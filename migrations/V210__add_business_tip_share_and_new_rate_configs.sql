-- V210: Business tip-share crediting + admin-configurable venue/redemption conversion rates
--
-- Two independent, additive changes:
-- 1. A new column so a tip scan can also record a business-share amount credited to the
--    venue (store) that employs the tipped worker, mirroring tip_credited exactly (V203).
--    Only ever populated for store-role partners - never for brand/advertiser partners.
-- 2. Two new system_configurations rows, same shape as the existing tip_conversion_rate:
--    - business_tip_share_rate: cents-per-point paid to the venue per tip scan. Seeded at
--      0 (off) so this is a true no-op until an admin explicitly configures it.
--    - redemption_conversion_rate: cents-per-point used when a venue cashes out its
--      accumulated redemption/business-share points. Seeded at 1.0 to exactly match
--      today's hardcoded "100 points = $1" behavior in both website and mobile clients.
--
-- Purely additive - no existing tables, columns, or config rows are modified or removed.

ALTER TABLE kshipra_core.redemption_scan_logs
    ADD COLUMN IF NOT EXISTS business_share_credited DECIMAL(10, 4);

COMMENT ON COLUMN kshipra_core.redemption_scan_logs.business_share_credited IS
    'Dollar amount credited to the tip-scanning employee''s partner (venue) cash_balance for this scan. Non-null only when the scan was a tip at a store-role partner with a non-zero business_tip_share_rate configured - never populated for brand-role partners.';

CREATE INDEX IF NOT EXISTS idx_scan_logs_partner_employee_month
    ON kshipra_core.redemption_scan_logs(scanned_by_partner_id, scanned_by_user_id, scanned_at)
    WHERE tip_credited IS NOT NULL;

INSERT INTO kshipra_core.system_configurations (config_key, config_value, description, is_active, updated_by)
VALUES (
    'business_tip_share_rate',
    '{"cents_per_point": 0}'::jsonb,
    'Cents credited to a venue (store-role partner) per point on an employee tip scan. Zero means the feature is off.',
    true,
    'migration'
)
ON CONFLICT (config_key) DO NOTHING;

INSERT INTO kshipra_core.system_configurations (config_key, config_value, description, is_active, updated_by)
VALUES (
    'redemption_conversion_rate',
    '{"cents_per_point": 1.0}'::jsonb,
    'Cents per point used when a venue cashes out its accumulated redemption/business-share points to cash.',
    true,
    'migration'
)
ON CONFLICT (config_key) DO NOTHING;
