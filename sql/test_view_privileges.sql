/* =====================================================================
   Test script: view privilege preservation
   Run in a DEV database only, as a superuser, in ONE session
   (it uses temp tables). Execute section by section and read the
   expected result in each comment.
   Prerequisite: view_privilege_automation.sql installed.
   ===================================================================== */

/* ---------- 0. Clean slate (safe to re-run) ---------- */
DROP SCHEMA IF EXISTS test_vp CASCADE;
DROP GROUP test_vp_grp;     -- ignore "does not exist" errors on first run
DROP ROLE  test_vp_role;
DROP USER  IF EXISTS test_vp_user1;
DROP USER  IF EXISTS test_vp_user2;
DROP USER  IF EXISTS test_vp_user3;

/* ---------- 1. Fixtures ---------- */
CREATE SCHEMA test_vp;
CREATE TABLE test_vp.t (id INT, name VARCHAR(50), secret VARCHAR(50));
INSERT INTO test_vp.t VALUES (1, 'alice', 's1'), (2, 'bob', 's2');

CREATE USER test_vp_user1 PASSWORD DISABLE;
CREATE USER test_vp_user2 PASSWORD DISABLE;
CREATE USER test_vp_user3 PASSWORD DISABLE;
CREATE GROUP test_vp_grp WITH USER test_vp_user2;
CREATE ROLE test_vp_role;

GRANT USAGE ON SCHEMA test_vp TO test_vp_user1, test_vp_user2, test_vp_user3, GROUP test_vp_grp, ROLE test_vp_role;
GRANT SELECT ON test_vp.t TO test_vp_user1, test_vp_user3, GROUP test_vp_grp, ROLE test_vp_role;

CREATE VIEW test_vp.v1 AS SELECT id, name, secret FROM test_vp.t;

GRANT SELECT ON test_vp.v1 TO test_vp_user1;                            -- user
GRANT SELECT ON test_vp.v1 TO GROUP test_vp_grp;                        -- group
GRANT SELECT ON test_vp.v1 TO ROLE test_vp_role;                        -- role
GRANT SELECT ON test_vp.v1 TO test_vp_user3 WITH GRANT OPTION;          -- grant option
GRANT SELECT (id, name) ON test_vp.v1 TO test_vp_user2;                 -- column level

/* ---------- 2. Record the "before" state ---------- */
CREATE TEMP TABLE before_obj AS
SELECT identity_name, identity_type, privilege_type, admin_option
FROM svv_relation_privileges
WHERE namespace_name = 'test_vp' AND relation_name = 'v1';

CREATE TEMP TABLE before_col AS
SELECT column_name, identity_name, identity_type, privilege_type
FROM svv_column_privileges
WHERE namespace_name = 'test_vp' AND relation_name = 'v1';

SELECT COUNT(*) AS before_obj_rows FROM before_obj;   -- expect >= 4 (the 4 object grants; owner rows may add more)
SELECT COUNT(*) AS before_col_rows FROM before_col;   -- expect >= 2 (id, name for user2)

/* ---------- 3. TEST A: happy path (new definition adds a column) ---------- */
CALL admin_utils.sp_safe_recreate_view(
    'test_vp', 'v1',
    'CREATE VIEW test_vp.v1 AS SELECT id, name, secret, id * 2 AS id_x2 FROM test_vp.t'
);

-- Both queries must return ZERO rows (grants identical before and after)
SELECT * FROM before_obj
EXCEPT
SELECT identity_name, identity_type, privilege_type, admin_option
FROM svv_relation_privileges WHERE namespace_name = 'test_vp' AND relation_name = 'v1';

SELECT * FROM before_col
EXCEPT
SELECT column_name, identity_name, identity_type, privilege_type
FROM svv_column_privileges WHERE namespace_name = 'test_vp' AND relation_name = 'v1';

-- Snapshot history: expect one row, status RESTORED
SELECT batch_id, status, captured_at, restored_at
FROM admin_utils.view_privilege_batch
WHERE namespace_name = 'test_vp' AND relation_name = 'v1';

-- Behavioural check: user1 can read, user2 only sees id/name
SET SESSION AUTHORIZATION test_vp_user1;
SELECT id, name, secret, id_x2 FROM test_vp.v1;       -- expect 2 rows
RESET SESSION AUTHORIZATION;

SET SESSION AUTHORIZATION test_vp_user2;
SELECT id, name FROM test_vp.v1;                      -- expect 2 rows
-- SELECT secret FROM test_vp.v1;                     -- expect permission denied (run manually)
RESET SESSION AUTHORIZATION;

/* ---------- 4. TEST B: bad DDL rolls everything back ---------- */
-- Expect an ERROR from the next statement (column does not exist)
CALL admin_utils.sp_safe_recreate_view(
    'test_vp', 'v1',
    'CREATE VIEW test_vp.v1 AS SELECT no_such_column FROM test_vp.t'
);

-- The original view must still exist with all grants (expect 4+ rows) ...
SELECT COUNT(*) AS grants_still_there
FROM svv_relation_privileges WHERE namespace_name = 'test_vp' AND relation_name = 'v1';
-- ... and no dangling snapshot in CAPTURED state (expect 0 rows)
SELECT * FROM admin_utils.view_privilege_batch
WHERE namespace_name = 'test_vp' AND relation_name = 'v1' AND status = 'CAPTURED';

/* ---------- 5. TEST C: dependent view blocks the drop and rolls back ---------- */
CREATE VIEW test_vp.v2 AS SELECT id FROM test_vp.v1;
-- Expect an ERROR (v2 depends on v1)
CALL admin_utils.sp_safe_recreate_view(
    'test_vp', 'v1',
    'CREATE VIEW test_vp.v1 AS SELECT id, name, secret FROM test_vp.t'
);
SELECT COUNT(*) AS grants_still_there FROM svv_relation_privileges
WHERE namespace_name = 'test_vp' AND relation_name = 'v1';       -- expect unchanged

/* ---------- 6. TEST D: three-step pattern and re-run safety ---------- */
DROP VIEW test_vp.v2;
CALL admin_utils.sp_backup_view_privileges('test_vp', 'v1');
CALL admin_utils.sp_backup_view_privileges('test_vp', 'v1');     -- second call supersedes the first
SELECT batch_id, status FROM admin_utils.view_privilege_batch
WHERE namespace_name = 'test_vp' AND relation_name = 'v1' ORDER BY captured_at;
-- expect: older rows RESTORED/SUPERSEDED, exactly one CAPTURED

DROP VIEW test_vp.v1;
CREATE VIEW test_vp.v1 AS SELECT id, name, secret FROM test_vp.t;
SELECT COUNT(*) AS grants_after_drop FROM svv_relation_privileges
WHERE namespace_name = 'test_vp' AND relation_name = 'v1' AND identity_name LIKE 'test_vp_%';   -- expect 0

CALL admin_utils.sp_restore_view_privileges('test_vp', 'v1');
SELECT COUNT(*) AS grants_after_restore FROM svv_relation_privileges
WHERE namespace_name = 'test_vp' AND relation_name = 'v1' AND identity_name LIKE 'test_vp_%';  -- expect 4

-- Restoring twice must fail cleanly: expect ERROR "No un-restored privilege snapshot"
CALL admin_utils.sp_restore_view_privileges('test_vp', 'v1');

/* ---------- 7. TEST E: deploy procedure (create vs recreate) ---------- */
-- Requires V002 (deploy_views.sql procedure section) installed
CALL admin_utils.sp_deploy_view('test_vp', 'v3', 'CREATE VIEW test_vp.v3 AS SELECT id FROM test_vp.t');   -- CREATED
CALL admin_utils.sp_deploy_view('test_vp', 'v3', 'CREATE VIEW test_vp.v3 AS SELECT id, name FROM test_vp.t'); -- RECREATED
SELECT namespace_name, relation_name, action, grants_before, grants_after
FROM admin_utils.view_deploy_log WHERE namespace_name = 'test_vp' ORDER BY deployed_at;

/* ---------- 8. Cleanup ---------- */
DROP SCHEMA test_vp CASCADE;
DROP GROUP test_vp_grp;
DROP ROLE  test_vp_role;
DROP USER  test_vp_user1;
DROP USER  test_vp_user2;
DROP USER  test_vp_user3;
DELETE FROM admin_utils.view_privilege_backup        WHERE namespace_name = 'test_vp';
DELETE FROM admin_utils.view_column_privilege_backup WHERE namespace_name = 'test_vp';
DELETE FROM admin_utils.view_privilege_batch         WHERE namespace_name = 'test_vp';
DELETE FROM admin_utils.view_deploy_log              WHERE namespace_name = 'test_vp';
