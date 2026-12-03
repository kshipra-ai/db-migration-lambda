-- V230: phone numbers are stored normalized, and rewards unlock only once per phone number.
--
-- Found by the 2026-12-01 review (dev). Starts from V226's release_profile_completion_rewards.
--  1. Phone numbers were stored exactly as typed, so "(416) 555-1234", "4165551234" and
--     "+14165551234" counted as different numbers and each could verify a separate account (the
--     unique index V145 compares the raw text). New: kshipra_core.normalize_phone() (same rules as
--     auth-lambda's normalizePhoneNumber, which now stores normalized numbers) and existing numbers
--     are normalized once here.
--  2. "One account per phone" only covered accounts verified right now: changing your phone, or
--     deleting the account and signing up again, freed the number for a new account, which then
--     unlocked the signup bonus (points + a real tree) and held referral cash again. New: a
--     permanent record of phones that have unlocked rewards (no link to user_profile, so deleting
--     an account doesn't erase it). release_profile_completion_rewards pays nothing when the
--     user's phone already unlocked rewards for another account.
-- Additive: new function and table; phone_number values are rewritten to their normalized form.

CREATE OR REPLACE FUNCTION kshipra_core.normalize_phone(p TEXT)
RETURNS TEXT AS $$
    SELECT CASE
        WHEN p IS NULL OR btrim(p) = '' THEN NULL
        WHEN length(regexp_replace(p, '\D', '', 'g')) = 10 THEN '+1' || regexp_replace(p, '\D', '', 'g')
        WHEN length(regexp_replace(p, '\D', '', 'g')) > 7 THEN '+' || regexp_replace(p, '\D', '', 'g')
        ELSE NULL
    END
$$ LANGUAGE sql IMMUTABLE;

-- Normalize stored numbers (dev had none that collide after normalizing).
UPDATE kshipra_core.user_profile
SET phone_number = kshipra_core.normalize_phone(phone_number)
WHERE phone_number IS NOT NULL AND phone_number <> ''
  AND kshipra_core.normalize_phone(phone_number) IS NOT NULL
  AND phone_number <> kshipra_core.normalize_phone(phone_number);

CREATE TABLE IF NOT EXISTS kshipra_core.reward_unlocked_phones (
    phone       TEXT PRIMARY KEY,
    user_id     TEXT NOT NULL,
    unlocked_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE kshipra_core.reward_unlocked_phones IS
'Phone numbers (normalized) that have unlocked the signup bonus / referral rewards, and for which account. Permanent - survives account deletion - so a number unlocks rewards only once (V230).';

-- Backfill: verified phones of accounts that already received the bonus.
INSERT INTO kshipra_core.reward_unlocked_phones (phone, user_id, unlocked_at)
SELECT DISTINCT ON (kshipra_core.normalize_phone(up.phone_number))
       kshipra_core.normalize_phone(up.phone_number), up.user_id, COALESCE(up.signup_bonus_granted_at, NOW())
FROM kshipra_core.user_profile up
WHERE up.signup_bonus_granted_at IS NOT NULL
  AND COALESCE(up.mobile_verified, false)
  AND kshipra_core.normalize_phone(up.phone_number) IS NOT NULL
ORDER BY kshipra_core.normalize_phone(up.phone_number), up.signup_bonus_granted_at
ON CONFLICT (phone) DO NOTHING;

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
            UPDATE kshipra_core.user_profile up
            SET signup_bonus_points = 0,
                signup_bonus_granted_at = COALESCE(up.signup_bonus_granted_at, NOW())
            WHERE up.user_id = p_user_id;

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
GRANT EXECUTE ON FUNCTION kshipra_core.normalize_phone(TEXT) TO kshipra_admin;
GRANT SELECT, INSERT ON kshipra_core.reward_unlocked_phones TO kshipra_admin;
