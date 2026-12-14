-- V244: free video requests: email addresses that unsubscribed from our emails (Canada's anti-spam law: every
-- commercial email has a working unsubscribe link, and an opt-out is honoured from then on).
--
-- email_key is the mailbox as ad-video-studio free_requests.py _email_key() writes it (lower case, no +tag, Gmail
-- without dots), so every spelling of one mailbox is one row. The service checks it before sending any free
-- video email.
--
-- Additive only: one new table.

CREATE TABLE IF NOT EXISTS kshipra_core.free_video_optouts (
    email_key   VARCHAR(320) PRIMARY KEY,
    request_id  UUID,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

COMMENT ON TABLE kshipra_core.free_video_optouts IS
    'Mailboxes that unsubscribed from free video emails (the link in each email); never emailed again';
