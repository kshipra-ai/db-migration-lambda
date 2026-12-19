-- V256: business carousel slides follow the venue's own choice (revenue sharing or featured ads).
--
-- A business that switched to featured ads (venue_reward_mode.revenue_share_enabled = false, V245/V250)
-- no longer gets revenue sharing, so a "Revenue sharing" slide is wrong for it. Each slide now says
-- which businesses see it:
--   all            - every business (default; existing slides unchanged)
--   revenue_share  - only businesses on revenue sharing
--   featured       - only businesses that chose featured ads
-- Only used when slides are shown on the business dashboard (audience 'brand'); the user dashboard
-- ignores it. The filtering is done by survey-rewards-lambda GET /config/promo-carousel, so the app
-- needs no change. Admin sets it in Admin -> Carousel (admin-lambda /admin/promo-carousel).
-- Additive only.

ALTER TABLE kshipra_core.promo_carousel_slides
    ADD COLUMN IF NOT EXISTS venue_mode VARCHAR(20) NOT NULL DEFAULT 'all';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'promo_carousel_slides_venue_mode_check') THEN
        ALTER TABLE kshipra_core.promo_carousel_slides
            ADD CONSTRAINT promo_carousel_slides_venue_mode_check
            CHECK (venue_mode IN ('all', 'revenue_share', 'featured'));
    END IF;
END $$;

-- The business's current choice, from its owner's user id (same lookup as redemption-lambda's
-- resolveCallerPartnerID: the user's active partners row). NULL = not a business owner.
CREATE OR REPLACE FUNCTION kshipra_core.business_venue_mode(p_user_id TEXT)
RETURNS TEXT AS $$
    SELECT CASE WHEN kshipra_core.venue_revenue_share_on(p.partner_id) THEN 'revenue_share' ELSE 'featured' END
    FROM kshipra_core.partners p
    WHERE p.user_id::text = p_user_id AND p.is_active = TRUE
    LIMIT 1;
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION kshipra_core.business_venue_mode(TEXT) IS
'V256: revenue_share / featured for the business this user owns (its venue_reward_mode), NULL if none. Picks the business carousel slides.';

GRANT EXECUTE ON FUNCTION kshipra_core.business_venue_mode(TEXT) TO kshipra_admin;
