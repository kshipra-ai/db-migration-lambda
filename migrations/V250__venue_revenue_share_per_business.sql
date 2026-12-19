-- V250: a business's revenue-share switch works on its own (2026-12-16)
--
-- V245's venue_revenue_share_on() ignored a venue's own choice while the global featured venue ads
-- program (featured_venue_ads_config.enabled) was off. Now the business's own setting decides:
--   venue_reward_mode.revenue_share_enabled = false -> no business share on brand-ad views, surveys,
--     offers and ad views, and no cut of employee tips (redemption-lambda, survey-rewards-lambda)
--   true or no row -> revenue share as before. A NULL partner (no venue) -> TRUE.
-- Featured ads themselves are unchanged: they are only served and paid while the program is on
-- (get_next_unviewed_campaign / compute_featured_allocations check featured_venue_ads_config.enabled).
-- Redemption earnings at the venue's till are not affected.

CREATE OR REPLACE FUNCTION kshipra_core.venue_revenue_share_on(p_partner_id UUID)
RETURNS BOOLEAN AS $$
    SELECT CASE
        WHEN p_partner_id IS NULL THEN TRUE
        ELSE COALESCE((SELECT vrm.revenue_share_enabled FROM kshipra_core.venue_reward_mode vrm
                        WHERE vrm.partner_id = p_partner_id), TRUE)
    END;
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION kshipra_core.venue_revenue_share_on(UUID) IS
'V250: TRUE = the venue gets its business share; FALSE = the business turned revenue sharing off (venue_reward_mode), whether or not the featured venue ads program is on.';
