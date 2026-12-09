-- V237: the brand-ad view reward splits the campaign's own price (campaigns.reward_rate).
--
-- Starts from V229 (the latest complete_deep_link_view_session) with ONE change: the amount that is
-- split (v_scan_reward_points) is c.reward_rate. Before, it was
-- COALESCE(partners.config->>'scan_reward_points', c.reward_rate), and the admin brands page wrote
-- scan_reward_points = 25 into partners.config on any save of a brand, so a view could pay out more
-- or less than the price the brand pays for it. The now-unused LEFT JOIN to partners (it only fed
-- that expression; partner_id comes from campaigns) is dropped. Everything else is identical to
-- V229: V201 row lock + claim gate, V219 server-verified watch time, V222 venue fallback, V229
-- payable-campaign and current-scan-session checks, venue-owner rules, reward split and the
-- kshipra_earnings row. partners.config->>'scan_reward_points' is left in place (not read any more).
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
        RAISE EXCEPTION 'Campaign not found';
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
'V237: splits the campaign''s own reward_rate (partners.config scan_reward_points ignored). V229: pays only for a payable campaign (rotation rules) and a view started in the current scan session; venue share only to an existing owner who is not the viewer. Keeps V222 venue fallback, V219 server-verified watch time, V201 row lock + claim gate.';
