-- V215: Boost Points
--
-- Google AdMob / Unity Ads / ironSource rewarded-ad policies do not allow paying users cash per
-- view. Instead each view earns admin-configured "Boost Points" (never cash: not withdrawable,
-- not usable for redemptions or tips, not transferable). Users spend Boost Points to unlock more
-- ways to earn:
--   * +1 survey today for CPX / TheoremReach / TapResearch once that day's limit is used up
--   * extend the QR scan session
--   * +1 friend-referral slot
--
-- Additive only. Kshipra keeps 100% of these three networks' ad revenue while Boost Points are
-- enabled (boost_points_config.enabled = false restores the previous cash behaviour).

-- Balance + permanently purchased referral slots
ALTER TABLE kshipra_core.user_profile
  ADD COLUMN IF NOT EXISTS boost_points INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS bonus_referral_slots INTEGER NOT NULL DEFAULT 0;

COMMENT ON COLUMN kshipra_core.user_profile.boost_points IS
  'Boost Points balance (earned from Google/Unity/ironSource ad views). In-app only, never cash.';
COMMENT ON COLUMN kshipra_core.user_profile.bonus_referral_slots IS
  'Extra referral slots bought with Boost Points; added to max_codes_per_user and max_referrals_per_user.';

-- Today's unlocks (reset naturally per view_date)
ALTER TABLE kshipra_core.user_daily_ad_views
  ADD COLUMN IF NOT EXISTS cpx_bonus_unlocks INTEGER DEFAULT 0,
  ADD COLUMN IF NOT EXISTS theoremreach_bonus_unlocks INTEGER DEFAULT 0,
  ADD COLUMN IF NOT EXISTS tapresearch_bonus_unlocks INTEGER DEFAULT 0,
  ADD COLUMN IF NOT EXISTS session_extensions INTEGER DEFAULT 0;

COMMENT ON COLUMN kshipra_core.user_daily_ad_views.cpx_bonus_unlocks IS
  'Extra CPX surveys unlocked today with Boost Points (added to daily_cpx_survey_limit)';
COMMENT ON COLUMN kshipra_core.user_daily_ad_views.theoremreach_bonus_unlocks IS
  'Extra TheoremReach surveys unlocked today with Boost Points';
COMMENT ON COLUMN kshipra_core.user_daily_ad_views.tapresearch_bonus_unlocks IS
  'Extra TapResearch surveys unlocked today with Boost Points';
COMMENT ON COLUMN kshipra_core.user_daily_ad_views.session_extensions IS
  'QR scan session extensions bought today with Boost Points';

-- Ledger: every earn (+) and spend (-). Audit trail and the user's history.
CREATE TABLE IF NOT EXISTS kshipra_core.boost_points_ledger (
  id          BIGSERIAL    PRIMARY KEY,
  user_id     UUID         NOT NULL,
  delta       INTEGER      NOT NULL,
  reason      VARCHAR(32)  NOT NULL,
  ref         TEXT,
  created_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_boost_points_ledger_user_created
  ON kshipra_core.boost_points_ledger (user_id, created_at DESC);

COMMENT ON TABLE kshipra_core.boost_points_ledger IS
  'Boost Points earn/spend ledger. reason: google_ad | unity_ad | ironsource_ad | survey_unlock | session_extension | referral_slot | admin_adjust';

GRANT INSERT, SELECT ON kshipra_core.boost_points_ledger TO kshipra_admin;
GRANT USAGE, SELECT ON SEQUENCE kshipra_core.boost_points_ledger_id_seq TO kshipra_admin;

-- Admin-editable config (placeholders; admin sets real values)
INSERT INTO kshipra_core.system_configurations (
  config_key,
  config_value,
  description,
  is_active,
  created_at,
  updated_at,
  updated_by
)
VALUES (
  'boost_points_config',
  '{
    "enabled": true,
    "earn": {"google_ad": 5, "unity_ad": 5, "ironsource_ad": 5},
    "cost": {"survey_unlock": 20, "session_extension": 15, "referral_slot": 50},
    "session_extension_minutes": 15,
    "max_survey_unlocks_per_provider_per_day": 3,
    "max_session_extensions_per_day": 2,
    "max_referral_slots_total": 5
  }'::jsonb,
  'Boost Points: points per Google/Unity/ironSource ad view, unlock costs and caps',
  true,
  NOW(),
  NOW(),
  'system'
)
ON CONFLICT (config_key) DO NOTHING;

-- TapResearch daily limit was never seeded; add the 10/day default only if missing
INSERT INTO kshipra_core.system_configurations (
  config_key,
  config_value,
  description,
  is_active,
  created_at,
  updated_at,
  updated_by
)
VALUES (
  'daily_tapresearch_survey_limit',
  '{"limit": 10}'::jsonb,
  'Maximum number of TapResearch surveys a user can complete per day',
  true,
  NOW(),
  NOW(),
  'system'
)
ON CONFLICT (config_key) DO NOTHING;
