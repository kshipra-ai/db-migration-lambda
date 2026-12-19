-- V255: a user can unlock instant redemption for the day by completing actions (2026-12-17)
--
-- While the 12 AM points hold is on, the admin can now let users earn "instant redemption for today":
-- complete ANY ONE of the requirements the admin set (e.g. 1 survey, or 50 brand ads) and, for the
-- rest of that Toronto day, everything held today becomes usable at once and nothing more is held.
-- At 12 AM it switches back off (the counts start again from zero each day).
--
-- Admin config: system_configurations 'instant_unlock_config'
--   {"enabled": false, "requirements": {"brand_ads": 0, "surveys": 0, "rewarded_ads": 0,
--     "ask_ai_questions": 0, "referrals": 0, "trees_donated": 0, "feedback": 0}}
--   0 = that action is not a requirement. enabled=false or every requirement 0 = no unlocking.
--
-- What counts today (Toronto day, from 12 AM):
--   brand_ads         brand ads watched to the end (kshipra_earnings 'scan_earn' / 'featured_venue_ad')
--   surveys           surveys completed and credited (kshipra_earnings 'survey')
--   rewarded_ads      video / game ads watched: Boost Points earned from them (boost_points_ledger), or
--                     their cash earnings when Boost Points is off - whichever is higher
--   ask_ai_questions  Ask AI questions that counted (user_activity_log 'ask_ai_question', counted=true)
--   referrals         friends who used the user's referral code today (referrals)
--   trees_donated     trees the user donated (transactions 'tree_donation')
--   feedback          app feedback sent (app_feedback)
--
-- Who can unlock: only users on the default (global) setting. An admin's per-user setting (V249)
-- always wins - "hold until 12 AM" stays held, "instant" stays instant.
--
-- Only points_hold_active(user) changes; the earnings trigger and user_held_earnings() already use
-- it, so once unlocked today's bucket is usable at once (user_held_earnings returns 0) and new
-- earnings are not held. The 12 AM job clears the bucket as usual.

INSERT INTO kshipra_core.system_configurations (config_key, config_value, description, is_active, updated_by)
VALUES (
    'instant_unlock_config',
    '{"enabled": false, "requirements": {"brand_ads": 0, "surveys": 0, "rewarded_ads": 0,
      "ask_ai_questions": 0, "referrals": 0, "trees_donated": 0, "feedback": 0}}'::jsonb,
    'While the 12 AM points hold is on: completing any one requirement unlocks instant redemption for the rest of the day. 0 = not a requirement.',
    true,
    'migration'
)
ON CONFLICT (config_key) DO NOTHING;

-- Today's count of each action for one user.
CREATE OR REPLACE FUNCTION kshipra_core.instant_unlock_counts(p_user_id TEXT)
RETURNS TABLE (action TEXT, done INTEGER) AS $$
DECLARE
    v_start     TIMESTAMPTZ := (date_trunc('day', clock_timestamp() AT TIME ZONE 'America/Toronto')) AT TIME ZONE 'America/Toronto';
    v_start_utc TIMESTAMP   := v_start AT TIME ZONE 'UTC';   -- for columns stored as UTC without a time zone
BEGIN
    RETURN QUERY
    SELECT 'brand_ads', COUNT(*)::int FROM kshipra_core.kshipra_earnings ke
     WHERE ke.user_id = p_user_id AND ke.source_type IN ('scan_earn', 'featured_venue_ad') AND ke.earned_at >= v_start_utc
    UNION ALL
    SELECT 'surveys', COUNT(*)::int FROM kshipra_core.kshipra_earnings ke
     WHERE ke.user_id = p_user_id AND ke.source_type = 'survey' AND ke.earned_at >= v_start_utc
    UNION ALL
    SELECT 'rewarded_ads', GREATEST(
        (SELECT COUNT(*) FROM kshipra_core.boost_points_ledger b
          WHERE b.user_id::text = p_user_id AND b.reason IN ('google_ad', 'unity_ad', 'ironsource_ad')
            AND b.delta > 0 AND b.created_at >= v_start),
        (SELECT COUNT(*) FROM kshipra_core.kshipra_earnings ke
          WHERE ke.user_id = p_user_id AND ke.source_type IN ('google_ad', 'unity_ad', 'ironsource_ad')
            AND ke.earned_at >= v_start_utc))::int
    UNION ALL
    SELECT 'ask_ai_questions', COUNT(*)::int FROM kshipra_core.user_activity_log a
     WHERE a.user_id::text = p_user_id AND a.activity_type = 'ask_ai_question'
       AND COALESCE((a.details->>'counted')::boolean, FALSE) AND a.created_at >= v_start
    UNION ALL
    SELECT 'referrals', COUNT(*)::int FROM kshipra_core.referrals r
     WHERE r.referrer_user_id = p_user_id AND r.referred_user_id IS NOT NULL AND r.created_at >= v_start
    UNION ALL
    SELECT 'trees_donated', COALESCE(SUM(COALESCE((NULLIF(t.description, '')::jsonb->>'trees')::int, 1)), 0)::int
      FROM kshipra_core.transactions t
     WHERE t.user_id::text = p_user_id AND t.transaction_type = 'tree_donation' AND t.created_at >= v_start_utc
    UNION ALL
    SELECT 'feedback', COUNT(*)::int FROM kshipra_core.app_feedback f
     WHERE f.user_id = p_user_id AND f.created_at >= v_start_utc;
END;
$$ LANGUAGE plpgsql STABLE;

-- The admin's requirements (needed > 0 only) with today's progress. Empty when unlocking is off.
CREATE OR REPLACE FUNCTION kshipra_core.instant_unlock_progress(p_user_id TEXT)
RETURNS TABLE (action TEXT, needed INTEGER, done INTEGER) AS $$
    WITH cfg AS (
        SELECT sc.config_value AS v FROM kshipra_core.system_configurations sc
         WHERE sc.config_key = 'instant_unlock_config' AND sc.is_active = TRUE
    ), req AS (
        SELECT r.key AS action, GREATEST(COALESCE((r.value #>> '{}')::int, 0), 0) AS needed
        FROM cfg, jsonb_each(COALESCE(cfg.v->'requirements', '{}'::jsonb)) r
        WHERE COALESCE((cfg.v->>'enabled')::boolean, FALSE)
    )
    SELECT req.action, req.needed, COALESCE(c.done, 0)
    FROM req
    JOIN kshipra_core.instant_unlock_counts(p_user_id) c ON c.action = req.action
    WHERE req.needed > 0
    ORDER BY req.action;
$$ LANGUAGE sql STABLE;

-- TRUE once any one requirement is met today.
CREATE OR REPLACE FUNCTION kshipra_core.instant_unlocked_today(p_user_id TEXT)
RETURNS BOOLEAN AS $$
    SELECT EXISTS (SELECT 1 FROM kshipra_core.instant_unlock_progress(p_user_id) p WHERE p.done >= p.needed);
$$ LANGUAGE sql STABLE;

-- V249 + V255: the admin's per-user setting first (always wins); else the global switch, and when
-- that holds, the user is not held once they have unlocked instant redemption today.
CREATE OR REPLACE FUNCTION kshipra_core.points_hold_active(p_user_id TEXT)
RETURNS BOOLEAN AS $$
    SELECT CASE
        WHEN EXISTS (SELECT 1 FROM kshipra_core.user_points_hold_override o WHERE o.user_id = p_user_id)
            THEN (SELECT NOT o.instant_redemption_enabled
                    FROM kshipra_core.user_points_hold_override o WHERE o.user_id = p_user_id)
        WHEN NOT kshipra_core.points_hold_active() THEN FALSE
        ELSE NOT kshipra_core.instant_unlocked_today(p_user_id)
    END;
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION kshipra_core.points_hold_active(TEXT) IS
'V255: is the 12 AM hold on for this user? Admin per-user setting (V249) wins; else the global switch, unless the user unlocked instant redemption today (instant_unlock_config).';

GRANT EXECUTE ON FUNCTION kshipra_core.instant_unlock_counts(TEXT) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.instant_unlock_progress(TEXT) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.instant_unlocked_today(TEXT) TO kshipra_admin;
