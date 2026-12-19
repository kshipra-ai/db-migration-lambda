-- V249: the 12 AM points hold can be set per user by an admin (2026-12-16)
--
-- Until now the hold was one global switch (system_configurations 'points_hold_config'
-- .instant_redemption_enabled). Now an admin can set it for one user (Admin -> Venue Rewards):
--   user_points_hold_override.instant_redemption_enabled = true  -> that user is never held
--                                                        = false -> that user is held until 12 AM
--   no row                                                       -> the global switch applies (as before)
-- Only the switch lookup changes: points_hold_active(user_id) is used by the earnings trigger and by
-- user_held_earnings() (balance API, redeem / donate / payout checks, tips). The held bucket, the
-- 12 AM job (V248), tips and the ledger are unchanged.
-- Switching a user to instant mid-day: user_held_earnings() returns 0 for them, so today's bucket is
-- usable at once (it is cleared by the 12 AM job as usual). Switching to hold: only earnings from then on
-- are held. The global points_hold_active() stays as it is.

CREATE TABLE IF NOT EXISTS kshipra_core.user_points_hold_override (
    user_id                    TEXT PRIMARY KEY REFERENCES kshipra_core.user_profile(user_id) ON DELETE CASCADE,
    instant_redemption_enabled BOOLEAN NOT NULL,
    updated_by                 TEXT,
    updated_at                 TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE kshipra_core.user_points_hold_override IS
'V249: per-user 12 AM points hold set by an admin. instant_redemption_enabled true = never held, false = held until 12 AM Toronto. No row = the global points_hold_config switch.';

-- Is the hold on for this user? Their own setting, else the global switch.
CREATE OR REPLACE FUNCTION kshipra_core.points_hold_active(p_user_id TEXT)
RETURNS BOOLEAN AS $$
    SELECT COALESCE(
        (SELECT NOT o.instant_redemption_enabled
           FROM kshipra_core.user_points_hold_override o
          WHERE o.user_id = p_user_id),
        kshipra_core.points_hold_active());
$$ LANGUAGE sql STABLE;

-- Same as V246, but the hold is checked for the earning user.
CREATE OR REPLACE FUNCTION kshipra_core.trg_hold_brand_ad_earnings()
RETURNS TRIGGER AS $$
DECLARE
    v_points INTEGER := GREATEST(COALESCE(NEW.user_rewards_points, 0), 0);
    v_cash INTEGER := GREATEST(COALESCE(NEW.cashback_cents, 0), 0);
    v_day_start TIMESTAMPTZ := (date_trunc('day', clock_timestamp() AT TIME ZONE 'America/Toronto')) AT TIME ZONE 'America/Toronto';
    v_old_points INTEGER;
    v_old_cash INTEGER;
    v_old_since TIMESTAMPTZ;
BEGIN
    IF (v_points = 0 AND v_cash = 0) OR NOT kshipra_core.points_hold_active(NEW.user_id) THEN
        RETURN NEW;
    END IF;

    SELECT up.held_points, up.held_cash_cents, up.held_since
    INTO v_old_points, v_old_cash, v_old_since
    FROM kshipra_core.user_profile up
    WHERE up.user_id = NEW.user_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    -- A bucket from before today's midnight (job missed) is released, not carried over.
    IF v_old_since IS NOT NULL AND v_old_since < v_day_start AND (v_old_points > 0 OR v_old_cash > 0) THEN
        INSERT INTO kshipra_core.held_earnings_ledger (user_id, points_change, cash_cents_change, reason)
        VALUES (NEW.user_id, -v_old_points, -v_old_cash, 'expired_bucket');
        v_old_points := 0;
        v_old_cash := 0;
    END IF;

    UPDATE kshipra_core.user_profile up
    SET held_points = v_old_points + v_points,
        held_cash_cents = v_old_cash + v_cash,
        held_since = CASE WHEN v_old_points + v_old_cash = 0 THEN clock_timestamp() ELSE up.held_since END
    WHERE up.user_id = NEW.user_id;

    INSERT INTO kshipra_core.held_earnings_ledger (user_id, points_change, cash_cents_change, reason, reference_id)
    VALUES (NEW.user_id, v_points, v_cash, 'earned', NEW.campaign_id);

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Same as V246, but the hold is checked for this user.
CREATE OR REPLACE FUNCTION kshipra_core.user_held_earnings(p_user_id TEXT)
RETURNS TABLE (held_points INTEGER, held_cash_cents INTEGER) AS $$
BEGIN
    IF NOT kshipra_core.points_hold_active(p_user_id) THEN
        RETURN QUERY SELECT 0, 0;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT COALESCE(MAX(CASE WHEN up.held_since >= (date_trunc('day', clock_timestamp() AT TIME ZONE 'America/Toronto')) AT TIME ZONE 'America/Toronto'
                             THEN up.held_points END), 0)::INTEGER,
           COALESCE(MAX(CASE WHEN up.held_since >= (date_trunc('day', clock_timestamp() AT TIME ZONE 'America/Toronto')) AT TIME ZONE 'America/Toronto'
                             THEN up.held_cash_cents END), 0)::INTEGER
    FROM kshipra_core.user_profile up
    WHERE up.user_id = p_user_id;
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION kshipra_core.user_held_earnings IS
'V249 (V246 + per-user switch): the user''s held bucket (user_profile.held_points / held_cash_cents), released at 12 AM Toronto by release_held_earnings(). 0, 0 when the hold is off for this user (their own setting, else the global switch) or the bucket is from before today.';

GRANT EXECUTE ON FUNCTION kshipra_core.points_hold_active(TEXT) TO kshipra_admin;
GRANT SELECT, INSERT, UPDATE, DELETE ON kshipra_core.user_points_hold_override TO kshipra_admin;
