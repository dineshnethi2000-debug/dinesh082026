-- =============================================================================
-- Redshift: preserve view privileges across DROP / CREATE
-- Pattern: snapshot -> drop/recreate -> restore
-- Run once as a superuser / schema admin. Review names before deploying.
-- =============================================================================

CREATE SCHEMA IF NOT EXISTS admin_utils;

-- -----------------------------------------------------------------------------
-- 1. Backup tables (history is kept: restored_at is stamped, rows are not deleted)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS admin_utils.view_privilege_backup (
    backup_id       BIGINT IDENTITY(1,1),
    namespace_name  VARCHAR(128),
    relation_name   VARCHAR(128),
    view_owner      VARCHAR(128),
    privilege_type  VARCHAR(32),
    identity_name   VARCHAR(128),
    identity_type   VARCHAR(32),      -- user / role / group / public
    admin_option    BOOLEAN,
    captured_at     TIMESTAMP DEFAULT GETDATE(),
    restored_at     TIMESTAMP
);

CREATE TABLE IF NOT EXISTS admin_utils.view_column_privilege_backup (
    backup_id       BIGINT IDENTITY(1,1),
    namespace_name  VARCHAR(128),
    relation_name   VARCHAR(128),
    column_name     VARCHAR(128),
    privilege_type  VARCHAR(32),
    identity_name   VARCHAR(128),
    identity_type   VARCHAR(32),
    captured_at     TIMESTAMP DEFAULT GETDATE(),
    restored_at     TIMESTAMP
);

-- -----------------------------------------------------------------------------
-- 2. Capture
--    Retry-safe: if the view no longer exists (a previous run dropped it and
--    failed), the existing un-restored snapshot is KEPT, not overwritten.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE admin_utils.sp_backup_view_privileges(
    p_schema VARCHAR(128),
    p_view   VARCHAR(128)
)
AS $$
DECLARE
    v_exists INT;
    v_owner  VARCHAR(128);
BEGIN
    SELECT COUNT(*) INTO v_exists
    FROM pg_views
    WHERE schemaname = p_schema AND viewname = p_view;

    IF v_exists = 0 THEN
        RAISE INFO 'View %.% not found; keeping any existing un-restored snapshot.', p_schema, p_view;
        RETURN;
    END IF;

    SELECT viewowner INTO v_owner
    FROM pg_views
    WHERE schemaname = p_schema AND viewname = p_view;

    -- discard stale, never-restored snapshots of this view; the live state wins
    DELETE FROM admin_utils.view_privilege_backup
     WHERE namespace_name = p_schema AND relation_name = p_view AND restored_at IS NULL;
    DELETE FROM admin_utils.view_column_privilege_backup
     WHERE namespace_name = p_schema AND relation_name = p_view AND restored_at IS NULL;

    -- object-level privileges
    INSERT INTO admin_utils.view_privilege_backup
        (namespace_name, relation_name, view_owner, privilege_type,
         identity_name, identity_type, admin_option)
    SELECT namespace_name, relation_name, v_owner, privilege_type,
           identity_name, identity_type, admin_option
    FROM svv_relation_privileges
    WHERE namespace_name = p_schema
      AND relation_name  = p_view;

    -- column-level privileges
    INSERT INTO admin_utils.view_column_privilege_backup
        (namespace_name, relation_name, column_name, privilege_type,
         identity_name, identity_type)
    SELECT namespace_name, relation_name, column_name, privilege_type,
           identity_name, identity_type
    FROM svv_column_privileges
    WHERE namespace_name = p_schema
      AND relation_name  = p_view;

    RAISE INFO 'Backed up privileges for %.%', p_schema, p_view;
END;
$$ LANGUAGE plpgsql;

-- -----------------------------------------------------------------------------
-- 3. Restore
--    Rebuilds GRANTs from the snapshot, with safely quoted identifiers.
--    WITH GRANT OPTION is only valid for users, so it is applied only there.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE admin_utils.sp_restore_view_privileges(
    p_schema VARCHAR(128),
    p_view   VARCHAR(128)
)
AS $$
DECLARE
    rec             RECORD;
    grant_sql       VARCHAR(4000);
    identity_clause VARCHAR(400);
    v_owner         VARCHAR(128);
    v_target        VARCHAR(300);
BEGIN
    v_target := quote_ident(p_schema) || '.' || quote_ident(p_view);

    -- ownership
    SELECT MAX(view_owner) INTO v_owner
    FROM admin_utils.view_privilege_backup
    WHERE namespace_name = p_schema AND relation_name = p_view AND restored_at IS NULL;

    IF v_owner IS NOT NULL THEN
        EXECUTE 'ALTER TABLE ' || v_target || ' OWNER TO ' || quote_ident(v_owner);
    END IF;

    -- object-level grants
    FOR rec IN
        SELECT privilege_type, identity_name, identity_type, admin_option
        FROM admin_utils.view_privilege_backup
        WHERE namespace_name = p_schema
          AND relation_name  = p_view
          AND restored_at IS NULL
    LOOP
        identity_clause := CASE rec.identity_type
                              WHEN 'group'  THEN 'GROUP ' || quote_ident(rec.identity_name)
                              WHEN 'role'   THEN 'ROLE '  || quote_ident(rec.identity_name)
                              WHEN 'public' THEN 'PUBLIC'
                              ELSE quote_ident(rec.identity_name)
                           END;

        grant_sql := 'GRANT ' || rec.privilege_type || ' ON ' || v_target ||
                     ' TO ' || identity_clause ||
                     CASE WHEN rec.admin_option AND rec.identity_type = 'user'
                          THEN ' WITH GRANT OPTION' ELSE '' END;
        EXECUTE grant_sql;
    END LOOP;

    -- column-level grants
    FOR rec IN
        SELECT column_name, privilege_type, identity_name, identity_type
        FROM admin_utils.view_column_privilege_backup
        WHERE namespace_name = p_schema
          AND relation_name  = p_view
          AND restored_at IS NULL
    LOOP
        identity_clause := CASE rec.identity_type
                              WHEN 'group'  THEN 'GROUP ' || quote_ident(rec.identity_name)
                              WHEN 'role'   THEN 'ROLE '  || quote_ident(rec.identity_name)
                              WHEN 'public' THEN 'PUBLIC'
                              ELSE quote_ident(rec.identity_name)
                           END;

        grant_sql := 'GRANT ' || rec.privilege_type || '(' || quote_ident(rec.column_name) || ')' ||
                     ' ON ' || v_target || ' TO ' || identity_clause;
        EXECUTE grant_sql;
    END LOOP;

    -- keep history: stamp instead of delete
    UPDATE admin_utils.view_privilege_backup
       SET restored_at = GETDATE()
     WHERE namespace_name = p_schema AND relation_name = p_view AND restored_at IS NULL;

    UPDATE admin_utils.view_column_privilege_backup
       SET restored_at = GETDATE()
     WHERE namespace_name = p_schema AND relation_name = p_view AND restored_at IS NULL;

    RAISE INFO 'Restored privileges for %.%', p_schema, p_view;
END;
$$ LANGUAGE plpgsql;

-- -----------------------------------------------------------------------------
-- 4. One-call wrapper: backup -> drop -> create -> restore
--    The procedure is atomic: if the new DDL fails, the DROP rolls back too,
--    so the original view and its grants remain untouched.
--    p_new_ddl must be a full CREATE [OR REPLACE] VIEW ... statement.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE admin_utils.sp_safe_recreate_view(
    p_schema  VARCHAR(128),
    p_view    VARCHAR(128),
    p_new_ddl VARCHAR(65535)
)
AS $$
BEGIN
    IF UPPER(LTRIM(p_new_ddl)) NOT LIKE 'CREATE %VIEW %' THEN
        RAISE EXCEPTION 'p_new_ddl must be a CREATE VIEW statement';
    END IF;

    CALL admin_utils.sp_backup_view_privileges(p_schema, p_view);

    EXECUTE 'DROP VIEW IF EXISTS ' || quote_ident(p_schema) || '.' || quote_ident(p_view);
    EXECUTE p_new_ddl;

    CALL admin_utils.sp_restore_view_privileges(p_schema, p_view);
END;
$$ LANGUAGE plpgsql;

-- -----------------------------------------------------------------------------
-- Usage
-- -----------------------------------------------------------------------------
-- Manual three-step:
--   CALL admin_utils.sp_backup_view_privileges('analytics', 'vw_customer_orders');
--   DROP VIEW analytics.vw_customer_orders;
--   CREATE VIEW analytics.vw_customer_orders AS SELECT ...;
--   CALL admin_utils.sp_restore_view_privileges('analytics', 'vw_customer_orders');
--
-- Single call:
--   CALL admin_utils.sp_safe_recreate_view(
--       'analytics', 'vw_customer_orders',
--       'CREATE VIEW analytics.vw_customer_orders AS SELECT order_id, customer_id FROM sales.orders'
--   );
--
-- Audit:
--   SELECT * FROM admin_utils.view_privilege_backup ORDER BY captured_at DESC;
