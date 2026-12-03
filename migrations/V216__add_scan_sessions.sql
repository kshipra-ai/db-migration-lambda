-- V216: Server-side QR scan sessions
--
-- The scan session (45 min by default) used to exist only in the app. It is now owned by the
-- backend: qr-validation-lambda starts/reuses a session on /qr/scan and refuses brand-ad view
-- rewards (/qr/complete-view) once the session has expired (plus a short grace period).
-- Boost Points session extensions (survey-rewards-lambda) push expires_at back.
--
-- Additive only. complete_deep_link_view_session (V201) is unchanged.

CREATE TABLE IF NOT EXISTS kshipra_core.scan_sessions (
  session_id        UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id           UUID         NOT NULL,
  qr_code_id        TEXT,
  started_at        TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  expires_at        TIMESTAMPTZ  NOT NULL,
  extended_minutes  INTEGER      NOT NULL DEFAULT 0,
  created_at        TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_scan_sessions_user_expires
  ON kshipra_core.scan_sessions (user_id, expires_at DESC);

COMMENT ON TABLE kshipra_core.scan_sessions IS
  'Server-owned QR scan sessions. Brand-ad views earn only while a session is active (expires_at + grace).';

GRANT INSERT, SELECT, UPDATE ON kshipra_core.scan_sessions TO kshipra_admin;

INSERT INTO kshipra_core.system_configurations (
  config_key,
  config_value,
  description,
  is_active,
  created_at,
  updated_at,
  updated_by
)
VALUES (
  'scan_session_config',
  '{"duration_minutes": 45, "grace_seconds": 120}'::jsonb,
  'QR scan session length (minutes) and grace period (seconds) after expiry for an in-progress ad view',
  true,
  NOW(),
  NOW(),
  'system'
)
ON CONFLICT (config_key) DO NOTHING;
