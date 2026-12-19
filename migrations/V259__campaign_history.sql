-- V259: campaign change history (who created, edited, paused, activated, deleted, approved or
-- declined a campaign, and when).
--
-- Until now nothing recorded these actions: campaigns only keeps the latest state (updated_at,
-- reviewed_by/reviewed_at for the last review). campaigns-lambda (create, edit, pause/activate,
-- delete, admin toggle/delete, Ask AI toggle, auto-disable, landing page review reset) and
-- campaign-review-lambda (approve, decline) now add one row here per action. The writes are
-- best-effort: a failed history insert is logged and never fails or rolls back the action itself.
--
-- Append-only: the code only INSERTs. No foreign keys, so the history stays readable after a
-- campaign or partner row is removed and a history row can never block those deletes.
--
-- changes: which fields changed ({"fields": [...]}) and, for status fields only (is_active,
-- review_status, redemption_enabled, ask_ai_enabled), {"from": old, "to": new}. Never media
-- contents.
--
-- Additive only: one new table and two indexes. The admin Activity Log (admin-lambda) reads it.

CREATE TABLE IF NOT EXISTS kshipra_core.campaign_history (
    id            BIGSERIAL PRIMARY KEY,
    campaign_id   UUID NOT NULL,
    partner_id    UUID,
    action        TEXT NOT NULL CHECK (action IN (
                      'created', 'edited', 'paused', 'activated', 'deleted',
                      'approved', 'declined', 'review_reset')),
    actor_user_id UUID,
    actor_role    TEXT,
    changes       JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_campaign_history_campaign_created
    ON kshipra_core.campaign_history (campaign_id, created_at);

CREATE INDEX IF NOT EXISTS idx_campaign_history_partner_created
    ON kshipra_core.campaign_history (partner_id, created_at);

COMMENT ON TABLE kshipra_core.campaign_history IS
    'Append-only log of campaign actions (created/edited/paused/activated/deleted/approved/declined/review_reset), written best-effort by campaigns-lambda and campaign-review-lambda (V259)';
COMMENT ON COLUMN kshipra_core.campaign_history.actor_user_id IS
    'user_id from the caller''s login token (business user or admin); NULL for internal/system calls';
COMMENT ON COLUMN kshipra_core.campaign_history.changes IS
    '{"fields": [changed field names]} plus {"from": old, "to": new} for status fields only; never media contents';
