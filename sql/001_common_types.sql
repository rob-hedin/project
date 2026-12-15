-- 001_common_types.sql
-- Shared ENUMs, DOMAINs and helper functions used by later migrations.
-- Target: PostgreSQL 19 (uses built-in uuidv7(), available since PG 18).

-- btree_gist lets plain scalar columns (uuid, text) take part in GiST-backed
-- constraints such as UNIQUE ... WITHOUT OVERLAPS.
CREATE EXTENSION IF NOT EXISTS btree_gist;

-------------------------------------------------------------------------------
-- Enums
-------------------------------------------------------------------------------

-- Declared in ISO-8601 order (Monday = 1 ... Sunday = 7) so enum ordering
-- matches extract(isodow FROM date).
CREATE TYPE weekday AS ENUM (
    'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'sunday'
);
COMMENT ON TYPE weekday IS 'Day of week, ordered Monday..Sunday to match ISO-8601 (isodow 1..7).';

-------------------------------------------------------------------------------
-- Helper functions (needed by domain checks below)
-------------------------------------------------------------------------------

CREATE FUNCTION is_valid_time_zone(tz text)
RETURNS boolean
LANGUAGE sql STABLE PARALLEL SAFE
RETURN EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names WHERE name = tz);
COMMENT ON FUNCTION is_valid_time_zone(text) IS 'True when tz is a time zone name known to this server (IANA tz database).';

CREATE FUNCTION weekday_iso(d weekday)
RETURNS smallint
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN CASE d
    WHEN 'monday'    THEN 1
    WHEN 'tuesday'   THEN 2
    WHEN 'wednesday' THEN 3
    WHEN 'thursday'  THEN 4
    WHEN 'friday'    THEN 5
    WHEN 'saturday'  THEN 6
    WHEN 'sunday'    THEN 7
END;
COMMENT ON FUNCTION weekday_iso(weekday) IS 'ISO day number (Monday = 1 .. Sunday = 7) for a weekday.';

CREATE FUNCTION weekday_of(d date)
RETURNS weekday
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN CASE extract(isodow FROM d)::int
    WHEN 1 THEN 'monday'::weekday
    WHEN 2 THEN 'tuesday'::weekday
    WHEN 3 THEN 'wednesday'::weekday
    WHEN 4 THEN 'thursday'::weekday
    WHEN 5 THEN 'friday'::weekday
    WHEN 6 THEN 'saturday'::weekday
    WHEN 7 THEN 'sunday'::weekday
END;
COMMENT ON FUNCTION weekday_of(date) IS 'The weekday a calendar date falls on.';

CREATE FUNCTION array_is_distinct_nonnull(arr anyarray)
RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE
-- Quoted body: SQL-standard bodies cannot take polymorphic arguments.
AS $$
    SELECT arr IS NOT NULL
       AND array_position(arr, NULL) IS NULL
       AND cardinality(arr) = (SELECT count(DISTINCT e) FROM unnest(arr) AS e);
$$;
COMMENT ON FUNCTION array_is_distinct_nonnull(anyarray) IS 'True when the array has no NULL elements and no duplicates.';

-------------------------------------------------------------------------------
-- Domains
-------------------------------------------------------------------------------

CREATE DOMAIN label_text AS text
    CHECK (VALUE = btrim(VALUE) AND char_length(VALUE) BETWEEN 1 AND 200);
COMMENT ON DOMAIN label_text IS 'Short human-readable name: 1..200 chars, no leading/trailing whitespace.';

CREATE DOMAIN iana_time_zone AS text
    CHECK (is_valid_time_zone(VALUE));
COMMENT ON DOMAIN iana_time_zone IS 'IANA time zone name, e.g. America/Chicago.';

CREATE DOMAIN weekday_set AS weekday[]
    CHECK (cardinality(VALUE) BETWEEN 1 AND 7 AND array_is_distinct_nonnull(VALUE));
COMMENT ON DOMAIN weekday_set IS 'Non-empty set of distinct weekdays.';

CREATE DOMAIN month_of_year AS smallint
    CHECK (VALUE BETWEEN 1 AND 12);
COMMENT ON DOMAIN month_of_year IS 'Calendar month, 1 = January .. 12 = December.';

CREATE DOMAIN day_of_month AS smallint
    CHECK (VALUE BETWEEN 1 AND 31);
-- Only the generic 1..31 range is checkable here, since a domain can't see the month.
-- Tables pair it with a month and enforce the real month length (see holiday_rule_params_chk).
COMMENT ON DOMAIN day_of_month IS 'Day within a month, 1..31. Month-specific validity (30-day months, February) is checked by the using table.';

CREATE DOMAIN week_ordinal AS smallint
    CHECK (VALUE BETWEEN -5 AND 5 AND VALUE <> 0);
COMMENT ON DOMAIN week_ordinal IS 'Which occurrence of a weekday in a month: 1..5 from the start, -1..-5 from the end (-1 = last).';

CREATE DOMAIN day_offset AS smallint
    CHECK (VALUE BETWEEN -366 AND 366);
COMMENT ON DOMAIN day_offset IS 'Signed number of days relative to an anchor date.';

CREATE DOMAIN day_count AS smallint
    CHECK (VALUE BETWEEN 1 AND 366);
COMMENT ON DOMAIN day_count IS 'Positive number of consecutive days, 1..366.';

-------------------------------------------------------------------------------
-- Trigger helpers
-------------------------------------------------------------------------------

CREATE FUNCTION set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;
COMMENT ON FUNCTION set_updated_at() IS 'BEFORE UPDATE trigger: stamps updated_at with the transaction time.';
