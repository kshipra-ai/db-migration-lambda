-- V264: a QR location can only belong to a venue (store) business.
--
-- The venue share in complete_deep_link_view_session goes to whichever business owns the scanned
-- QR's location. Advertisers (brand role) get no venue share, so they must never own a location.
-- partner-lambda createLocation already refuses them; this guard covers every other path (admin
-- SQL, other lambdas). Additive: only new locations and moves to another business are checked;
-- existing rows are left as they are. The money function is not changed.

CREATE OR REPLACE FUNCTION kshipra_core.partner_locations_venue_only()
RETURNS TRIGGER AS $$
DECLARE
    v_role TEXT;
BEGIN
    SELECT u.role INTO v_role
    FROM kshipra_core.partners p
    LEFT JOIN kshipra_core.user_profile u ON u.user_id = p.user_id
    WHERE p.partner_id = NEW.partner_id;

    IF v_role IS DISTINCT FROM 'store' THEN
        RAISE EXCEPTION 'QR locations can only belong to a venue (store) business; partner % has role %',
            NEW.partner_id, COALESCE(v_role, '(no login)')
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_partner_locations_venue_only ON kshipra_core.partner_locations;
CREATE TRIGGER trg_partner_locations_venue_only
    BEFORE INSERT OR UPDATE OF partner_id ON kshipra_core.partner_locations
    FOR EACH ROW EXECUTE FUNCTION kshipra_core.partner_locations_venue_only();

COMMENT ON FUNCTION kshipra_core.partner_locations_venue_only() IS
'V264: refuses a new QR location (or moving one) for a business that is not a venue (store role); advertisers get no venue share.';
