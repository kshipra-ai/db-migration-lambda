-- V263: featured venue ads - compare provinces by code, so a venue saved as "ON" and one saved as
-- "Ontario" count as the same province.
--
-- Re-creates kshipra_core.get_next_unviewed_campaign exactly as V253 left it, except the two
-- province expressions now use kshipra_core.province_code(province, postal_code) (added in V262):
--   * where the user is (their scan-session venue): province code instead of lower(trim(province))
--   * the venue-side match in the nearness tier: province code on both sides
-- Ordering only: which featured ads are eligible, pay, holdout, caps and weights are unchanged.
-- Needs V262 (province_code).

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
                   NULLIF(lower(trim(pl.city)), ''), kshipra_core.province_code(pl.province, pl.postal_code)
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
                               WHEN v_province IS NOT NULL AND bool_or(kshipra_core.province_code(pl.province, pl.postal_code) = v_province) THEN 'province'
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

GRANT EXECUTE ON FUNCTION kshipra_core.get_next_unviewed_campaign(VARCHAR) TO kshipra_admin;
