-- V217: User activity log (admin-visible)
--
-- One row per notable user activity from the Boost Points / scan session features, including
-- refusals that change no balance (so they never appear in ledgers):
--   boost_earned          Google/Unity/ironSource ad view credited Boost Points
--   boost_spent           Boost Points spent on an unlock (survey / session extension / referral slot)
--   scan_session_started  New server-side scan session started by a QR scan
--   scan_session_extended Scan session extended with Boost Points
--   ad_view_session_expired  Brand-ad view refused because the scan session had ended
--   survey_limit_reached  Survey open refused because today's limit (plus unlocks) was used
--
-- Writes are best-effort (after the money transaction commits); the authoritative financial
-- records remain boost_points_ledger, kshipra_earnings, user_surveys, transactions.
-- Additive only.

CREATE TABLE IF NOT EXISTS kshipra_core.user_activity_log (
  id             BIGSERIAL    PRIMARY KEY,
  user_id        UUID         NOT NULL,
  activity_type  VARCHAR(48)  NOT NULL,
  source         VARCHAR(32)  NOT NULL,
  details        JSONB        NOT NULL DEFAULT '{}'::jsonb,
  created_at     TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_user_activity_log_created
  ON kshipra_core.user_activity_log (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_user_activity_log_user_created
  ON kshipra_core.user_activity_log (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_user_activity_log_type_created
  ON kshipra_core.user_activity_log (activity_type, created_at DESC);

COMMENT ON TABLE kshipra_core.user_activity_log IS
  'Admin-visible user activity log (Boost Points, scan sessions, limit refusals). Best-effort; financial truth stays in the ledgers.';

GRANT INSERT, SELECT ON kshipra_core.user_activity_log TO kshipra_admin;
GRANT USAGE, SELECT ON SEQUENCE kshipra_core.user_activity_log_id_seq TO kshipra_admin;
