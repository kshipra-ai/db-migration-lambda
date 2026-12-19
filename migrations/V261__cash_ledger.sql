-- V261: cash ledger - every change to a user's cash is recorded.
--
-- user_profile.cash_balance (CAD) is changed by ~35 code paths (brand-ad cashback, survey/ad provider
-- postbacks and reversals, referral cash, scratch cards, tips, venue shares, payouts and refunds,
-- cash used for redemptions/tree donations, admin edits, account reset). `transactions` records points
-- only, so a cash balance could not be explained row by row.
--
-- This adds an append-only table and an AFTER trigger on user_profile that writes one row whenever
-- cash_balance or pending_balance actually changes (before, after, delta). Nothing else changes:
-- no existing function, amount, rule or lambda is touched.
--
--   * Columns covered: cash_balance (spendable CAD) and pending_balance (CAD waiting for a survey
--     provider to confirm). held_cash_cents is NOT covered here: it is a part of cash_balance that is
--     not yet spendable (V245/V246 hold), and every change to it is already recorded with a reason in
--     held_earnings_ledger by the three functions that change it.
--   * Source label: the trigger reads the session setting kshipra.cash_source (and kshipra.cash_ref),
--     which a caller can set inside its transaction with
--         SET LOCAL kshipra.cash_source = 'scratch_card';  SET LOCAL kshipra.cash_ref = '<id>';
--     Nothing sets them yet, so rows are labelled 'unlabelled' until callers are updated one by one.
--     application_name and the transaction id are recorded too, so rows written by one money
--     transaction can be grouped and matched to kshipra_earnings / user_payouts / ... rows.
--   * Safety: the trigger must never break the money transaction it runs in. The insert is wrapped in
--     its own exception block: if it fails for any reason, a WARNING is raised and the cash update
--     goes ahead unrecorded. The trigger does no lookups and returns NULL (AFTER trigger, row
--     unchanged). No foreign key to user_profile, so ledger rows outlive a deleted profile.
--   * Starting point: there is no backfill. A user's first ledger row has balance_before = the
--     balance before the first recorded change, so for any user
--         SUM(delta) since their first row = current balance - first row's balance_before.
--
-- Additive only: one new table, one new function, one new trigger.

CREATE TABLE IF NOT EXISTS kshipra_core.cash_ledger (
    id               BIGSERIAL PRIMARY KEY,
    user_id          TEXT          NOT NULL,
    column_name      TEXT          NOT NULL,          -- 'cash_balance' | 'pending_balance'
    delta            NUMERIC(14,4) NOT NULL,          -- CAD dollars, balance_after - balance_before
    balance_before   NUMERIC(14,4),                   -- NULL for a new profile
    balance_after    NUMERIC(14,4),                   -- NULL for a deleted profile
    source           TEXT          NOT NULL DEFAULT 'unlabelled',
    ref              TEXT,
    operation        TEXT          NOT NULL,          -- INSERT | UPDATE | DELETE on user_profile
    db_user          TEXT          NOT NULL DEFAULT current_user,
    application_name TEXT,
    txid             BIGINT,
    created_at       TIMESTAMPTZ   NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_cash_ledger_user_created
    ON kshipra_core.cash_ledger(user_id, created_at, id);

COMMENT ON TABLE kshipra_core.cash_ledger IS
    'Append-only trail of every change to user_profile.cash_balance / pending_balance (CAD), written by trigger trg_cash_ledger (V261).';
COMMENT ON COLUMN kshipra_core.cash_ledger.source IS
    'From SET LOCAL kshipra.cash_source in the writing transaction; unlabelled when not set.';
COMMENT ON COLUMN kshipra_core.cash_ledger.txid IS
    'txid_current() of the writing transaction: groups the rows of one money operation.';

CREATE OR REPLACE FUNCTION kshipra_core.trg_record_cash_ledger()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_user   TEXT;
    v_source TEXT;
    v_ref    TEXT;
    v_app    TEXT;
    v_txid   BIGINT;
BEGIN
    BEGIN
        IF TG_OP = 'DELETE' THEN
            v_user := OLD.user_id::text;
        ELSE
            v_user := NEW.user_id::text;
        END IF;
        -- After a SET LOCAL ends, a custom setting reads '' (not NULL) for the rest of the session.
        v_source := COALESCE(NULLIF(current_setting('kshipra.cash_source', true), ''), 'unlabelled');
        v_ref    := NULLIF(current_setting('kshipra.cash_ref', true), '');
        v_app    := NULLIF(current_setting('application_name', true), '');
        v_txid   := txid_current();

        IF TG_OP = 'INSERT' THEN
            IF COALESCE(NEW.cash_balance, 0) <> 0 THEN
                INSERT INTO kshipra_core.cash_ledger
                    (user_id, column_name, delta, balance_before, balance_after, source, ref, operation, application_name, txid)
                VALUES (v_user, 'cash_balance', NEW.cash_balance, NULL, NEW.cash_balance, v_source, v_ref, TG_OP, v_app, v_txid);
            END IF;
            IF COALESCE(NEW.pending_balance, 0) <> 0 THEN
                INSERT INTO kshipra_core.cash_ledger
                    (user_id, column_name, delta, balance_before, balance_after, source, ref, operation, application_name, txid)
                VALUES (v_user, 'pending_balance', NEW.pending_balance, NULL, NEW.pending_balance, v_source, v_ref, TG_OP, v_app, v_txid);
            END IF;
        ELSIF TG_OP = 'UPDATE' THEN
            IF NEW.cash_balance IS DISTINCT FROM OLD.cash_balance THEN
                INSERT INTO kshipra_core.cash_ledger
                    (user_id, column_name, delta, balance_before, balance_after, source, ref, operation, application_name, txid)
                VALUES (v_user, 'cash_balance', COALESCE(NEW.cash_balance, 0) - COALESCE(OLD.cash_balance, 0),
                        OLD.cash_balance, NEW.cash_balance, v_source, v_ref, TG_OP, v_app, v_txid);
            END IF;
            IF NEW.pending_balance IS DISTINCT FROM OLD.pending_balance THEN
                INSERT INTO kshipra_core.cash_ledger
                    (user_id, column_name, delta, balance_before, balance_after, source, ref, operation, application_name, txid)
                VALUES (v_user, 'pending_balance', COALESCE(NEW.pending_balance, 0) - COALESCE(OLD.pending_balance, 0),
                        OLD.pending_balance, NEW.pending_balance, v_source, v_ref, TG_OP, v_app, v_txid);
            END IF;
        ELSE -- DELETE
            IF COALESCE(OLD.cash_balance, 0) <> 0 THEN
                INSERT INTO kshipra_core.cash_ledger
                    (user_id, column_name, delta, balance_before, balance_after, source, ref, operation, application_name, txid)
                VALUES (v_user, 'cash_balance', -OLD.cash_balance, OLD.cash_balance, NULL, v_source, v_ref, TG_OP, v_app, v_txid);
            END IF;
            IF COALESCE(OLD.pending_balance, 0) <> 0 THEN
                INSERT INTO kshipra_core.cash_ledger
                    (user_id, column_name, delta, balance_before, balance_after, source, ref, operation, application_name, txid)
                VALUES (v_user, 'pending_balance', -OLD.pending_balance, OLD.pending_balance, NULL, v_source, v_ref, TG_OP, v_app, v_txid);
            END IF;
        END IF;
    EXCEPTION WHEN others THEN
        -- Never fail the money transaction because the trail could not be written.
        RAISE WARNING 'cash_ledger: could not record % for user %: % (%)', TG_OP, v_user, SQLERRM, SQLSTATE;
    END;
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_cash_ledger ON kshipra_core.user_profile;
CREATE TRIGGER trg_cash_ledger
    AFTER INSERT OR DELETE OR UPDATE OF cash_balance, pending_balance
    ON kshipra_core.user_profile
    FOR EACH ROW
    EXECUTE FUNCTION kshipra_core.trg_record_cash_ledger();

GRANT SELECT, INSERT ON kshipra_core.cash_ledger TO kshipra_admin;
GRANT USAGE ON SEQUENCE kshipra_core.cash_ledger_id_seq TO kshipra_admin;
