-- V231: log of verification-code SMS sends, so auth-lambda can limit them (SMS pumping:
-- unlimited "send code" requests to premium numbers run up the SMS bill).
-- Limits are enforced in auth-lambda (handleRequestMobileOTP): one per minute and 5 per day per
-- account, 5 per day per phone number. Additive only.

CREATE TABLE IF NOT EXISTS kshipra_core.mobile_otp_sends (
    id       BIGSERIAL PRIMARY KEY,
    user_id  TEXT        NOT NULL,
    phone    TEXT        NOT NULL,
    sent_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_mobile_otp_sends_user_time  ON kshipra_core.mobile_otp_sends (user_id, sent_at);
CREATE INDEX IF NOT EXISTS idx_mobile_otp_sends_phone_time ON kshipra_core.mobile_otp_sends (phone, sent_at);

GRANT SELECT, INSERT ON kshipra_core.mobile_otp_sends TO kshipra_admin;
GRANT USAGE ON SEQUENCE kshipra_core.mobile_otp_sends_id_seq TO kshipra_admin;
