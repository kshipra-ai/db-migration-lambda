-- V247: featured venue ads - data-driven ranking (decided 2026-12-16)
--
-- Replaces V245's simple scan-count split. Decisions (user, 2026-12-16):
--   * Only the venue's FREE ad (campaigns.is_store_free_ad) is featured. A featured venue with no
--     approved free ad is left out.
--   * Each ad is shown and paid once per user, ever (unchanged: user_deep_link_views is one row per
--     user + ad and complete_deep_link_view_session pays 0 for an already completed view).
--   * No per-user daily limit on featured views.
--   * Both POPULARITY (busy venues get more) and PROVEN EFFECT (new visits the ad caused, measured
--     against a random holdout group) are weighted. All weights are admin settings.
--
-- 1. How many views per venue per Toronto day (compute_featured_allocations):
--      day's views  = daily_budget_cents / (points + cash cents per view)
--      popularity   = unique (user, day) visits at the venue, each weighted 0.5^(age / half_life_days),
--                     per day the venue has been live, smoothed toward the average of all featured
--                     venues for new venues (new_venue_prior_days). Owner and staff scans not counted.
--      effect       = new-visit rate of users shown the ad minus that of the holdout group (users who
--                     would have been shown it but were held back), both smoothed toward the platform
--                     rate (effect_prior_views). One random draw from that estimate's uncertainty is
--                     used each day (Thompson sampling), so venues with little data still get tried.
--                     A "new visit" = a scan at the venue within attribution_days of the exposure by a
--                     user with no scan there in the new_customer_days before it.
--      ad quality   = finish rate of the venue's ad when shown, smoothed, relative to the average
--                     (multiplier 0.5 - 1.5).
--      score        = (popularity_weight x popularity/avg + effect_weight x effect/avg)
--                     / (popularity_weight + effect_weight) x ad quality        (100 = average venue)
--      quota        = min_views_per_venue each + the rest in proportion to score, at most
--                     max_share_pct of the day per venue; views over that limit go to the others.
--    Runs from the 12 AM job (redemption-lambda) and, as before, lazily on the first rotation of the day.
--
-- 2. Which featured ad on this scan (get_next_unviewed_campaign):
--      featured slot: rotation_share_pct of scans, or whenever no paid ad / only the default ad exists.
--      eligible: today's quota not used up, not the venue being scanned, not its owner/staff, not an ad
--                the user already finished, not a venue the user is held out from.
--      priority = nearness x customer type x pacing x small random factor
--        nearness      : same postal area (first 3 characters) > same city > same province > other
--        customer type : never visited > lapsed (no visit in lapsed_days) > regular
--        pacing        : behind its expected share of today's views (from the last 28 days' hourly
--                        scan pattern) = boost, ahead = slowed.
--      The first time a user would be shown a venue's ad, they are put in that venue's "shown" or
--      "holdout" group for good (holdout_pct, fixed per user + venue) - venue_featured_exposures.
--
-- complete_deep_link_view_session is NOT changed (V245 is the latest): it pays a featured view only for
-- a campaign in today's allocation, which now holds only free ads.

-- ---------------------------------------------------------------------------------------------
-- Config: new settings added, admin values kept; recent_days / recent_weight are no longer used
-- ---------------------------------------------------------------------------------------------
UPDATE kshipra_core.system_configurations
SET config_value = ('{
        "popularity_weight": 50,
        "effect_weight": 50,
        "half_life_days": 14,
        "new_venue_prior_days": 7,
        "holdout_pct": 10,
        "attribution_days": 14,
        "new_customer_days": 60,
        "effect_prior_views": 100,
        "lapsed_days": 30,
        "nearness_weights": {"postal_area": 1.0, "city": 0.6, "province": 0.3, "other": 0.1},
        "customer_weights": {"new": 1.0, "lapsed": 0.7, "regular": 0.4}
    }'::jsonb || config_value) - 'recent_days' - 'recent_weight',
    updated_at = CURRENT_TIMESTAMP
WHERE config_key = 'featured_venue_ads_config';

-- ---------------------------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------------------------
-- First time each user would be shown each featured venue's ad: which group they are in for good.
CREATE TABLE IF NOT EXISTS kshipra_core.venue_featured_exposures (
    user_id          TEXT NOT NULL,
    partner_id       UUID NOT NULL REFERENCES kshipra_core.partners(partner_id) ON DELETE CASCADE,
    campaign_id      UUID NOT NULL,
    exposure_group   TEXT NOT NULL CHECK (exposure_group IN ('shown', 'holdout')),
    nearness         TEXT,
    customer_status  TEXT,
    exposed_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (user_id, partner_id)
);

CREATE INDEX IF NOT EXISTS idx_venue_featured_exposures_partner
    ON kshipra_core.venue_featured_exposures(partner_id, exposed_at);

COMMENT ON TABLE kshipra_core.venue_featured_exposures IS
'V247: first time a user would be shown a featured venue''s ad. shown = served; holdout = held back on purpose (holdout_pct) to measure the new visits the ad really causes.';

ALTER TABLE kshipra_core.venue_featured_allocations
    ADD COLUMN IF NOT EXISTS popularity         NUMERIC(12,4),
    ADD COLUMN IF NOT EXISTS effect_lift        NUMERIC(12,6),
    ADD COLUMN IF NOT EXISTS ad_quality         NUMERIC(6,3),
    ADD COLUMN IF NOT EXISTS shown_users        INTEGER,
    ADD COLUMN IF NOT EXISTS shown_new_visits   INTEGER,
    ADD COLUMN IF NOT EXISTS holdout_users      INTEGER,
    ADD COLUMN IF NOT EXISTS holdout_new_visits INTEGER,
    ADD COLUMN IF NOT EXISTS extra_visits       INTEGER;

COMMENT ON COLUMN kshipra_core.venue_featured_allocations.score IS
'V247: combined score, 100 = an average featured venue (V245: weighted scan count).';
COMMENT ON COLUMN kshipra_core.venue_featured_allocations.extra_visits IS
'V247: estimated new visits the ad caused over the look-back window = (shown new-visit rate - holdout rate) x shown users, NULL until the holdout group has users.';

-- Cumulative share of a day's scans by the end of each Toronto hour (24 values), for pacing.
ALTER TABLE kshipra_core.venue_featured_allocation_runs
    ADD COLUMN IF NOT EXISTS hourly_pace NUMERIC[];

-- ---------------------------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------------------------
-- Fixed per user + venue: is this user in the venue's holdout group?
CREATE OR REPLACE FUNCTION kshipra_core.featured_in_holdout(p_user_id TEXT, p_partner_id UUID, p_pct NUMERIC)
RETURNS BOOLEAN AS $$
    SELECT COALESCE(p_pct, 0) > 0
       AND (('x' || lpad(substr(md5(p_user_id || ':' || p_partner_id::text), 1, 8), 16, '0'))::bit(64)::bigint % 10000)
           < LEAST(GREATEST(p_pct, 0), 100) * 100;
$$ LANGUAGE sql IMMUTABLE;

-- Postal area: first 3 characters of a Canadian postal code, upper case.
CREATE OR REPLACE FUNCTION kshipra_core.postal_area(p_postal TEXT)
RETURNS TEXT AS $$
    SELECT NULLIF(upper(left(regexp_replace(COALESCE(p_postal, ''), '\s', '', 'g'), 3)), '');
$$ LANGUAGE sql IMMUTABLE;

-- Scans mapped to the venue (partner) whose location the QR belongs to.
CREATE OR REPLACE VIEW kshipra_core.v_venue_scans AS
SELECT pl.partner_id, qs.user_id::text AS user_id, qs.scanned_at
FROM kshipra_core.qr_scans qs
LEFT JOIN kshipra_core.location_qr_codes lqc
       ON lqc.qr_code_id = qs.qr_code_id AND lqc.is_active = TRUE
JOIN kshipra_core.partner_locations pl
       ON pl.location_id = COALESCE(qs.location_id, lqc.location_id);

-- ---------------------------------------------------------------------------------------------
-- Daily allocation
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

    IF COALESCE((v_cfg->>'enabled')::boolean, FALSE) AND v_cost > 0 THEN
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

COMMENT ON FUNCTION kshipra_core.compute_featured_allocations IS
'V247: per-day featured views per venue: popularity (fading unique visits) and proven effect (new visits vs holdout, Thompson sampled) weighted by admin, x ad quality; capped per venue with the excess shared out. Free ads only. Runs once per Toronto day; p_force=true recomputes (admin, after a config change).';

-- ---------------------------------------------------------------------------------------------
-- Rotation
-- ---------------------------------------------------------------------------------------------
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

    IF COALESCE((v_cfg->>'enabled')::boolean, FALSE) THEN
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
                       p.brand_name, vfa.partner_id, cand.nearness, cand.customer_status,
                       kshipra_core.featured_in_holdout(p_user_id, vfa.partner_id, v_holdout_pct) AS held_out,
                       ex.exposure_group
                INTO v_featured
                FROM kshipra_core.venue_featured_allocations vfa
                JOIN kshipra_core.campaigns c ON c.campaign_id = vfa.campaign_id
                JOIN kshipra_core.partners p ON p.partner_id = vfa.partner_id
                LEFT JOIN kshipra_core.venue_featured_exposures ex
                       ON ex.user_id = p_user_id AND ex.partner_id = vfa.partner_id
                JOIN LATERAL (SELECT kshipra_core.featured_views_today(vfa.campaign_id) AS served) sv ON TRUE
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
                             WHERE vs.partner_id = vfa.partner_id AND vs.user_id = p_user_id) AS customer_status
                    FROM kshipra_core.partner_locations pl
                    WHERE pl.partner_id = vfa.partner_id AND pl.is_active = TRUE
                ) cand ON TRUE
                WHERE vfa.alloc_date = v_today
                  AND vfa.daily_views_quota > 0
                  AND sv.served < vfa.daily_views_quota
                  AND NOT (vfa.partner_id = ANY (v_skip))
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
                  -- already recorded as held back from this venue: never offered again
                  AND ex.exposure_group IS DISTINCT FROM 'holdout'
                ORDER BY
                    COALESCE((v_near->>cand.nearness)::numeric, 1)
                  * COALESCE((v_cust->>cand.customer_status)::numeric, 1)
                  * LEAST(GREATEST(1 + (vfa.daily_views_quota * v_day_frac - sv.served)
                                       / GREATEST(vfa.daily_views_quota * 0.1, 1), 0.25), 3)
                  * (0.85 + 0.3 * random()) DESC,
                    vfa.scan_rank ASC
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

COMMENT ON FUNCTION kshipra_core.get_next_unviewed_campaign(VARCHAR) IS
'V247: paid rotation (get_next_paid_campaign = V154) with featured venue free ads on rotation_share_pct of scans (or when no paid ad): chosen by nearness x customer type x pacing; a holdout_pct of users per venue is held back to measure real new visits. Never a venue''s own ad to its own visitors, owner or staff; never an ad the user already finished.';

GRANT EXECUTE ON FUNCTION kshipra_core.get_next_unviewed_campaign(VARCHAR) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.featured_in_holdout(TEXT, UUID, NUMERIC) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.postal_area(TEXT) TO kshipra_admin;
GRANT SELECT ON kshipra_core.v_venue_scans TO kshipra_admin;
GRANT SELECT, INSERT, UPDATE, DELETE ON kshipra_core.venue_featured_exposures TO kshipra_admin;
