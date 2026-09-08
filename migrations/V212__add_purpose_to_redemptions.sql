-- V212: Record whether a redemption QR was generated as a direct redemption or a tip
--
-- Previously nothing distinguished a QR generated via "Redeem Points" from one generated
-- via "Tip an Employee" - both produced an identical redemption row and QR JWT (type
-- always "redemption"). scan_redemption.go decided tip vs. direct-redemption purely by
-- who scanned it (an employee's personal account vs. the venue's own business login),
-- with no way to check what the customer actually chose on the generation screen. That
-- meant a customer who picked "Redeem Points" - intending a normal discount at the venue -
-- would be silently converted into a cash tip to whichever individual employee happened to
-- scan it, at any venue without a separate till login (i.e. most of them, since staff just
-- use their own phones).
--
-- This column captures the customer's actual choice at generation time so scan_redemption.go
-- can route on stored intent instead of scanner identity alone. Purely additive - no
-- existing rows, columns, or constraints are changed. Backfilled to 'redeem' for all
-- existing rows (the safer of the two: a pending tip QR created before this ships will,
-- if scanned by an employee after this ships, be credited to the business as a normal
-- redemption rather than as a personal tip - a fail-closed default, not fail-open).

ALTER TABLE kshipra_core.redemptions
    ADD COLUMN IF NOT EXISTS purpose VARCHAR(10) NOT NULL DEFAULT 'redeem'
    CHECK (purpose IN ('redeem', 'tip'));

COMMENT ON COLUMN kshipra_core.redemptions.purpose IS
    'Customer''s chosen intent at QR generation time: ''redeem'' (Redeem Points) or ''tip'' (Tip an Employee). scan_redemption.go routes crediting on this, not on who scans. Existing rows before this column was added are backfilled to ''redeem''.';
