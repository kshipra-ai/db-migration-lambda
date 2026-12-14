-- V242: free video requests get their own script, written with the AI in the website chat.
--
-- The business first enters its details (status 'draft'), then chats with the AI to fine-tune a 30-second script,
-- then submits it: only then does the request enter the admin's queue (status 'new'). A draft that is never
-- submitted stays out of the queue.
--
-- chat_token: the secret the visitor's page holds for its own draft (no login). chat: the conversation
-- ([{role, content, hidden?}]). script: the script they submitted.
--
-- Additive: four new columns, and the status check also allows 'draft'.

ALTER TABLE kshipra_core.free_video_requests ADD COLUMN IF NOT EXISTS script       TEXT        NOT NULL DEFAULT '';
ALTER TABLE kshipra_core.free_video_requests ADD COLUMN IF NOT EXISTS chat         JSONB       NOT NULL DEFAULT '[]'::jsonb;
ALTER TABLE kshipra_core.free_video_requests ADD COLUMN IF NOT EXISTS chat_token   VARCHAR(64);
ALTER TABLE kshipra_core.free_video_requests ADD COLUMN IF NOT EXISTS submitted_at TIMESTAMPTZ;

ALTER TABLE kshipra_core.free_video_requests DROP CONSTRAINT IF EXISTS free_video_requests_status_chk;
ALTER TABLE kshipra_core.free_video_requests ADD CONSTRAINT free_video_requests_status_chk
    CHECK (status IN ('draft', 'new', 'making', 'sent', 'rejected'));

COMMENT ON COLUMN kshipra_core.free_video_requests.script IS
    'The 30-second script the business wrote with the AI in the website chat and submitted';
