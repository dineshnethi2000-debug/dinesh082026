/* =====================================================================
   Redshift: preserve view privileges across DROP / CREATE
   Pattern : Snapshot -> Drop/Recreate -> Restore
   Objects : admin_utils.view_privilege_batch          (one row per snapshot)
             admin_utils.view_privilege_backup         (object-level grants)
             admin_utils.view_column_privilege_backup  (column-level grants)
             admin_utils.sp_backup_view_privileges
             admin_utils.sp_restore_view_privileges
             admin_utils.sp_safe_recreate_view         (one-call wrapper)
   Run as  : superuser or the view owner (needs to GRANT on the view)
   ===================================================================== */


/* ---------------------------------------------------------------------
   1. Metadata schema and tables
   --------------------------------------------------------------------- */
CREATE SCHEMA IF NOT EXISTS admin_utils;

-- One row per snapshot. Status: CAPTURED -> RESTORED, or SUPERSEDED if a
-- newer snapshot of the same view was taken before this one was restored.
CREATE TABLE IF NOT EXISTS admin_utils.view_privilege_batch (
    batch_id        VARCHAR(64)   NOT NULL,
    namespace_name  VARCHAR(128)  NOT NULL,
    relation_name   VARCHAR(128)  NOT NULL,
    view_owner      VARCHAR(128),
    captured_by     VARCHAR(128)  DEFAULT current_user,
    captured_at     TIMESTAMP     DEFAULT GETDATE(),
    restored_at     TIMESTAMP,
    status          VARCHAR(16)   DEFAULT 'CAPTURED'
);

-- Object-level grants (SELECT / INSERT / UPDATE / DELETE ...)
CREATE TABLE IF NOT EXISTS admin_utils.view_privilege_backup (
    backup_id       BIGINT IDENTITY(1,1),
    batch_id        VARCHAR(64)   NOT NULL,
    namespace_name  VARCHAR(128),
    relation_name   VARCHAR(128),
    privilege_type  VARCHAR(32),
    identity_name   VARCHAR(128),
    identity_type   VARCHAR(32),   -- user / role / group / public
    admin_option    BOOLEAN,
    captured_at     TIMESTAMP DEFAULT GETDATE()
);

-- Column-level grants (SVV_RELATION_PRIVILEGES does not show these)
CREATE TABLE IF NOT EXISTS admin_utils.view_column_privilege_backup (
    backup_id       BIGINT IDENTITY(1,1),
    batch_id        VARCHAR(64)   NOT NULL,
    namespace_name  VARCHAR(128),
    relation_name   VARCHAR(128),
    column_name     VARCHAR(128),
    privilege_type  VARCHAR(32),
    identity_name   VARCHAR(128),
    identity_type   VARCHAR(32),
    captured_at     TIMESTAMP DEFAULT GETDATE()
);


/* ---------------------------------------------------------------------
   2. Capture procedure: run BEFORE dropping the view
   --------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE admin_utils.sp_backup_view_privileges(
    p_schema VARCHAR(128),
    p_view   VARCHAR(128)
)
AS $$
DECLARE
    v_batch_id VARCHAR(64);
    v_owner    VARCHAR(128);
    v_obj_cnt  INT;
    v_col_cnt  INT;
BEGIN
    -- the view must exist (also captures the owner)
    SELECT viewowner INTO v_owner
    FROM pg_views
    WHERE schemaname = p_schema
      AND viewname   = p_view;

    IF v_owner IS NULL THEN
        RAISE EXCEPTION 'View %.% does not exist - nothing to back up', p_schema, p_view;
    END IF;

    v_batch_id := TO_CHAR(SYSDATE, 'YYYYMMDDHH24MISSUS') || '_' || pg_backend_pid()::VARCHAR;

    -- re-runnable: any earlier un-restored snapshot of this view is superseded
    UPDATE admin_utils.view_privilege_batch
       SET status = 'SUPERSEDED'
     WHERE namespace_name = p_schema
       AND relation_name  = p_view
       AND status         = 'CAPTURED';

    INSERT INTO admin_utils.view_privilege_batch
        (batch_id, namespace_name, relation_name, view_owner)
    VALUES (v_batch_id, p_schema, p_view, v_owner);

    -- object-level privileges
    INSERT INTO admin_utils.view_privilege_backup
        (batch_id, namespace_name, relation_name, privilege_type,
         identity_name, identity_type, admin_option)
    SELECT v_batch_id, namespace_name, relation_name, privilege_type,
           identity_name, identity_type, admin_option
    FROM svv_relation_privileges
    WHERE namespace_name = p_schema
      AND relation_name  = p_view;

    GET DIAGNOSTICS v_obj_cnt = ROW_COUNT;

    -- column-level privileges
    INSERT INTO admin_utils.view_column_privilege_backup
        (batch_id, namespace_name, relation_name, column_name,
         privilege_type, identity_name, identity_type)
    SELECT v_batch_id, namespace_name, relation_name, column_name,
           privilege_type, identity_name, identity_type
    FROM svv_column_privileges
    WHERE namespace_name = p_schema
      AND relation_name  = p_view;

    GET DIAGNOSTICS v_col_cnt = ROW_COUNT;

    RAISE INFO 'Backed up % object-level and % column-level privileges for %.% (batch %)',
               v_obj_cnt, v_col_cnt, p_schema, p_view, v_batch_id;
END;
$$ LANGUAGE plpgsql;


/* ---------------------------------------------------------------------
   3. Restore procedure: run AFTER the view is recreated
   --------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE admin_utils.sp_restore_view_privileges(
    p_schema VARCHAR(128),
    p_view   VARCHAR(128)
)
AS $$
DECLARE
    rec              RECORD;
    v_batch_id       VARCHAR(64);
    v_saved_owner    VARCHAR(128);
    v_current_owner  VARCHAR(128);
    v_target         VARCHAR(300);
    v_identity       VARCHAR(300);
    v_sql            VARCHAR(4000);
    v_obj_cnt        INT := 0;
    v_col_cnt        INT := 0;
BEGIN
    -- latest un-restored snapshot for this view
    SELECT batch_id, view_owner
      INTO v_batch_id, v_saved_owner
    FROM admin_utils.view_privilege_batch
    WHERE namespace_name = p_schema
      AND relation_name  = p_view
      AND status         = 'CAPTURED'
    ORDER BY captured_at DESC
    LIMIT 1;

    IF v_batch_id IS NULL THEN
        RAISE EXCEPTION 'No un-restored privilege snapshot found for %.%', p_schema, p_view;
    END IF;

    SELECT viewowner INTO v_current_owner
    FROM pg_views
    WHERE schemaname = p_schema
      AND viewname   = p_view;

    IF v_current_owner IS NULL THEN
        RAISE EXCEPTION 'View %.% does not exist - recreate it before restoring', p_schema, p_view;
    END IF;

    v_target := quote_ident(p_schema) || '.' || quote_ident(p_view);

    -- ownership (a recreated view is owned by whoever ran CREATE VIEW)
    IF v_saved_owner IS NOT NULL AND v_saved_owner <> v_current_owner THEN
        EXECUTE 'ALTER TABLE ' || v_target || ' OWNER TO ' || quote_ident(v_saved_owner);
    END IF;

    -- object-level grants
    FOR rec IN
        SELECT privilege_type, identity_name, identity_type, admin_option
        FROM admin_utils.view_privilege_backup
        WHERE batch_id = v_batch_id
    LOOP
        v_identity := CASE rec.identity_type
                          WHEN 'group'  THEN 'GROUP ' || quote_ident(rec.identity_name)
                          WHEN 'role'   THEN 'ROLE '  || quote_ident(rec.identity_name)
                          WHEN 'public' THEN 'PUBLIC'
                          ELSE quote_ident(rec.identity_name)          -- user
                      END;

        v_sql := 'GRANT ' || rec.privilege_type || ' ON ' || v_target || ' TO ' || v_identity;

        -- WITH GRANT OPTION is only valid for users and roles
        IF rec.admin_option AND rec.identity_type IN ('user', 'role') THEN
            v_sql := v_sql || ' WITH GRANT OPTION';
        END IF;

        EXECUTE v_sql;
        v_obj_cnt := v_obj_cnt + 1;
    END LOOP;

    -- column-level grants
    FOR rec IN
        SELECT column_name, privilege_type, identity_name, identity_type
        FROM admin_utils.view_column_privilege_backup
        WHERE batch_id = v_batch_id
    LOOP
        v_identity := CASE rec.identity_type
                          WHEN 'group'  THEN 'GROUP ' || quote_ident(rec.identity_name)
                          WHEN 'role'   THEN 'ROLE '  || quote_ident(rec.identity_name)
                          WHEN 'public' THEN 'PUBLIC'
                          ELSE quote_ident(rec.identity_name)
                      END;

        v_sql := 'GRANT ' || rec.privilege_type || ' (' || quote_ident(rec.column_name) || ') ON '
                 || v_target || ' TO ' || v_identity;

        EXECUTE v_sql;
        v_col_cnt := v_col_cnt + 1;
    END LOOP;

    -- keep history instead of deleting
    UPDATE admin_utils.view_privilege_batch
       SET status = 'RESTORED', restored_at = GETDATE()
     WHERE batch_id = v_batch_id;

    RAISE INFO 'Restored % object-level and % column-level privileges on %.% (batch %)',
               v_obj_cnt, v_col_cnt, p_schema, p_view, v_batch_id;
END;
$$ LANGUAGE plpgsql;


/* ---------------------------------------------------------------------
   4. One-call wrapper: backup -> drop -> create -> restore
      Runs as one atomic unit: if DROP, CREATE or any GRANT fails, the
      whole call rolls back, so the old view and its grants stay intact.
   --------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE admin_utils.sp_safe_recreate_view(
    p_schema     VARCHAR(128),
    p_view       VARCHAR(128),
    p_create_ddl VARCHAR(65535)   -- full CREATE [OR REPLACE] VIEW ... statement
)
AS $$
DECLARE
    v_ddl_check VARCHAR(65535);
BEGIN
    -- light validation of the supplied DDL
    v_ddl_check := LOWER(LTRIM(p_create_ddl));
    IF v_ddl_check NOT LIKE 'create%view%' THEN
        RAISE EXCEPTION 'p_create_ddl must be a CREATE VIEW statement';
    END IF;
    -- a trailing semicolon is fine; anything after it is not
    IF RTRIM(v_ddl_check, '; ' || CHR(10) || CHR(13) || CHR(9)) LIKE '%;%' THEN
        RAISE EXCEPTION 'p_create_ddl must contain a single statement';
    END IF;

    CALL admin_utils.sp_backup_view_privileges(p_schema, p_view);

    EXECUTE 'DROP VIEW ' || quote_ident(p_schema) || '.' || quote_ident(p_view);
    EXECUTE p_create_ddl;

    CALL admin_utils.sp_restore_view_privileges(p_schema, p_view);
END;
$$ LANGUAGE plpgsql;


/* ---------------------------------------------------------------------
   5. Usage
   --------------------------------------------------------------------- */

-- 5a. Single call (recommended)
-- CALL admin_utils.sp_safe_recreate_view(
--     'analytics',
--     'vw_customer_orders',
--     'CREATE VIEW analytics.vw_customer_orders AS
--      SELECT o.order_id, o.customer_id, o.order_ts, o.amount
--      FROM   sales.orders o'      -- double any single quotes inside the DDL
-- );

-- 5b. Three steps (use when drop/create runs in a separate pipeline task)
-- CALL admin_utils.sp_backup_view_privileges('analytics', 'vw_customer_orders');
-- DROP VIEW analytics.vw_customer_orders;
-- CREATE VIEW analytics.vw_customer_orders AS SELECT ...;
-- CALL admin_utils.sp_restore_view_privileges('analytics', 'vw_customer_orders');


/* ---------------------------------------------------------------------
   6. Verification and audit queries
   --------------------------------------------------------------------- */

-- Current grants on the view (compare before vs after)
-- SELECT identity_name, identity_type, privilege_type, admin_option
-- FROM   svv_relation_privileges
-- WHERE  namespace_name = 'analytics' AND relation_name = 'vw_customer_orders'
-- ORDER  BY identity_type, identity_name, privilege_type;

-- Snapshot history / audit trail
-- SELECT * FROM admin_utils.view_privilege_batch
-- WHERE  namespace_name = 'analytics' AND relation_name = 'vw_customer_orders'
-- ORDER  BY captured_at DESC;

-- Snapshots captured but never restored (a drop/create that failed midway
-- in the three-step pattern)
-- SELECT * FROM admin_utils.view_privilege_batch
-- WHERE  status = 'CAPTURED' AND captured_at < DATEADD(hour, -1, GETDATE());
