-- V205: Index to support per-employee-per-business tip totals
-- ListPartnerEmployees (redemption-lambda) now aggregates tip_credited per
-- (partner_id, user_id) to show each employee's tip earnings on the business's
-- employee roster. This partial index backs that lookup - purely additive,
-- no existing tables or code are modified.

CREATE INDEX IF NOT EXISTS idx_scan_logs_partner_tips
    ON kshipra_core.redemption_scan_logs(scanned_by_partner_id, scanned_by_user_id)
    WHERE tip_credited IS NOT NULL;
