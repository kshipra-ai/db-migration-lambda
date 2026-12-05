-- V235: per-IP limits on auth-lambda's public actions.
--
-- The auth API's only throttle is shared by all callers (25 requests/s): one source could use it
-- all up and lock everyone out of login/signup, or flood signups (each creates a Cognito account
-- and sends a code email). auth-lambda now counts requests per caller IP in one-hour windows and
-- answers 429 over the limit:
--   signup - email_signup
--   email  - resend_verification, send_email_verification, forgot_password (each sends an email)
--   login  - email_login
-- Additive only: one new table and one new system_configurations row.

CREATE TABLE IF NOT EXISTS kshipra_core.auth_ip_rate_limits (
    bucket       VARCHAR(20) NOT NULL,   -- signup | email | login
    ip           VARCHAR(64) NOT NULL,   -- caller IP as seen by API Gateway (not a client header)
    window_start TIMESTAMPTZ NOT NULL,   -- start of the hour
    hits         INTEGER     NOT NULL DEFAULT 0,
    PRIMARY KEY (bucket, ip, window_start)
);

-- auth-lambda deletes windows older than a day
CREATE INDEX IF NOT EXISTS idx_auth_ip_rate_limits_window ON kshipra_core.auth_ip_rate_limits (window_start);

GRANT SELECT, INSERT, UPDATE, DELETE ON kshipra_core.auth_ip_rate_limits TO kshipra_admin;

-- The limits (per IP per hour). A missing row = these defaults in auth-lambda.
-- enabled=false switches every limit off (e.g. on dev during a load test); a limit of 0 switches
-- off that one bucket; exempt_ips lists caller IPs that are never limited.
INSERT INTO kshipra_core.system_configurations (config_key, config_value, description, is_active, created_at, updated_at, updated_by)
SELECT 'auth_ip_rate_limits',
       '{"enabled": true, "limits": {"signup": 20, "email": 20, "login": 60}, "exempt_ips": []}'::jsonb,
       'Per-IP limits per hour on signup, code/password emails and email login (auth-lambda)',
       true, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, 'system'
WHERE NOT EXISTS (
  SELECT 1 FROM kshipra_core.system_configurations WHERE config_key = 'auth_ip_rate_limits'
);
