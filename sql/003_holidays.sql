-- 003_holidays.sql
-- Per-organization, full-day holidays with recurrence rules.
--
-- A holiday is stored once as a *rule*; its concrete date for any year is
-- computed by holiday_actual_date() / holiday_observed_date(). Supported rules:
--
--   fixed_date       same month/day every year         (Jan 1, Jul 4, Dec 25)
--   nth_weekday      Nth (or Nth-from-last) weekday     (US Thanksgiving = 4th Thu of Nov,
--                    of a month                          US Memorial Day = last Mon of May)
--   easter_relative  offset in days from Western        (Good Friday = -2, Easter Monday = +1)
--                    (Gregorian) Easter Sunday
--   one_off          a single specific date             (company shutdown 2026-12-24)
--
-- Every rule except one_off repeats yearly, optionally limited to a range of
-- years (effective_years), e.g. Juneteenth from 2021 onward.
--
-- A holiday can span several consecutive days (duration_days): the rule gives
-- the first day. E.g. Thanksgiving + Friday = 4th Thu of Nov, 2 days; winter
-- break = fixed Dec 26, 6 days. A span may cross into the next year.

-------------------------------------------------------------------------------
-- Enums
-------------------------------------------------------------------------------

CREATE TYPE holiday_kind AS ENUM ('government', 'company');
COMMENT ON TYPE holiday_kind IS 'Source of a holiday: a public/government holiday or one defined by the company.';

CREATE TYPE holiday_rule_type AS ENUM ('fixed_date', 'nth_weekday', 'easter_relative', 'one_off');
COMMENT ON TYPE holiday_rule_type IS 'How a holiday''s date is determined each year.';

CREATE TYPE holiday_observance AS ENUM ('none', 'nearest_weekday', 'following_weekday');
COMMENT ON TYPE holiday_observance IS
    'Weekend shift for the day off: none = no shift; nearest_weekday = Sat->Fri, Sun->Mon (US federal); '
    'following_weekday = Sat/Sun->Mon (UK style).';

-------------------------------------------------------------------------------
-- Pure date helpers
-------------------------------------------------------------------------------

-- Western (Gregorian) Easter Sunday, Anonymous Gregorian / Meeus-Jones-Butcher algorithm.
CREATE FUNCTION easter_sunday(yr int)
RETURNS date
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
AS $$
DECLARE
    a int := yr % 19;
    b int := yr / 100;
    c int := yr % 100;
    d int := b / 4;
    e int := b % 4;
    f int := (b + 8) / 25;
    g int := (b - f + 1) / 3;
    h int := (19 * a + b - d - g + 15) % 30;
    i int := c / 4;
    k int := c % 4;
    l int := (32 + 2 * e + 2 * i - h - k) % 7;
    m int := (a + 11 * h + 22 * l) / 451;
BEGIN
    RETURN make_date(yr, (h + l - 7 * m + 114) / 31, ((h + l - 7 * m + 114) % 31) + 1);
END;
$$;
COMMENT ON FUNCTION easter_sunday(int) IS 'Date of Western (Gregorian) Easter Sunday for a year.';

-- Nth weekday of a month; n < 0 counts from the end (-1 = last).
-- Returns NULL when that occurrence does not exist (e.g. 5th Monday).
CREATE FUNCTION nth_weekday_of_month(yr int, mon int, wd weekday, n int)
RETURNS date
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
AS $$
DECLARE
    first_day date := make_date(yr, mon, 1);
    last_day  date := (make_date(yr, mon, 1) + interval '1 month - 1 day')::date;
    target    int  := weekday_iso(wd);
    result    date;
BEGIN
    IF n > 0 THEN
        result := first_day + ((target - extract(isodow FROM first_day)::int + 7) % 7) + 7 * (n - 1);
    ELSIF n < 0 THEN
        result := last_day - ((extract(isodow FROM last_day)::int - target + 7) % 7) - 7 * (-n - 1);
    ELSE
        RETURN NULL;
    END IF;

    IF extract(month FROM result) <> mon THEN
        RETURN NULL;
    END IF;
    RETURN result;
END;
$$;
COMMENT ON FUNCTION nth_weekday_of_month(int, int, weekday, int) IS
    'Nth occurrence of a weekday in a month (n = 1..5, or -1..-5 from the end). NULL if it does not exist.';

CREATE FUNCTION observed_date(d date, rule holiday_observance)
RETURNS date
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
RETURN CASE
    WHEN rule = 'nearest_weekday'   AND weekday_of(d) = 'saturday' THEN d - 1
    WHEN rule = 'nearest_weekday'   AND weekday_of(d) = 'sunday'   THEN d + 1
    WHEN rule = 'following_weekday' AND weekday_of(d) = 'saturday' THEN d + 2
    WHEN rule = 'following_weekday' AND weekday_of(d) = 'sunday'   THEN d + 1
    ELSE d
END;
COMMENT ON FUNCTION observed_date(date, holiday_observance) IS 'Applies a weekend observance rule to a holiday date.';

-------------------------------------------------------------------------------
-- Table
-------------------------------------------------------------------------------

CREATE TABLE holiday (
    id                  uuid               PRIMARY KEY DEFAULT uuidv7(),
    organization_id     uuid               NOT NULL REFERENCES organization (id) ON DELETE CASCADE,
    name                label_text         NOT NULL,
    kind                holiday_kind       NOT NULL,
    rule_type           holiday_rule_type  NOT NULL,

    -- Rule parameters; which ones are required depends on rule_type (see holiday_rule_params_chk).
    month               month_of_year,     -- fixed_date, nth_weekday
    day_of_month        day_of_month,      -- fixed_date
    weekday             weekday,           -- nth_weekday
    week_ordinal        week_ordinal,      -- nth_weekday
    easter_offset_days  day_offset,        -- easter_relative
    one_off_date        date,              -- one_off

    duration_days       day_count          NOT NULL DEFAULT 1,
    observance          holiday_observance NOT NULL DEFAULT 'none',
    -- Years in which the rule applies; '(,)' = every year. Set automatically for one_off.
    effective_years     int4range          NOT NULL DEFAULT '(,)',
    is_recurring        boolean            GENERATED ALWAYS AS (rule_type <> 'one_off') STORED,
    created_at          timestamptz        NOT NULL DEFAULT now(),
    updated_at          timestamptz        NOT NULL DEFAULT now(),

    CONSTRAINT holiday_rule_params_chk CHECK (
        CASE rule_type
            WHEN 'fixed_date' THEN
                    month IS NOT NULL AND day_of_month IS NOT NULL
                AND num_nulls(weekday, week_ordinal, easter_offset_days, one_off_date) = 4
                -- day must exist in that month (Feb 29 allowed; skipped in non-leap years)
                AND day_of_month <= CASE WHEN month = 2 THEN 29
                                         WHEN month IN (4, 6, 9, 11) THEN 30
                                         ELSE 31 END
            WHEN 'nth_weekday' THEN
                    num_nonnulls(month, weekday, week_ordinal) = 3
                AND num_nulls(day_of_month, easter_offset_days, one_off_date) = 3
            WHEN 'easter_relative' THEN
                    easter_offset_days IS NOT NULL
                AND num_nulls(month, day_of_month, weekday, week_ordinal, one_off_date) = 5
            WHEN 'one_off' THEN
                    one_off_date IS NOT NULL
                AND num_nulls(month, day_of_month, weekday, week_ordinal, easter_offset_days) = 5
        END
    ),
    -- Weekend observance shifts are defined for single days only.
    CONSTRAINT holiday_observance_single_day_chk CHECK (observance = 'none' OR duration_days = 1),
    CONSTRAINT holiday_effective_years_chk CHECK (NOT isempty(effective_years)),
    CONSTRAINT holiday_one_off_years_chk CHECK (
        rule_type <> 'one_off'
        OR effective_years = int4range(extract(year FROM one_off_date)::int,
                                       extract(year FROM one_off_date)::int + 1)
    ),
    -- A name may be reused (e.g. yearly one-off "Winter shutdown" rows, or a rule that
    -- changed over time) as long as the year ranges for that name don't overlap.
    CONSTRAINT holiday_org_name_years_key
        UNIQUE (organization_id, name, effective_years WITHOUT OVERLAPS)
);

COMMENT ON TABLE  holiday IS 'Full-day holidays per organization, stored as recurrence rules.';
COMMENT ON COLUMN holiday.kind               IS 'government (public holiday) or company (company-defined).';
COMMENT ON COLUMN holiday.rule_type          IS 'Which recurrence rule determines the date; selects which rule columns are used.';
COMMENT ON COLUMN holiday.month              IS 'fixed_date / nth_weekday: month of the holiday.';
COMMENT ON COLUMN holiday.day_of_month       IS 'fixed_date: day of month.';
COMMENT ON COLUMN holiday.weekday            IS 'nth_weekday: the weekday counted.';
COMMENT ON COLUMN holiday.week_ordinal       IS 'nth_weekday: 1..5 from start of month, -1..-5 from end (-1 = last).';
COMMENT ON COLUMN holiday.easter_offset_days IS 'easter_relative: days from Western Easter Sunday (Good Friday = -2).';
COMMENT ON COLUMN holiday.one_off_date       IS 'one_off: the single date of a non-repeating holiday.';
COMMENT ON COLUMN holiday.duration_days      IS 'Number of consecutive days off, starting on the rule''s date (1 = single day).';
COMMENT ON COLUMN holiday.observance         IS 'Weekend shift applied to get the day actually taken off. Single-day holidays only.';
COMMENT ON COLUMN holiday.effective_years    IS 'Calendar years the rule applies to, e.g. [2021,) for Juneteenth. Auto-set for one_off.';
COMMENT ON COLUMN holiday.is_recurring       IS 'True for every rule type except one_off.';

CREATE INDEX holiday_one_off_date_idx ON holiday (organization_id, one_off_date)
    WHERE rule_type = 'one_off';

-- Keep effective_years in step with one_off_date so callers don't have to.
CREATE FUNCTION holiday_sync_one_off_years()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.rule_type = 'one_off' AND NEW.one_off_date IS NOT NULL THEN
        NEW.effective_years := int4range(extract(year FROM NEW.one_off_date)::int,
                                         extract(year FROM NEW.one_off_date)::int + 1);
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER holiday_sync_one_off_years
    BEFORE INSERT OR UPDATE ON holiday
    FOR EACH ROW EXECUTE FUNCTION holiday_sync_one_off_years();

CREATE TRIGGER holiday_set_updated_at
    BEFORE UPDATE ON holiday
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-------------------------------------------------------------------------------
-- Resolvers
-------------------------------------------------------------------------------

-- First calendar date of a holiday in a year, before any weekend observance shift.
-- NULL when the holiday does not occur that year (outside effective_years,
-- Feb 29 in a non-leap year, a 5th weekday that doesn't exist, ...).
CREATE FUNCTION holiday_actual_date(h holiday, yr int)
RETURNS date
LANGUAGE sql IMMUTABLE PARALLEL SAFE
RETURN CASE
    WHEN yr IS NULL OR NOT (h.effective_years @> yr) THEN NULL
    WHEN h.rule_type = 'fixed_date' THEN
        CASE WHEN h.month = 2 AND h.day_of_month = 29
                  AND NOT (yr % 4 = 0 AND (yr % 100 <> 0 OR yr % 400 = 0))
             THEN NULL
             ELSE make_date(yr, h.month, h.day_of_month)
        END
    WHEN h.rule_type = 'nth_weekday' THEN
        nth_weekday_of_month(yr, h.month, h.weekday, h.week_ordinal)
    WHEN h.rule_type = 'easter_relative' THEN
        easter_sunday(yr) + h.easter_offset_days
    WHEN h.rule_type = 'one_off' THEN
        h.one_off_date
END;
COMMENT ON FUNCTION holiday_actual_date(holiday, int) IS
    'First date the holiday falls on in a given year (no observance shift), or NULL if it does not occur that year.';

CREATE FUNCTION holiday_observed_date(h holiday, yr int)
RETURNS date
LANGUAGE sql IMMUTABLE PARALLEL SAFE
RETURN observed_date(holiday_actual_date(h, yr), h.observance);
COMMENT ON FUNCTION holiday_observed_date(holiday, int) IS
    'First day off for the holiday in a given year, after applying its observance rule.';

-- All days off for the holiday's occurrence in a year, as a half-open range.
CREATE FUNCTION holiday_span(h holiday, yr int)
RETURNS daterange
LANGUAGE sql IMMUTABLE PARALLEL SAFE
RETURN daterange(holiday_observed_date(h, yr), holiday_observed_date(h, yr) + h.duration_days);
COMMENT ON FUNCTION holiday_span(holiday, int) IS
    'Days off for the holiday''s occurrence in a given year, as a [start, end) daterange; NULL if it does not occur.';

-- One row per day off for an organization's holidays within [from_date, to_date].
-- Neighbouring years are scanned too, because observance or a multi-day span can
-- cross a year boundary (e.g. Sat 2022-01-01 observed Fri 2021-12-31).
CREATE FUNCTION organization_holidays(org_id uuid, from_date date, to_date date)
RETURNS TABLE (
    holiday_id   uuid,
    name         label_text,
    kind         holiday_kind,
    holiday_date date,       -- a single day off
    span         daterange,  -- the whole occurrence this day belongs to
    actual_date  date        -- rule date before observance shift
)
LANGUAGE sql STABLE PARALLEL SAFE
BEGIN ATOMIC
    SELECT h.id, h.name, h.kind, day::date, o.span, o.actual
      FROM holiday h
     CROSS JOIN LATERAL generate_series(extract(year FROM from_date)::int - 1,
                                        extract(year FROM to_date)::int + 1) AS y(yr)
     CROSS JOIN LATERAL (SELECT holiday_span(h, y.yr)        AS span,
                                holiday_actual_date(h, y.yr) AS actual) AS o
     CROSS JOIN LATERAL generate_series(lower(o.span), upper(o.span) - 1, interval '1 day') AS day
     WHERE h.organization_id = org_id
       AND o.span && daterange(from_date, to_date, '[]')
       AND day::date BETWEEN from_date AND to_date
     ORDER BY day, h.name;
END;
COMMENT ON FUNCTION organization_holidays(uuid, date, date) IS
    'Days off from an organization''s holidays within [from_date, to_date], one row per day.';

CREATE FUNCTION is_working_day(org_id uuid, d date)
RETURNS boolean
LANGUAGE sql STABLE PARALLEL SAFE
BEGIN ATOMIC
    SELECT weekday_of(d) = ANY (o.working_days)
           AND NOT EXISTS (SELECT 1 FROM organization_holidays(org_id, d, d))
      FROM organization o
     WHERE o.id = org_id;
END;
COMMENT ON FUNCTION is_working_day(uuid, date) IS
    'True when d is one of the organization''s working weekdays and not an observed holiday. NULL for an unknown org.';
