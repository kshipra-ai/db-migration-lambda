-- V243: free video requests: the look the business picked (anime, realistic, 2D cartoon, ...).
--
-- style is a key of the Video Studio's looks (ad-video-studio brand/presets.json "styles"); '' = they left it
-- to us. Approve makes the Video Studio video in this look.
--
-- Additive only: one new column.

ALTER TABLE kshipra_core.free_video_requests ADD COLUMN IF NOT EXISTS style VARCHAR(40) NOT NULL DEFAULT '';

COMMENT ON COLUMN kshipra_core.free_video_requests.style IS
    'The video look the business picked on the free video page (a Video Studio style key; empty = our choice)';
