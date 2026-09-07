-- V211: Track the cash-funded portion of a redemption, so it can be correctly restored
--
-- CreateRedemption can split a redemption between rewards_earned points and cash_balance
-- (when rewards_earned alone isn't enough) - cash_balance is debited immediately, but
-- nothing on the redemptions row recorded how much of it was cash. rewards_earned is
-- never debited (it's a cumulative total; availability is computed dynamically as
-- rewards_earned - SUM(active redemptions)), so an unscanned redemption expiring simply
-- drops out of that SUM and the points-based portion is naturally "returned". The cash
-- portion has no equivalent - without knowing how much cash a given redemption used,
-- there was no way to credit it back on expiry, so it was previously lost permanently.
--
-- Purely additive - no existing rows, columns, or constraints are changed. Backfilled to
-- 0 for all existing rows, since the true historical split isn't recoverable; only
-- redemptions created after this ships will have an accurate value.

ALTER TABLE kshipra_core.redemptions
    ADD COLUMN IF NOT EXISTS points_from_cash INTEGER NOT NULL DEFAULT 0;

COMMENT ON COLUMN kshipra_core.redemptions.points_from_cash IS
    'Portion of points_redeemed that was funded from cash_balance rather than rewards_earned, at 1 point = 1 cent. Used to correctly restore cash_balance if this redemption expires or is cancelled unscanned. Existing rows before this column was added are backfilled to 0 - their true historical split is not recoverable.';
