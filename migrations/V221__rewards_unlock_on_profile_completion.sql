-- V221: Signup bonus and referral cash unlock only when the user completes their profile.
--
-- Fake / bot accounts were the multiplier for farming: the signup bonus (points + real trees)
-- was granted at account creation and referral cash was credited to both sides as soon as a
-- code was applied. Completing the profile requires a verified phone number, and a phone can
-- be verified on only one account, so each bonus now costs a real phone.
--
-- New behaviour (auth-lambda + referral-lambda):
--   * New users start with 0 points / 0 trees; the bonus is held (signup_bonus_granted_at NULL).
--   * A referral code applied before the profile is complete creates both rewards with status
--     'awaiting_profile' and credits nothing.
--   * When profile_completed becomes true, auth-lambda calls
--     release_profile_completion_rewards(), which credits both exactly once.
-- Existing users already received their bonus at signup, so they are marked as granted.
-- Additive only.

ALTER TABLE kshipra_core.user_profile
  ADD COLUMN IF NOT EXISTS signup_bonus_granted_at TIMESTAMPTZ;

COMMENT ON COLUMN kshipra_core.user_profile.signup_bonus_granted_at IS
  'When the signup bonus was credited (V221: on profile completion). NULL = not yet granted.';

-- Everyone who exists today got the bonus (or none, if it was disabled) when they signed up.
UPDATE kshipra_core.user_profile
SET signup_bonus_granted_at = COALESCE(created_at, NOW())
WHERE signup_bonus_granted_at IS NULL;

-- Allow the new referral reward status (widened, nothing removed).
ALTER TABLE kshipra_core.referral_rewards DROP CONSTRAINT IF EXISTS referral_rewards_status_check;
ALTER TABLE kshipra_core.referral_rewards ADD CONSTRAINT referral_rewards_status_check
  CHECK (status IN ('pending', 'credited', 'failed', 'expired', 'awaiting_profile'));

CREATE INDEX IF NOT EXISTS idx_referral_rewards_awaiting_profile
  ON kshipra_core.referral_rewards (referral_id)
  WHERE status = 'awaiting_profile';

-- Credits the held signup bonus and referral cash for a user whose profile is complete.
-- Idempotent: the bonus is guarded by signup_bonus_granted_at, referral rewards by their
-- status, all under row locks, so calling it twice (or in parallel) credits once.
-- p_bonus_points / p_bonus_trees are the admin signup-bonus config read by auth-lambda
-- (same function as before), so 'disabled' and defaults behave exactly as they did.
CREATE OR REPLACE FUNCTION kshipra_core.release_profile_completion_rewards(
    p_user_id TEXT,
    p_bonus_points INTEGER,
    p_bonus_trees INTEGER
)
RETURNS TABLE (
    bonus_points INTEGER,
    bonus_trees INTEGER,
    referral_cash_cents INTEGER,
    rewards_earned INTEGER,
    trees_planted INTEGER
) AS $$
DECLARE
    v_role TEXT;
    v_completed BOOLEAN;
    v_granted_at TIMESTAMPTZ;
    v_points INTEGER := 0;
    v_trees INTEGER := 0;
    v_referee_cash NUMERIC := 0;
    r RECORD;
BEGIN
    SELECT up.role, COALESCE(up.profile_completed, false), up.signup_bonus_granted_at
    INTO v_role, v_completed, v_granted_at
    FROM kshipra_core.user_profile up
    WHERE up.user_id = p_user_id AND COALESCE(up.is_deleted, false) = false
    FOR UPDATE;

    IF NOT FOUND OR v_role <> 'user' OR NOT v_completed THEN
        RETURN QUERY SELECT 0, 0, 0,
            COALESCE((SELECT up.rewards_earned FROM kshipra_core.user_profile up WHERE up.user_id = p_user_id), 0),
            COALESCE((SELECT up.trees_planted FROM kshipra_core.user_profile up WHERE up.user_id = p_user_id), 0);
        RETURN;
    END IF;

    -- 1. Signup bonus, once
    IF v_granted_at IS NULL THEN
        v_points := GREATEST(COALESCE(p_bonus_points, 0), 0);
        v_trees := GREATEST(COALESCE(p_bonus_trees, 0), 0);
        UPDATE kshipra_core.user_profile up
        SET rewards_earned = COALESCE(up.rewards_earned, 0) + v_points,
            trees_planted = COALESCE(up.trees_planted, 0) + v_trees,
            signup_bonus_points = v_points,
            signup_bonus_granted_at = NOW()
        WHERE up.user_id = p_user_id;
    END IF;

    -- 2. Referral rewards held for this user's referral (both sides), once.
    --    Same rules as the immediate credit in referral-lambda (creditReferralCashRewards):
    --    referee reward -> 'credited' (cash added for a cashback type);
    --    referrer reward -> cash added + 'credited' for a cashback type, else 'pending'.
    FOR r IN
        SELECT rr.reward_id, rr.user_id, rr.reward_type, rr.reward_amount
        FROM kshipra_core.referral_rewards rr
        JOIN kshipra_core.referrals ref ON ref.referral_id = rr.referral_id
        WHERE ref.referred_user_id = p_user_id
          AND rr.status = 'awaiting_profile'
        FOR UPDATE OF rr
    LOOP
        IF r.user_id = p_user_id THEN
            IF r.reward_type = 'cashback' THEN
                UPDATE kshipra_core.user_profile up
                SET cash_balance = COALESCE(up.cash_balance, 0) + (r.reward_amount / 100.0)
                WHERE up.user_id = p_user_id;
                v_referee_cash := v_referee_cash + r.reward_amount;
            END IF;
            UPDATE kshipra_core.referral_rewards SET status = 'credited', credited_at = NOW() WHERE reward_id = r.reward_id;
        ELSE
            IF r.reward_type = 'cashback' THEN
                UPDATE kshipra_core.user_profile up
                SET cash_balance = COALESCE(up.cash_balance, 0) + (r.reward_amount / 100.0)
                WHERE up.user_id = r.user_id;
                UPDATE kshipra_core.referral_rewards SET status = 'credited', credited_at = NOW() WHERE reward_id = r.reward_id;
            ELSE
                UPDATE kshipra_core.referral_rewards SET status = 'pending' WHERE reward_id = r.reward_id;
            END IF;
        END IF;
    END LOOP;

    RETURN QUERY
    SELECT v_points, v_trees, v_referee_cash::INTEGER, COALESCE(up.rewards_earned, 0), COALESCE(up.trees_planted, 0)
    FROM kshipra_core.user_profile up WHERE up.user_id = p_user_id;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION kshipra_core.release_profile_completion_rewards(TEXT, INTEGER, INTEGER) TO kshipra_admin;
