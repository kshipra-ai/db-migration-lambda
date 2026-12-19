-- V260: Fix the numbers on the business Insights / analytics screens.
--
-- Read by analytics-lambda only (GET /analytics/campaigns, /campaigns/{id}, /funnel, /qr-scans,
-- /redemptions). Column names, types and order are unchanged (CREATE OR REPLACE VIEW); one new
-- column is added at the END of brand_campaign_analytics (total_points_awarded).
-- Aggregated metrics only - no user-level rows or PII leave these views.
--
-- What was wrong (V49 / V96 definitions):
--  1. Redemptions were joined to a campaign by partner_id + the campaign's date range, so every
--     campaign of a business showed ALL of that business's redemptions (tips included).
--     redemptions has no campaign column, so a redemption now counts for a campaign only when
--     there is a real link: the redeeming customer completed a view of one of this business's
--     ads before creating the redemption. It goes to the LAST such ad (last-touch), so each
--     redemption counts for at most one campaign and per-campaign sums never double count.
--     Redemptions with no prior ad view stay business-level only (brand_redemption_analytics).
--     Tips (redemptions.purpose = 'tip', V212) are never counted as redemptions.
--  2. Views x redemptions were joined together (fan-out): points redeemed, views_last_24h/7d and
--     the funnel rates were multiplied. Every many-sided table is now aggregated per campaign in
--     its own LATERAL subquery (one row per campaign, uses the campaign_id / partner_id indexes).
--  3. QR numbers used qr_scans.campaign_id, which points to qr_campaigns (venue QR codes), never
--     to the brand ad, so they were always 0. An ad view reached through a venue QR is recorded
--     by complete_deep_link_view_session (V253) in kshipra_earnings.qr_code_id (one row per paid
--     view - the only per-event record, user_deep_link_views keeps one row per user+campaign),
--     plus the view row's qr_code_id for views started from a QR but not finished yet.
--  4. Points awarded: campaigns.total_points_awarded has not been written since V77. The new
--     total_points_awarded column sums kshipra_earnings.total_reward_points for the campaign
--     (what the campaign paid out: user points + cashback + commission + venue share).
--  5. View duration: actual_view_duration_seconds is never written (complete_deep_link_view_session
--     only sets completed_at). The server-recorded watch time is completed_at - session_start_at
--     for completed views. session_start_at is reset when a finished view is started again
--     (start_deep_link_view_session, V171), so rows where it is later than completed_at have no
--     usable duration and are left out (NULL when no view has one, never a fake 0).
--
-- The reward functions are NOT changed. brand_daily_analytics (materialized) is left as it is;
-- analytics-lambda's /analytics/daily now reads the live tables instead.

-- ============================================================
-- 1. brand_campaign_analytics
-- ============================================================
CREATE OR REPLACE VIEW kshipra_core.brand_campaign_analytics AS
SELECT
    c.campaign_id,
    c.partner_id,
    c.campaign_name,
    c.campaign_description,
    c.reward_rate,
    c.is_active,
    c.review_status,
    c.start_date,
    c.end_date,
    c.created_at,

    COALESCE(vw.total_views, 0)::bigint                AS total_views,
    COALESCE(vw.completed_views, 0)::bigint            AS completed_views,
    COALESCE(vw.unique_users, 0)::bigint               AS unique_users,

    vw.avg_view_duration_seconds                       AS avg_view_duration_seconds,
    vw.max_view_duration_seconds                       AS max_view_duration_seconds,
    vw.min_view_duration_seconds                       AS min_view_duration_seconds,

    CASE WHEN COALESCE(vw.total_views, 0) > 0
         THEN ROUND((vw.completed_views::numeric / vw.total_views::numeric) * 100, 2)
         ELSE 0::numeric
    END                                                AS completion_rate_percent,

    COALESCE(ra.total_redemptions, 0)::bigint          AS total_redemptions,
    COALESCE(ra.successful_redemptions, 0)::bigint     AS successful_redemptions,
    COALESCE(ra.total_points_redeemed, 0)::bigint      AS total_points_redeemed,

    COALESCE(qr.qr_scans, 0)::bigint                   AS qr_scans,

    vw.last_engagement_at                              AS last_engagement_at,
    COALESCE(vw.views_last_24h, 0)::bigint             AS views_last_24h,
    COALESCE(vw.views_last_7d, 0)::bigint              AS views_last_7d,

    -- V260 (new, last): points this campaign paid out
    COALESCE(ea.total_points_awarded, 0)::bigint       AS total_points_awarded

FROM kshipra_core.campaigns c

LEFT JOIN LATERAL (
    SELECT
        COUNT(*)                                        AS total_views,
        COUNT(*) FILTER (WHERE v.is_completed)          AS completed_views,
        COUNT(DISTINCT v.user_id)                       AS unique_users,
        AVG(d.secs)                                     AS avg_view_duration_seconds,
        (MAX(d.secs))::integer                          AS max_view_duration_seconds,
        (MIN(d.secs) FILTER (WHERE d.secs > 0))::integer AS min_view_duration_seconds,
        MAX(v.session_start_at)                         AS last_engagement_at,
        COUNT(*) FILTER (WHERE v.created_at >= NOW() - INTERVAL '24 hours') AS views_last_24h,
        COUNT(*) FILTER (WHERE v.created_at >= NOW() - INTERVAL '7 days')   AS views_last_7d
    FROM kshipra_core.user_deep_link_views v
    CROSS JOIN LATERAL (
        SELECT CASE
                   WHEN v.is_completed AND v.completed_at IS NOT NULL AND v.session_start_at IS NOT NULL
                        AND v.completed_at >= v.session_start_at
                   THEN EXTRACT(EPOCH FROM (v.completed_at - v.session_start_at))::numeric
               END AS secs
    ) d
    WHERE v.campaign_id = c.campaign_id
) vw ON true

LEFT JOIN LATERAL (
    SELECT
        COUNT(*)                                              AS total_redemptions,
        COUNT(*) FILTER (WHERE r.status = 'scanned')          AS successful_redemptions,
        SUM(r.points_redeemed) FILTER (WHERE r.status = 'scanned') AS total_points_redeemed
    FROM kshipra_core.redemptions r
    WHERE r.partner_id = c.partner_id
      AND COALESCE(r.purpose, 'redeem') <> 'tip'
      AND (
          SELECT v2.campaign_id
          FROM kshipra_core.user_deep_link_views v2
          JOIN kshipra_core.campaigns c2 ON c2.campaign_id = v2.campaign_id
          WHERE c2.partner_id = r.partner_id
            AND v2.user_id = r.user_id
            AND v2.is_completed
            AND v2.completed_at <= r.created_at
          ORDER BY v2.completed_at DESC, v2.campaign_id
          LIMIT 1
      ) = c.campaign_id
) ra ON true

LEFT JOIN LATERAL (
    SELECT
        (SELECT COUNT(*)
           FROM kshipra_core.kshipra_earnings e
          WHERE e.campaign_id = c.campaign_id::text
            AND NULLIF(e.qr_code_id, '') IS NOT NULL)
      + (SELECT COUNT(*)
           FROM kshipra_core.user_deep_link_views v3
          WHERE v3.campaign_id = c.campaign_id
            AND NOT COALESCE(v3.is_completed, false)
            AND NULLIF(v3.qr_code_id, '') IS NOT NULL) AS qr_scans
) qr ON true

LEFT JOIN LATERAL (
    SELECT SUM(e.total_reward_points) AS total_points_awarded
    FROM kshipra_core.kshipra_earnings e
    WHERE e.campaign_id = c.campaign_id::text
      AND e.source_type IN ('scan_earn', 'featured_venue_ad')
) ea ON true;

COMMENT ON VIEW kshipra_core.brand_campaign_analytics IS
    'Per-campaign metrics for the business dashboard (V260): views = one per customer per ad; redemptions = last-touch attributed, tips excluded; points awarded from kshipra_earnings. Aggregated only, no user PII.';

-- ============================================================
-- 2. brand_funnel_analytics
-- ============================================================
CREATE OR REPLACE VIEW kshipra_core.brand_funnel_analytics AS
SELECT
    c.campaign_id,
    c.partner_id,
    c.campaign_name,

    COALESCE(vw.views, 0)::bigint                      AS stage_1_views,
    COALESCE(vw.completions, 0)::bigint                AS stage_2_completions,
    COALESCE(ra.attempts, 0)::bigint                   AS stage_3_redemption_attempts,
    COALESCE(ra.successful, 0)::bigint                 AS stage_4_successful_redemptions,

    CASE WHEN COALESCE(vw.views, 0) > 0
         THEN ROUND((vw.completions::numeric / vw.views::numeric) * 100, 2)
         ELSE 0::numeric
    END                                                AS view_to_completion_rate,

    -- share of customers who finished the ad and then redeemed at this business (<= 100%)
    CASE WHEN COALESCE(vw.completions, 0) > 0
         THEN ROUND((COALESCE(ra.redeeming_users, 0)::numeric / vw.completions::numeric) * 100, 2)
         ELSE 0::numeric
    END                                                AS completion_to_redemption_rate,

    CASE WHEN COALESCE(ra.attempts, 0) > 0
         THEN ROUND((ra.successful::numeric / ra.attempts::numeric) * 100, 2)
         ELSE 0::numeric
    END                                                AS redemption_success_rate

FROM kshipra_core.campaigns c

LEFT JOIN LATERAL (
    SELECT COUNT(*)                               AS views,
           COUNT(*) FILTER (WHERE v.is_completed) AS completions
    FROM kshipra_core.user_deep_link_views v
    WHERE v.campaign_id = c.campaign_id
) vw ON true

LEFT JOIN LATERAL (
    SELECT COUNT(*)                                      AS attempts,
           COUNT(*) FILTER (WHERE r.status = 'scanned')  AS successful,
           COUNT(DISTINCT r.user_id)                     AS redeeming_users
    FROM kshipra_core.redemptions r
    WHERE r.partner_id = c.partner_id
      AND COALESCE(r.purpose, 'redeem') <> 'tip'
      AND (
          SELECT v2.campaign_id
          FROM kshipra_core.user_deep_link_views v2
          JOIN kshipra_core.campaigns c2 ON c2.campaign_id = v2.campaign_id
          WHERE c2.partner_id = r.partner_id
            AND v2.user_id = r.user_id
            AND v2.is_completed
            AND v2.completed_at <= r.created_at
          ORDER BY v2.completed_at DESC, v2.campaign_id
          LIMIT 1
      ) = c.campaign_id
) ra ON true;

COMMENT ON VIEW kshipra_core.brand_funnel_analytics IS
    'View -> completion -> redemption funnel per campaign (V260): last-touch attributed redemptions, tips excluded, no fan-out.';

-- ============================================================
-- 3. brand_qr_analytics: one row per campaign + venue QR code
-- ============================================================
CREATE OR REPLACE VIEW kshipra_core.brand_qr_analytics AS
WITH qr_events AS (
    -- a finished (paid) ad view reached through a venue QR
    SELECT e.campaign_id                              AS campaign_key,
           e.qr_code_id::varchar                      AS qr_code_id,
           e.user_id::text                            AS user_id,
           (e.earned_at AT TIME ZONE 'UTC')           AS event_at,   -- earned_at is UTC (V228)
           true                                       AS completed,
           COALESCE(e.total_reward_points, 0)         AS points
    FROM kshipra_core.kshipra_earnings e
    WHERE e.source_type = 'scan_earn'
      AND e.campaign_id IS NOT NULL
      AND NULLIF(e.qr_code_id, '') IS NOT NULL
    UNION ALL
    -- a view started from a venue QR that is not finished
    SELECT v.campaign_id::text,
           v.qr_code_id::varchar,
           v.user_id::text,
           v.session_start_at,
           false,
           0
    FROM kshipra_core.user_deep_link_views v
    WHERE NOT COALESCE(v.is_completed, false)
      AND NULLIF(v.qr_code_id, '') IS NOT NULL
)
SELECT
    c.campaign_id,
    c.partner_id,
    c.campaign_name,
    COALESCE(q.qr_code_id, ('CAMPAIGN_' || c.campaign_id)::varchar)::varchar AS qr_code_id,

    COUNT(q.campaign_key)::bigint                                    AS total_qr_scans,
    COUNT(DISTINCT q.user_id)::bigint                                AS unique_users_via_qr,
    COUNT(*) FILTER (WHERE q.completed)::bigint                      AS qr_scans_completed,
    CASE WHEN COUNT(q.campaign_key) > 0
         THEN ROUND((COUNT(*) FILTER (WHERE q.completed))::numeric / COUNT(q.campaign_key)::numeric * 100, 2)
         ELSE 0::numeric
    END                                                              AS qr_completion_rate_percent,
    COUNT(*) FILTER (WHERE q.event_at >= NOW() - INTERVAL '24 hours')::bigint AS qr_scans_last_24h,
    COUNT(*) FILTER (WHERE q.event_at >= NOW() - INTERVAL '7 days')::bigint   AS qr_scans_last_7d,
    COUNT(*) FILTER (WHERE q.event_at >= NOW() - INTERVAL '30 days')::bigint  AS qr_scans_last_30d,
    COALESCE(AVG(q.points), 0)::numeric                              AS avg_points_per_qr_scan,
    COALESCE(SUM(q.points), 0)::bigint                               AS total_points_from_qr,
    MAX(q.event_at)                                                  AS last_qr_scan_at
FROM kshipra_core.campaigns c
LEFT JOIN qr_events q ON q.campaign_key = c.campaign_id::text
GROUP BY c.campaign_id, c.partner_id, c.campaign_name, q.qr_code_id;

COMMENT ON VIEW kshipra_core.brand_qr_analytics IS
    'Ad views reached through venue QR codes, per campaign and QR (V260): finished views from kshipra_earnings.qr_code_id + unfinished views started from a QR.';

-- ============================================================
-- 4. brand_redemption_analytics: business totals, tips excluded
-- ============================================================
CREATE OR REPLACE VIEW kshipra_core.brand_redemption_analytics AS
SELECT
    p.partner_id,
    p.brand_name,
    p.company_name,

    COUNT(r.redemption_id) AS total_redemptions_created,
    COUNT(CASE WHEN r.status = 'scanned' THEN 1 END) AS successful_redemptions,
    COUNT(CASE WHEN r.status = 'pending' THEN 1 END) AS pending_redemptions,
    COUNT(CASE WHEN r.status = 'expired' THEN 1 END) AS expired_redemptions,

    COALESCE(SUM(CASE WHEN r.status = 'scanned' THEN r.points_redeemed ELSE 0 END), 0) AS total_points_redeemed,
    COALESCE(AVG(CASE WHEN r.status = 'scanned' THEN r.points_redeemed END), 0) AS avg_points_per_redemption,
    COALESCE(MAX(CASE WHEN r.status = 'scanned' THEN r.points_redeemed END), 0) AS max_points_redeemed,

    CASE
        WHEN COUNT(r.redemption_id) > 0 THEN
            ROUND((COUNT(CASE WHEN r.status = 'scanned' THEN 1 END)::numeric / COUNT(r.redemption_id)::numeric) * 100, 2)
        ELSE 0
    END AS redemption_success_rate_percent,

    COUNT(CASE WHEN r.created_at >= NOW() - INTERVAL '24 hours' THEN 1 END) AS redemptions_last_24h,
    COUNT(CASE WHEN r.created_at >= NOW() - INTERVAL '7 days' THEN 1 END) AS redemptions_last_7d,
    COUNT(CASE WHEN r.created_at >= NOW() - INTERVAL '30 days' THEN 1 END) AS redemptions_last_30d,

    MAX(r.scanned_at) AS last_redemption_at,

    COUNT(DISTINCT r.user_id) AS unique_users_redeemed

FROM kshipra_core.partners p
LEFT JOIN kshipra_core.redemptions r
       ON p.partner_id = r.partner_id
      AND COALESCE(r.purpose, 'redeem') <> 'tip'   -- V260: tips are not redemptions
GROUP BY p.partner_id, p.brand_name, p.company_name;

COMMENT ON VIEW kshipra_core.brand_redemption_analytics IS
    'Business-level redemption totals (V260: tips excluded). Not split by campaign.';

GRANT SELECT ON kshipra_core.brand_campaign_analytics TO kshipra_admin;
GRANT SELECT ON kshipra_core.brand_funnel_analytics TO kshipra_admin;
GRANT SELECT ON kshipra_core.brand_qr_analytics TO kshipra_admin;
GRANT SELECT ON kshipra_core.brand_redemption_analytics TO kshipra_admin;
