-- Smoke tests for the organization/holiday schema.
-- Run against a scratch database after applying the migrations:
--   psql -v ON_ERROR_STOP=1 -d scratch -f sql/tests/holidays_test.sql
-- Everything runs in a transaction that is rolled back.

BEGIN;

CREATE TEMP TABLE expect (label text, got date, want date) ON COMMIT DROP;

WITH org AS (
    INSERT INTO organization (name, time_zone, workday_start, workday_end)
    VALUES ('Test Co', 'America/Chicago', '08:00', '17:00')
    RETURNING id
)
INSERT INTO holiday (organization_id, name, kind, rule_type, month, day_of_month, weekday,
                     week_ordinal, easter_offset_days, one_off_date, observance, effective_years)
SELECT org.id, v.* FROM org, (VALUES
    ('New Year''s Day',  'government'::holiday_kind, 'fixed_date'::holiday_rule_type, 1::smallint, 1::smallint, NULL::weekday, NULL::smallint, NULL::smallint, NULL::date, 'nearest_weekday'::holiday_observance, '(,)'::int4range),
    ('MLK Day',          'government', 'nth_weekday',     1,    NULL, 'monday',   3,    NULL, NULL, 'none',            '(,)'),
    ('Good Friday',      'company',    'easter_relative', NULL, NULL, NULL,       NULL, -2,   NULL, 'none',            '(,)'),
    ('Memorial Day',     'government', 'nth_weekday',     5,    NULL, 'monday',   -1,   NULL, NULL, 'none',            '(,)'),
    ('Juneteenth',       'government', 'fixed_date',      6,    19,   NULL,       NULL, NULL, NULL, 'nearest_weekday', '[2021,)'),
    ('Independence Day', 'government', 'fixed_date',      7,    4,    NULL,       NULL, NULL, NULL, 'nearest_weekday', '(,)'),
    ('Thanksgiving',     'government', 'nth_weekday',     11,   NULL, 'thursday', 4,    NULL, NULL, 'none',            '(,)'),
    ('Christmas Day',    'government', 'fixed_date',      12,   25,   NULL,       NULL, NULL, NULL, 'nearest_weekday', '(,)'),
    ('Leap Day Party',   'company',    'fixed_date',      2,    29,   NULL,       NULL, NULL, NULL, 'none',            '(,)'),
    ('Winter shutdown',  'company',    'one_off',         NULL, NULL, NULL,       NULL, NULL, '2026-12-24', 'none',     '(,)'),
    ('Winter shutdown',  'company',    'one_off',         NULL, NULL, NULL,       NULL, NULL, '2027-12-24', 'none',     '(,)')
) AS v;

INSERT INTO expect
SELECT 'easter 2024', easter_sunday(2024), date '2024-03-31' UNION ALL
SELECT 'easter 2025', easter_sunday(2025), '2025-04-20' UNION ALL
SELECT 'easter 2026', easter_sunday(2026), '2026-04-05' UNION ALL
SELECT 'easter 2038', easter_sunday(2038), '2038-04-25' UNION ALL
SELECT 'easter 2285', easter_sunday(2285), '2285-03-22' UNION ALL
SELECT '5th monday missing', nth_weekday_of_month(2026, 2, 'monday', 5), NULL;

INSERT INTO expect
SELECT h.name || ' ' || y, holiday_observed_date(h, y), w
  FROM holiday h
  JOIN (VALUES
    ('New Year''s Day',  2022, '2021-12-31'::date),  -- Sat -> Fri, crosses year
    ('MLK Day',          2026, '2026-01-19'),
    ('Good Friday',      2026, '2026-04-03'),
    ('Memorial Day',     2026, '2026-05-25'),
    ('Juneteenth',       2020, NULL),                -- before effective range
    ('Juneteenth',       2027, '2027-06-18'),        -- Sat -> Fri
    ('Independence Day', 2026, '2026-07-03'),        -- Sat -> Fri
    ('Thanksgiving',     2026, '2026-11-26'),
    ('Thanksgiving',     2027, '2027-11-25'),
    ('Christmas Day',    2027, '2027-12-24'),        -- Sat -> Fri
    ('Leap Day Party',   2027, NULL),
    ('Leap Day Party',   2028, '2028-02-29')
  ) AS t(n, y, w) ON t.n = h.name;

-- Multi-day holidays: Thanksgiving is Thu+Fri; winter break runs Dec 26 for 8 days, into January.
UPDATE holiday SET duration_days = 2 WHERE name = 'Thanksgiving';
INSERT INTO holiday (organization_id, name, kind, rule_type, month, day_of_month, duration_days)
SELECT id, 'Winter break', 'company', 'fixed_date', 12, 26, 8 FROM organization;

INSERT INTO expect
SELECT 'thanksgiving span 2026', upper(holiday_span(h, 2026)) - 1, date '2026-11-27'
  FROM holiday h WHERE name = 'Thanksgiving'
UNION ALL
SELECT 'winter break last day 2026', max(holiday_date), date '2027-01-02'
  FROM organization_holidays((SELECT id FROM organization), '2026-12-01', '2027-01-31')
 WHERE name = 'Winter break';

-- Two one-off rows with the same name got distinct, auto-set year ranges.
INSERT INTO expect
SELECT 'one_off years ' || lower(effective_years), one_off_date, make_date(lower(effective_years), 12, 24)
  FROM holiday WHERE rule_type = 'one_off';

-- Range query crosses the year boundary.
INSERT INTO expect
SELECT 'range new year 2022', holiday_date, date '2021-12-31'
  FROM organization_holidays((SELECT id FROM organization), '2021-12-01', '2021-12-31')
 WHERE name = 'New Year''s Day';

DO $$
DECLARE
    bad text;
    org uuid := (SELECT id FROM organization);
BEGIN
    SELECT string_agg(format('%s: got %s, want %s', label, got, want), E'\n')
      INTO bad FROM expect WHERE got IS DISTINCT FROM want;
    IF bad IS NOT NULL THEN RAISE EXCEPTION E'date checks failed:\n%', bad; END IF;

    IF NOT is_working_day(org, '2026-11-25') THEN RAISE EXCEPTION 'Wed before Thanksgiving should be a working day'; END IF;
    IF is_working_day(org, '2026-11-26')     THEN RAISE EXCEPTION 'Thanksgiving should not be a working day'; END IF;
    IF is_working_day(org, '2026-11-27')     THEN RAISE EXCEPTION 'Day after Thanksgiving should not be a working day'; END IF;
    IF is_working_day(org, '2026-11-28')     THEN RAISE EXCEPTION 'Saturday should not be a working day'; END IF;
    IF is_working_day(org, '2026-01-02')     THEN RAISE EXCEPTION 'Jan 2 is in the 2025 winter break'; END IF;
    IF NOT is_working_day(org, '2026-01-05') THEN RAISE EXCEPTION 'Jan 5 should be a working day'; END IF;
    -- 8 single-day rows + Thanksgiving x2 + winter break 2026 (Dec 26-31) x6 + 2025 break spill-over (Jan 1-2) x2
    IF (SELECT count(*) FROM organization_holidays(org, '2026-01-01', '2026-12-31')) <> 18 THEN
        RAISE EXCEPTION 'expected 18 holiday days in 2026, got %', (SELECT count(*) FROM organization_holidays(org, '2026-01-01', '2026-12-31'));
    END IF;

    -- Constraint checks: each statement must fail.
    BEGIN
        INSERT INTO holiday (organization_id, name, kind, rule_type, month, day_of_month)
        VALUES (org, 'Bad', 'company', 'fixed_date', 4, 31);
        RAISE EXCEPTION 'April 31 was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO holiday (organization_id, name, kind, rule_type, month, day_of_month)
        VALUES (org, 'Bad', 'company', 'fixed_date', 2, 30);
        RAISE EXCEPTION 'February 30 was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO holiday (organization_id, name, kind, rule_type, month, day_of_month, duration_days, observance)
        VALUES (org, 'Bad', 'company', 'fixed_date', 7, 4, 2, 'nearest_weekday');
        RAISE EXCEPTION 'observance on a multi-day holiday was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO holiday (organization_id, name, kind, rule_type, month, weekday)
        VALUES (org, 'Bad', 'company', 'nth_weekday', 4, 'monday');
        RAISE EXCEPTION 'nth_weekday without ordinal was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO holiday (organization_id, name, kind, rule_type, month, day_of_month)
        VALUES (org, 'Christmas Day', 'government', 'fixed_date', 12, 25);
        RAISE EXCEPTION 'duplicate holiday name with overlapping years was accepted';
    EXCEPTION WHEN exclusion_violation OR unique_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO organization (name, time_zone, workday_start, workday_end)
        VALUES ('Bad TZ', 'Mars/Olympus', '09:00', '17:00');
        RAISE EXCEPTION 'invalid time zone was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO organization (name, time_zone, workday_start, workday_end, working_days)
        VALUES ('Bad days', 'UTC', '09:00', '17:00', '{monday,monday}');
        RAISE EXCEPTION 'duplicate working days were accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO organization (name, time_zone, workday_start, workday_end)
        VALUES ('Bad hours', 'UTC', '17:00', '09:00');
        RAISE EXCEPTION 'end before start was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    RAISE NOTICE 'all holiday tests passed';
END;
$$;

ROLLBACK;
