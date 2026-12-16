/* =====================================================================
   Redshift view deployment
   Prerequisite: view_privilege_automation.sql already installed
                 (admin_utils.sp_safe_recreate_view etc.)
   Run as      : superuser or the view owner
   Behaviour   : view missing -> CREATE
                 view exists  -> backup grants, DROP, CREATE, restore grants
   ===================================================================== */

-- Deployment log (successful deployments only: a failed call rolls back
-- everything, including its own log row, so check the client error output)
CREATE TABLE IF NOT EXISTS admin_utils.view_deploy_log (
    deploy_id       BIGINT IDENTITY(1,1),
    namespace_name  VARCHAR(128),
    relation_name   VARCHAR(128),
    action          VARCHAR(16),       -- CREATED / RECREATED
    grants_before   INT,
    grants_after    INT,
    deployed_by     VARCHAR(128) DEFAULT current_user,
    deployed_at     TIMESTAMP    DEFAULT GETDATE(),
    ddl_text        VARCHAR(65535)
);


CREATE OR REPLACE PROCEDURE admin_utils.sp_deploy_view(
    p_schema     VARCHAR(128),
    p_view       VARCHAR(128),
    p_create_ddl VARCHAR(65535)
)
AS $$
DECLARE
    v_exists  INT;
    v_before  INT := 0;
    v_after   INT := 0;
    v_action  VARCHAR(16);
BEGIN
    SELECT COUNT(*) INTO v_exists
    FROM pg_views
    WHERE schemaname = p_schema AND viewname = p_view;

    IF v_exists = 0 THEN
        EXECUTE p_create_ddl;
        v_action := 'CREATED';
    ELSE
        SELECT COUNT(*) INTO v_before
        FROM svv_relation_privileges
        WHERE namespace_name = p_schema AND relation_name = p_view;

        CALL admin_utils.sp_safe_recreate_view(p_schema, p_view, p_create_ddl);
        v_action := 'RECREATED';
    END IF;

    SELECT COUNT(*) INTO v_after
    FROM svv_relation_privileges
    WHERE namespace_name = p_schema AND relation_name = p_view;

    -- sanity check: warn (not fail) if the grant count changed
    IF v_action = 'RECREATED' AND v_before <> v_after THEN
        RAISE WARNING 'Grant count on %.% changed: before=%, after=%',
                      p_schema, p_view, v_before, v_after;
    END IF;

    INSERT INTO admin_utils.view_deploy_log
        (namespace_name, relation_name, action, grants_before, grants_after, ddl_text)
    VALUES (p_schema, p_view, v_action, v_before, v_after, p_create_ddl);

    RAISE INFO '% %.% (grants before=%, after=%)', v_action, p_schema, p_view, v_before, v_after;
END;
$$ LANGUAGE plpgsql;


/* ---------------------------------------------------------------------
   Deployments: replace the examples below with your own views.
   List dependencies first (a view that others select from must be
   deployed before the views that depend on it, and DROP fails if
   dependents exist).
   --------------------------------------------------------------------- */

CALL admin_utils.sp_deploy_view(
    'analytics',
    'vw_customer_orders',
    'CREATE VIEW analytics.vw_customer_orders AS
     SELECT o.order_id, o.customer_id, o.order_ts, o.amount
     FROM   sales.orders o'
);

CALL admin_utils.sp_deploy_view(
    'analytics',
    'vw_daily_sales',
    -- single quotes inside the DDL must be doubled
    'CREATE VIEW analytics.vw_daily_sales AS
     SELECT DATE_TRUNC(''day'', order_ts) AS sales_date,
            SUM(amount)                   AS total_amount
     FROM   analytics.vw_customer_orders
     GROUP  BY 1'
);


/* ---------------------------------------------------------------------
   Post-deployment checks
   --------------------------------------------------------------------- */
-- SELECT * FROM admin_utils.view_deploy_log ORDER BY deployed_at DESC LIMIT 20;
--
-- SELECT namespace_name, relation_name, identity_name, identity_type, privilege_type
-- FROM   svv_relation_privileges
-- WHERE  namespace_name = 'analytics'
-- ORDER  BY relation_name, identity_name;
