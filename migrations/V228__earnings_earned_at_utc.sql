-- V228: kshipra_earnings.earned_at is UTC for every row.
--
-- earned_at is TIMESTAMP WITHOUT TIME ZONE. The brand-ad function (complete_deep_link_view_session)
-- and admin-lambda write UTC, but survey-rewards-lambda's DB session runs in America/Toronto, so its
-- NOW() stored Toronto local time for the ad and survey earnings it writes (google_ad, unity_ad,
-- ironsource_ad, survey, survey_bonus, offerwall). Reports that group or filter by time were 4-5
-- hours off for those rows. Decision 2026-11-30: UTC everywhere. survey-rewards-lambda now writes
-- (NOW() AT TIME ZONE 'UTC'); this migration converts the rows it wrote before that.
--
-- Which rows: those six source types, except rows an admin created by resolving a failed-credit
-- ticket (metadata.resolved_by = 'admin'; admin-lambda already wrote UTC), and only rows written
-- before the UTC code went live in this environment:
--   * system_configurations 'earned_at_utc_since' {"since": "<UTC timestamp>"} when present
--     (dev: set to when the new survey-rewards-lambda was deployed, 2026-12-01 00:18:53 UTC)
--   * otherwise every such row - correct as long as this migration runs BEFORE the new
--     survey-rewards-lambda is deployed (the documented release order: migrations first).
-- Toronto local -> UTC uses the zone rules for each row's own date, so daylight saving is right.
-- Must run exactly once (the migration runner guarantees this); running it again would shift rows twice.

DO $$
DECLARE
    v_cutoff TIMESTAMP;
    v_rows   INTEGER;
BEGIN
    SELECT (config_value->>'since')::TIMESTAMP
      INTO v_cutoff
      FROM kshipra_core.system_configurations
     WHERE config_key = 'earned_at_utc_since';

    UPDATE kshipra_core.kshipra_earnings
       SET earned_at = (earned_at AT TIME ZONE 'America/Toronto') AT TIME ZONE 'UTC'
     WHERE source_type IN ('google_ad', 'unity_ad', 'ironsource_ad', 'survey', 'survey_bonus', 'offerwall')
       AND COALESCE(metadata->>'resolved_by', '') <> 'admin'
       AND earned_at < COALESCE(v_cutoff, 'infinity'::TIMESTAMP);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RAISE NOTICE 'V228: converted % kshipra_earnings rows from Toronto time to UTC (cutoff %)', v_rows, COALESCE(v_cutoff::TEXT, 'none');
END $$;
