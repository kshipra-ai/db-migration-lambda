-- V241: free 30-second video requests from businesses (website chat -> Video Studio), dev only for now.
--
-- A business fills in the "free video" form in the website chat. The request is only saved: an admin
-- reviews it in the Video Studio, makes the video (priced and approved as usual), checks the business is
-- genuine and then sends it. Nothing is made or emailed without an admin.
--
-- status: new -> making (a video was started for it) -> sent, or rejected at any point before sent.
-- watch_token: the secret in the emailed watch link (the page gets a fresh video link each time it opens).
--
-- Additive only: one new table, nothing else changes.

CREATE TABLE IF NOT EXISTS kshipra_core.free_video_requests (
    request_id     UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    business_name  VARCHAR(255) NOT NULL,
    website        VARCHAR(500) NOT NULL,
    website_host   VARCHAR(255) NOT NULL,                     -- lower-case host without www.: one free video per business
    email          VARCHAR(320) NOT NULL,
    phone          VARCHAR(40)  NOT NULL DEFAULT '',
    offer          TEXT         NOT NULL DEFAULT '',          -- what they want the video to promote
    consent        BOOLEAN      NOT NULL,                     -- runs the business, allows its name/logo/photos
    status         VARCHAR(20)  NOT NULL DEFAULT 'new',
    project_id     VARCHAR(100) REFERENCES kshipra_core.video_studio_projects(project_id) ON DELETE SET NULL,
    admin_note     TEXT         NOT NULL DEFAULT '',          -- why it was rejected, or a note
    reviewed_by    VARCHAR(255) NOT NULL DEFAULT '',
    reviewed_at    TIMESTAMPTZ,
    sent_file      VARCHAR(255) NOT NULL DEFAULT '',          -- the final video file that was sent
    sent_by        VARCHAR(255) NOT NULL DEFAULT '',
    sent_at        TIMESTAMPTZ,
    watch_token    VARCHAR(64) UNIQUE,
    watch_until    TIMESTAMPTZ,
    source_ip      VARCHAR(64)  NOT NULL DEFAULT '',          -- for the per-visitor limit only
    created_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT free_video_requests_status_chk CHECK (status IN ('new', 'making', 'sent', 'rejected'))
);

CREATE INDEX IF NOT EXISTS idx_free_video_requests_created
    ON kshipra_core.free_video_requests (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_free_video_requests_host
    ON kshipra_core.free_video_requests (website_host);
CREATE INDEX IF NOT EXISTS idx_free_video_requests_email
    ON kshipra_core.free_video_requests (lower(email));
CREATE INDEX IF NOT EXISTS idx_free_video_requests_ip
    ON kshipra_core.free_video_requests (source_ip, created_at);

COMMENT ON TABLE kshipra_core.free_video_requests IS
    'Free 30-second video requests from the website chat; an admin reviews, makes and sends each video';
