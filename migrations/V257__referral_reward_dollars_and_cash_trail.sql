-- V257: referral reward amounts in dollars + a money trail for referral cash.
--
-- 1. referral_rewards.reward_amount has always held CAD CENTS (50 = $0.50); every payment path divides
--    by 100. The column had no unit, so admin screens showed "50.00" next to "CAD". It stays in cents
--    (payment code depends on it); a generated column reward_amount_cad holds the same value in dollars
--    for reports and admin screens.
-- 2. Referral cash credits now write a 'referral_cash_credited' row to user_activity_log in the same
--    transaction as the cash (amount, side, reward_id, balance after). referral-lambda writes the same
--    row for an immediate credit. release_profile_completion_rewards below is V234's function with only
--    those two inserts added.
-- Additive only.

ALTER TABLE kshipra_core.referral_rewards
    ADD COLUMN IF NOT EXISTS reward_amount_cad NUMERIC(10,2)
    GENERATED ALWAYS AS (round(reward_amount / 100.0, 2)) STORED;

COMMENT ON COLUMN kshipra_core.referral_rewards.reward_amount IS
    'Reward amount in CAD CENTS (50 = $0.50). Dollars: reward_amount_cad.';
COMMENT ON COLUMN kshipra_core.referral_rewards.reward_amount_cad IS
    'reward_amount in CAD dollars (generated).';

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
    v_phone TEXT;
    v_phone_owner TEXT;
    r RECORD;
BEGIN
    SELECT up.role, COALESCE(up.profile_completed, false), up.signup_bonus_granted_at,
           kshipra_core.normalize_phone(up.phone_number)
    INTO v_role, v_completed, v_granted_at, v_phone
    FROM kshipra_core.user_profile up
    WHERE up.user_id = p_user_id AND COALESCE(up.is_deleted, false) = false
    FOR UPDATE;

    IF NOT FOUND OR v_role <> 'user' OR NOT v_completed THEN
        RETURN QUERY SELECT 0, 0, 0,
            COALESCE((SELECT up.rewards_earned FROM kshipra_core.user_profile up WHERE up.user_id = p_user_id), 0),
            COALESCE((SELECT up.trees_planted FROM kshipra_core.user_profile up WHERE up.user_id = p_user_id), 0);
        RETURN;
    END IF;

    -- V230: rewards unlock only once per phone number, ever. If this phone already unlocked rewards
    -- for another account (e.g. the number was moved to a new account, or the old account was
    -- deleted and the person signed up again), nothing is paid: the signup bonus is marked as
    -- handled with 0 points and any held referral for this user expires unpaid (both sides).
    IF v_phone IS NOT NULL THEN
        SELECT rup.user_id INTO v_phone_owner
        FROM kshipra_core.reward_unlocked_phones rup
        WHERE rup.phone = v_phone
        FOR UPDATE;

        IF v_phone_owner IS NOT NULL AND v_phone_owner <> p_user_id THEN
            -- V234: only a bonus that was never granted is marked as handled with 0 points. Since
            -- 2026-12-03 the signup bonus is granted at signup, so signup_bonus_points already
            -- records what this user got and must not be overwritten.
            UPDATE kshipra_core.user_profile up
            SET signup_bonus_points = 0,
                signup_bonus_granted_at = NOW()
            WHERE up.user_id = p_user_id
              AND up.signup_bonus_granted_at IS NULL;

            UPDATE kshipra_core.referral_rewards rr
            SET status = 'expired'
            FROM kshipra_core.referrals ref
            WHERE ref.referral_id = rr.referral_id
              AND ref.referred_user_id = p_user_id
              AND rr.status = 'awaiting_profile';
            UPDATE kshipra_core.referrals ref
            SET status = 'expired'
            WHERE ref.referred_user_id = p_user_id
              AND ref.status = 'pending';

            RETURN QUERY SELECT 0, 0, 0,
                COALESCE((SELECT up.rewards_earned FROM kshipra_core.user_profile up WHERE up.user_id = p_user_id), 0),
                COALESCE((SELECT up.trees_planted FROM kshipra_core.user_profile up WHERE up.user_id = p_user_id), 0);
            RETURN;
        END IF;

        IF v_phone_owner IS NULL THEN
            INSERT INTO kshipra_core.reward_unlocked_phones (phone, user_id)
            VALUES (v_phone, p_user_id)
            ON CONFLICT (phone) DO NOTHING;
        END IF;
    END IF;

    -- 1. Signup bonus, once. Since 2026-12-03 auth-lambda grants it at signup and sets
    --    signup_bonus_granted_at, so this only runs for users who signed up while it was held (V221).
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

    -- V226: a referral held longer than referral_expiry_days has expired - it frees the referrer's
    -- slot and is not paid (the welcome bonus above is unaffected).
    PERFORM kshipra_core.expire_held_referrals(NULL, p_user_id);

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
                -- V257: money trail for the cash just credited (same transaction).
                INSERT INTO kshipra_core.user_activity_log (user_id, activity_type, source, details)
                SELECT p_user_id::uuid, 'referral_cash_credited', 'referral',
                       jsonb_build_object('amount_cad', round(r.reward_amount / 100.0, 2), 'side', 'referee',
                         'reward_id', r.reward_id, 'released_by', 'profile_completion',
                         'cash_balance_after', up.cash_balance)
                FROM kshipra_core.user_profile up WHERE up.user_id = p_user_id;
            END IF;
            UPDATE kshipra_core.referral_rewards SET status = 'credited', credited_at = NOW() WHERE reward_id = r.reward_id;
        ELSE
            IF r.reward_type = 'cashback' THEN
                UPDATE kshipra_core.user_profile up
                SET cash_balance = COALESCE(up.cash_balance, 0) + (r.reward_amount / 100.0)
                WHERE up.user_id = r.user_id;
                -- V257: money trail for the cash just credited (same transaction).
                INSERT INTO kshipra_core.user_activity_log (user_id, activity_type, source, details)
                SELECT r.user_id::uuid, 'referral_cash_credited', 'referral',
                       jsonb_build_object('amount_cad', round(r.reward_amount / 100.0, 2), 'side', 'referrer',
                         'reward_id', r.reward_id, 'released_by', 'profile_completion',
                         'referee_user_id', p_user_id, 'cash_balance_after', up.cash_balance)
                FROM kshipra_core.user_profile up WHERE up.user_id = r.user_id;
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
