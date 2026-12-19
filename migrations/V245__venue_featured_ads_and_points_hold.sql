-- V245: two admin switches (decided 2026-12-16)
--
-- 1. Venue revenue share OR featured ads
--    Global: system_configurations 'featured_venue_ads_config'.enabled (default false = everyone keeps
--    today's revenue share). Per venue: kshipra_core.venue_reward_mode.revenue_share_enabled
--    (no row = true = today's behaviour). A venue is "featured" only when the global switch is on AND
--    its own revenue_share_enabled = false. A featured venue:
--      * gets NO business share from brand-ad views at its venue (Kshipra keeps it, the same as a scan
--        with no venue today);
--      * has its own approved ad mixed into the scan rotation. ScanCent pays the viewer a fixed admin
--        amount per completed view (kshipra_earnings source_type 'featured_venue_ad', commission 0).
--    How many paid views each featured venue gets per Toronto day comes from its scan ranking
--    (compute_featured_allocations): score = unique (user, day) scans at the venue over the last
--    lookback_days, days within recent_days weighted recent_weight; the venue's owner and its active
--    employees are not counted. Daily views = daily_budget_cents / cost per view, shared
--    min_views_per_venue each + the rest in proportion to score, capped at max_share_pct per venue.
--
-- 2. Instant redemption (points hold)
--    system_configurations 'points_hold_config'.instant_redemption_enabled (default true = today).
--    When false, a user's brand-ad earnings (points AND cashback) from the current Toronto day are on
--    hold until 12 AM Toronto. Nothing is moved at midnight: user_held_earnings() simply stops counting
--    them once the day changes. Spend paths (redemption, tree donation, payouts, cash redemption)
--    subtract the held amounts; tips (redemptions.purpose = 'tip') may use held points right away.
--
-- complete_deep_link_view_session starts from V237 (the latest) with two additions only: the venue
-- share is skipped for a featured venue, and a featured venue ad (not a paid campaign) is paid by
-- ScanCent. V201 row lock + claim gate, V219 watch time, V222 venue fallback, V229 campaign/session
-- checks and V237 price are unchanged. get_next_unviewed_campaign (V154) is renamed to
-- get_next_paid_campaign unchanged and wrapped by a new get_next_unviewed_campaign.

-- ---------------------------------------------------------------------------------------------
-- Config rows (both default to today's behaviour)
-- ---------------------------------------------------------------------------------------------
INSERT INTO kshipra_core.system_configurations (config_key, config_value, description, is_active, updated_by)
VALUES (
    'points_hold_config',
    '{"instant_redemption_enabled": true}'::jsonb,
    'true = brand-ad points and cashback are usable the same day. false = held until 12 AM Toronto (tips to employees still allowed).',
    true,
    'migration'
)
ON CONFLICT (config_key) DO NOTHING;

INSERT INTO kshipra_core.system_configurations (config_key, config_value, description, is_active, updated_by)
VALUES (
    'featured_venue_ads_config',
    '{
        "enabled": false,
        "user_points_per_view": 0,
        "user_cash_cents_per_view": 0,
        "daily_budget_cents": 0,
        "min_views_per_venue": 0,
        "max_share_pct": 40,
        "rotation_share_pct": 25,
        "lookback_days": 30,
        "recent_days": 7,
        "recent_weight": 2
    }'::jsonb,
    'Featured venue ads instead of revenue share. enabled=false: every venue keeps revenue share. Pay per view and daily budget are set by admin; with 0 no featured views are served.',
    true,
    'migration'
)
ON CONFLICT (config_key) DO NOTHING;

-- ---------------------------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS kshipra_core.venue_reward_mode (
    partner_id             UUID PRIMARY KEY REFERENCES kshipra_core.partners(partner_id) ON DELETE CASCADE,
    revenue_share_enabled  BOOLEAN NOT NULL DEFAULT TRUE,
    updated_by             TEXT,
    updated_at             TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE kshipra_core.venue_reward_mode IS
'V245: per-venue choice. revenue_share_enabled=true (or no row) = business share as before; false = featured ads instead (only while featured_venue_ads_config.enabled is true).';

CREATE TABLE IF NOT EXISTS kshipra_core.venue_featured_allocations (
    alloc_date         DATE NOT NULL,
    partner_id         UUID NOT NULL REFERENCES kshipra_core.partners(partner_id) ON DELETE CASCADE,
    campaign_id        UUID NOT NULL,
    score              NUMERIC(12,2) NOT NULL DEFAULT 0,
    scan_rank          INTEGER NOT NULL,
    daily_views_quota  INTEGER NOT NULL DEFAULT 0,
    computed_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (alloc_date, partner_id)
);

CREATE INDEX IF NOT EXISTS idx_venue_featured_alloc_campaign
    ON kshipra_core.venue_featured_allocations(alloc_date, campaign_id);

COMMENT ON TABLE kshipra_core.venue_featured_allocations IS
'V245: per Toronto day, each featured venue''s ad, scan score, rank and number of ScanCent-paid views. Computed lazily on the first rotation of the day (compute_featured_allocations).';

CREATE TABLE IF NOT EXISTS kshipra_core.venue_featured_allocation_runs (
    alloc_date    DATE PRIMARY KEY,
    total_views   INTEGER NOT NULL DEFAULT 0,
    venue_count   INTEGER NOT NULL DEFAULT 0,
    config        JSONB,
    computed_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Featured views served today per campaign (quota check) and held earnings per user today.
CREATE INDEX IF NOT EXISTS idx_kshipra_earnings_featured_day
    ON kshipra_core.kshipra_earnings(campaign_id, earned_at)
    WHERE source_type = 'featured_venue_ad';

CREATE INDEX IF NOT EXISTS idx_kshipra_earnings_user_scan_day
    ON kshipra_core.kshipra_earnings(user_id, earned_at)
    WHERE source_type IN ('scan_earn', 'featured_venue_ad');

-- ---------------------------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------------------------
-- Toronto "today" and its start as a UTC TIMESTAMP (kshipra_earnings.earned_at is UTC, no time zone - V228)
CREATE OR REPLACE FUNCTION kshipra_core.toronto_today()
RETURNS DATE AS $$
    SELECT (clock_timestamp() AT TIME ZONE 'America/Toronto')::date;
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION kshipra_core.toronto_day_start_utc()
RETURNS TIMESTAMP AS $$
    SELECT ((date_trunc('day', clock_timestamp() AT TIME ZONE 'America/Toronto')) AT TIME ZONE 'America/Toronto') AT TIME ZONE 'UTC';
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION kshipra_core.featured_venue_ads_config()
RETURNS JSONB AS $$
    SELECT COALESCE(
        (SELECT sc.config_value FROM kshipra_core.system_configurations sc
          WHERE sc.config_key = 'featured_venue_ads_config' AND sc.is_active = TRUE),
        '{"enabled": false}'::jsonb);
$$ LANGUAGE sql STABLE;

-- TRUE = the venue gets its business share as before. FALSE = featured venue.
CREATE OR REPLACE FUNCTION kshipra_core.venue_revenue_share_on(p_partner_id UUID)
RETURNS BOOLEAN AS $$
    SELECT CASE
        WHEN p_partner_id IS NULL THEN TRUE
        WHEN COALESCE((kshipra_core.featured_venue_ads_config()->>'enabled')::boolean, FALSE) = FALSE THEN TRUE
        ELSE COALESCE((SELECT vrm.revenue_share_enabled FROM kshipra_core.venue_reward_mode vrm
                        WHERE vrm.partner_id = p_partner_id), TRUE)
    END;
$$ LANGUAGE sql STABLE;

-- Brand-ad earnings on hold for a user (0, 0 when instant redemption is on).
CREATE OR REPLACE FUNCTION kshipra_core.user_held_earnings(p_user_id TEXT)
RETURNS TABLE (held_points INTEGER, held_cash_cents INTEGER) AS $$
DECLARE
    v_instant BOOLEAN;
BEGIN
    SELECT COALESCE((sc.config_value->>'instant_redemption_enabled')::boolean, TRUE)
    INTO v_instant
    FROM kshipra_core.system_configurations sc
    WHERE sc.config_key = 'points_hold_config' AND sc.is_active = TRUE;

    IF COALESCE(v_instant, TRUE) THEN
        RETURN QUERY SELECT 0, 0;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT COALESCE(SUM(ke.user_rewards_points), 0)::INTEGER,
           COALESCE(SUM(ke.cashback_cents), 0)::INTEGER
    FROM kshipra_core.kshipra_earnings ke
    WHERE ke.user_id = p_user_id
      AND ke.source_type IN ('scan_earn', 'featured_venue_ad')
      AND ke.earned_at >= kshipra_core.toronto_day_start_utc();
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION kshipra_core.user_held_earnings IS
'V245: brand-ad points and cashback earned today (Toronto) when points_hold_config.instant_redemption_enabled = false; they unlock at 12 AM Toronto. 0, 0 when instant redemption is on.';

-- ---------------------------------------------------------------------------------------------
-- Daily featured allocation (scan ranking)
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION kshipra_core.compute_featured_allocations(p_date DATE, p_force BOOLEAN DEFAULT FALSE)
RETURNS INTEGER AS $$
DECLARE
    v_cfg JSONB := kshipra_core.featured_venue_ads_config();
    v_cost INTEGER;
    v_budget INTEGER;
    v_total_views INTEGER := 0;
    v_min_views INTEGER;
    v_max_share NUMERIC;
    v_lookback INTEGER;
    v_recent INTEGER;
    v_recent_weight NUMERIC;
    v_n INTEGER := 0;
    v_score_sum NUMERIC := 0;
    v_rest INTEGER;
    v_cap INTEGER;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('kshipra_featured_allocations'));

    IF NOT p_force AND EXISTS (SELECT 1 FROM kshipra_core.venue_featured_allocation_runs r WHERE r.alloc_date = p_date) THEN
        RETURN (SELECT r.total_views FROM kshipra_core.venue_featured_allocation_runs r WHERE r.alloc_date = p_date);
    END IF;

    DELETE FROM kshipra_core.venue_featured_allocations a WHERE a.alloc_date = p_date;

    v_cost          := GREATEST(COALESCE((v_cfg->>'user_points_per_view')::int, 0), 0)
                     + GREATEST(COALESCE((v_cfg->>'user_cash_cents_per_view')::int, 0), 0);
    v_budget        := GREATEST(COALESCE((v_cfg->>'daily_budget_cents')::int, 0), 0);
    v_min_views     := GREATEST(COALESCE((v_cfg->>'min_views_per_venue')::int, 0), 0);
    v_max_share     := LEAST(GREATEST(COALESCE((v_cfg->>'max_share_pct')::numeric, 100), 1), 100);
    v_lookback      := LEAST(GREATEST(COALESCE((v_cfg->>'lookback_days')::int, 30), 1), 365);
    v_recent        := LEAST(GREATEST(COALESCE((v_cfg->>'recent_days')::int, 7), 0), v_lookback);
    v_recent_weight := GREATEST(COALESCE((v_cfg->>'recent_weight')::numeric, 1), 1);

    IF COALESCE((v_cfg->>'enabled')::boolean, FALSE) AND v_cost > 0 THEN
        v_total_views := v_budget / v_cost;
    END IF;

    IF v_total_views > 0 THEN
        CREATE TEMP TABLE IF NOT EXISTS tmp_featured_venues (
            partner_id UUID PRIMARY KEY, campaign_id UUID, score NUMERIC
        ) ON COMMIT DROP;
        TRUNCATE tmp_featured_venues;

        -- Featured venues with an eligible ad of their own (newest approved one).
        INSERT INTO tmp_featured_venues (partner_id, campaign_id, score)
        SELECT p.partner_id, ad.campaign_id, 0
        FROM kshipra_core.partners p
        JOIN kshipra_core.venue_reward_mode vrm ON vrm.partner_id = p.partner_id AND vrm.revenue_share_enabled = FALSE
        JOIN LATERAL (
            SELECT c.campaign_id
            FROM kshipra_core.campaigns c
            WHERE c.partner_id = p.partner_id
              AND c.is_active = TRUE
              AND c.deleted = FALSE
              AND c.review_status = 'approved'
              AND c.url_healthy = TRUE
              AND c.landing_url IS NOT NULL
              AND (c.start_date IS NULL OR c.start_date <= CURRENT_TIMESTAMP)
            ORDER BY c.created_at DESC
            LIMIT 1
        ) ad ON TRUE
        WHERE p.is_active = TRUE
          AND p.partner_id <> '00000000-0000-0000-0000-000000000002'::uuid
          AND EXISTS (SELECT 1 FROM kshipra_core.partner_locations pl
                       WHERE pl.partner_id = p.partner_id AND pl.is_active = TRUE);

        -- Score: unique (user, Toronto day) scans at the venue; owner and employees not counted.
        UPDATE tmp_featured_venues fv
        SET score = s.score
        FROM (
            SELECT d.partner_id,
                   SUM(CASE WHEN d.scan_day > p_date - v_recent - 1 THEN v_recent_weight ELSE 1 END) AS score
            FROM (
                SELECT DISTINCT pl.partner_id, qs.user_id::text AS user_id,
                       (qs.scanned_at AT TIME ZONE 'America/Toronto')::date AS scan_day
                FROM kshipra_core.qr_scans qs
                LEFT JOIN kshipra_core.location_qr_codes lqc
                       ON lqc.qr_code_id = qs.qr_code_id AND lqc.is_active = TRUE
                JOIN kshipra_core.partner_locations pl
                       ON pl.location_id = COALESCE(qs.location_id, lqc.location_id)
                JOIN tmp_featured_venues fv2 ON fv2.partner_id = pl.partner_id
                JOIN kshipra_core.partners p ON p.partner_id = pl.partner_id
                WHERE qs.scanned_at >= ((p_date - v_lookback)::timestamp AT TIME ZONE 'America/Toronto')
                  AND qs.scanned_at <  ((p_date)::timestamp AT TIME ZONE 'America/Toronto')
                  AND qs.user_id::text IS DISTINCT FROM p.user_id::text
                  AND NOT EXISTS (SELECT 1 FROM kshipra_core.partner_employees pe
                                   WHERE pe.partner_id = pl.partner_id
                                     AND pe.user_id = qs.user_id::text
                                     AND pe.is_active = TRUE)
            ) d
            GROUP BY d.partner_id
        ) s
        WHERE fv.partner_id = s.partner_id;

        SELECT COUNT(*), COALESCE(SUM(score), 0) INTO v_n, v_score_sum FROM tmp_featured_venues;

        IF v_n > 0 THEN
            v_min_views := LEAST(v_min_views, v_total_views / v_n);
            v_rest := v_total_views - v_min_views * v_n;
            v_cap := CEIL(v_total_views * v_max_share / 100.0)::int;

            INSERT INTO kshipra_core.venue_featured_allocations
                (alloc_date, partner_id, campaign_id, score, scan_rank, daily_views_quota)
            SELECT p_date, fv.partner_id, fv.campaign_id, fv.score,
                   RANK() OVER (ORDER BY fv.score DESC)::int,
                   LEAST(v_cap,
                         v_min_views + CASE
                             WHEN v_score_sum > 0 THEN FLOOR(v_rest * fv.score / v_score_sum)::int
                             ELSE v_rest / v_n
                         END)
            FROM tmp_featured_venues fv;
        END IF;
    END IF;

    INSERT INTO kshipra_core.venue_featured_allocation_runs (alloc_date, total_views, venue_count, config, computed_at)
    VALUES (p_date, v_total_views, v_n, v_cfg, NOW())
    ON CONFLICT (alloc_date) DO UPDATE
       SET total_views = EXCLUDED.total_views, venue_count = EXCLUDED.venue_count,
           config = EXCLUDED.config, computed_at = EXCLUDED.computed_at;

    RETURN v_total_views;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION kshipra_core.compute_featured_allocations IS
'V245: per-day featured views per venue from scan ranking. Runs once per Toronto day (first rotation call); p_force=true recomputes (admin, after a config change).';

-- Featured views ScanCent has paid for today for one campaign.
CREATE OR REPLACE FUNCTION kshipra_core.featured_views_today(p_campaign_id UUID)
RETURNS INTEGER AS $$
    SELECT COUNT(*)::int
    FROM kshipra_core.kshipra_earnings ke
    WHERE ke.source_type = 'featured_venue_ad'
      AND ke.campaign_id = p_campaign_id::varchar
      AND ke.earned_at >= kshipra_core.toronto_day_start_utc();
$$ LANGUAGE sql STABLE;

-- ---------------------------------------------------------------------------------------------
-- Rotation: paid rotation (V154, unchanged) + featured venue ads
-- ---------------------------------------------------------------------------------------------
ALTER FUNCTION kshipra_core.get_next_unviewed_campaign(VARCHAR) RENAME TO get_next_paid_campaign;

CREATE OR REPLACE FUNCTION kshipra_core.get_next_unviewed_campaign(
    p_user_id VARCHAR(255)
)
RETURNS TABLE (
    campaign_id UUID,
    landing_url VARCHAR(2048),
    campaign_name VARCHAR(255),
    campaign_description TEXT,
    min_view_duration_seconds INTEGER,
    reward_rate INTEGER,
    partner_brand VARCHAR(255)
) AS $$
DECLARE
    v_cfg JSONB := kshipra_core.featured_venue_ads_config();
    v_today DATE := kshipra_core.toronto_today();
    v_default_partner_id UUID := '00000000-0000-0000-0000-000000000002';
    v_session_partner UUID;
    v_paid RECORD;
    v_featured RECORD;
    v_featured_pay INTEGER;
    v_share NUMERIC;
BEGIN
    SELECT * INTO v_paid FROM kshipra_core.get_next_paid_campaign(p_user_id) LIMIT 1;

    IF COALESCE((v_cfg->>'enabled')::boolean, FALSE) THEN
        PERFORM kshipra_core.compute_featured_allocations(v_today, FALSE);

        v_featured_pay := GREATEST(COALESCE((v_cfg->>'user_points_per_view')::int, 0), 0)
                        + GREATEST(COALESCE((v_cfg->>'user_cash_cents_per_view')::int, 0), 0);
        v_share := LEAST(GREATEST(COALESCE((v_cfg->>'rotation_share_pct')::numeric, 0), 0), 100);

        -- The venue the user is scanning at right now: its own ad is not featured to its own visitors.
        SELECT pl.partner_id INTO v_session_partner
        FROM kshipra_core.scan_sessions ss
        JOIN kshipra_core.location_qr_codes lqc ON lqc.qr_code_id = ss.qr_code_id AND lqc.is_active = TRUE
        JOIN kshipra_core.partner_locations pl ON pl.location_id = lqc.location_id
        WHERE ss.user_id::text = p_user_id
          AND ss.expires_at > clock_timestamp() - INTERVAL '10 minutes'
        ORDER BY ss.started_at DESC
        LIMIT 1;

        -- Featured ad furthest behind its share of today's views, best-ranked first.
        SELECT c.campaign_id, c.landing_url, c.campaign_name, c.campaign_description,
               COALESCE(c.min_view_duration_seconds, 10) AS min_view_duration_seconds,
               p.brand_name
        INTO v_featured
        FROM kshipra_core.venue_featured_allocations vfa
        JOIN kshipra_core.campaigns c ON c.campaign_id = vfa.campaign_id
        JOIN kshipra_core.partners p ON p.partner_id = vfa.partner_id
        JOIN LATERAL (SELECT kshipra_core.featured_views_today(vfa.campaign_id) AS served) sv ON TRUE
        WHERE vfa.alloc_date = v_today
          AND vfa.daily_views_quota > 0
          AND sv.served < vfa.daily_views_quota
          AND NOT kshipra_core.venue_revenue_share_on(vfa.partner_id)
          AND p.is_active = TRUE
          AND c.is_active = TRUE AND c.deleted = FALSE AND c.review_status = 'approved'
          AND c.url_healthy = TRUE AND c.landing_url IS NOT NULL
          AND vfa.partner_id IS DISTINCT FROM v_session_partner
          AND p.user_id::text IS DISTINCT FROM p_user_id
          AND NOT EXISTS (SELECT 1 FROM kshipra_core.partner_employees pe
                           WHERE pe.partner_id = vfa.partner_id AND pe.user_id = p_user_id AND pe.is_active = TRUE)
          AND NOT EXISTS (SELECT 1 FROM kshipra_core.user_deep_link_views udlv
                           WHERE udlv.campaign_id = c.campaign_id AND udlv.user_id = p_user_id
                             AND udlv.is_completed = TRUE)
        ORDER BY sv.served::numeric / vfa.daily_views_quota ASC, vfa.scan_rank ASC
        LIMIT 1;

        IF v_featured.campaign_id IS NOT NULL
           AND (v_paid.campaign_id IS NULL
                OR EXISTS (SELECT 1 FROM kshipra_core.campaigns dc
                            WHERE dc.campaign_id = v_paid.campaign_id AND dc.partner_id = v_default_partner_id)
                OR random() * 100 < v_share) THEN
            RETURN QUERY SELECT v_featured.campaign_id, v_featured.landing_url::varchar(2048),
                                v_featured.campaign_name::varchar(255), v_featured.campaign_description,
                                v_featured.min_view_duration_seconds, v_featured_pay,
                                v_featured.brand_name::varchar(255);
            RETURN;
        END IF;
    END IF;

    IF v_paid.campaign_id IS NOT NULL THEN
        RETURN QUERY SELECT v_paid.campaign_id, v_paid.landing_url, v_paid.campaign_name, v_paid.campaign_description,
                            v_paid.min_view_duration_seconds, v_paid.reward_rate, v_paid.partner_brand;
    END IF;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION kshipra_core.get_next_unviewed_campaign(VARCHAR) TO kshipra_admin;

COMMENT ON FUNCTION kshipra_core.get_next_unviewed_campaign(VARCHAR) IS
'V245: paid rotation (get_next_paid_campaign = V154 unchanged) with featured venue ads mixed in: rotation_share_pct of picks, or whenever no paid ad is available, if a featured venue still has views left today. Never a venue''s own ad to its own visitors, owner or employees.';

-- ---------------------------------------------------------------------------------------------
-- complete_deep_link_view_session: V237 + featured venue switch
-- ---------------------------------------------------------------------------------------------
DROP FUNCTION IF EXISTS kshipra_core.complete_deep_link_view_session(VARCHAR, UUID, INTEGER);

CREATE OR REPLACE FUNCTION kshipra_core.complete_deep_link_view_session(
    p_user_id VARCHAR(255),
    p_campaign_id UUID,
    p_actual_duration_seconds INTEGER
)
RETURNS TABLE (
    is_completed BOOLEAN,
    points_awarded INTEGER,
    user_rewards_points INTEGER,
    cashback_cents INTEGER,
    total_user_points INTEGER
) AS $$
DECLARE
    v_required_duration INTEGER;
    v_is_completed BOOLEAN := FALSE;
    v_already_completed BOOLEAN := FALSE;
    v_reward_rate INTEGER;
    v_scan_reward_points INTEGER;
    v_points_awarded INTEGER := 0;
    v_partner_id UUID;
    v_total_points INTEGER := 0;
    v_scan_id UUID;
    v_location_id UUID;
    v_qr_code_id VARCHAR(255);
    v_business_user_id TEXT;
    v_business_partner_id UUID;
    v_claim_rowcount INTEGER := 0;
    v_session_start_at TIMESTAMPTZ;
    v_server_elapsed_seconds INTEGER := 0;
    v_effective_duration INTEGER := 0;
    v_session_qr VARCHAR(255);
    v_session_location UUID;
    v_current_session_started TIMESTAMPTZ;

    v_user_rewards_pct DECIMAL(5,2);
    v_cashback_pct DECIMAL(5,2);
    v_kshipra_commission_pct DECIMAL(5,2);
    v_business_share_pct DECIMAL(5,2);
    v_override_business_share_pct DECIMAL(5,2);
    v_max_business_share_pct DECIMAL(5,2);
    v_user_rewards_cents INTEGER := 0;
    v_cashback_cents INTEGER := 0;
    v_kshipra_commission_cents INTEGER := 0;
    v_business_share_cents INTEGER := 0;

    -- V245
    v_is_featured BOOLEAN := FALSE;
    v_featured_cfg JSONB;
BEGIN
    -- SECURITY: lock the row here so a concurrent/duplicate call to this function for
    -- the same user+campaign blocks until this transaction commits, instead of both
    -- reading is_completed = FALSE and both proceeding to award money.
    SELECT COALESCE(udlv.is_completed, false), udlv.session_start_at
    INTO v_already_completed, v_session_start_at
    FROM kshipra_core.user_deep_link_views udlv
    WHERE udlv.user_id::VARCHAR = p_user_id
      AND udlv.campaign_id = p_campaign_id
    FOR UPDATE;

    IF v_already_completed THEN
        SELECT COALESCE(up.rewards_earned, 0)
        INTO v_total_points
        FROM kshipra_core.user_profile up
        WHERE up.user_id::VARCHAR = p_user_id;

        RETURN QUERY SELECT false, 0, 0, 0, v_total_points;
        RETURN;
    END IF;

    SELECT
        c.min_view_duration_seconds,
        c.reward_rate,
        c.partner_id,
        c.reward_rate as scan_points -- V237: the campaign's price only (partners.config scan_reward_points ignored)
    INTO v_required_duration, v_reward_rate, v_partner_id, v_scan_reward_points
    FROM kshipra_core.campaigns c
    WHERE c.campaign_id = p_campaign_id
      AND c.is_active = true
      AND c.deleted = false
      -- V229: same payable rules as the paid QR rotation (V154)
      AND c.review_status = 'approved'
      AND c.scannable = true
      AND c.partner_id <> '00000000-0000-0000-0000-000000000002'::uuid -- Kshipra Universal (default)
      AND (c.start_date IS NULL OR c.start_date <= CURRENT_TIMESTAMP)
      AND (c.view_count IS NULL OR COALESCE(c.total_engagements, 0) < c.view_count);

    IF NOT FOUND THEN
        -- V245: not a paid campaign - a featured venue ad for today, paid by ScanCent?
        SELECT c.min_view_duration_seconds, c.partner_id
        INTO v_required_duration, v_partner_id
        FROM kshipra_core.campaigns c
        JOIN kshipra_core.venue_featured_allocations vfa
          ON vfa.campaign_id = c.campaign_id
         AND vfa.alloc_date = kshipra_core.toronto_today()
         AND vfa.daily_views_quota > 0
        JOIN kshipra_core.partners p ON p.partner_id = c.partner_id AND p.is_active = TRUE
        WHERE c.campaign_id = p_campaign_id
          AND c.is_active = true
          AND c.deleted = false
          AND c.review_status = 'approved'
          AND NOT kshipra_core.venue_revenue_share_on(c.partner_id)
          -- never the venue's own owner or employees
          AND p.user_id::text IS DISTINCT FROM p_user_id
          AND NOT EXISTS (SELECT 1 FROM kshipra_core.partner_employees pe
                           WHERE pe.partner_id = c.partner_id AND pe.user_id = p_user_id AND pe.is_active = TRUE);

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Campaign not found';
        END IF;

        v_is_featured := TRUE;
        v_featured_cfg := kshipra_core.featured_venue_ads_config();
        v_user_rewards_cents := GREATEST(COALESCE((v_featured_cfg->>'user_points_per_view')::int, 0), 0);
        v_cashback_cents := GREATEST(COALESCE((v_featured_cfg->>'user_cash_cents_per_view')::int, 0), 0);
        v_scan_reward_points := v_user_rewards_cents + v_cashback_cents;
    END IF;

    -- V229: the view must belong to the user's current scan session (not an old visit).
    SELECT ss.started_at
    INTO v_current_session_started
    FROM kshipra_core.scan_sessions ss
    WHERE ss.user_id::text = p_user_id
      AND ss.expires_at > clock_timestamp() - INTERVAL '10 minutes'
    ORDER BY ss.started_at DESC
    LIMIT 1;

    IF v_current_session_started IS NOT NULL
       AND v_session_start_at IS NOT NULL
       AND v_session_start_at < v_current_session_started - INTERVAL '1 minute' THEN
        RAISE EXCEPTION 'Campaign not found';
    END IF;

    v_required_duration := COALESCE(v_required_duration, 10);

    SELECT qs.scan_id, qs.location_id, qs.qr_code_id
    INTO v_scan_id, v_location_id, v_qr_code_id
    FROM kshipra_core.qr_scans qs
    WHERE qs.user_id::VARCHAR = p_user_id
      AND qs.campaign_id = p_campaign_id
      AND (qs.scanned_at AT TIME ZONE 'America/Toronto')::date = (CURRENT_TIMESTAMP AT TIME ZONE 'America/Toronto')::date
    ORDER BY qs.scanned_at DESC
    LIMIT 1;

    IF v_scan_id IS NULL THEN
        SELECT qs.scan_id, qs.location_id, qs.qr_code_id
        INTO v_scan_id, v_location_id, v_qr_code_id
        FROM kshipra_core.qr_scans qs
        WHERE qs.user_id::VARCHAR = p_user_id
          AND qs.location_id IS NOT NULL
          AND qs.scanned_at >= CURRENT_TIMESTAMP - INTERVAL '45 minutes'
          AND (qs.scanned_at AT TIME ZONE 'America/Toronto')::date = (CURRENT_TIMESTAMP AT TIME ZONE 'America/Toronto')::date
        ORDER BY qs.scanned_at DESC
        LIMIT 1;
    END IF;

    IF v_location_id IS NULL AND v_qr_code_id IS NOT NULL THEN
        SELECT lqc.location_id
        INTO v_location_id
        FROM kshipra_core.location_qr_codes lqc
        WHERE lqc.qr_code_id = v_qr_code_id
          AND lqc.is_active = TRUE
        LIMIT 1;
    END IF;

    -- V222: no venue found from recent scans -> use the QR that started the user's current scan
    -- session (lasts the whole visit, including Boost Points extensions). Same 2-minute grace
    -- as the lambda's session check, plus margin.
    IF v_location_id IS NULL THEN
        SELECT ss.qr_code_id
        INTO v_session_qr
        FROM kshipra_core.scan_sessions ss
        WHERE ss.user_id::text = p_user_id
          AND ss.expires_at > clock_timestamp() - INTERVAL '10 minutes'
        ORDER BY ss.started_at DESC
        LIMIT 1;

        IF v_session_qr IS NOT NULL THEN
            SELECT lqc.location_id
            INTO v_session_location
            FROM kshipra_core.location_qr_codes lqc
            WHERE lqc.qr_code_id = v_session_qr
              AND lqc.is_active = TRUE
            LIMIT 1;

            IF v_session_location IS NOT NULL THEN
                v_location_id := v_session_location;
                v_qr_code_id := v_session_qr;
            END IF;
        END IF;
    END IF;

    IF v_location_id IS NOT NULL THEN
        SELECT p.user_id, p.partner_id
        INTO v_business_user_id, v_business_partner_id
        FROM kshipra_core.partner_locations pl
        JOIN kshipra_core.partners p ON p.partner_id = pl.partner_id
        WHERE pl.location_id = v_location_id
          AND pl.is_active = TRUE
          AND p.is_active = TRUE
        LIMIT 1;

        -- V229: only an existing owner account gets the venue share, and never the viewer themself.
        IF v_business_user_id IS NULL
           OR v_business_user_id = p_user_id
           OR NOT EXISTS (SELECT 1 FROM kshipra_core.user_profile bup WHERE bup.user_id::text = v_business_user_id) THEN
            v_business_user_id := NULL;
            v_business_partner_id := NULL;
        END IF;

        -- V245: a featured venue takes featured ads instead of the revenue share.
        IF v_business_partner_id IS NOT NULL AND NOT kshipra_core.venue_revenue_share_on(v_business_partner_id) THEN
            v_business_user_id := NULL;
            v_business_partner_id := NULL;
        END IF;
    END IF;

    -- SECURITY (V219): never trust the app's reported watch time alone. Use the smaller of
    -- the reported time and the real time since this view started (2 s network tolerance).
    -- No view row (never started) = 0 seconds = not completed.
    IF v_session_start_at IS NOT NULL THEN
        -- clock_timestamp() (real time), not CURRENT_TIMESTAMP (frozen at transaction start)
        v_server_elapsed_seconds := FLOOR(EXTRACT(EPOCH FROM (clock_timestamp() - v_session_start_at)))::INTEGER + 2;
    END IF;
    v_effective_duration := LEAST(COALESCE(p_actual_duration_seconds, 0), v_server_elapsed_seconds);

    IF v_effective_duration >= v_required_duration THEN
        -- SECURITY: this UPDATE is now the atomic gate — if it affects zero rows
        -- (should not happen given the FOR UPDATE lock above, but checked as
        -- defense-in-depth on a money-critical path), no reward is credited.
        UPDATE kshipra_core.user_deep_link_views udlv
        SET
            completed_at = CURRENT_TIMESTAMP,
            is_completed = TRUE
        WHERE udlv.user_id::VARCHAR = p_user_id
          AND udlv.campaign_id = p_campaign_id
          AND udlv.is_completed = FALSE;

        GET DIAGNOSTICS v_claim_rowcount = ROW_COUNT;

        IF v_claim_rowcount = 0 THEN
            SELECT COALESCE(up.rewards_earned, 0)
            INTO v_total_points
            FROM kshipra_core.user_profile up
            WHERE up.user_id::VARCHAR = p_user_id;

            RETURN QUERY SELECT false, 0, 0, 0, v_total_points;
            RETURN;
        END IF;

        v_is_completed := TRUE;
        v_points_awarded := v_scan_reward_points;

        IF v_is_featured THEN
            -- V245: ScanCent pays the viewer the admin amount; no commission, no venue share.
            UPDATE kshipra_core.user_profile up
            SET
                rewards_earned = COALESCE(up.rewards_earned, 0) + v_user_rewards_cents,
                cash_balance = COALESCE(up.cash_balance, 0) + (v_cashback_cents::DECIMAL / 100)
            WHERE up.user_id::VARCHAR = p_user_id;

            INSERT INTO kshipra_core.kshipra_earnings (
                user_id, campaign_id, qr_code_id, source_type,
                total_reward_points, user_rewards_points, user_rewards_percentage,
                cashback_cents, cashback_percentage, commission_points, commission_percentage,
                earned_at, location_id, business_share_points, business_share_percentage
            ) VALUES (
                p_user_id, p_campaign_id::VARCHAR, NULL, 'featured_venue_ad',
                v_scan_reward_points, v_user_rewards_cents,
                CASE WHEN v_scan_reward_points > 0 THEN ROUND(v_user_rewards_cents::DECIMAL * 100 / v_scan_reward_points, 2) ELSE 0 END,
                v_cashback_cents,
                CASE WHEN v_scan_reward_points > 0 THEN ROUND(v_cashback_cents::DECIMAL * 100 / v_scan_reward_points, 2) ELSE 0 END,
                0, 0,
                CURRENT_TIMESTAMP, NULL, 0, 0
            );

            IF v_scan_id IS NOT NULL THEN
                UPDATE kshipra_core.qr_scans qs
                SET points_awarded = v_scan_reward_points
                WHERE qs.scan_id = v_scan_id
                  AND qs.campaign_id = p_campaign_id
                  AND qs.points_awarded = 0;
            END IF;
        ELSE

        SELECT
            user_rewards_percentage,
            cashback_percentage,
            kshipra_commission_percentage,
            business_share_percentage
        INTO
            v_user_rewards_pct,
            v_cashback_pct,
            v_kshipra_commission_pct,
            v_business_share_pct
        FROM kshipra_core.reward_distribution_config
        WHERE is_active = TRUE
        ORDER BY created_at DESC
        LIMIT 1;

        IF NOT FOUND THEN
            v_user_rewards_pct := 50.00;
            v_cashback_pct := 25.00;
            v_kshipra_commission_pct := 25.00;
            v_business_share_pct := 0.00;
        END IF;

        IF v_location_id IS NULL OR v_business_partner_id IS NULL THEN
            v_business_share_pct := 0.00;
        ELSE
            SELECT prsc.business_share_percentage
            INTO v_override_business_share_pct
            FROM kshipra_core.partner_reward_share_config prsc
            WHERE prsc.partner_id = v_business_partner_id
              AND prsc.is_active = TRUE
              AND prsc.effective_from <= CURRENT_TIMESTAMP
            ORDER BY prsc.effective_from DESC, prsc.created_at DESC
            LIMIT 1;

            IF FOUND THEN
                v_business_share_pct := v_override_business_share_pct;
            END IF;
        END IF;

        v_max_business_share_pct := 100.00 - v_user_rewards_pct - v_cashback_pct;
        IF v_max_business_share_pct < 0 THEN
            v_max_business_share_pct := 0.00;
        END IF;
        IF v_business_share_pct > v_max_business_share_pct THEN
            v_business_share_pct := v_max_business_share_pct;
        END IF;

        v_user_rewards_cents := FLOOR(v_scan_reward_points * v_user_rewards_pct / 100);
        v_cashback_cents := FLOOR(v_scan_reward_points * v_cashback_pct / 100);
        v_business_share_cents := FLOOR(v_scan_reward_points * v_business_share_pct / 100);
        v_kshipra_commission_cents := v_scan_reward_points - v_user_rewards_cents - v_cashback_cents - v_business_share_cents;

        UPDATE kshipra_core.user_profile up
        SET
            rewards_earned = COALESCE(up.rewards_earned, 0) + v_user_rewards_cents,
            cash_balance = COALESCE(up.cash_balance, 0) + (v_cashback_cents::DECIMAL / 100)
        WHERE up.user_id::VARCHAR = p_user_id;

        IF v_business_share_cents > 0 AND v_business_user_id IS NOT NULL THEN
            UPDATE kshipra_core.user_profile up
            SET rewards_earned = COALESCE(up.rewards_earned, 0) + v_business_share_cents
            WHERE up.user_id::VARCHAR = v_business_user_id;
        END IF;

        INSERT INTO kshipra_core.kshipra_earnings (
            user_id,
            campaign_id,
            qr_code_id,
            source_type,
            total_reward_points,
            user_rewards_points,
            user_rewards_percentage,
            cashback_cents,
            cashback_percentage,
            commission_points,
            commission_percentage,
            earned_at,
            location_id,
            business_share_points,
            business_share_percentage
        ) VALUES (
            p_user_id,
            p_campaign_id::VARCHAR,
            v_qr_code_id,
            'scan_earn',
            v_scan_reward_points,
            v_user_rewards_cents,
            v_user_rewards_pct,
            v_cashback_cents,
            v_cashback_pct,
            v_kshipra_commission_cents,
            CASE
                WHEN v_scan_reward_points > 0 THEN ROUND((v_kshipra_commission_cents::DECIMAL / v_scan_reward_points) * 100, 2)
                ELSE v_kshipra_commission_pct
            END,
            CURRENT_TIMESTAMP,
            v_location_id,
            v_business_share_cents,
            v_business_share_pct
        );

        IF v_scan_id IS NOT NULL THEN
            UPDATE kshipra_core.qr_scans qs
            SET points_awarded = v_scan_reward_points
            WHERE qs.scan_id = v_scan_id
              AND qs.campaign_id = p_campaign_id
              AND qs.points_awarded = 0;
        END IF;
        END IF; -- V245 featured / paid
    ELSE
        IF v_scan_id IS NOT NULL THEN
            UPDATE kshipra_core.qr_scans qs
            SET points_awarded = 0
            WHERE qs.scan_id = v_scan_id
              AND qs.campaign_id = p_campaign_id;
        END IF;
    END IF;

    SELECT COALESCE(up.rewards_earned, 0)
    INTO v_total_points
    FROM kshipra_core.user_profile up
    WHERE up.user_id::VARCHAR = p_user_id;

    RETURN QUERY
    SELECT
        v_is_completed,
        v_points_awarded,
        v_user_rewards_cents,
        v_cashback_cents,
        v_total_points;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION kshipra_core.complete_deep_link_view_session TO kshipra_admin;

COMMENT ON FUNCTION kshipra_core.complete_deep_link_view_session IS
'V245: V237 + featured venues: no business share for a venue whose revenue share is off; a featured venue ad (today''s allocation) is paid by ScanCent (featured_venue_ads_config amounts, source_type featured_venue_ad). Keeps V237 price, V229 payable/session checks, V222 venue fallback, V219 server-verified watch time, V201 row lock + claim gate.';

GRANT EXECUTE ON FUNCTION kshipra_core.user_held_earnings(TEXT) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.compute_featured_allocations(DATE, BOOLEAN) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.venue_revenue_share_on(UUID) TO kshipra_admin;
GRANT SELECT, INSERT, UPDATE, DELETE ON kshipra_core.venue_reward_mode TO kshipra_admin;
GRANT SELECT, INSERT, UPDATE, DELETE ON kshipra_core.venue_featured_allocations TO kshipra_admin;
GRANT SELECT, INSERT, UPDATE, DELETE ON kshipra_core.venue_featured_allocation_runs TO kshipra_admin;
