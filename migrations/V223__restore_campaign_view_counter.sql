-- V223: Restore the campaign view counter (campaigns.total_engagements).
--
-- V19 created trigger_increment_campaign_stats on user_deep_link_views to add 1 to
-- campaigns.total_engagements whenever a view becomes completed. V22 dropped and recreated
-- user_deep_link_views with CASCADE, which silently dropped that trigger, and it was never
-- re-created - so total_engagements has stayed 0 for every campaign since.
--
-- total_engagements is what "the brand's purchased views are used up" is measured with:
--   * campaign rotation only shows campaigns with total_engagements < view_count
--   * auto-disable switches a campaign off once total_engagements >= view_count AND the end
--     date has passed (both conditions, V153 - unchanged)
--
-- This re-creates the trigger with the existing function (unchanged since V19), so views
-- completed from now on are counted. No backfill of past views (product decision 2026-11-30).
-- Additive only.

DROP TRIGGER IF EXISTS trigger_increment_campaign_stats ON kshipra_core.user_deep_link_views;

CREATE TRIGGER trigger_increment_campaign_stats
    AFTER INSERT OR UPDATE ON kshipra_core.user_deep_link_views
    FOR EACH ROW
    EXECUTE FUNCTION kshipra_core.increment_campaign_stats_on_complete();
