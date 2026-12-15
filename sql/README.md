# Purpose
Stores SQL source files for creating a PostgreSQL 19 database

# Migrations
Numbered files (`NNN_description.sql`) are applied in order, each in its own transaction:

```sh
for f in sql/[0-9][0-9][0-9]_*.sql; do
  psql -v ON_ERROR_STOP=1 --single-transaction -d "$DB" -f "$f" || break
done
```

| File | Contents |
| --- | --- |
| `001_common_types.sql` | `btree_gist` extension, `weekday` enum, shared domains (`label_text`, `iana_time_zone`, `weekday_set`, ...), helper functions |
| `002_organization.sql` | `organization` (tenant): name, time zone, workday start/end, working days |
| `003_holidays.sql` | `holiday` recurrence rules per org, plus date resolvers |
| `004_users.sql` | `pgcrypto`, `app_user` (name, login id, bcrypt password hash), password helpers |
| `005_projects.sql` | `project` (short name, name, description), `project_member` with `project_role`, owner rules |

# Holidays
Each holiday is stored once as a rule, and its date is computed per year:

| `rule_type` | Columns used | Example |
| --- | --- | --- |
| `fixed_date` | `month`, `day_of_month` | Christmas: 12 / 25 |
| `nth_weekday` | `month`, `weekday`, `week_ordinal` (-1 = last) | Thanksgiving: 11, thursday, 4; Memorial Day: 5, monday, -1 |
| `easter_relative` | `easter_offset_days` | Good Friday: -2 |
| `one_off` | `one_off_date` | Company shutdown 2026-12-24 |

- `kind` is `government` or `company`.
- `duration_days` (default 1) makes a holiday span consecutive days starting on the rule's date, e.g. Thanksgiving + Friday (4th Thursday of November, 2 days) or a winter break (Dec 26, 6 days). A span can run into the next year.
- `fixed_date` rows must name a real day: 30-day months stop at 30 and February at 29. A Feb 29 holiday is skipped in non-leap years.
- `observance` shifts weekend dates to the day off: `nearest_weekday` (Sat to Fri, Sun to Mon, US federal) or `following_weekday` (Sat/Sun to Mon). Single-day holidays only.
- `effective_years` limits a recurring rule to a range of years, e.g. `[2021,)` for Juneteenth. It is set automatically for `one_off` rows.
- A name can repeat within an org as long as its year ranges don't overlap.

Useful functions:

- `holiday_actual_date(holiday, year)` / `holiday_observed_date(holiday, year)`: first day of the occurrence
- `holiday_span(holiday, year)`: all days off for the occurrence, as a `daterange`
- `organization_holidays(org_id, from_date, to_date)`: one row per day off in the range
- `is_working_day(org_id, date)`
- `easter_sunday(year)`, `nth_weekday_of_month(year, month, weekday, n)`

# Users
`app_user` (`user` is a reserved word) belongs to one organization.

- `login_id` is a username or email: 3 to 254 characters, no whitespace. It is unique within its organization, ignoring case. The organization is known at sign-in (inferred or chosen by the user).
- `password_hash` holds a bcrypt hash, never the plaintext. The domain rejects anything that isn't a bcrypt string.
- `hash_password(plaintext [, cost])` hashes with a fresh salt (cost 12 by default). Passwords must be 8 characters to 72 bytes (bcrypt ignores anything past 72 bytes, so longer ones are rejected rather than silently truncated).
- `authenticate_user(org_id, login, plaintext)` returns the user id, or NULL.

```sql
INSERT INTO app_user (organization_id, name, login_id, password_hash)
VALUES (:org, 'Alice', 'alice@example.com', hash_password('correct horse'));
```

# Projects and access
- `short_name` is the human-friendly key: 1 to 20 of `A-Z`, `0-9`, `_`. It is unique within an organization (two organizations can both have `WEB`).
- `description` is optional.
- `project_member` gives a user one `project_role` on a project: `owner`, `administrator`, `read_write` or `read_only`. Members must be in the project's organization.
- The enum is ordered least to most privileged, so `role >= 'read_write'` means "can edit". `project_role_of(project_id, user_id)` returns the role or NULL.
- Inserting a project requires `created_by`; that user is added as `owner` automatically.
- A project must always have at least one owner. Demoting, removing or deleting the last owner fails at commit. The check is deferred, so a handover can happen in either order within one transaction. Deleting the project itself is always allowed.
- Deleting the creator sets `created_by` to NULL (as long as another owner remains).

# Tests
Files in `sql/tests/` run smoke tests inside rolled-back transactions against a database with the migrations applied:

```sh
for t in sql/tests/*.sql; do psql -v ON_ERROR_STOP=1 -d "$DB" -f "$t"; done
```
