-- 002_organization.sql
-- Top-level tenant. Only one organization exists today, but every
-- org-scoped table references organization(id) so the schema is
-- multi-tenant ready.

CREATE TABLE organization (
    id             uuid           PRIMARY KEY DEFAULT uuidv7(),
    name           label_text     NOT NULL,
    time_zone      iana_time_zone NOT NULL,
    workday_start  time           NOT NULL,
    workday_end    time           NOT NULL,
    working_days   weekday_set    NOT NULL
        DEFAULT '{monday,tuesday,wednesday,thursday,friday}',
    created_at     timestamptz    NOT NULL DEFAULT now(),
    updated_at     timestamptz    NOT NULL DEFAULT now(),

    CONSTRAINT organization_name_key UNIQUE (name),
    CONSTRAINT organization_workday_order_chk CHECK (workday_end > workday_start)
);

COMMENT ON TABLE  organization IS 'Tenant / company. Root of all org-scoped data.';
COMMENT ON COLUMN organization.time_zone     IS 'IANA zone that workday_start/workday_end and holiday dates are interpreted in.';
COMMENT ON COLUMN organization.workday_start IS 'Typical start of a working day, local wall-clock time in time_zone.';
COMMENT ON COLUMN organization.workday_end   IS 'Typical end of a working day, local wall-clock time in time_zone. Must be after workday_start (no overnight shifts).';
COMMENT ON COLUMN organization.working_days  IS 'Weekdays that are normally worked.';

CREATE TRIGGER organization_set_updated_at
    BEFORE UPDATE ON organization
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- Today's date as seen from the organization's time zone.
CREATE FUNCTION organization_local_date(org_id uuid, at_time timestamptz DEFAULT now())
RETURNS date
LANGUAGE sql STABLE PARALLEL SAFE
RETURN (SELECT (at_time AT TIME ZONE o.time_zone)::date FROM organization o WHERE o.id = org_id);
COMMENT ON FUNCTION organization_local_date(uuid, timestamptz) IS 'Calendar date in the organization''s time zone at the given instant (default now).';
