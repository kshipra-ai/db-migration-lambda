-- V220: Gift card payout safety (admin-configurable).
--
-- Gift card payouts are sent automatically through the payout provider, so they are the main
-- route for turning farmed rewards from fake/bot accounts into real money. Interac payouts
-- are already reviewed by an admin by hand. payouts-lambda now applies these checks to gift
-- card payouts only:
--   min_account_age_days - account must be at least this old
--   daily_cap_cad        - max total gift card payouts per user per (Toronto) day
--   first_payout_review  - a user's first gift card waits for admin approval (status 'review')
-- enabled=false turns all three checks off. A missing row means the defaults below.
-- Additive only.

INSERT INTO kshipra_core.system_configurations (config_key, config_value, description, is_active, created_at, updated_at, updated_by)
SELECT 'payout_safety_config',
       '{"enabled": true, "min_account_age_days": 7, "daily_cap_cad": 50, "first_payout_review": true}'::jsonb,
       'Gift card payout safety: minimum account age, daily cap per user, admin review of a user''s first gift card',
       true, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, 'system'
WHERE NOT EXISTS (
  SELECT 1 FROM kshipra_core.system_configurations WHERE config_key = 'payout_safety_config'
);

-- Admin review list: gift card payouts waiting for approval
CREATE INDEX IF NOT EXISTS idx_user_payouts_review
  ON kshipra_core.user_payouts (requested_at)
  WHERE status = 'review';
