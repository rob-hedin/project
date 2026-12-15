-- Smoke tests for users, projects and project membership.
-- Run against a scratch database after applying the migrations:
--   psql -v ON_ERROR_STOP=1 -d scratch -f sql/tests/projects_test.sql
-- Each block runs in a transaction that is rolled back. The owner rule is
-- checked at commit, so those cases use SET CONSTRAINTS ... IMMEDIATE to
-- surface it inside the test.

BEGIN;

DO $$
DECLARE
    org    uuid;
    org2   uuid;
    alice  uuid;
    bob    uuid;
    carol  uuid;
    outsider uuid;
    proj   uuid;
    n      int;
    r      project_role;
BEGIN
    INSERT INTO organization (name, time_zone, workday_start, workday_end)
    VALUES ('Test Co', 'UTC', '09:00', '17:00') RETURNING id INTO org;
    INSERT INTO organization (name, time_zone, workday_start, workday_end)
    VALUES ('Other Co', 'UTC', '09:00', '17:00') RETURNING id INTO org2;

    INSERT INTO app_user (organization_id, name, login_id, password_hash)
    VALUES (org, 'Alice', 'alice@example.com', hash_password('correct horse', 4)) RETURNING id INTO alice;
    INSERT INTO app_user (organization_id, name, login_id, password_hash)
    VALUES (org, 'Bob', 'bob', hash_password('hunter2hunter2', 4)) RETURNING id INTO bob;
    INSERT INTO app_user (organization_id, name, login_id, password_hash)
    VALUES (org, 'Carol', 'carol', hash_password('carolcarol', 4)) RETURNING id INTO carol;
    INSERT INTO app_user (organization_id, name, login_id, password_hash)
    VALUES (org2, 'Olga', 'olga', hash_password('olgaolga', 4)) RETURNING id INTO outsider;

    ---------------------------------------------------------------- passwords
    ASSERT authenticate_user(org, 'ALICE@example.com', 'correct horse') = alice, 'login is case-insensitive';
    ASSERT authenticate_user(org, 'alice@example.com', 'wrong horse') IS NULL, 'wrong password rejected';
    ASSERT authenticate_user(org, 'nobody', 'whatever1') IS NULL, 'unknown login rejected';
    ASSERT (SELECT password_hash NOT LIKE '%correct horse%' FROM app_user WHERE id = alice), 'no plaintext stored';

    BEGIN
        PERFORM hash_password('short');
        RAISE EXCEPTION 'short password was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        PERFORM hash_password(repeat('x', 73));
        RAISE EXCEPTION 'password over 72 bytes was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO app_user (organization_id, name, login_id, password_hash)
        VALUES (org, 'Plain', 'plain', 'plaintext-password');
        RAISE EXCEPTION 'non-bcrypt password_hash was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    ASSERT authenticate_user(org2, 'alice@example.com', 'correct horse') IS NULL, 'login is scoped to its org';
    BEGIN
        INSERT INTO app_user (organization_id, name, login_id, password_hash)
        VALUES (org, 'Alice 2', 'Alice@Example.com', hash_password('whatever1', 4));
        RAISE EXCEPTION 'duplicate login id (different case, same org) was accepted';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    -- The same login id is fine in another organization.
    INSERT INTO app_user (organization_id, name, login_id, password_hash)
    VALUES (org2, 'Alice at Other', 'alice@example.com', hash_password('other pass', 4));
    ASSERT authenticate_user(org2, 'alice@example.com', 'other pass') IS NOT NULL, 'same login in other org works';
    BEGIN
        INSERT INTO app_user (organization_id, name, login_id, password_hash)
        VALUES (org, 'Space', 'has space', hash_password('whatever1', 4));
        RAISE EXCEPTION 'login id with whitespace was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    ---------------------------------------------------------------- projects
    INSERT INTO project (organization_id, short_name, name, description, created_by)
    VALUES (org, 'WEB_REDESIGN_2027', 'Website redesign', 'New marketing site.', alice)
    RETURNING id INTO proj;

    ASSERT project_role_of(proj, alice) = 'owner', 'creator is owner';
    ASSERT project_role_of(proj, bob) IS NULL, 'non-member has no role';
    SELECT count(*) INTO n FROM project_member WHERE project_id = proj;
    ASSERT n = 1, 'only the creator is a member at first';

    -- Same short name is fine in another org, not in the same one.
    INSERT INTO project (organization_id, short_name, name, created_by)
    VALUES (org2, 'WEB_REDESIGN_2027', 'Their redesign', outsider);
    BEGIN
        INSERT INTO project (organization_id, short_name, name, created_by)
        VALUES (org, 'WEB_REDESIGN_2027', 'Dup', bob);
        RAISE EXCEPTION 'duplicate short name in one org was accepted';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;

    -- Short name format.
    BEGIN
        INSERT INTO project (organization_id, short_name, name, created_by) VALUES (org, 'web', 'x', bob);
        RAISE EXCEPTION 'lowercase short name was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO project (organization_id, short_name, name, created_by) VALUES (org, 'A-B', 'x', bob);
        RAISE EXCEPTION 'hyphen in short name was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO project (organization_id, short_name, name, created_by) VALUES (org, repeat('A', 21), 'x', bob);
        RAISE EXCEPTION '21-char short name was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO project (organization_id, short_name, name, created_by) VALUES (org, '', 'x', bob);
        RAISE EXCEPTION 'empty short name was accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    INSERT INTO project (organization_id, short_name, name, created_by) VALUES (org, repeat('Z', 20), 'max len', bob);

    -- Creator is required, and must be in the same org.
    BEGIN
        INSERT INTO project (organization_id, short_name, name) VALUES (org, 'NO_CREATOR', 'x');
        RAISE EXCEPTION 'project without created_by was accepted';
    EXCEPTION WHEN not_null_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO project (organization_id, short_name, name, created_by) VALUES (org, 'CROSS_ORG', 'x', outsider);
        RAISE EXCEPTION 'creator from another org was accepted';
    EXCEPTION WHEN foreign_key_violation THEN NULL;
    END;

    ---------------------------------------------------------------- membership
    INSERT INTO project_member (project_id, user_id, organization_id, role)
    VALUES (proj, bob, org, 'read_write'), (proj, carol, org, 'read_only');
    ASSERT project_role_of(proj, bob) >= 'read_write', 'read_write can edit';
    ASSERT NOT project_role_of(proj, carol) >= 'read_write', 'read_only cannot edit';
    ASSERT 'owner'::project_role > 'administrator', 'owner outranks administrator';

    BEGIN
        INSERT INTO project_member (project_id, user_id, organization_id, role)
        VALUES (proj, outsider, org, 'read_only');
        RAISE EXCEPTION 'member from another org was accepted';
    EXCEPTION WHEN foreign_key_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO project_member (project_id, user_id, organization_id, role)
        VALUES (proj, bob, org, 'administrator');
        RAISE EXCEPTION 'second role for the same user was accepted';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;

    ---------------------------------------------------------------- last owner
    SET CONSTRAINTS ALL IMMEDIATE;

    BEGIN
        UPDATE project_member SET role = 'administrator' WHERE project_id = proj AND user_id = alice;
        RAISE EXCEPTION 'demoting the last owner was accepted';
    EXCEPTION WHEN integrity_constraint_violation THEN NULL;
    END;
    BEGIN
        DELETE FROM project_member WHERE project_id = proj AND user_id = alice;
        RAISE EXCEPTION 'removing the last owner was accepted';
    EXCEPTION WHEN integrity_constraint_violation THEN NULL;
    END;
    BEGIN
        DELETE FROM app_user WHERE id = alice;
        RAISE EXCEPTION 'deleting the last owner''s user was accepted';
    EXCEPTION WHEN integrity_constraint_violation THEN NULL;
    END;
    ASSERT project_role_of(proj, alice) = 'owner', 'failed attempts left alice as owner';

    -- With a second owner, the first can step down.
    UPDATE project_member SET role = 'owner' WHERE project_id = proj AND user_id = bob;
    UPDATE project_member SET role = 'administrator' WHERE project_id = proj AND user_id = alice;
    ASSERT project_role_of(proj, alice) = 'administrator', 'alice demoted once bob is owner';

    -- Deleting the creator nulls created_by and drops their memberships.
    DELETE FROM app_user WHERE id = alice;
    ASSERT (SELECT created_by IS NULL FROM project WHERE id = proj), 'created_by cleared when creator deleted';

    -- Deleting a whole project (and its owners) is fine.
    DELETE FROM project WHERE id = proj;
    SELECT count(*) INTO n FROM project_member WHERE project_id = proj;
    ASSERT n = 0, 'members removed with the project';

    -- Deleting an organization removes its users, projects and memberships.
    DELETE FROM organization WHERE id = org2;

    SET CONSTRAINTS ALL DEFERRED;

    RAISE NOTICE 'all project tests passed';
END;
$$;

ROLLBACK;

-- Deferred check: swapping owners in either order inside one transaction works.
BEGIN;
DO $$
DECLARE
    org uuid; a uuid; b uuid; proj uuid;
BEGIN
    INSERT INTO organization (name, time_zone, workday_start, workday_end)
    VALUES ('Swap Co', 'UTC', '09:00', '17:00') RETURNING id INTO org;
    INSERT INTO app_user (organization_id, name, login_id, password_hash)
    VALUES (org, 'A', 'swap_a', hash_password('aaaaaaaa', 4)) RETURNING id INTO a;
    INSERT INTO app_user (organization_id, name, login_id, password_hash)
    VALUES (org, 'B', 'swap_b', hash_password('bbbbbbbb', 4)) RETURNING id INTO b;
    INSERT INTO project (organization_id, short_name, name, created_by)
    VALUES (org, 'SWAP', 'Swap', a) RETURNING id INTO proj;
    -- Demote first, promote second: only valid because the check runs at commit.
    UPDATE project_member SET role = 'read_only' WHERE project_id = proj AND user_id = a;
    INSERT INTO project_member (project_id, user_id, organization_id, role) VALUES (proj, b, org, 'owner');
    SET CONSTRAINTS ALL IMMEDIATE;
    ASSERT project_role_of(proj, b) = 'owner';
    RAISE NOTICE 'deferred owner swap passed';
END;
$$;
ROLLBACK;
