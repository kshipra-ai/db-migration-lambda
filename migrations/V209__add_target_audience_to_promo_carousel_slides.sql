-- V209__add_target_audience_to_promo_carousel_slides.sql
-- Lets admin target promo carousel slides to users, brands, or both - same pattern
-- as announcements (V147). Existing slides default to 'user' so today's user-facing
-- content keeps showing only on the user dashboard, unchanged.

ALTER TABLE kshipra_core.promo_carousel_slides
ADD COLUMN target_audience VARCHAR(10) NOT NULL DEFAULT 'user' CHECK (target_audience IN ('user', 'brand', 'both'));

CREATE INDEX idx_promo_carousel_enabled_audience
ON kshipra_core.promo_carousel_slides (is_enabled, target_audience, display_order);
