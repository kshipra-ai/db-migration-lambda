-- V240: Video Studio records (admin portal -> Video Studio, dev only for now).
--
-- One row per video an admin makes in the Video Studio, and one row per change to it (who did
-- what, when, before -> after, and what each step cost). The pictures, clips and videos themselves
-- stay in the Video Studio S3 bucket under projects/<project_id>/; these tables are the record.
--
-- partner_id links a video to the business it was made for (optional: a video can be made for a
-- company that hasn't signed up). script_request_id is for linking a video to a business's video
-- script request later (those requests aren't stored in this database yet).
--
-- Additive only: two new tables, nothing else changes.

CREATE TABLE IF NOT EXISTS kshipra_core.video_studio_projects (
    project_id         VARCHAR(100) PRIMARY KEY,               -- the S3 folder name
    partner_id         UUID REFERENCES kshipra_core.partners(partner_id) ON DELETE SET NULL,
    company_name       VARCHAR(255) NOT NULL,                  -- the partner's name when linked
    script_request_id  VARCHAR(100),
    title              TEXT NOT NULL DEFAULT '',
    prompt             TEXT NOT NULL DEFAULT '',
    brief              JSONB NOT NULL DEFAULT '{}'::jsonb,     -- the options chosen when it was started
    step               VARCHAR(30) NOT NULL DEFAULT 'script',  -- script, pictures, approve, clips, final, done
    finals             INTEGER NOT NULL DEFAULT 0,             -- finished versions made so far
    spent_usd          NUMERIC(10, 4) NOT NULL DEFAULT 0,
    created_by         VARCHAR(255) NOT NULL DEFAULT '',
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_by         VARCHAR(255) NOT NULL DEFAULT '',
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_video_studio_projects_updated
    ON kshipra_core.video_studio_projects (updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_video_studio_projects_partner
    ON kshipra_core.video_studio_projects (partner_id) WHERE partner_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_video_studio_projects_company
    ON kshipra_core.video_studio_projects (lower(company_name));

CREATE TABLE IF NOT EXISTS kshipra_core.video_studio_events (
    event_id    BIGSERIAL PRIMARY KEY,
    project_id  VARCHAR(100) NOT NULL REFERENCES kshipra_core.video_studio_projects(project_id) ON DELETE CASCADE,
    at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    by_admin    VARCHAR(255) NOT NULL DEFAULT '',
    action      VARCHAR(30) NOT NULL,                          -- created, edit, picture, approve, pictures, redraw, draft, clips, final, details
    ok          BOOLEAN,                                       -- for steps: did it work
    spent_usd   NUMERIC(10, 4),                                -- for paid steps: what it cost
    detail      JSONB NOT NULL DEFAULT '{}'::jsonb             -- scene, before/after, note, error, result
);

CREATE INDEX IF NOT EXISTS idx_video_studio_events_project
    ON kshipra_core.video_studio_events (project_id, at DESC);

COMMENT ON TABLE kshipra_core.video_studio_projects IS
    'Video Studio: one row per video made by an admin (files in the video-studio S3 bucket under projects/<project_id>/)';
COMMENT ON TABLE kshipra_core.video_studio_events IS
    'Video Studio: every change to a video (who, when, what, before -> after, cost)';
COMMENT ON COLUMN kshipra_core.video_studio_projects.script_request_id IS
    'For linking to a business video script request later (not stored in this database yet)';
