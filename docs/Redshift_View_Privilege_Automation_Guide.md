---
title: "Redshift View Privilege Automation: Development and Testing Guide"
---

# 1. Purpose

In Amazon Redshift, dropping and recreating a view removes every privilege granted on it. After each view change someone has to re-grant access by hand, and missed grants turn into repeat support tickets.

This project automates a **Snapshot, Recreate, Restore** pattern and wraps it in a GitHub Actions CI/CD pipeline, so a view change keeps its access control without manual steps.

# 2. Repository contents

| Path | What it is |
|---|---|
| `sql/view_privilege_automation.sql` | Metadata tables, backup procedure, restore procedure and the one-call wrapper `sp_safe_recreate_view` |
| `sql/deploy_views.sql` | Deployment log table, `sp_deploy_view` (create if new, recreate if existing) and example calls |
| `sql/test_view_privileges.sql` | Manual test script with expected results |
| `redshift-cicd/` | CI/CD project: GitHub Actions workflow, Python runner, versioned migrations, view files |
| `docs/` | This guide |

# 3. How it works

1. **Capture.** `sp_backup_view_privileges(schema, view)` reads object-level grants from `svv_relation_privileges` and column-level grants from `svv_column_privileges`. It writes them to backup tables under a new `batch_id` and records the view owner. An earlier un-restored snapshot of the same view is marked `SUPERSEDED`.
2. **Recreate.** The view is dropped and created again from the new DDL.
3. **Restore.** `sp_restore_view_privileges(schema, view)` takes the latest `CAPTURED` snapshot, restores the owner if it changed, rebuilds each `GRANT` with quoted identifiers, runs it, and marks the snapshot `RESTORED`.
4. **Wrapper.** `sp_safe_recreate_view(schema, view, ddl)` runs all three steps in one call. It is atomic: if the drop, the create or any grant fails, everything rolls back and the old view and its grants stay in place.
5. **Deploy.** `sp_deploy_view(schema, view, ddl)` creates the view if it does not exist, otherwise calls the wrapper. It logs the grant count before and after and warns if they differ.

Design decisions:

- Snapshots live in tables, so a restore still works when a pipeline run is split across tasks.
- Backup rows are never deleted. The tables double as an audit trail.
- `WITH GRANT OPTION` is applied only to users and roles, because Redshift does not allow it for groups or PUBLIC.
- `svv_relation_privileges` is used for discovery. AWS recommends `SHOW GRANTS` as the forward-compatible option. Check its output columns on your cluster before switching.

# 4. Prerequisites

- An Amazon Redshift cluster or serverless workgroup for **development**, separate from production.
- A database user that is a superuser or owns the views. Procedures run as the caller (SECURITY INVOKER) and need the right to `GRANT` on the view.
- A SQL client (Redshift query editor v2, DBeaver or `psql`) that keeps one session open. The test script uses temp tables.
- For CI/CD: a GitHub repository, AWS permissions to create an IAM role, Python 3.12 and `pip` locally.

# 5. Developing the SQL

## 5.1 Set up a dev database

1. Create a dev database or schema. Never develop against production.
2. Connect as a superuser.
3. Run `sql/view_privilege_automation.sql` in full. It is safe to re-run (`CREATE ... IF NOT EXISTS`, `CREATE OR REPLACE`).
4. Run the procedure section of `sql/deploy_views.sql` (the log table and `sp_deploy_view`). Skip the example `CALL`s at the bottom unless you have matching schemas.
5. Confirm the objects exist:

```sql
SELECT proname FROM pg_proc_info
WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'admin_utils');

SELECT tablename FROM pg_tables WHERE schemaname = 'admin_utils';
```

## 5.2 Conventions

- Use lower-case snake_case names for schemas and views. The CI runner enforces this.
- Pass DDL to procedures as a normal quoted string and **double every single quote** inside it (`DATE_TRUNC(''day'', ts)`). The CI runner does this escaping for you.
- A view file holds exactly one `CREATE VIEW` statement.
- A view that selects from another view must be deployed after it. `DROP VIEW` fails when dependents exist.
- Do not edit a migration after it has been applied. Add a new `V###` file.

## 5.3 Making a change to a view manually

```sql
CALL admin_utils.sp_safe_recreate_view(
    'analytics', 'vw_customer_orders',
    'CREATE VIEW analytics.vw_customer_orders AS
     SELECT order_id, customer_id, order_ts, amount FROM sales.orders'
);
```

If the change keeps the same columns and types, `CREATE OR REPLACE VIEW` keeps grants without any of this.

## 5.4 Changing the procedures themselves

1. Edit the SQL in a dev database first.
2. In the CI/CD project, never change an applied migration. Add `migrations/V003__describe_change.sql` with `CREATE OR REPLACE PROCEDURE` and the table `ALTER` statements.
3. Run the full test script (section 6) before opening a pull request.

# 6. Testing

Test in dev, as a superuser, in one session. `sql/test_view_privileges.sql` builds its own fixtures and cleans up at the end. Run it section by section and compare with the expected result written in each comment.

| Test | What it proves | Expected result |
|---|---|---|
| Setup | User, group, role, grant-option and column-level grants exist on a view | Before-state captured in temp tables |
| A. Happy path | Recreate with a changed definition keeps all grants | Both `EXCEPT` queries return 0 rows. Snapshot status `RESTORED`. A user can read the view and a column-restricted user cannot read `secret` |
| B. Bad DDL | A failing `CREATE VIEW` rolls everything back | The call raises an error. The original view and grants are still there. No snapshot is left in `CAPTURED` |
| C. Dependent view | `DROP VIEW` blocked by a dependent view does not lose grants | The call raises an error. Grants are unchanged |
| D. Three-step pattern | Backup, manual drop and create, restore. A second backup supersedes the first. A second restore fails cleanly | Grants are 0 right after the drop and 4 after the restore. Exactly one `CAPTURED` row after two backups. Second restore raises "No un-restored privilege snapshot" |
| E. Deploy procedure | `sp_deploy_view` creates when missing and recreates when present | `view_deploy_log` shows `CREATED` then `RECREATED` |

Also test these in your own environment, because they depend on your setup:

- **Ownership.** Recreate a view as a different superuser than the original owner. Confirm the owner is restored.
- **Late-binding views** (`WITH NO SCHEMA BINDING`). Confirm backup and restore work.
- **Case-sensitive identifiers**, if `enable_case_sensitive_identifier` is on.
- **Volume.** A view with hundreds of grants. Check run time and the 4000-character limit on each generated `GRANT`.
- **PUBLIC grants** at object and column level.

Before relying on this in production, check that `INSERT INTO ... SELECT FROM svv_relation_privileges` works on your cluster. It was not run against a live cluster when this guide was written.

# 7. CI/CD with GitHub Actions

## 7.1 Pipeline

| Event | Jobs |
|---|---|
| Pull request | `validate`: manifest and file checks (`deploy.py --check`) and `sqlfluff` lint of `views/` |
| Merge to `main` | `validate`, then `deploy-staging` (plan, then apply), then `deploy-production` after manual approval |

## 7.2 Project layout

```
redshift-cicd/
  .github/workflows/redshift-deploy.yml
  scripts/deploy.py, requirements.txt
  migrations/V001__view_privilege_automation.sql
  migrations/V002__deploy_view_procedure.sql
  views/order.txt
  views/<schema>/<view>.sql
  .sqlfluff
```

`deploy.py` keeps state in `admin_utils.schema_migrations`. Versioned migrations run once and are checksum-locked. View files run again whenever their content changes. Each deployment and its tracking row run in one transaction through the Redshift Data API.

## 7.3 One-time setup

1. **IAM role per environment**, trusted by GitHub OIDC (`token.actions.githubusercontent.com`). Restrict the trust policy `sub` to `repo:<org>/<repo>:environment:<env>`. Permissions: `redshift-data:ExecuteStatement`, `BatchExecuteStatement`, `DescribeStatement`, `GetStatementResult`, and credential access (`redshift-serverless:GetCredentials`, `redshift:GetClusterCredentials`, or `secretsmanager:GetSecretValue`).
2. **Database user** behind the role: superuser or owner of the views.
3. **GitHub environments** `staging` and `production`. Add required reviewers to `production`.
4. **Environment variables** in each: `AWS_ROLE_ARN`, `AWS_REGION`, `REDSHIFT_DATABASE`, `REDSHIFT_WORKGROUP` or `REDSHIFT_CLUSTER_ID`, and optionally `REDSHIFT_SECRET_ARN`.
5. **Branch protection** on `main`, requiring the `validate` check.

## 7.4 Working day to day

1. Create a branch.
2. Edit or add `views/<schema>/<view>.sql`. For a new view, add it to `views/order.txt` after its dependencies.
3. Run `python scripts/deploy.py --check` locally.
4. Open a pull request and wait for `validate` to pass.
5. Merge. Staging deploys automatically. Approve production when staging looks right.

Local commands:

```
pip install -r scripts/requirements.txt
python scripts/deploy.py --check    # offline validation
python scripts/deploy.py --plan     # connects, lists pending work
python scripts/deploy.py            # applies
```

`--plan` and the apply step need AWS credentials and the `REDSHIFT_*` environment variables.

## 7.5 Testing the pipeline itself

1. Point a test branch at a staging database that has no real data.
2. Merge a trivial view change. Confirm `view_deploy_log` has a `CREATED` row.
3. Add a grant on that view, change the view, merge again. Confirm `RECREATED`, and the grant count before and after are equal.
4. Introduce a syntax error in a view file. Confirm the deploy fails and the old view and grants are untouched.
5. Edit an already-applied migration. Confirm the runner refuses ("was modified").
6. Add a view file without listing it in `order.txt`. Confirm `validate` fails.

# 8. Operations

**Audit queries**

```sql
SELECT * FROM admin_utils.view_privilege_batch ORDER BY captured_at DESC LIMIT 50;
SELECT * FROM admin_utils.view_deploy_log ORDER BY deployed_at DESC LIMIT 50;
SELECT * FROM admin_utils.schema_migrations ORDER BY applied_at DESC;
```

**Snapshots stuck in `CAPTURED`.** In the three-step pattern a pipeline can fail between backup and restore. Find them with:

```sql
SELECT * FROM admin_utils.view_privilege_batch
WHERE status = 'CAPTURED' AND captured_at < DATEADD(hour, -1, GETDATE());
```

Recreate the view if it is missing, then call `sp_restore_view_privileges`.

**Rollback.** Put the previous version of the view file back in Git and merge. The grants are preserved the same way.

**Retention.** Backup tables grow with every deployment. Schedule a periodic delete of rows older than your audit window.

# 9. Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `permission denied` on `GRANT` or `DROP VIEW` | The calling user is neither superuser nor view owner |
| `cannot drop view ... other objects depend on it` | Dependent views exist. Deploy them in order, or recreate dependents first |
| `No un-restored privilege snapshot found` | Restore was already run, or no backup was taken |
| `syntax error` near a quote in a manual `CALL` | Single quotes inside the DDL were not doubled |
| Grant count warning after a recreate | Owner-implied privileges can change the count. Compare the `svv_relation_privileges` rows before and after |
| `Applied migration ... was modified` | An applied file was edited. Revert it and add a new `V###` file |
| Data API `AccessDenied` | The IAM role lacks a Data API or credentials permission, or the OIDC trust `sub` does not match the environment name |
| `views/order.txt and view files differ` | A view file is missing from the manifest, or the manifest lists a file that does not exist |

# 10. Security notes

- Use OIDC, not long-lived AWS keys, and scope each role to one environment.
- Give the deployment database user only what it needs. Superuser is the simplest choice and the broadest.
- Protect the `production` environment with required reviewers.
- The backup tables hold the access map of your warehouse. Restrict who can read `admin_utils`.
- Review the generated SQL if identity names can come from untrusted input. The procedures use `quote_ident`, and the runner escapes literals.
