-- V253: a venue's ad is featured only after the venue has had enough real visits (2026-12-17)
--
-- A venue that chose featured ads (revenue share off) is featured - its free ad offered once to every
-- user, as in V252 - only once it has had featured_venue_ads_config.min_venue_scans unique visits
-- (default 100; admin-configurable). Counted all-time: one per user per Toronto day, the venue's own
-- owner and active employees not counted (so a venue can't qualify by scanning its own QR).
-- Once a venue reaches it, it stays qualified for good (venue_reward_mode.featured_qualified_at),
-- even if the number is raised later or it switches to revenue share and back.
--
-- compute_featured_allocations = V251, get_next_unviewed_campaign and complete_deep_link_view_session
-- = V252, each with the one qualification check added. Nothing else changes.

ALTER TABLE kshipra_core.venue_reward_mode
    ADD COLUMN IF NOT EXISTS featured_qualified_at TIMESTAMPTZ;

COMMENT ON COLUMN kshipra_core.venue_reward_mode.featured_qualified_at IS
'V253: when the venue first reached featured_venue_ads_config.min_venue_scans unique visits; set once, never cleared. Its ad is featured only when this is set.';

-- Add the setting to the stored config (keeps an admin-set value).
UPDATE kshipra_core.system_configurations
SET config_value = config_value || '{"min_venue_scans": 100}'::jsonb
WHERE config_key = 'featured_venue_ads_config'
  AND NOT (config_value ? 'min_venue_scans');

-- Unique visits: one per (user, Toronto day), owner and active employees left out.
CREATE OR REPLACE FUNCTION kshipra_core.venue_unique_visits(p_partner_id UUID)
RETURNS INTEGER AS $$
    SELECT COUNT(*)::int
    FROM (
        SELECT DISTINCT vs.user_id, (vs.scanned_at AT TIME ZONE 'America/Toronto')::date
        FROM kshipra_core.v_venue_scans vs
        JOIN kshipra_core.partners p ON p.partner_id = vs.partner_id
        WHERE vs.partner_id = p_partner_id
          AND vs.user_id IS NOT NULL
          AND vs.user_id IS DISTINCT FROM p.user_id::text
          AND NOT EXISTS (SELECT 1 FROM kshipra_core.partner_employees pe
                           WHERE pe.partner_id = vs.partner_id AND pe.user_id = vs.user_id
                             AND pe.is_active = TRUE)
    ) v;
$$ LANGUAGE sql STABLE;

-- TRUE once the venue has reached the minimum (then for good). Records the moment it first does.
CREATE OR REPLACE FUNCTION kshipra_core.venue_featured_qualified(p_partner_id UUID)
RETURNS BOOLEAN AS $$
DECLARE
    v_at  TIMESTAMPTZ;
    v_min INTEGER;
BEGIN
    IF p_partner_id IS NULL THEN
        RETURN FALSE;
    END IF;

    SELECT vrm.featured_qualified_at INTO v_at
    FROM kshipra_core.venue_reward_mode vrm WHERE vrm.partner_id = p_partner_id;
    IF NOT FOUND THEN
        RETURN FALSE;   -- no row = revenue share (never featured)
    END IF;
    IF v_at IS NOT NULL THEN
        RETURN TRUE;
    END IF;

    v_min := GREATEST(COALESCE((kshipra_core.featured_venue_ads_config()->>'min_venue_scans')::int, 100), 0);
    IF v_min > 0 AND kshipra_core.venue_unique_visits(p_partner_id) < v_min THEN
        RETURN FALSE;
    END IF;

    UPDATE kshipra_core.venue_reward_mode
    SET featured_qualified_at = clock_timestamp()
    WHERE partner_id = p_partner_id AND featured_qualified_at IS NULL;
    RETURN TRUE;
END;
$$ LANGUAGE plpgsql VOLATILE;

GRANT EXECUTE ON FUNCTION kshipra_core.venue_unique_visits(UUID) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.venue_featured_qualified(UUID) TO kshipra_admin;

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
    v_half_life NUMERIC;
    v_r NUMERIC;
    v_prior_days NUMERIC;
    v_w_pop NUMERIC;
    v_w_eff NUMERIC;
    v_attr INTEGER;
    v_newcust INTEGER;
    v_prior_views NUMERIC;
    v_day_start TIMESTAMPTZ := (p_date::timestamp AT TIME ZONE 'America/Toronto');
    v_n INTEGER := 0;
    v_mean_rate NUMERIC;
    v_p1 NUMERIC;
    v_p0 NUMERIC;
    v_q NUMERIC;
    v_avg_pop NUMERIC;
    v_avg_eff NUMERIC;
    v_cap INTEGER;
    v_capx NUMERIC;
    v_rest NUMERIC;
    v_sum NUMERIC;
    v_over INTEGER;
    v_left INTEGER;
    v_pace NUMERIC[];
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('kshipra_featured_allocations'));

    IF NOT p_force AND EXISTS (SELECT 1 FROM kshipra_core.venue_featured_allocation_runs r WHERE r.alloc_date = p_date) THEN
        RETURN (SELECT r.total_views FROM kshipra_core.venue_featured_allocation_runs r WHERE r.alloc_date = p_date);
    END IF;

    DELETE FROM kshipra_core.venue_featured_allocations a WHERE a.alloc_date = p_date;

    v_cost        := GREATEST(COALESCE((v_cfg->>'user_points_per_view')::int, 0), 0)
                   + GREATEST(COALESCE((v_cfg->>'user_cash_cents_per_view')::int, 0), 0);
    v_budget      := GREATEST(COALESCE((v_cfg->>'daily_budget_cents')::int, 0), 0);
    v_min_views   := GREATEST(COALESCE((v_cfg->>'min_views_per_venue')::int, 0), 0);
    v_max_share   := LEAST(GREATEST(COALESCE((v_cfg->>'max_share_pct')::numeric, 100), 1), 100);
    v_lookback    := LEAST(GREATEST(COALESCE((v_cfg->>'lookback_days')::int, 30), 1), 365);
    v_half_life   := LEAST(GREATEST(COALESCE((v_cfg->>'half_life_days')::numeric, 14), 1), 365);
    v_r           := power(0.5, 1.0 / v_half_life);
    v_prior_days  := GREATEST(COALESCE((v_cfg->>'new_venue_prior_days')::numeric, 7), 0);
    v_w_pop       := GREATEST(COALESCE((v_cfg->>'popularity_weight')::numeric, 50), 0);
    v_w_eff       := GREATEST(COALESCE((v_cfg->>'effect_weight')::numeric, 50), 0);
    v_attr        := LEAST(GREATEST(COALESCE((v_cfg->>'attribution_days')::int, 14), 1), 90);
    v_newcust     := LEAST(GREATEST(COALESCE((v_cfg->>'new_customer_days')::int, 60), 0), 365);
    v_prior_views := GREATEST(COALESCE((v_cfg->>'effect_prior_views')::numeric, 100), 1);

    -- V251: no global on/off; the venues' own choice + the daily budget decide.
    IF v_cost > 0 THEN
        v_total_views := v_budget / v_cost;
    END IF;

    IF v_total_views > 0 THEN
        CREATE TEMP TABLE IF NOT EXISTS tmp_fv (
            partner_id UUID PRIMARY KEY, campaign_id UUID,
            live_days INTEGER, visit_w NUMERIC, exposure_w NUMERIC, popularity NUMERIC,
            n1 INTEGER, x1 INTEGER, n0 INTEGER, x0 INTEGER, finished INTEGER,
            lift NUMERIC, lift_sample NUMERIC, quality NUMERIC,
            score NUMERIC, extra NUMERIC, fixed BOOLEAN, quota INTEGER
        ) ON COMMIT DROP;
        TRUNCATE tmp_fv;

        -- Featured venues with an approved FREE ad.
        INSERT INTO tmp_fv (partner_id, campaign_id, live_days, visit_w, exposure_w, n1, x1, n0, x0, finished, fixed, quota)
        SELECT p.partner_id, ad.campaign_id,
               LEAST(v_lookback, GREATEST(p_date - (SELECT MIN((pl.created_at AT TIME ZONE 'America/Toronto')::date)
                                                      FROM kshipra_core.partner_locations pl
                                                     WHERE pl.partner_id = p.partner_id AND pl.is_active = TRUE), 0)),
               0, 0, 0, 0, 0, 0, 0, FALSE, 0
        FROM kshipra_core.partners p
        JOIN kshipra_core.venue_reward_mode vrm ON vrm.partner_id = p.partner_id AND vrm.revenue_share_enabled = FALSE
        JOIN LATERAL (
            SELECT c.campaign_id
            FROM kshipra_core.campaigns c
            WHERE c.partner_id = p.partner_id
              AND c.is_store_free_ad = TRUE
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
          AND kshipra_core.venue_featured_qualified(p.partner_id)   -- V253: enough unique visits
          AND p.partner_id <> '00000000-0000-0000-0000-000000000002'::uuid
          AND EXISTS (SELECT 1 FROM kshipra_core.partner_locations pl
                       WHERE pl.partner_id = p.partner_id AND pl.is_active = TRUE);

        SELECT COUNT(*) INTO v_n FROM tmp_fv;
    END IF;

    IF v_n > 0 THEN
        -- Popularity: unique (user, Toronto day) visits, older days fading (half-life), owner/staff out.
        UPDATE tmp_fv fv
        SET visit_w = s.w
        FROM (
            SELECT d.partner_id, SUM(power(v_r, (p_date - d.scan_day))) AS w
            FROM (
                SELECT DISTINCT vs.partner_id, vs.user_id,
                       (vs.scanned_at AT TIME ZONE 'America/Toronto')::date AS scan_day
                FROM kshipra_core.v_venue_scans vs
                JOIN tmp_fv f ON f.partner_id = vs.partner_id
                JOIN kshipra_core.partners p ON p.partner_id = vs.partner_id
                WHERE vs.scanned_at >= ((p_date - v_lookback)::timestamp AT TIME ZONE 'America/Toronto')
                  AND vs.scanned_at <  v_day_start
                  AND vs.user_id IS DISTINCT FROM p.user_id::text
                  AND NOT EXISTS (SELECT 1 FROM kshipra_core.partner_employees pe
                                   WHERE pe.partner_id = vs.partner_id
                                     AND pe.user_id = vs.user_id
                                     AND pe.is_active = TRUE)
            ) d
            GROUP BY d.partner_id
        ) s
        WHERE fv.partner_id = s.partner_id;

        -- Weight of the days each venue has been live (same fading), so new venues are judged per day.
        UPDATE tmp_fv SET exposure_w = CASE WHEN live_days <= 0 THEN 0
                                            ELSE v_r * (1 - power(v_r, live_days)) / (1 - v_r) END;

        SELECT CASE WHEN SUM(exposure_w) > 0 THEN SUM(visit_w) / SUM(exposure_w) ELSE 0 END
        INTO v_mean_rate FROM tmp_fv;

        UPDATE tmp_fv SET popularity = CASE WHEN exposure_w + v_prior_days > 0
                                            THEN (visit_w + v_prior_days * v_mean_rate) / (exposure_w + v_prior_days)
                                            ELSE 0 END;

        -- Effect: new visits after exposure, shown vs holdout.
        UPDATE tmp_fv fv
        SET n1 = e.n1, x1 = e.x1, n0 = e.n0, x0 = e.x0, finished = e.fin
        FROM (
            SELECT ex.partner_id,
                   COUNT(*) FILTER (WHERE ex.exposure_group = 'shown')::int AS n1,
                   COUNT(*) FILTER (WHERE ex.exposure_group = 'shown' AND ex.new_visit)::int AS x1,
                   COUNT(*) FILTER (WHERE ex.exposure_group = 'holdout')::int AS n0,
                   COUNT(*) FILTER (WHERE ex.exposure_group = 'holdout' AND ex.new_visit)::int AS x0,
                   COUNT(*) FILTER (WHERE ex.exposure_group = 'shown' AND ex.finished)::int AS fin
            FROM (
                SELECT e.partner_id, e.exposure_group,
                       (EXISTS (SELECT 1 FROM kshipra_core.v_venue_scans vs
                                 WHERE vs.partner_id = e.partner_id AND vs.user_id = e.user_id
                                   AND vs.scanned_at >  e.exposed_at
                                   AND vs.scanned_at <= e.exposed_at + make_interval(days => v_attr)
                                   AND vs.scanned_at <  v_day_start)
                        AND NOT EXISTS (SELECT 1 FROM kshipra_core.v_venue_scans vs
                                         WHERE vs.partner_id = e.partner_id AND vs.user_id = e.user_id
                                           AND vs.scanned_at <= e.exposed_at
                                           AND vs.scanned_at >  e.exposed_at - make_interval(days => v_newcust)))
                       AS new_visit,
                       EXISTS (SELECT 1 FROM kshipra_core.user_deep_link_views udlv
                                WHERE udlv.user_id = e.user_id AND udlv.campaign_id = e.campaign_id
                                  AND udlv.is_completed = TRUE) AS finished
                FROM kshipra_core.venue_featured_exposures e
                JOIN tmp_fv f ON f.partner_id = e.partner_id
                WHERE e.exposed_at >= ((p_date - v_lookback)::timestamp AT TIME ZONE 'America/Toronto')
                  AND e.exposed_at <  v_day_start
            ) ex
            GROUP BY ex.partner_id
        ) e
        WHERE fv.partner_id = e.partner_id;

        -- Platform rates = the starting point for venues with little data.
        SELECT CASE WHEN SUM(n1) > 0 THEN SUM(x1)::numeric / SUM(n1) ELSE 0 END,
               CASE WHEN SUM(n0) > 0 THEN SUM(x0)::numeric / SUM(n0) ELSE 0 END,
               CASE WHEN SUM(n1) > 0 THEN SUM(finished)::numeric / SUM(n1) ELSE 0 END
        INTO v_p1, v_p0, v_q FROM tmp_fv;

        -- Smoothed lift and one random draw from its uncertainty (Thompson sampling).
        UPDATE tmp_fv fv
        SET lift = s.l,
            lift_sample = GREATEST(s.l + sqrt(GREATEST(s.var, 0))
                                   * sqrt(-2 * ln(1 - random())) * cos(2 * pi() * random()), 0),
            quality = CASE WHEN v_q > 0
                           THEN LEAST(GREATEST(((fv.finished + 50 * v_q) / (fv.n1 + 50)) / v_q, 0.5), 1.5)
                           ELSE 1 END
        FROM (
            SELECT t.partner_id, (t.a1 - t.a0) AS l,
                   t.a1 * (1 - t.a1) / (t.n1 + v_prior_views) + t.a0 * (1 - t.a0) / (t.n0 + v_prior_views) AS var
            FROM (
                SELECT partner_id, n1, n0,
                       (x1 + v_prior_views * v_p1) / (n1 + v_prior_views) AS a1,
                       (x0 + v_prior_views * v_p0) / (n0 + v_prior_views) AS a0
                FROM tmp_fv
            ) t
        ) s
        WHERE fv.partner_id = s.partner_id;

        SELECT AVG(popularity), AVG(lift_sample) INTO v_avg_pop, v_avg_eff FROM tmp_fv;

        UPDATE tmp_fv
        SET score = (CASE WHEN v_w_pop + v_w_eff > 0 THEN
                        (v_w_pop * (CASE WHEN v_avg_pop > 0 THEN LEAST(popularity / v_avg_pop, 5) ELSE 1 END)
                       + v_w_eff * (CASE WHEN v_avg_eff > 1e-9 THEN LEAST(lift_sample / v_avg_eff, 5) ELSE 1 END))
                        / (v_w_pop + v_w_eff)
                     ELSE 1 END) * quality;

        -- Share the day's views: minimum each, the rest by score, capped per venue; views over the cap
        -- go to the other venues (repeat until nobody is over).
        v_min_views := LEAST(v_min_views, v_total_views / v_n);
        v_cap  := GREATEST(CEIL(v_total_views * v_max_share / 100.0)::int, v_min_views);
        v_capx := v_cap - v_min_views;
        v_rest := v_total_views - v_min_views * v_n;
        UPDATE tmp_fv SET extra = 0, fixed = FALSE;

        LOOP
            SELECT COALESCE(SUM(score), 0), COUNT(*) INTO v_sum, v_over FROM tmp_fv WHERE NOT fixed;
            EXIT WHEN v_over = 0;
            IF v_rest <= 0 THEN
                UPDATE tmp_fv SET extra = 0 WHERE NOT fixed;
                EXIT;
            END IF;
            UPDATE tmp_fv SET extra = CASE WHEN v_sum > 0 THEN v_rest * score / v_sum ELSE v_rest / v_over END
            WHERE NOT fixed;
            UPDATE tmp_fv SET extra = v_capx, fixed = TRUE WHERE NOT fixed AND extra > v_capx;
            GET DIAGNOSTICS v_over = ROW_COUNT;
            EXIT WHEN v_over = 0;
            SELECT v_total_views - v_min_views * v_n - COALESCE(SUM(extra), 0) INTO v_rest FROM tmp_fv WHERE fixed;
        END LOOP;

        UPDATE tmp_fv SET quota = v_min_views + FLOOR(extra)::int;

        -- Whole views lost to rounding: one each to the largest remainders still under the cap.
        SELECT GREATEST(LEAST(v_total_views, v_n * v_cap) - SUM(quota), 0) INTO v_left FROM tmp_fv;
        UPDATE tmp_fv f SET quota = f.quota + 1
        FROM (SELECT partner_id FROM tmp_fv WHERE quota < v_cap
               ORDER BY extra - FLOOR(extra) DESC, score DESC LIMIT v_left) t
        WHERE f.partner_id = t.partner_id;

        INSERT INTO kshipra_core.venue_featured_allocations
            (alloc_date, partner_id, campaign_id, score, scan_rank, daily_views_quota,
             popularity, effect_lift, ad_quality, shown_users, shown_new_visits, holdout_users,
             holdout_new_visits, extra_visits)
        SELECT p_date, f.partner_id, f.campaign_id, ROUND(f.score * 100, 2),
               RANK() OVER (ORDER BY f.score DESC)::int, f.quota,
               ROUND(f.popularity, 4), ROUND(f.lift, 6), ROUND(f.quality, 3),
               f.n1, f.x1, f.n0, f.x0,
               CASE WHEN f.n0 > 0 AND f.n1 > 0
                    THEN GREATEST(ROUND((f.x1::numeric / f.n1 - f.x0::numeric / f.n0) * f.n1), 0)::int END
        FROM tmp_fv f;
    END IF;

    -- Pacing: cumulative share of scans by the end of each Toronto hour, last 28 days.
    SELECT array_agg(COALESCE(c.cum, h.hr::numeric / 24) ORDER BY h.hr)
    INTO v_pace
    FROM generate_series(1, 24) h(hr)
    LEFT JOIN (
        SELECT hr, SUM(cnt) OVER (ORDER BY hr) / NULLIF(SUM(cnt) OVER (), 0) AS cum
        FROM (
            SELECT g.hr, COUNT(qs.scan_id)::numeric AS cnt
            FROM generate_series(1, 24) g(hr)
            LEFT JOIN kshipra_core.qr_scans qs
                   ON EXTRACT(HOUR FROM qs.scanned_at AT TIME ZONE 'America/Toronto') + 1 = g.hr
                  AND qs.scanned_at >= v_day_start - INTERVAL '28 days'
                  AND qs.scanned_at <  v_day_start
            GROUP BY g.hr
        ) x
    ) c ON c.hr = h.hr;

    INSERT INTO kshipra_core.venue_featured_allocation_runs (alloc_date, total_views, venue_count, config, computed_at, hourly_pace)
    VALUES (p_date, v_total_views, v_n, v_cfg, NOW(), v_pace)
    ON CONFLICT (alloc_date) DO UPDATE
       SET total_views = EXCLUDED.total_views, venue_count = EXCLUDED.venue_count,
           config = EXCLUDED.config, computed_at = EXCLUDED.computed_at, hourly_pace = EXCLUDED.hourly_pace;

    RETURN v_total_views;
END;
$$ LANGUAGE plpgsql;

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
        JOIN kshipra_core.partners p ON p.partner_id = c.partner_id AND p.is_active = TRUE
        WHERE c.campaign_id = p_campaign_id
          AND c.is_store_free_ad = TRUE   -- V252: the venue's free ad; paid once per user, no daily quota
          AND c.is_active = true
          AND c.deleted = false
          AND c.review_status = 'approved'
          AND NOT kshipra_core.venue_revenue_share_on(c.partner_id)
          AND kshipra_core.venue_featured_qualified(c.partner_id)   -- V253: enough unique visits
          -- V252: never to a user held back from this venue's ad (effect measurement)
          AND NOT EXISTS (SELECT 1 FROM kshipra_core.venue_featured_exposures ex
                           WHERE ex.user_id = p_user_id AND ex.partner_id = c.partner_id
                             AND ex.exposure_group = 'holdout')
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
    v_area TEXT;
    v_city TEXT;
    v_province TEXT;
    v_paid RECORD;
    v_featured RECORD;
    v_featured_pay INTEGER;
    v_share NUMERIC;
    v_holdout_pct NUMERIC;
    v_lapsed INTEGER;
    v_near JSONB;
    v_cust JSONB;
    v_pace NUMERIC[];
    v_now_tor TIMESTAMP := clock_timestamp() AT TIME ZONE 'America/Toronto';
    v_hr INTEGER;
    v_day_frac NUMERIC;
    v_skip UUID[] := ARRAY[]::UUID[];
    v_try INTEGER := 0;
BEGIN
    SELECT * INTO v_paid FROM kshipra_core.get_next_paid_campaign(p_user_id) LIMIT 1;

    -- V252: no global on/off; every venue that chose featured ads is offered once to each user.
    IF TRUE THEN
        v_share := LEAST(GREATEST(COALESCE((v_cfg->>'rotation_share_pct')::numeric, 0), 0), 100);

        -- Featured slot only on rotation_share_pct of scans, or when there is no paid ad to show.
        IF v_paid.campaign_id IS NULL
           OR EXISTS (SELECT 1 FROM kshipra_core.campaigns dc
                       WHERE dc.campaign_id = v_paid.campaign_id AND dc.partner_id = v_default_partner_id)
           OR random() * 100 < v_share THEN

            PERFORM kshipra_core.compute_featured_allocations(v_today, FALSE);

            v_featured_pay := GREATEST(COALESCE((v_cfg->>'user_points_per_view')::int, 0), 0)
                            + GREATEST(COALESCE((v_cfg->>'user_cash_cents_per_view')::int, 0), 0);
            v_holdout_pct := LEAST(GREATEST(COALESCE((v_cfg->>'holdout_pct')::numeric, 10), 0), 50);
            v_lapsed := GREATEST(COALESCE((v_cfg->>'lapsed_days')::int, 30), 1);
            v_near := COALESCE(v_cfg->'nearness_weights',
                               '{"postal_area": 1.0, "city": 0.6, "province": 0.3, "other": 0.1}'::jsonb);
            v_cust := COALESCE(v_cfg->'customer_weights',
                               '{"new": 1.0, "lapsed": 0.7, "regular": 0.4}'::jsonb);

            -- Where the user is: the venue of their current scan session, else their profile postal code.
            SELECT pl.partner_id, kshipra_core.postal_area(pl.postal_code),
                   NULLIF(lower(trim(pl.city)), ''), NULLIF(lower(trim(pl.province)), '')
            INTO v_session_partner, v_area, v_city, v_province
            FROM kshipra_core.scan_sessions ss
            JOIN kshipra_core.location_qr_codes lqc ON lqc.qr_code_id = ss.qr_code_id AND lqc.is_active = TRUE
            JOIN kshipra_core.partner_locations pl ON pl.location_id = lqc.location_id
            WHERE ss.user_id::text = p_user_id
              AND ss.expires_at > clock_timestamp() - INTERVAL '10 minutes'
            ORDER BY ss.started_at DESC
            LIMIT 1;

            IF v_area IS NULL THEN
                SELECT kshipra_core.postal_area(up.postal_code) INTO v_area
                FROM kshipra_core.user_profile up WHERE up.user_id::text = p_user_id;
            END IF;

            -- Expected share of today's views by now (hourly scan pattern).
            SELECT r.hourly_pace INTO v_pace
            FROM kshipra_core.venue_featured_allocation_runs r WHERE r.alloc_date = v_today;
            v_hr := EXTRACT(HOUR FROM v_now_tor)::int;  -- 0..23
            IF v_pace IS NOT NULL AND array_length(v_pace, 1) = 24 THEN
                v_day_frac := (CASE WHEN v_hr = 0 THEN 0 ELSE v_pace[v_hr] END)
                            + (v_pace[v_hr + 1] - CASE WHEN v_hr = 0 THEN 0 ELSE v_pace[v_hr] END)
                              * EXTRACT(MINUTE FROM v_now_tor) / 60.0;
            ELSE
                v_day_frac := (v_hr + EXTRACT(MINUTE FROM v_now_tor) / 60.0) / 24.0;
            END IF;

            LOOP
                v_try := v_try + 1;
                EXIT WHEN v_try > 10;

                SELECT c.campaign_id, c.landing_url, c.campaign_name, c.campaign_description,
                       COALESCE(c.min_view_duration_seconds, 10) AS min_view_duration_seconds,
                       p.brand_name, p.partner_id, cand.nearness, cand.customer_status,
                       kshipra_core.featured_in_holdout(p_user_id, p.partner_id, v_holdout_pct) AS held_out,
                       ex.exposure_group
                INTO v_featured
                -- V252: every featured venue with an approved free ad (not only today's allocations);
                -- today's allocation (budget views, rank) only affects the order.
                FROM kshipra_core.partners p
                JOIN kshipra_core.venue_reward_mode vrm ON vrm.partner_id = p.partner_id AND vrm.revenue_share_enabled = FALSE
                JOIN LATERAL (
                    SELECT fc.campaign_id
                    FROM kshipra_core.campaigns fc
                    WHERE fc.partner_id = p.partner_id
                      AND fc.is_store_free_ad = TRUE
                      AND fc.is_active = TRUE AND fc.deleted = FALSE AND fc.review_status = 'approved'
                      AND fc.url_healthy = TRUE AND fc.landing_url IS NOT NULL
                      AND (fc.start_date IS NULL OR fc.start_date <= CURRENT_TIMESTAMP)
                    ORDER BY fc.created_at DESC
                    LIMIT 1
                ) fad ON TRUE
                JOIN kshipra_core.campaigns c ON c.campaign_id = fad.campaign_id
                LEFT JOIN kshipra_core.venue_featured_allocations vfa
                       ON vfa.partner_id = p.partner_id AND vfa.alloc_date = v_today
                LEFT JOIN kshipra_core.venue_featured_exposures ex
                       ON ex.user_id = p_user_id AND ex.partner_id = p.partner_id
                JOIN LATERAL (SELECT kshipra_core.featured_views_today(c.campaign_id) AS served) sv ON TRUE
                JOIN LATERAL (
                    SELECT CASE
                               WHEN v_area IS NULL AND v_city IS NULL THEN 'unknown'
                               WHEN v_area IS NOT NULL AND bool_or(kshipra_core.postal_area(pl.postal_code) = v_area) THEN 'postal_area'
                               WHEN v_city IS NOT NULL AND bool_or(lower(trim(pl.city)) = v_city) THEN 'city'
                               WHEN v_province IS NOT NULL AND bool_or(lower(trim(pl.province)) = v_province) THEN 'province'
                               ELSE 'other'
                           END AS nearness,
                           (SELECT CASE WHEN MAX(vs.scanned_at) IS NULL THEN 'new'
                                        WHEN MAX(vs.scanned_at) < clock_timestamp() - make_interval(days => v_lapsed) THEN 'lapsed'
                                        ELSE 'regular' END
                              FROM kshipra_core.v_venue_scans vs
                             WHERE vs.partner_id = p.partner_id AND vs.user_id = p_user_id) AS customer_status
                    FROM kshipra_core.partner_locations pl
                    WHERE pl.partner_id = p.partner_id AND pl.is_active = TRUE
                ) cand ON TRUE
                WHERE NOT (p.partner_id = ANY (v_skip))
                  AND NOT kshipra_core.venue_revenue_share_on(p.partner_id)
                  AND kshipra_core.venue_featured_qualified(p.partner_id)   -- V253: enough unique visits
                  AND p.is_active = TRUE
                  AND p.partner_id <> v_default_partner_id
                  AND c.is_active = TRUE AND c.deleted = FALSE AND c.review_status = 'approved'
                  AND c.url_healthy = TRUE AND c.landing_url IS NOT NULL
                  AND p.partner_id IS DISTINCT FROM v_session_partner
                  AND p.user_id::text IS DISTINCT FROM p_user_id
                  AND NOT EXISTS (SELECT 1 FROM kshipra_core.partner_employees pe
                                   WHERE pe.partner_id = p.partner_id AND pe.user_id = p_user_id AND pe.is_active = TRUE)
                  AND NOT EXISTS (SELECT 1 FROM kshipra_core.user_deep_link_views udlv
                                   WHERE udlv.campaign_id = c.campaign_id AND udlv.user_id = p_user_id
                                     AND udlv.is_completed = TRUE)
                  -- already recorded as held back from this venue: never offered again
                  AND ex.exposure_group IS DISTINCT FROM 'holdout'
                ORDER BY
                    COALESCE((v_near->>cand.nearness)::numeric, 1)
                  * COALESCE((v_cust->>cand.customer_status)::numeric, 1)
                  * LEAST(GREATEST(1 + (COALESCE(vfa.daily_views_quota, 0) * v_day_frac - sv.served)
                                       / GREATEST(COALESCE(vfa.daily_views_quota, 0) * 0.1, 1), 0.25), 3)
                  * (0.85 + 0.3 * random()) DESC,
                    COALESCE(vfa.scan_rank, 2147483647) ASC
                LIMIT 1;

                EXIT WHEN v_featured.campaign_id IS NULL;

                IF v_featured.held_out THEN
                    -- This user would have been shown this venue's ad: record them in its holdout group.
                    INSERT INTO kshipra_core.venue_featured_exposures
                        (user_id, partner_id, campaign_id, exposure_group, nearness, customer_status)
                    VALUES (p_user_id, v_featured.partner_id, v_featured.campaign_id, 'holdout',
                            v_featured.nearness, v_featured.customer_status)
                    ON CONFLICT (user_id, partner_id) DO NOTHING;
                    v_skip := v_skip || v_featured.partner_id;
                    CONTINUE;
                END IF;

                INSERT INTO kshipra_core.venue_featured_exposures
                    (user_id, partner_id, campaign_id, exposure_group, nearness, customer_status)
                VALUES (p_user_id, v_featured.partner_id, v_featured.campaign_id, 'shown',
                        v_featured.nearness, v_featured.customer_status)
                ON CONFLICT (user_id, partner_id) DO NOTHING;

                RETURN QUERY SELECT v_featured.campaign_id, v_featured.landing_url::varchar(2048),
                                    v_featured.campaign_name::varchar(255), v_featured.campaign_description,
                                    v_featured.min_view_duration_seconds, v_featured_pay,
                                    v_featured.brand_name::varchar(255);
                RETURN;
            END LOOP;
        END IF;
    END IF;

    IF v_paid.campaign_id IS NOT NULL THEN
        RETURN QUERY SELECT v_paid.campaign_id, v_paid.landing_url, v_paid.campaign_name, v_paid.campaign_description,
                            v_paid.min_view_duration_seconds, v_paid.reward_rate, v_paid.partner_brand;
    END IF;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION kshipra_core.complete_deep_link_view_session TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.get_next_unviewed_campaign(VARCHAR) TO kshipra_admin;
