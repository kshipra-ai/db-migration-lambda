-- V204: Add tip conversion rate configuration to system_configurations
-- Makes the points-to-cents rate for restaurant employee tips (redemption QR scans)
-- admin-configurable without a code deploy - a growth lever to promote tipping adoption.
-- Default matches the original hardcoded rate (1 point = $0.01) so behavior is unchanged
-- until an admin explicitly sets a different rate.

INSERT INTO kshipra_core.system_configurations (config_key, config_value, description, is_active, updated_by)
VALUES (
    'tip_conversion_rate',
    '{
        "cents_per_point": 1.0
    }'::jsonb,
    'Cents credited to a restaurant employee per point on a tip scan (redemption QR). Default 1.0 = 1 point = $0.01.',
    true,
    'migration'
)
ON CONFLICT (config_key) DO NOTHING;
