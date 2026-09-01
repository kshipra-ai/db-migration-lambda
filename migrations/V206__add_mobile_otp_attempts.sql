-- V206: Track failed mobile OTP verification attempts
-- handleVerifyMobileOTP had no rate limiting on OTP guesses - a straight string
-- comparison against a 6-digit code, with no attempt counter, inside a 10-minute
-- expiry window. This column backs a simple max-attempts lockout: exceeding it
-- requires the user to request a fresh code (which resets the counter), rather than
-- letting an unlimited number of guesses run against the same code.
-- Purely additive - no existing tables or code are modified.

ALTER TABLE kshipra_core.user_profile
    ADD COLUMN IF NOT EXISTS mobile_otp_attempts INTEGER NOT NULL DEFAULT 0;
