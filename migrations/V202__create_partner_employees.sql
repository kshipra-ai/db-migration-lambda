-- V202: Create partner_employees table
-- Associates a role='user' account with a partner (brand/store) as an employee who
-- can receive tips via the customer redemption QR scan flow (redemption-lambda's
-- ScanRedemption credits the employee's own cash_balance instead of brand_credits
-- when the scanner resolves to an active row here).
-- Added immediately by the business (no invite/accept step) — trusted by construction.
-- This table is purely additive — no existing tables or code are modified.

CREATE TABLE IF NOT EXISTS kshipra_core.partner_employees (
    partner_employee_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    partner_id          UUID NOT NULL REFERENCES kshipra_core.partners(partner_id) ON DELETE CASCADE,
    user_id              TEXT NOT NULL REFERENCES kshipra_core.user_profile(user_id) ON DELETE CASCADE,
    added_by_user_id     TEXT NOT NULL REFERENCES kshipra_core.user_profile(user_id),
    is_active            BOOLEAN NOT NULL DEFAULT true,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT unique_partner_employee UNIQUE (partner_id, user_id)
);

-- Index for the mobile app's "am I an active employee anywhere" lookup
CREATE INDEX IF NOT EXISTS idx_partner_employees_user_id
    ON kshipra_core.partner_employees(user_id, is_active);

-- Index for the business's "who works here" lookup
CREATE INDEX IF NOT EXISTS idx_partner_employees_partner_id
    ON kshipra_core.partner_employees(partner_id, is_active);

COMMENT ON TABLE kshipra_core.partner_employees IS
    'Associates a role=user account with a partner (brand/store) as an employee who can receive tips via the customer redemption QR scan flow. Created immediately by the business - no invite/accept step. is_active supports future removal without deleting history.';
