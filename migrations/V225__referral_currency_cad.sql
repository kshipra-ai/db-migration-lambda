-- V225: Referral rewards are in Canadian dollars.
--
-- V64 created referral_rewards.currency with DEFAULT 'INR' and seeded the referral_system config
-- with "currency": "INR". ScanCent pays in CAD (referral cash goes to user_profile.cash_balance,
-- which is CAD), and the admin Referrals page already saves "CAD" - but a config that was never
-- re-saved by an admin still says INR. This makes CAD the default and corrects the saved config.
-- (V64 itself must not be edited.) Additive only.

ALTER TABLE kshipra_core.referral_rewards ALTER COLUMN currency SET DEFAULT 'CAD';

UPDATE kshipra_core.system_configurations
SET config_value = jsonb_set(
        jsonb_set(config_value, '{referrer_reward,currency}', '"CAD"'::jsonb, false),
        '{referee_reward,currency}', '"CAD"'::jsonb, false),
    updated_at = CURRENT_TIMESTAMP,
    updated_by = 'system'
WHERE config_key = 'referral_system'
  AND (config_value #>> '{referrer_reward,currency}' IS DISTINCT FROM 'CAD'
       OR config_value #>> '{referee_reward,currency}' IS DISTINCT FROM 'CAD');

-- Any reward rows recorded with the old INR label were paid in CAD (cash_balance is CAD)
UPDATE kshipra_core.referral_rewards SET currency = 'CAD' WHERE currency = 'INR';
