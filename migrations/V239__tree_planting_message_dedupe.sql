-- V239: tree-planting-service identifies a planting by its SQS message id.
--
-- Before, a planting was identified by (user_id, planted_at to the second). Two tree messages for
-- the same user in the same second (e.g. a points milestone and a referral tree) were treated as
-- one: the second was skipped as "already planted" although trees_planted had already been raised
-- for it, so that tree was never planted.
--
-- Additive only: a nullable column + a unique index on it. SQS keeps a message's id across
-- redeliveries, so the unique index is the guard against planting the same message twice.
-- Rows written before this migration keep sqs_message_id NULL; the service still matches those
-- by (user_id, planted_at) as before.

ALTER TABLE kshipra_core.tree_planting_history
    ADD COLUMN IF NOT EXISTS sqs_message_id VARCHAR(255);

CREATE UNIQUE INDEX IF NOT EXISTS uq_tree_planting_history_sqs_message_id
    ON kshipra_core.tree_planting_history (sqs_message_id)
    WHERE sqs_message_id IS NOT NULL;

COMMENT ON COLUMN kshipra_core.tree_planting_history.sqs_message_id IS
    'SQS message id of the tree planting request (one row per message; NULL for rows before V239)';
