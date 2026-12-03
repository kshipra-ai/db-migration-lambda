-- V218: Boost Points expiry (admin-configurable: never expire, or expire N days after earning)
--
-- Each Boost Points credit becomes a "lot" with its earned time. Spending consumes the oldest lots
-- first. When the admin turns expiry on (boost_points_config.expiry_enabled = true), lots older than
-- expiry_days are expired lazily by survey-rewards-lambda at the start of every Boost Points
-- operation for that user, with an 'expired' ledger row. Expiry is computed from earned_at and the
-- CURRENT setting, so admin changes (on/off, number of days) apply to all points immediately.
-- Existing balances become one lot per user earned "now", so they get the full period.
-- Additive only.

CREATE TABLE IF NOT EXISTS kshipra_core.boost_points_lots (
  id          BIGSERIAL    PRIMARY KEY,
  user_id     UUID         NOT NULL,
  ledger_id   BIGINT,
  earned_at   TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  points      INTEGER      NOT NULL,
  remaining   INTEGER      NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_boost_points_lots_open
  ON kshipra_core.boost_points_lots (user_id, earned_at)
  WHERE remaining > 0;

COMMENT ON TABLE kshipra_core.boost_points_lots IS
  'Boost Points by earning batch, for expiry. Sum of remaining = user_profile.boost_points.';

GRANT INSERT, SELECT, UPDATE ON kshipra_core.boost_points_lots TO kshipra_admin;
GRANT USAGE, SELECT ON SEQUENCE kshipra_core.boost_points_lots_id_seq TO kshipra_admin;

-- Existing balances: one lot each, treated as earned now (full expiry period if expiry is on)
INSERT INTO kshipra_core.boost_points_lots (user_id, earned_at, points, remaining)
SELECT user_id::uuid, NOW(), boost_points, boost_points
FROM kshipra_core.user_profile
WHERE boost_points > 0
  AND user_id::text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';

-- Admin settings (only if not set yet): expire after 30 days
UPDATE kshipra_core.system_configurations
SET config_value = config_value || '{"expiry_enabled": true, "expiry_days": 30}'::jsonb,
    updated_at = CURRENT_TIMESTAMP,
    updated_by = 'system'
WHERE config_key = 'boost_points_config'
  AND NOT (config_value ? 'expiry_enabled');
