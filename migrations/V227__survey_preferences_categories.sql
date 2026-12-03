-- V227: user_survey_preferences.preferred_categories
--
-- survey-rewards-lambda reads and writes preferred_categories (GET/PUT /surveys/preferences and the
-- survey list), but V99 created the table without it, so GET /surveys/preferences always failed
-- with "column preferred_categories does not exist". Nullable, no default: existing rows read as
-- "no category preference", which is what the code already returns for NULL.
-- Additive only.

ALTER TABLE kshipra_core.user_survey_preferences
    ADD COLUMN IF NOT EXISTS preferred_categories TEXT;

COMMENT ON COLUMN kshipra_core.user_survey_preferences.preferred_categories IS
    'Optional survey category preference set by the user (free text); NULL = no preference';
