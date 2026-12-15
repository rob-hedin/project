-- 005_projects.sql
-- Projects and who can access them.
--
-- Every project belongs to an organization and has a human-friendly short
-- name (e.g. WEB_REDESIGN) next to its uuid. Access is granted per user
-- through project_member with one of four roles.
--
-- Rules enforced here:
--   * the user who creates a project (created_by) becomes its owner automatically;
--   * a project always has at least one owner. Removing or demoting the last
--     owner, including by deleting that user, fails at commit. Add the new
--     owner first, or do both changes in one transaction.

-------------------------------------------------------------------------------
-- Types
-------------------------------------------------------------------------------

-- Declared from least to most privileged, so roles compare naturally:
-- role >= 'read_write' means "can edit".
CREATE TYPE project_role AS ENUM ('read_only', 'read_write', 'administrator', 'owner');
COMMENT ON TYPE project_role IS 'Access level on a project, ordered least to most privileged.';

CREATE DOMAIN project_short_name AS text
    CHECK (VALUE ~ '^[A-Z0-9_]{1,20}$');
COMMENT ON DOMAIN project_short_name IS 'Human-friendly project key: 1..20 of A-Z, 0-9 and _.';

CREATE DOMAIN description_text AS text
    CHECK (VALUE = btrim(VALUE) AND char_length(VALUE) BETWEEN 1 AND 10000);
COMMENT ON DOMAIN description_text IS 'Free-form description: 1..10000 chars, no leading/trailing whitespace. Use NULL for none.';

-------------------------------------------------------------------------------
-- Tables
-------------------------------------------------------------------------------

CREATE TABLE project (
    id               uuid               PRIMARY KEY DEFAULT uuidv7(),
    organization_id  uuid               NOT NULL REFERENCES organization (id) ON DELETE CASCADE,
    short_name       project_short_name NOT NULL,
    name             label_text         NOT NULL,
    description      description_text,
    -- Required on insert (see project_add_creator_as_owner); NULL later only if that user is deleted.
    created_by       uuid,
    created_at       timestamptz        NOT NULL DEFAULT now(),
    updated_at       timestamptz        NOT NULL DEFAULT now(),

    CONSTRAINT project_org_short_name_key UNIQUE (organization_id, short_name),
    CONSTRAINT project_org_id_key UNIQUE (organization_id, id),
    CONSTRAINT project_created_by_fkey FOREIGN KEY (organization_id, created_by)
        REFERENCES app_user (organization_id, id) ON DELETE SET NULL (created_by)
);

COMMENT ON TABLE  project IS 'A project within an organization.';
COMMENT ON COLUMN project.short_name  IS 'Human-friendly key, e.g. WEB_REDESIGN. Unique within the organization.';
COMMENT ON COLUMN project.description IS 'Optional free-form description.';
COMMENT ON COLUMN project.created_by  IS 'User who created the project; made its first owner. Same organization. NULL once that user is deleted.';

CREATE TRIGGER project_set_updated_at
    BEFORE UPDATE ON project
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE project_member (
    project_id       uuid         NOT NULL,
    user_id          uuid         NOT NULL,
    organization_id  uuid         NOT NULL,
    role             project_role NOT NULL,
    created_at       timestamptz  NOT NULL DEFAULT now(),
    updated_at       timestamptz  NOT NULL DEFAULT now(),

    PRIMARY KEY (project_id, user_id),
    -- Composite keys keep the user and the project in the same organization.
    CONSTRAINT project_member_project_fkey FOREIGN KEY (organization_id, project_id)
        REFERENCES project (organization_id, id) ON DELETE CASCADE,
    CONSTRAINT project_member_user_fkey FOREIGN KEY (organization_id, user_id)
        REFERENCES app_user (organization_id, id) ON DELETE CASCADE
);

CREATE INDEX project_member_user_idx ON project_member (user_id);
CREATE INDEX project_member_owner_idx ON project_member (project_id) WHERE role = 'owner';

COMMENT ON TABLE  project_member IS 'Grants a user a role on a project. At most one role per user per project.';
COMMENT ON COLUMN project_member.organization_id IS 'Copied from the project; lets foreign keys require the user to be in the same organization.';
COMMENT ON COLUMN project_member.role IS 'owner, administrator, read_write or read_only. Every project keeps at least one owner.';

CREATE TRIGGER project_member_set_updated_at
    BEFORE UPDATE ON project_member
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-------------------------------------------------------------------------------
-- Creator becomes owner
-------------------------------------------------------------------------------

CREATE FUNCTION project_add_creator_as_owner()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.created_by IS NULL THEN
        RAISE EXCEPTION 'project % must have created_by set', NEW.short_name
            USING ERRCODE = 'not_null_violation';
    END IF;
    INSERT INTO project_member (project_id, user_id, organization_id, role)
    VALUES (NEW.id, NEW.created_by, NEW.organization_id, 'owner');
    RETURN NULL;
END;
$$;

CREATE TRIGGER project_add_creator_as_owner
    AFTER INSERT ON project
    FOR EACH ROW EXECUTE FUNCTION project_add_creator_as_owner();

-------------------------------------------------------------------------------
-- At least one owner
-------------------------------------------------------------------------------

-- Deferred to commit so ownership can be handed over in any order within a
-- transaction. The project row is locked first, so two transactions that
-- each remove a different owner can't both succeed.
CREATE FUNCTION project_require_owner()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    pid   uuid;
    short text;
BEGIN
    IF TG_TABLE_NAME = 'project' THEN
        pid := NEW.id;
    ELSE
        pid := OLD.project_id;
    END IF;

    SELECT short_name INTO short FROM project WHERE id = pid FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RETURN NULL;  -- project was deleted; its members went with it
    END IF;

    IF NOT EXISTS (SELECT 1 FROM project_member WHERE project_id = pid AND role = 'owner') THEN
        RAISE EXCEPTION 'project % must have at least one owner', short
            USING ERRCODE = 'integrity_constraint_violation',
                  HINT = 'Make another member owner before removing or demoting the last one.';
    END IF;
    RETURN NULL;
END;
$$;
COMMENT ON FUNCTION project_require_owner() IS
    'Deferred constraint trigger: raises if a still-existing project ends the transaction with no owner.';

CREATE CONSTRAINT TRIGGER project_member_require_owner
    AFTER UPDATE OR DELETE ON project_member
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW
    WHEN (OLD.role = 'owner')
    EXECUTE FUNCTION project_require_owner();

CREATE CONSTRAINT TRIGGER project_require_owner
    AFTER INSERT ON project
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW
    EXECUTE FUNCTION project_require_owner();

-------------------------------------------------------------------------------
-- Lookup
-------------------------------------------------------------------------------

CREATE FUNCTION project_role_of(p_project_id uuid, p_user_id uuid)
RETURNS project_role
LANGUAGE sql STABLE PARALLEL SAFE
RETURN (SELECT role FROM project_member WHERE project_id = p_project_id AND user_id = p_user_id);
COMMENT ON FUNCTION project_role_of(uuid, uuid) IS
    'The user''s role on the project, or NULL if they have no access. Compare with >=, e.g. >= ''read_write''.';
