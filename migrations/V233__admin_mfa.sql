-- V233: SMS multi-factor sign-in for admin accounts (auth-lambda, admin_mfa.go).
-- The SMS code at each sign-in is Cognito's own SMS MFA (user pool mfa_configuration = OPTIONAL,
-- only admin users have it switched on). This table holds what auth-lambda needs around that:
--   * the one-time phone setup code an admin confirms before MFA is switched on (hashed, 10 min,
--     5 tries), so a mistyped number can't lock the admin out;
--   * sessions_valid_after: admin refresh tokens issued before this time are refused, so sessions
--     from before MFA (or before a re-setup) end.
-- Code sends are rate-limited through kshipra_core.mobile_otp_sends (V231). Additive only.

CREATE TABLE IF NOT EXISTS kshipra_core.admin_mfa (
    user_id               TEXT        PRIMARY KEY,
    phone_number          TEXT,
    enrolled_at           TIMESTAMPTZ,
    sessions_valid_after  TIMESTAMPTZ,
    setup_phone           TEXT,
    setup_code_hash       TEXT,
    setup_code_expires_at TIMESTAMPTZ,
    setup_attempts        INTEGER     NOT NULL DEFAULT 0,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at            TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

GRANT SELECT, INSERT, UPDATE ON kshipra_core.admin_mfa TO kshipra_admin;
