-- V248: the 12 AM job releases only buckets started BEFORE today's Toronto midnight (2026-12-16)
--
-- V246's release_held_earnings() emptied every bucket. The EventBridge schedule fires at 00:00 and
-- may retry for up to an hour, so a run at 00:40 would also free what users earned between 00:00
-- and 00:40 - money that should stay held until the NEXT midnight. Now a bucket whose held_since is
-- today (Toronto) is left alone. A bucket only ever holds one day's earnings (the earnings trigger
-- starts a new bucket when the old one is from an earlier day), so this frees exactly yesterday's
-- and older. Running it late, twice, or after a missed night is still safe.
-- Everything else in V246 (trigger, user_held_earnings, tips, ledger, run row) is unchanged.

CREATE OR REPLACE FUNCTION kshipra_core.release_held_earnings()
RETURNS TABLE (released_users INTEGER, released_points BIGINT, released_cash_cents BIGINT) AS $$
DECLARE
    v_started TIMESTAMPTZ := clock_timestamp();
    v_day_start TIMESTAMPTZ := (date_trunc('day', clock_timestamp() AT TIME ZONE 'America/Toronto')) AT TIME ZONE 'America/Toronto';
    v_users INTEGER := 0;
    v_points BIGINT := 0;
    v_cash BIGINT := 0;
BEGIN
    WITH released AS (
        UPDATE kshipra_core.user_profile up
        SET held_points = 0, held_cash_cents = 0, held_since = NULL
        FROM (SELECT u.user_id, u.held_points AS old_points, u.held_cash_cents AS old_cash
                FROM kshipra_core.user_profile u
               WHERE (u.held_points > 0 OR u.held_cash_cents > 0)
                 AND (u.held_since IS NULL OR u.held_since < v_day_start)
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
'V248: releases held buckets started before today''s Toronto midnight (12 AM job, EventBridge Scheduler -> redemption-lambda task release_held_earnings). Today''s buckets stay held. Idempotent; ledger + run row.';

GRANT EXECUTE ON FUNCTION kshipra_core.release_held_earnings() TO kshipra_admin;
