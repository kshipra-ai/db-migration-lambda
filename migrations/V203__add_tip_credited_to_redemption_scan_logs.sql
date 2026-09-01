-- V203: Track the actual dollar tip amount on employee/tip scans
-- Today a tip scan credits user_profile.cash_balance (a shared pool with every other
-- cash source - ad earnings, surveys, referrals) and writes a redemption_scan_logs row
-- with no way to tell it was a tip or how much. This column gives a real audit trail:
-- non-null only on successful employee scans, holding the exact dollar amount credited.
-- Purely additive - no existing tables or code are modified.

ALTER TABLE kshipra_core.redemption_scan_logs
    ADD COLUMN IF NOT EXISTS tip_credited DECIMAL(10, 4);

COMMENT ON COLUMN kshipra_core.redemption_scan_logs.tip_credited IS
    'Dollar amount credited to scanned_by_user_id''s cash_balance for this scan. Non-null only when the scanner was an active partner_employees association (a tip scan), not a brand/store billing scan.';

-- Query all tip scans for an employee: WHERE scanned_by_user_id = $1 AND tip_credited IS NOT NULL
CREATE INDEX IF NOT EXISTS idx_scan_logs_tip_credited
    ON kshipra_core.redemption_scan_logs(scanned_by_user_id, scanned_at DESC)
    WHERE tip_credited IS NOT NULL;
