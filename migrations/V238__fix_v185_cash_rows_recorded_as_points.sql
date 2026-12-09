-- V238: undo V185 for the ad rows whose user part was paid as CASH, not points.
--
-- V175 added user_rewards_points / cashback_cents (DEFAULT 0). V185 then assumed every older row
-- with both at 0 was "pre-cashback era" and put the whole user part
-- (total_reward_points - commission_points - business_share_points) into user_rewards_points.
-- That is wrong for the Google / Unity ad rows written by survey-rewards-lambda between
-- 2026-05-23 (7427508 / 2eb4ee7, first kshipra_earnings insert for ads) and 2026-05-26 (76d726f,
-- first version that writes cashback_cents): every one of those versions credited the user's part
-- to user_profile.cash_balance (never rewards_earned) and recorded it as metadata.user_amount
-- (dollars). So reports showed that cash as points.
--
-- This moves the amount from user_rewards_points to cashback_cents for exactly those rows. It is an
-- accounting fix of the revenue log only: user balances (rewards_earned / cash_balance) are NOT
-- touched - the users already have the cash. The per-row sum
-- (user_rewards_points + cashback_cents + commission_points + business_share_points
--  = total_reward_points, V177 check) is unchanged because the same amount moves between two columns.
--
-- A row is changed only when ALL of these hold:
--   * V185's fingerprint: cashback_cents = 0, user_rewards_points > 0 and exactly equal to
--     total - commission - business share (what V185 wrote). No code writes user_rewards_points for
--     these sources, so any such row got it from V185.
--   * written before V185 was applied (earned_at up to 1 day after V185's installed_on; the slack
--     covers V228's Toronto -> UTC shift of ad earned_at). No V185 history row -> nothing changes.
--   * an ad source written by those handlers (google_ad / unity_ad / ironsource_ad).
--   * metadata.user_amount is present, numeric and > 0 (proof the user was credited cash), and
--     matches user_rewards_points to within the cent truncation of the old writer (it stored
--     int(gross*100) - int(kshipra*100) - int(biz*100), so the V185 amount differs from
--     user_amount*100 by less than 2 cents).
-- Pre-V175 survey rows (no user_amount in their metadata) are left as V185 set them: nothing in
-- the row proves how they were paid.
UPDATE kshipra_core.kshipra_earnings ke
SET cashback_cents = ke.user_rewards_points,
    user_rewards_points = 0
WHERE ke.cashback_cents = 0
  AND ke.user_rewards_points > 0
  AND ke.user_rewards_points = COALESCE(ke.total_reward_points, 0)
                               - COALESCE(ke.commission_points, 0)
                               - COALESCE(ke.business_share_points, 0)
  AND ke.source_type IN ('google_ad', 'unity_ad', 'ironsource_ad')
  AND ke.earned_at <= (
        SELECT MIN(h.installed_on) + INTERVAL '1 day'
        FROM kshipra_core.flyway_schema_history h
        WHERE h.version = '185' AND h.success = TRUE
      )
  AND ke.metadata IS NOT NULL
  AND (ke.metadata->>'user_amount') ~ '^[0-9]+(\.[0-9]+)?$'
  AND (CASE
         WHEN (ke.metadata->>'user_amount') ~ '^[0-9]+(\.[0-9]+)?$'
         THEN (ke.metadata->>'user_amount')::NUMERIC
       END) > 0
  AND ABS(ke.user_rewards_points
          - (CASE
               WHEN (ke.metadata->>'user_amount') ~ '^[0-9]+(\.[0-9]+)?$'
               THEN (ke.metadata->>'user_amount')::NUMERIC * 100
             END)) < 2;
