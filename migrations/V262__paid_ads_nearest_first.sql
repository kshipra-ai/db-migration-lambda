-- V262: advertisers' paid ads are shown nearest-first (decided by the CEO, 2026-12-18)
--
-- A PREFERENCE, not targeting: the set of paid ads a user can get is exactly the same as before
-- (same filters, same return shape, same fallbacks). Only the ORDER changes. No ad is ever hidden
-- because of where it is, and a user always gets an ad whenever one is eligible.
--
-- Where the user is (same lookup as the featured venue ranking, V247-V253 get_next_unviewed_campaign):
--   the venue (partner_locations row of the QR) that started the user's current scan session
--   (expires_at within the last 10 minutes; qr-validation-lambda starts/reuses the session before it
--   picks the ad, so this is the venue being scanned). No venue -> the profile postal code
--   (postal area = first 3 characters; its first letter also gives the province). Neither -> every ad
--   is in the same tier, i.e. exactly today's order.
--
-- Where an ad is: campaigns.postal_code (rarely set; used only when present) / city / province.
--
-- Tiers (lower comes first):
--   0  same postal area   (ad has a postal code and its first 3 characters match)
--   1  same city          (case/space-insensitive; not when both provinces are known and differ,
--                          so Windsor ON and Windsor NS are not "the same city")
--   2  same province      ('ON' and 'Ontario' are the same; ad province may come from its postal code)
--   3  everything else, INCLUDING ads with no city/province.
-- Ads with no location are ranked with "elsewhere" (tier 3), not above or below it: they gave no local
-- signal, so they neither jump ahead of out-of-town ads (that would reward leaving the location blank)
-- nor get pushed behind them (they are not worse matches, just unknown). Ties inside a tier keep
-- today's order (oldest created first).
--
-- Rotation is unchanged apart from the order:
--   * unviewed eligible ads: nearest tier first, then oldest created first (was: oldest first);
--   * all viewed: the same round-robin (the ad after the user's last viewed one, wrapping round) over the
--     list ordered by (tier, created_at) instead of created_at only - so every eligible ad still comes
--     round, each cycle starting with the nearest ones;
--   * no brand ad at all: the Kshipra default ad, unchanged.
--
-- New helper kshipra_core.province_code(province, postal_code): two-letter Canadian province code
-- from a code, an English/French name, or (when the province is blank) the postal code's first letter.
-- Body of get_next_paid_campaign is otherwise the V154 rotation as it stands on dev (V245 renamed it).

CREATE OR REPLACE FUNCTION kshipra_core.province_code(p_province TEXT, p_postal TEXT DEFAULT NULL)
RETURNS TEXT AS $$
    SELECT COALESCE(
        CASE regexp_replace(lower(trim(COALESCE(p_province, ''))), '[^a-z]', '', 'g')
            WHEN '' THEN NULL
            WHEN 'on' THEN 'ON' WHEN 'ont' THEN 'ON' WHEN 'ontario' THEN 'ON'
            WHEN 'qc' THEN 'QC' WHEN 'pq' THEN 'QC' WHEN 'que' THEN 'QC' WHEN 'quebec' THEN 'QC' WHEN 'qubec' THEN 'QC'
            WHEN 'bc' THEN 'BC' WHEN 'britishcolumbia' THEN 'BC' WHEN 'colombiebritannique' THEN 'BC'
            WHEN 'ab' THEN 'AB' WHEN 'alta' THEN 'AB' WHEN 'alberta' THEN 'AB'
            WHEN 'mb' THEN 'MB' WHEN 'man' THEN 'MB' WHEN 'manitoba' THEN 'MB'
            WHEN 'sk' THEN 'SK' WHEN 'sask' THEN 'SK' WHEN 'saskatchewan' THEN 'SK'
            WHEN 'ns' THEN 'NS' WHEN 'novascotia' THEN 'NS' WHEN 'nouvellecosse' THEN 'NS'
            WHEN 'nb' THEN 'NB' WHEN 'newbrunswick' THEN 'NB' WHEN 'nouveaubrunswick' THEN 'NB'
            WHEN 'nl' THEN 'NL' WHEN 'nf' THEN 'NL' WHEN 'newfoundland' THEN 'NL' WHEN 'newfoundlandandlabrador' THEN 'NL'
            WHEN 'terreneuveetlabrador' THEN 'NL'
            WHEN 'pe' THEN 'PE' WHEN 'pei' THEN 'PE' WHEN 'princeedwardisland' THEN 'PE' WHEN 'leduprincedouard' THEN 'PE'
            WHEN 'yt' THEN 'YT' WHEN 'yukon' THEN 'YT'
            WHEN 'nt' THEN 'NT' WHEN 'nwt' THEN 'NT' WHEN 'northwestterritories' THEN 'NT'
            WHEN 'nu' THEN 'NU' WHEN 'nunavut' THEN 'NU'
            ELSE upper(trim(p_province))
        END,
        -- No province given: the postal code's first letter (X is NT or NU, so left unknown).
        CASE upper(left(trim(COALESCE(p_postal, '')), 1))
            WHEN 'A' THEN 'NL' WHEN 'B' THEN 'NS' WHEN 'C' THEN 'PE' WHEN 'E' THEN 'NB'
            WHEN 'G' THEN 'QC' WHEN 'H' THEN 'QC' WHEN 'J' THEN 'QC'
            WHEN 'K' THEN 'ON' WHEN 'L' THEN 'ON' WHEN 'M' THEN 'ON' WHEN 'N' THEN 'ON' WHEN 'P' THEN 'ON'
            WHEN 'R' THEN 'MB' WHEN 'S' THEN 'SK' WHEN 'T' THEN 'AB' WHEN 'V' THEN 'BC' WHEN 'Y' THEN 'YT'
            ELSE NULL
        END);
$$ LANGUAGE sql IMMUTABLE;

COMMENT ON FUNCTION kshipra_core.province_code(TEXT, TEXT) IS
'V262: two-letter Canadian province code from a code or English/French name; when blank, from the postal code''s first letter (X -> unknown). NULL when unknown.';

CREATE OR REPLACE FUNCTION kshipra_core.get_next_paid_campaign(p_user_id VARCHAR)
RETURNS TABLE(
    campaign_id UUID,
    landing_url VARCHAR,
    campaign_name VARCHAR,
    campaign_description TEXT,
    min_view_duration_seconds INTEGER,
    reward_rate INTEGER,
    partner_brand VARCHAR
) AS $$
DECLARE
    v_has_unviewed BOOLEAN;
    v_last_viewed_campaign_id UUID;
    v_default_partner_id UUID := '00000000-0000-0000-0000-000000000002'; -- Kshipra Universal
    -- V262: where the user is (venue of the current scan session, else profile postal code)
    v_area TEXT;
    v_city TEXT;
    v_province TEXT;
BEGIN
    -- V262: the venue of the user's current scan session (same lookup as the featured ranking).
    SELECT kshipra_core.postal_area(pl.postal_code),
           NULLIF(lower(trim(pl.city)), ''),
           kshipra_core.province_code(pl.province, pl.postal_code)
    INTO v_area, v_city, v_province
    FROM kshipra_core.scan_sessions ss
    JOIN kshipra_core.location_qr_codes lqc ON lqc.qr_code_id = ss.qr_code_id AND lqc.is_active = TRUE
    JOIN kshipra_core.partner_locations pl ON pl.location_id = lqc.location_id
    WHERE ss.user_id::text = p_user_id
      AND ss.expires_at > clock_timestamp() - INTERVAL '10 minutes'
    ORDER BY ss.started_at DESC
    LIMIT 1;

    -- No venue: the profile postal code (postal area, and the province from its first letter).
    IF v_area IS NULL AND v_city IS NULL AND v_province IS NULL THEN
        SELECT kshipra_core.postal_area(up.postal_code),
               kshipra_core.province_code(NULL, up.postal_code)
        INTO v_area, v_province
        FROM kshipra_core.user_profile up
        WHERE up.user_id::text = p_user_id;
    END IF;

    -- Check if user has any unviewed SCANNABLE brand campaigns (excluding default)
    SELECT EXISTS (
        SELECT 1
        FROM kshipra_core.campaigns c
        LEFT JOIN kshipra_core.user_deep_link_views udlv
            ON c.campaign_id = udlv.campaign_id
            AND udlv.user_id = p_user_id
            AND udlv.is_completed = true
        LEFT JOIN kshipra_core.qr_campaigns qc ON qc.campaign_id = c.campaign_id
        LEFT JOIN LATERAL (
            SELECT COUNT(*) as daily_scan_count
            FROM kshipra_core.qr_scans qs
            WHERE qs.user_id = p_user_id
              AND qs.campaign_id = c.campaign_id
              AND qs.scanned_at >= NOW() - INTERVAL '24 hours'
        ) daily_scans ON true
        WHERE
            c.is_active = true
            AND c.deleted = false
            AND c.review_status = 'approved'
            AND c.scannable = true
            AND c.url_healthy = true
            AND c.partner_id != v_default_partner_id
            AND c.landing_url IS NOT NULL
            AND (c.start_date IS NULL OR c.start_date <= CURRENT_TIMESTAMP)
            AND (c.view_count IS NULL OR c.total_engagements < c.view_count)
            AND udlv.view_id IS NULL
            AND (qc.max_daily_scans IS NULL OR qc.max_daily_scans = 0 OR daily_scans.daily_scan_count < qc.max_daily_scans)
    ) INTO v_has_unviewed;

    -- If all brand campaigns viewed, rotate through them (including already-viewed)
    IF NOT v_has_unviewed THEN
        -- Get the most recently viewed campaign
        SELECT udlv.campaign_id INTO v_last_viewed_campaign_id
        FROM kshipra_core.user_deep_link_views udlv
        WHERE udlv.user_id = p_user_id
        ORDER BY udlv.session_start_at DESC
        LIMIT 1;

        -- Return the next brand campaign after the last viewed one (circular rotation),
        -- V262: over the list ordered nearest tier first, then oldest first.
        RETURN QUERY
        WITH all_campaigns AS (
            SELECT
                c.campaign_id as camp_id,
                c.landing_url,
                c.campaign_name,
                c.campaign_description,
                COALESCE(c.min_view_duration_seconds, 10) as min_view_duration_seconds,
                c.reward_rate,
                p.brand_name as partner_brand,
                c.created_at,
                ROW_NUMBER() OVER (ORDER BY near.tier ASC, c.created_at ASC) as row_num
            FROM kshipra_core.campaigns c
            INNER JOIN kshipra_core.partners p ON c.partner_id = p.partner_id
            LEFT JOIN kshipra_core.qr_campaigns qc ON qc.campaign_id = c.campaign_id
            LEFT JOIN LATERAL (
                SELECT COUNT(*) as daily_scan_count
                FROM kshipra_core.qr_scans qs
                WHERE qs.user_id = p_user_id
                  AND qs.campaign_id = c.campaign_id
                  AND qs.scanned_at >= NOW() - INTERVAL '24 hours'
            ) daily_scans ON true
            CROSS JOIN LATERAL (
                SELECT CASE
                    WHEN v_area IS NOT NULL AND kshipra_core.postal_area(c.postal_code) = v_area THEN 0
                    WHEN v_city IS NOT NULL AND lower(trim(c.city)) = v_city
                         AND (v_province IS NULL
                              OR kshipra_core.province_code(c.province, c.postal_code) IS NULL
                              OR kshipra_core.province_code(c.province, c.postal_code) = v_province) THEN 1
                    WHEN v_province IS NOT NULL AND kshipra_core.province_code(c.province, c.postal_code) = v_province THEN 2
                    ELSE 3
                END AS tier
            ) near
            WHERE
                c.is_active = true
                AND c.deleted = false
                AND c.review_status = 'approved'
                AND c.scannable = true
                AND c.url_healthy = true
                AND c.partner_id != v_default_partner_id
                AND c.landing_url IS NOT NULL
                AND (c.start_date IS NULL OR c.start_date <= CURRENT_TIMESTAMP)
                AND (c.view_count IS NULL OR c.total_engagements < c.view_count)
                AND (qc.max_daily_scans IS NULL OR qc.max_daily_scans = 0 OR daily_scans.daily_scan_count < qc.max_daily_scans)
        ),
        target_campaign AS (
            SELECT
                camp_id,
                row_num,
                (SELECT row_num FROM all_campaigns WHERE camp_id = v_last_viewed_campaign_id) as last_viewed_row
            FROM all_campaigns
        )
        SELECT
            ac.camp_id::UUID,
            ac.landing_url,
            ac.campaign_name,
            ac.campaign_description,
            ac.min_view_duration_seconds,
            ac.reward_rate,
            ac.partner_brand
        FROM all_campaigns ac
        JOIN target_campaign tc ON TRUE
        WHERE ac.row_num > COALESCE(tc.last_viewed_row, 0)
        ORDER BY ac.row_num ASC
        LIMIT 1;

        -- If no campaigns after last viewed, wrap around to the first brand campaign
        -- (V262: nearest tier first, then oldest)
        IF NOT FOUND THEN
            RETURN QUERY
            SELECT
                c.campaign_id::UUID,
                c.landing_url,
                c.campaign_name,
                c.campaign_description,
                COALESCE(c.min_view_duration_seconds, 10) as min_view_duration_seconds,
                c.reward_rate,
                p.brand_name as partner_brand
            FROM kshipra_core.campaigns c
            INNER JOIN kshipra_core.partners p ON c.partner_id = p.partner_id
            LEFT JOIN kshipra_core.qr_campaigns qc ON qc.campaign_id = c.campaign_id
            LEFT JOIN LATERAL (
                SELECT COUNT(*) as daily_scan_count
                FROM kshipra_core.qr_scans qs
                WHERE qs.user_id = p_user_id
                  AND qs.campaign_id = c.campaign_id
                  AND qs.scanned_at >= NOW() - INTERVAL '24 hours'
            ) daily_scans ON true
            CROSS JOIN LATERAL (
                SELECT CASE
                    WHEN v_area IS NOT NULL AND kshipra_core.postal_area(c.postal_code) = v_area THEN 0
                    WHEN v_city IS NOT NULL AND lower(trim(c.city)) = v_city
                         AND (v_province IS NULL
                              OR kshipra_core.province_code(c.province, c.postal_code) IS NULL
                              OR kshipra_core.province_code(c.province, c.postal_code) = v_province) THEN 1
                    WHEN v_province IS NOT NULL AND kshipra_core.province_code(c.province, c.postal_code) = v_province THEN 2
                    ELSE 3
                END AS tier
            ) near
            WHERE
                c.is_active = true
                AND c.deleted = false
                AND c.review_status = 'approved'
                AND c.scannable = true
                AND c.url_healthy = true
                AND c.partner_id != v_default_partner_id
                AND c.landing_url IS NOT NULL
                AND (c.start_date IS NULL OR c.start_date <= CURRENT_TIMESTAMP)
                AND (c.view_count IS NULL OR c.total_engagements < c.view_count)
                AND (qc.max_daily_scans IS NULL OR qc.max_daily_scans = 0 OR daily_scans.daily_scan_count < qc.max_daily_scans)
            ORDER BY near.tier ASC, c.created_at ASC
            LIMIT 1;
        END IF;

        -- If STILL no brand campaigns found at all, fall back to default campaign
        IF NOT FOUND THEN
            RETURN QUERY
            SELECT
                c.campaign_id::UUID,
                c.landing_url,
                c.campaign_name,
                c.campaign_description,
                COALESCE(c.min_view_duration_seconds, 10) as min_view_duration_seconds,
                c.reward_rate,
                p.brand_name as partner_brand
            FROM kshipra_core.campaigns c
            INNER JOIN kshipra_core.partners p ON c.partner_id = p.partner_id
            WHERE
                c.is_active = true
                AND c.deleted = false
                AND c.partner_id = v_default_partner_id
            ORDER BY c.created_at ASC
            LIMIT 1;
        END IF;

        RETURN;
    END IF;

    -- Return next unviewed brand campaign (excludes default); V262: nearest tier first, then oldest
    RETURN QUERY
    SELECT
        c.campaign_id::UUID,
        c.landing_url,
        c.campaign_name,
        c.campaign_description,
        COALESCE(c.min_view_duration_seconds, 10) as min_view_duration_seconds,
        c.reward_rate,
        p.brand_name as partner_brand
    FROM kshipra_core.campaigns c
    INNER JOIN kshipra_core.partners p ON c.partner_id = p.partner_id
    LEFT JOIN kshipra_core.user_deep_link_views udlv
        ON c.campaign_id = udlv.campaign_id
        AND udlv.user_id = p_user_id
        AND udlv.is_completed = true
    LEFT JOIN kshipra_core.qr_campaigns qc ON qc.campaign_id = c.campaign_id
    LEFT JOIN LATERAL (
        SELECT COUNT(*) as daily_scan_count
        FROM kshipra_core.qr_scans qs
        WHERE qs.user_id = p_user_id
          AND qs.campaign_id = c.campaign_id
          AND qs.scanned_at >= NOW() - INTERVAL '24 hours'
    ) daily_scans ON true
    CROSS JOIN LATERAL (
        SELECT CASE
            WHEN v_area IS NOT NULL AND kshipra_core.postal_area(c.postal_code) = v_area THEN 0
            WHEN v_city IS NOT NULL AND lower(trim(c.city)) = v_city
                 AND (v_province IS NULL
                      OR kshipra_core.province_code(c.province, c.postal_code) IS NULL
                      OR kshipra_core.province_code(c.province, c.postal_code) = v_province) THEN 1
            WHEN v_province IS NOT NULL AND kshipra_core.province_code(c.province, c.postal_code) = v_province THEN 2
            ELSE 3
        END AS tier
    ) near
    WHERE
        c.is_active = true
        AND c.deleted = false
        AND c.review_status = 'approved'
        AND c.scannable = true
        AND c.url_healthy = true
        AND c.partner_id != v_default_partner_id
        AND c.landing_url IS NOT NULL
        AND (c.start_date IS NULL OR c.start_date <= CURRENT_TIMESTAMP)
        AND (c.view_count IS NULL OR c.total_engagements < c.view_count)
        AND udlv.view_id IS NULL
        AND (qc.max_daily_scans IS NULL OR qc.max_daily_scans = 0 OR daily_scans.daily_scan_count < qc.max_daily_scans)
    ORDER BY near.tier ASC, c.created_at ASC
    LIMIT 1;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION kshipra_core.get_next_paid_campaign(VARCHAR) IS
'V262: paid scannable brand-ad rotation (V154 filters unchanged). Order is a preference, never a filter: ads near the user''s current venue (else profile postal code) first - same postal area, then same city, then same province, then all others incl. ads with no location - and oldest first within a tier; round-robin over that order once all are viewed.';

GRANT EXECUTE ON FUNCTION kshipra_core.province_code(TEXT, TEXT) TO kshipra_admin;
GRANT EXECUTE ON FUNCTION kshipra_core.get_next_paid_campaign(VARCHAR) TO kshipra_admin;
