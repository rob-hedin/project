-- 004_users.sql
-- People who can sign in. Each user belongs to one organization.
--
-- Passwords are never stored in plaintext: password_hash holds a bcrypt hash
-- (pgcrypto crypt() format). Hash in the database with hash_password(), or
-- have the application supply its own bcrypt hash; either way the domain
-- rejects anything that isn't a well-formed bcrypt string.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-------------------------------------------------------------------------------
-- Domains
-------------------------------------------------------------------------------

CREATE DOMAIN login_identifier AS text
    CHECK (char_length(VALUE) BETWEEN 3 AND 254 AND VALUE !~ '\s');
COMMENT ON DOMAIN login_identifier IS
    'Sign-in name (a username or an email address): 3..254 chars, no whitespace. Unique per organization, case-insensitively.';

CREATE DOMAIN password_hash AS text
    CHECK (VALUE ~ '^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$');
COMMENT ON DOMAIN password_hash IS 'bcrypt hash in modular crypt format ($2a$/$2b$/$2y$, cost, 53-char salt+hash).';

-------------------------------------------------------------------------------
-- Password helpers
-------------------------------------------------------------------------------

-- bcrypt only looks at the first 72 bytes, so longer passwords are rejected
-- instead of being silently truncated.
CREATE FUNCTION hash_password(plaintext text, cost int DEFAULT 12)
RETURNS password_hash
LANGUAGE plpgsql VOLATILE STRICT
SET search_path = public, pg_temp
AS $$
BEGIN
    IF char_length(plaintext) < 8 THEN
        RAISE EXCEPTION 'password must be at least 8 characters'
            USING ERRCODE = 'check_violation';
    END IF;
    IF octet_length(plaintext) > 72 THEN
        RAISE EXCEPTION 'password must be at most 72 bytes (bcrypt limit)'
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN crypt(plaintext, gen_salt('bf', cost));
END;
$$;
COMMENT ON FUNCTION hash_password(text, int) IS
    'bcrypt-hashes a plaintext password (8 chars .. 72 bytes) with a fresh salt. Default cost 12.';

CREATE FUNCTION password_matches(hash password_hash, plaintext text)
RETURNS boolean
LANGUAGE sql STABLE STRICT
SET search_path = public, pg_temp
RETURN crypt(plaintext, hash) = hash;
COMMENT ON FUNCTION password_matches(password_hash, text) IS 'True when plaintext matches the bcrypt hash.';

-------------------------------------------------------------------------------
-- Table
-------------------------------------------------------------------------------

-- "user" is a reserved word, hence app_user.
CREATE TABLE app_user (
    id               uuid             PRIMARY KEY DEFAULT uuidv7(),
    organization_id  uuid             NOT NULL REFERENCES organization (id) ON DELETE CASCADE,
    name             label_text       NOT NULL,
    login_id         login_identifier NOT NULL,
    password_hash    password_hash    NOT NULL,
    created_at       timestamptz      NOT NULL DEFAULT now(),
    updated_at       timestamptz      NOT NULL DEFAULT now(),

    -- Target for composite foreign keys that keep related rows in one organization.
    CONSTRAINT app_user_org_id_key UNIQUE (organization_id, id)
);

-- The organization is known at sign-in (inferred or chosen by the user), so
-- login ids only need to be unique within an organization, ignoring case.
CREATE UNIQUE INDEX app_user_org_login_id_key ON app_user (organization_id, lower(login_id));

COMMENT ON TABLE  app_user IS 'A person who can sign in. Belongs to one organization.';
COMMENT ON COLUMN app_user.name          IS 'Display name.';
COMMENT ON COLUMN app_user.login_id      IS 'Sign-in name, unique within the organization (case-insensitive). Case is kept as entered.';
COMMENT ON COLUMN app_user.password_hash IS 'bcrypt hash of the password; never the plaintext. Set with hash_password().';

CREATE TRIGGER app_user_set_updated_at
    BEFORE UPDATE ON app_user
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-------------------------------------------------------------------------------
-- Authentication
-------------------------------------------------------------------------------

-- Returns the user's id when org, login and password match, otherwise NULL.
-- Always runs one crypt() so an unknown login takes about as long as a wrong password.
CREATE FUNCTION authenticate_user(org_id uuid, login text, plaintext text)
RETURNS uuid
LANGUAGE plpgsql STABLE STRICT
SET search_path = public, pg_temp
AS $$
DECLARE
    u app_user;
BEGIN
    SELECT * INTO u FROM app_user WHERE organization_id = org_id AND lower(login_id) = lower(login);
    IF NOT FOUND THEN
        PERFORM crypt(plaintext, '$2b$12$' || repeat('.', 53));
        RETURN NULL;
    END IF;
    IF password_matches(u.password_hash, plaintext) THEN
        RETURN u.id;
    END IF;
    RETURN NULL;
END;
$$;
COMMENT ON FUNCTION authenticate_user(uuid, text, text) IS
    'Id of the user in the organization whose login_id (case-insensitive) and password match, or NULL.';
