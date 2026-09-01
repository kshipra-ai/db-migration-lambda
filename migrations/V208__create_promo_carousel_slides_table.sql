-- V208__create_promo_carousel_slides_table.sql
-- Admin-managed scrolling image carousel shown at the top of the mobile dashboard.
-- Images are swappable by admin at any time (S3 URL + DB row), no app release needed.

CREATE TABLE kshipra_core.promo_carousel_slides (
    slide_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    image_url TEXT NOT NULL,
    title VARCHAR(100),
    target_route VARCHAR(50),
    is_enabled BOOLEAN NOT NULL DEFAULT false,
    display_order INT NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_promo_carousel_enabled_order
ON kshipra_core.promo_carousel_slides (is_enabled, display_order);
