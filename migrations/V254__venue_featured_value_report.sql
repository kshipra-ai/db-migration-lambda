-- V254: what featured ads have given each venue, all-time and live (2026-12-17)
--
-- The admin venue table showed the ad's effect only from the daily ranking (venue_featured_allocations),
-- which is computed only while there is a daily budget - so with budget $0 nothing was shown. This
-- function works it out from the raw records, whatever the budget, for the admin Venue Rewards page.
-- Read-only; changes no money or rules.
--
--   people_shown / people_held_back  venue_featured_exposures (shown / holdout group)
--   nearby_shown        shown users in the same postal area or city when picked
--   new_people_shown    shown users who had never visited the venue when picked
--   ads_watched(_30d, _today)  completed featured views of the venue's ad (kshipra_earnings
--                       source_type 'featured_venue_ad')
--   paid_points / paid_cents   what ScanCent paid those viewers
--   shown_new_visits / holdout_new_visits  of each group, how many then came to the venue as a NEW
--                       customer (no visit in new_customer_days before) within attribution_days -
--                       same rule as the ranking (V247), but all-time
--   extra_visits        visits the ad really caused: shown_new_visits minus what the shown group
--                       would have done anyway at the held-back group's rate (NULL until both groups
--                       have someone)

CREATE OR REPLACE FUNCTION kshipra_core.venue_featured_value(p_partner_id UUID)
RETURNS TABLE (
    people_shown        INTEGER,
    people_held_back    INTEGER,
    nearby_shown        INTEGER,
    new_people_shown    INTEGER,
    ads_watched         INTEGER,
    ads_watched_30d     INTEGER,
    ads_watched_today   INTEGER,
    paid_points         BIGINT,
    paid_cents          BIGINT,
    shown_new_visits    INTEGER,
    holdout_new_visits  INTEGER,
    extra_visits        INTEGER
) AS $$
DECLARE
    v_cfg     JSONB := kshipra_core.featured_venue_ads_config();
    v_attr    INTEGER := LEAST(GREATEST(COALESCE((v_cfg->>'attribution_days')::int, 14), 1), 90);
    v_newcust INTEGER := LEAST(GREATEST(COALESCE((v_cfg->>'new_customer_days')::int, 60), 0), 365);
BEGIN
    RETURN QUERY
    WITH ex AS (
        SELECT e.exposure_group, e.nearness, e.customer_status,
               (EXISTS (SELECT 1 FROM kshipra_core.v_venue_scans vs
                         WHERE vs.partner_id = e.partner_id AND vs.user_id = e.user_id
                           AND vs.scanned_at >  e.exposed_at
                           AND vs.scanned_at <= e.exposed_at + make_interval(days => v_attr))
                AND NOT EXISTS (SELECT 1 FROM kshipra_core.v_venue_scans vs
                                 WHERE vs.partner_id = e.partner_id AND vs.user_id = e.user_id
                                   AND vs.scanned_at <= e.exposed_at
                                   AND vs.scanned_at >  e.exposed_at - make_interval(days => v_newcust))) AS new_visit
        FROM kshipra_core.venue_featured_exposures e
        WHERE e.partner_id = p_partner_id
    ), g AS (
        SELECT COUNT(*) FILTER (WHERE exposure_group = 'shown')::int AS n1,
               COUNT(*) FILTER (WHERE exposure_group = 'holdout')::int AS n0,
               COUNT(*) FILTER (WHERE exposure_group = 'shown' AND nearness IN ('postal_area', 'city'))::int AS near,
               COUNT(*) FILTER (WHERE exposure_group = 'shown' AND customer_status = 'new')::int AS newp,
               COUNT(*) FILTER (WHERE exposure_group = 'shown' AND new_visit)::int AS x1,
               COUNT(*) FILTER (WHERE exposure_group = 'holdout' AND new_visit)::int AS x0
        FROM ex
    ), w AS (
        SELECT COUNT(*)::int AS n,
               COUNT(*) FILTER (WHERE ke.earned_at >= (NOW() AT TIME ZONE 'UTC') - INTERVAL '30 days')::int AS n30,
               COUNT(*) FILTER (WHERE ke.earned_at >= kshipra_core.toronto_day_start_utc())::int AS ntoday,
               COALESCE(SUM(ke.user_rewards_points), 0)::bigint AS pts,
               COALESCE(SUM(ke.cashback_cents), 0)::bigint AS cents
        FROM kshipra_core.kshipra_earnings ke
        JOIN kshipra_core.campaigns c ON c.campaign_id::varchar = ke.campaign_id
        WHERE ke.source_type = 'featured_venue_ad' AND c.partner_id = p_partner_id
    )
    SELECT g.n1, g.n0, g.near, g.newp, w.n, w.n30, w.ntoday, w.pts, w.cents, g.x1, g.x0,
           CASE WHEN g.n1 > 0 AND g.n0 > 0
                THEN GREATEST(ROUND(g.x1 - g.n1 * (g.x0::numeric / g.n0)), 0)::int
           END
    FROM g, w;
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION kshipra_core.venue_featured_value(UUID) IS
'V254: all-time value featured ads gave a venue (reach, views, what ScanCent paid viewers, new and extra visits vs the held-back group). Read-only; for the admin Venue Rewards page.';

GRANT EXECUTE ON FUNCTION kshipra_core.venue_featured_value(UUID) TO kshipra_admin;
