-- V258: one-time claim for releasing the signup trees held at email signup.
--
-- auth-lambda holds an email signup's welcome trees until the email code is confirmed
-- (releaseHeldSignupTrees). Its only "already sent" check was a 'signup_bonus' row in
-- tree_planting_history, which tree-planting-service writes later, from the SQS message. Two
-- email_verify calls at the same time could both pass that check and each queue a paid tree.
--
-- auth-lambda now claims the release first, with a conditional UPDATE that sets this column only
-- while it is NULL; only the call that set it queues the trees. The tree_planting_history check
-- stays (accounts that already got their trees before this column existed keep it NULL).
--
-- Additive only: one nullable column, no backfill. Run before the auth-lambda that uses it:
-- until then the release fails (logged) and no tree is queued.

ALTER TABLE kshipra_core.user_profile
    ADD COLUMN IF NOT EXISTS signup_trees_released_at TIMESTAMPTZ;

COMMENT ON COLUMN kshipra_core.user_profile.signup_trees_released_at IS
    'When auth-lambda queued the signup trees held until email verification (one-time claim; NULL = not released by that path)';
