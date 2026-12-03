-- V214: Add AdGem offerwall provider (cash rewards via server-to-server Postback v3)
--
-- Additive only, same pattern as V165 (Tapjoy offerwall). Ships switched OFF:
-- adgem_enabled / adgem_ios_enabled are seeded false in reward_methods_config and are
-- turned on from the admin panel once AdGem approves the app. Credentials live in SSM at
-- /kshipra/offerwall/adgem/{env}/credentials
-- ({"android_app_id","android_postback_key","ios_app_id","ios_postback_key"}).
-- V213 is reserved on the food-ordering branch; the runner applies pending versions
-- regardless of gaps.

ALTER TABLE kshipra_core.user_daily_ad_views
  ADD COLUMN IF NOT EXISTS adgem_offerwall_count INTEGER DEFAULT 0;

COMMENT ON COLUMN kshipra_core.user_daily_ad_views.adgem_offerwall_count IS
  'Number of AdGem offerwall rewards credited today';

INSERT INTO kshipra_core.survey_providers (
  name,
  display_name,
  is_active,
  credentials_ssm_path,
  base_url,
  webhook_path,
  priority,
  config,
  created_at,
  updated_at
)
VALUES (
  'adgem',
  'AdGem Offers',
  true,
  '/kshipra/offerwall/adgem',
  'https://api.adgem.com/v1/wall',
  '/webhooks/adgem/postback',
  85,
  '{
    "offerwall": true,
    "postbackVersion": "v3",
    "requiresServerSideCallback": true,
    "currency": "CAD"
  }'::jsonb,
  NOW(),
  NOW()
)
ON CONFLICT (name) DO UPDATE
SET
  display_name = EXCLUDED.display_name,
  is_active = EXCLUDED.is_active,
  credentials_ssm_path = EXCLUDED.credentials_ssm_path,
  base_url = EXCLUDED.base_url,
  webhook_path = EXCLUDED.webhook_path,
  priority = EXCLUDED.priority,
  config = kshipra_core.survey_providers.config || EXCLUDED.config,
  updated_at = NOW();

INSERT INTO kshipra_core.survey_revenue_config (
  provider_id,
  user_percentage,
  bagbuddy_percentage,
  effective_from,
  created_by
)
SELECT
  id,
  70.00,
  30.00,
  CURRENT_DATE,
  'system'
FROM kshipra_core.survey_providers
WHERE name = 'adgem'
ON CONFLICT (provider_id, is_active, effective_from) DO NOTHING;

UPDATE kshipra_core.system_configurations
SET
  config_value = jsonb_set(
    COALESCE(config_value, '{}'::jsonb),
    '{adgem_enabled}',
    'false'::jsonb,
    true
  ),
  updated_at = CURRENT_TIMESTAMP,
  updated_by = 'system'
WHERE config_key = 'reward_methods_config'
  AND NOT (COALESCE(config_value, '{}'::jsonb) ? 'adgem_enabled');

UPDATE kshipra_core.system_configurations
SET
  config_value = jsonb_set(
    COALESCE(config_value, '{}'::jsonb),
    '{adgem_ios_enabled}',
    'false'::jsonb,
    true
  ),
  updated_at = CURRENT_TIMESTAMP,
  updated_by = 'system'
WHERE config_key = 'reward_methods_config'
  AND NOT (COALESCE(config_value, '{}'::jsonb) ? 'adgem_ios_enabled');
