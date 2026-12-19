-- V246: held earnings become a real bucket, released at 12 AM Toronto by a scheduled job (decided 2026-12-16)
--
-- V245 computed "held" on the fly (brand-ad earnings since today's Toronto midnight). Now:
--   * user_profile.held_points / held_cash_cents hold today's brand-ad points and cashback while
--     points_hold_config.instant_redemption_enabled = false. They stay INCLUDED in rewards_earned /
--     cash_balance (every balance screen and report is unchanged); they are only not spendable,
--     except for a tip.
--   * The bucket is filled by a trigger on kshipra_earnings (scan_earn / featured_venue_ad rows), in
--     the same transaction as the credit, so complete_deep_link_view_session (V245) is unchanged.
--   * release_held_earnings() empties every bucket. It is run at 00:00 America/Toronto by EventBridge
--     Scheduler -> redemption-lambda {"task": "release_held_earnings"} (aws-terraform
--     held_earnings_release.tf). Idempotent; every change is written to held_earnings_ledger.
--   * A tip spends held points/cash first (redemption-lambda decrements the bucket).
--   * Safety net: a bucket filled before today's Toronto midnight is treated as released
--     (user_held_earnings returns 0, the next credit starts a new bucket), so a missed or failed
--     run never keeps anyone's money locked longer than the night.
--   * Switching instant redemption on makes all held earnings spendable right away (the job then
--     empties the buckets at midnight).
-- Spend paths (redemption-lambda, payouts-lambda) keep calling user_held_earnings() - same result shape.

ALTER TABLE kshipra_core.user_profile
    ADD COLUMN IF NOT EXISTS held_points INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS held_cash_cents INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS held_since TIMESTAMPTZ;

COMMENT ON COLUMN kshipra_core.user_profile.held_points IS
'V246: brand-ad points earned today that are on hold until 12 AM Toronto (included in rewards_earned). Released by release_held_earnings().';
COMMENT ON COLUMN kshipra_core.user_profile.held_cash_cents IS
'V246: brand-ad cashback (cents) earned today that is on hold until 12 AM Toronto (included in cash_balance).';

CREATE INDEX IF NOT EXISTS idx_user_profile_held
    ON kshipra_core.user_profile(user_id)
    WHERE held_points > 0 OR held_cash_cents > 0;

CREATE TABLE IF NOT EXISTS kshipra_core.held_earnings_ledger (
    ledger_id       BIGSERIAL PRIMARY KEY,
    user_id         TEXT NOT NULL,
    points_change   INTEGER NOT NULL,
    cash_cents_change INTEGER NOT NULL,
    reason          VARCHAR(20) NOT NULL CHECK (reason IN ('earned', 'tip', 'released', 'expired_bucket')),
    reference_id    TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_held_earnings_ledger_user
    ON kshipra_core.held_earnings_ledger(user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS kshipra_core.held_earnings_release_runs (
    run_id          BIGSERIAL PRIMARY KEY,
    released_users  INTEGER NOT NULL,
    released_points BIGINT NOT NULL,
    released_cash_cents BIGINT NOT NULL,
    started_at      TIMESTAMPTZ NOT NULL,
    finished_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE kshipra_core.held_earnings_release_runs IS
'V246: one row per run of release_held_earnings() (12 AM Toronto job). An empty night still writes a row, so a missing row = the job did not run.';

-- Is the hold on? (instant redemption off)
CREATE OR REPLACE FUNCTION kshipra_core.points_hold_active()
RETURNS BOOLEAN AS $$
    SELECT NOT COALESCE(
        (SELECT (sc.config_value->>'instant_redemption_enabled')::boolean
           FROM kshipra_core.system_configurations sc
          WHERE sc.config_key = 'points_hold_config' AND sc.is_active = TRUE),
        TRUE);
$$ LANGUAGE sql STABLE;

-- Fill the bucket when a brand-ad earning is recorded (same transaction as the credit).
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
    IF (v_points = 0 AND v_cash = 0) OR NOT kshipra_core.points_hold_active() THEN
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

DROP TRIGGER IF EXISTS trg_hold_brand_ad_earnings ON kshipra_core.kshipra_earnings;
CREATE TRIGGER trg_hold_brand_ad_earnings
    AFTER INSERT ON kshipra_core.kshipra_earnings
    FOR EACH ROW
    WHEN (NEW.source_type IN ('scan_earn', 'featured_venue_ad'))
    EXECUTE FUNCTION kshipra_core.trg_hold_brand_ad_earnings();

-- Held amounts for a user (same result shape as V245). 0, 0 when instant redemption is on or the
-- bucket is from before today's midnight (safety net if the job missed a night).
CREATE OR REPLACE FUNCTION kshipra_core.user_held_earnings(p_user_id TEXT)
RETURNS TABLE (held_points INTEGER, held_cash_cents INTEGER) AS $$
BEGIN
    IF NOT kshipra_core.points_hold_active() THEN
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
'V246: the user''s held bucket (user_profile.held_points / held_cash_cents), released at 12 AM Toronto by release_held_earnings(). 0, 0 when instant redemption is on or the bucket is from before today.';

-- A tip spends held earnings first (called by redemption-lambda in the tip''s transaction).
CREATE OR REPLACE FUNCTION kshipra_core.use_held_earnings_for_tip(
    p_user_id TEXT, p_points INTEGER, p_cash_cents INTEGER, p_reference TEXT)
RETURNS VOID AS $$
DECLARE
    v_points INTEGER;
    v_cash INTEGER;
BEGIN
    SELECT h.held_points, h.held_cash_cents INTO v_points, v_cash
    FROM kshipra_core.user_held_earnings(p_user_id) h;

    v_points := LEAST(COALESCE(v_points, 0), GREATEST(COALESCE(p_points, 0), 0));
    v_cash := LEAST(COALESCE(v_cash, 0), GREATEST(COALESCE(p_cash_cents, 0), 0));
    IF v_points = 0 AND v_cash = 0 THEN
        RETURN;
    END IF;

    UPDATE kshipra_core.user_profile up
    SET held_points = up.held_points - v_points,
        held_cash_cents = up.held_cash_cents - v_cash
    WHERE up.user_id = p_user_id;

    INSERT INTO kshipra_core.held_earnings_ledger (user_id, points_change, cash_cents_change, reason, reference_id)
    VALUES (p_user_id, -v_points, -v_cash, 'tip', p_reference);
END;
$$ LANGUAGE plpgsql;

-- 12 AM Toronto job: release every bucket. Safe to run any number of times.
CREATE OR REPLACE FUNCTION kshipra_core.release_held_earnings()
RETURNS TABLE (released_users INTEGER, released_points BIGINT, released_cash_cents BIGINT) AS $$
DECLARE
    v_started TIMESTAMPTZ := clock_timestamp();
    v_users INTEGER := 0;
    v_points BIGINT := 0;
    v_cash BIGINT := 0;
BEGIN
    WITH released AS (
        UPDATE kshipra_core.user_profile up
        SET held_points = 0, held_cash_cents = 0, held_since = NULL
        FROM (SELECT u.user_id, u.held_points AS old_points, u.held_cash_cents AS old_cash
                FROM kshipra_core.user_profile u
               WHERE u.held_points > 0 OR u.held_cash_cents > 0
               FOR UPDATE) old
        WHERE up.user_id = old.user_id
        RETURNING up.user_id, old.old_points, old.old_cash
    ), logged AS (
        INSERT INTO kshipra_core.held_earnings_ledger (user_id, points_change, cash_cents_change, reason)
        SELECT r.user_id, -r.old_points, -r.old_cash, 'released' FROM released r
        RETURNING 1
    )
    SELECT COUNT(*)::int, COALESCE(SUM(r.old_points), 0), COALESCE(SUM(r.old_cash), 0)
    INTO v_users, v_points, v_cash
    FROM released r;

    INSERT INTO kshipra_core.held_earnings_release_runs (released_users, released_points, released_cash_cents, started_at)
    VALUES (v_users, v_points, v_cash, v_started);

    RETURN QUERY SELECT v_users, v_points, v_cash;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION kshipra_core.release_held_earnings IS
'V246: releases every held bucket (12 AM America/Toronto, EventBridge Scheduler -> redemption-lambda task release_held_earnings). Idempotent; ledger + run row.';

GRANT EXECUTE ON FUNCTION kshipra_core.points_hold_active() TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.user_held_earnings(TEXT) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.use_held_earnings_for_tip(TEXT, INTEGER, INTEGER, TEXT) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.release_held_earnings() TO kshipra_admin;
GRANT SELECT, INSERT ON kshipra_core.held_earnings_ledger TO kshipra_admin;
GRANT SELECT, INSERT ON kshipra_core.held_earnings_release_runs TO kshipra_admin;
GRANT USAGE ON SEQUENCE kshipra_core.held_earnings_ledger_ledger_id_seq TO kshipra_admin;
GRANT USAGE ON SEQUENCE kshipra_core.held_earnings_release_runs_run_id_seq TO kshipra_admin;
