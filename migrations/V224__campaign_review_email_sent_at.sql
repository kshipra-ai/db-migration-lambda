-- V224: Record when a campaign's latest review email was sent.
--
-- campaign-review-lambda refuses an emailed approve link that is older than the campaign's
-- latest review email (the brand changed the campaign and a newer email went out), so the admin
-- can't approve content they never saw. It used to compare against campaigns.updated_at, but
-- that also changes on unrelated updates - e.g. every completed view now updates the campaign
-- (V223 view counter) - which could make a current link look out of date.
-- NULL (campaigns emailed before this) = no check, as before.
-- Additive only.

ALTER TABLE kshipra_core.campaigns
  ADD COLUMN IF NOT EXISTS review_email_sent_at TIMESTAMPTZ;

COMMENT ON COLUMN kshipra_core.campaigns.review_email_sent_at IS
  'When the latest approve/decline review email was sent (V224). Older approve links are refused.';
