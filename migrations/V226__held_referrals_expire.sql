-- V226: Held referrals expire after referral_expiry_days (30) and free the referrer's slot.
--
-- Since V221 a referral applied before the new user completes their profile is held
-- (reward rows 'awaiting_profile'), but the referral already counts toward the referrer's
-- max_referrals_per_user. If the friend never completes, that slot was used up for good.
-- Decision 2026-11-30: a held referral not completed within referral_expiry_days (the same admin
-- setting that limits how long a sent code is valid; 30 by default) expires:
--   * the referral -> status 'expired' (the cap counts only 'completed'), so the slot is free again
--   * both held reward rows -> 'expired' (nothing is paid)
-- Expiry runs lazily: in referral-lambda before the referrer's cap is checked, and in
-- release_profile_completion_rewards before held rewards are paid (a friend completing on day 40
-- still gets the welcome bonus, but no referral cash).
-- Additive only.

CREATE OR REPLACE FUNCTION kshipra_core.referral_hold_days()
RETURNS INTEGER AS $$
    SELECT COALESCE(NULLIF((config_value->>'referral_expiry_days'), '')::INTEGER, 30)
    FROM kshipra_core.system_configurations
    WHERE config_key = 'referral_system' AND is_active = true
    UNION ALL SELECT 30
    LIMIT 1;
$$ LANGUAGE sql STABLE;

-- Expires held referrals older than referral_hold_days() for a referrer and/or a referee.
-- Returns how many referrals expired.
CREATE OR REPLACE FUNCTION kshipra_core.expire_held_referrals(p_referrer_user_id TEXT, p_referred_user_id TEXT)
RETURNS INTEGER AS $$
DECLARE
    v_days INTEGER := GREATEST(kshipra_core.referral_hold_days(), 1);
    v_count INTEGER := 0;
BEGIN
    WITH stale AS (
        SELECT r.referral_id
        FROM kshipra_core.referrals r
        WHERE (p_referrer_user_id IS NULL OR r.referrer_user_id = p_referrer_user_id)
          AND (p_referred_user_id IS NULL OR r.referred_user_id = p_referred_user_id)
          AND (p_referrer_user_id IS NOT NULL OR p_referred_user_id IS NOT NULL)
          AND r.status = 'completed'
          AND COALESCE(r.completed_at, r.created_at) < NOW() - make_interval(days => v_days)
          AND EXISTS (SELECT 1 FROM kshipra_core.referral_rewards rr
                      WHERE rr.referral_id = r.referral_id AND rr.status = 'awaiting_profile')
        FOR UPDATE OF r
    ), rew AS (
        UPDATE kshipra_core.referral_rewards rr SET status = 'expired'
        FROM stale WHERE rr.referral_id = stale.referral_id AND rr.status = 'awaiting_profile'
        RETURNING rr.referral_id
    )
    UPDATE kshipra_core.referrals r SET status = 'expired'
    FROM stale WHERE r.referral_id = stale.referral_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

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
GRANT EXECUTE ON FUNCTION kshipra_core.expire_held_referrals(TEXT, TEXT) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.referral_hold_days() TO kshipra_admin;
