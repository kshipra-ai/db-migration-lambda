-- V236: A business cash request also pays out the owner's cash_balance.
--
-- A store owner's share of employee tips and direct redemptions is credited to the owner's
-- user_profile.cash_balance (redemption-lambda scan_redemption.go). It is shown on the
-- business dashboard but could never be requested. From now on redemption-lambda's
-- POST /brand/cash/redeem moves the owner's whole cash_balance into the request:
--   cash_amount       = points_redeemed x redemption_conversion_rate + cash_from_balance
--   cash_from_balance = the part taken from the owner's cash_balance (deducted in the same
--                       transaction; refunded if the admin rejects the request)
--
-- A request may now carry 0 points when it only pays out cash_balance, so the
-- points_redeemed check is relaxed from > 0 to >= 0 (cash_amount > 0 still applies).
-- Additive only: no column is dropped or renamed.

ALTER TABLE kshipra_core.brand_cash_redemptions
    ADD COLUMN IF NOT EXISTS cash_from_balance NUMERIC(10,4) NOT NULL DEFAULT 0;

COMMENT ON COLUMN kshipra_core.brand_cash_redemptions.cash_from_balance IS
    'Part of cash_amount taken from the business owner''s user_profile.cash_balance (tip / direct-redemption shares). Refunded to cash_balance when the request is rejected.';

DO $$
DECLARE
    c RECORD;
BEGIN
    -- Drop the original CHECK (points_redeemed > 0) from V83, whatever it was named.
    FOR c IN
        SELECT con.conname
        FROM pg_constraint con
        JOIN pg_class rel ON rel.oid = con.conrelid
        JOIN pg_namespace nsp ON nsp.oid = rel.relnamespace
        WHERE nsp.nspname = 'kshipra_core'
          AND rel.relname = 'brand_cash_redemptions'
          AND con.contype = 'c'
          AND pg_get_constraintdef(con.oid) ~ 'points_redeemed\s*>\s*0'
    LOOP
        EXECUTE format('ALTER TABLE kshipra_core.brand_cash_redemptions DROP CONSTRAINT %I', c.conname);
    END LOOP;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'brand_cash_redemptions_points_redeemed_nonneg'
    ) THEN
        ALTER TABLE kshipra_core.brand_cash_redemptions
            ADD CONSTRAINT brand_cash_redemptions_points_redeemed_nonneg CHECK (points_redeemed >= 0);
    END IF;
END $$;
