-- V207: Add the unique index refresh_brand_daily_analytics() requires.
--
-- REFRESH MATERIALIZED VIEW CONCURRENTLY (used by refresh_brand_daily_analytics(),
-- V49) requires at least one unique index on the materialized view — without one,
-- every call to that function fails. brand_daily_analytics has never had one, so
-- the function has never actually been callable, on top of nothing ever calling it.
--
-- (campaign_id, analytics_date) is safe as a unique key: the view's own
-- definition (V49) groups by exactly campaign_id, partner_id, DATE(v.created_at),
-- so partner_id is functionally dependent on campaign_id and this pair is already
-- guaranteed unique per row.

CREATE UNIQUE INDEX IF NOT EXISTS idx_daily_analytics_unique
    ON kshipra_core.brand_daily_analytics (campaign_id, analytics_date);
