# Redshift CI/CD with GitHub Actions

Pull request: validate files and manifest, lint view SQL.
Merge to `main`: deploy to staging, then production (manual approval).

## Repo layout
- `migrations/V###__name.sql`: one-time changes (tables, procedures, grants). Never edit an applied file; add a new one.
- `views/<schema>/<view>.sql`: one `CREATE VIEW` per file. Edit the file and merge to redeploy. Grants are kept automatically.
- `views/order.txt`: deploy order, dependencies first.
- `scripts/deploy.py`: runner. State is in `admin_utils.schema_migrations`.

## One-time setup
1. Create an IAM role per environment trusted by GitHub OIDC
   (`token.actions.githubusercontent.com`, condition `sub` = `repo:<org>/<repo>:environment:<env>`).
   Permissions: `redshift-data:ExecuteStatement`, `BatchExecuteStatement`, `DescribeStatement`,
   `GetStatementResult`, plus `redshift-serverless:GetCredentials` / `redshift:GetClusterCredentials`
   or `secretsmanager:GetSecretValue` for the secret.
2. The database user the role maps to must be a superuser or the owner of the views.
3. In GitHub, create environments `staging` and `production`. Add required reviewers to `production`.
4. Add these variables to each environment: `AWS_ROLE_ARN`, `AWS_REGION`, `REDSHIFT_DATABASE`,
   `REDSHIFT_WORKGROUP` (serverless) or `REDSHIFT_CLUSTER_ID` (provisioned), and optionally `REDSHIFT_SECRET_ARN`.
5. Optionally protect `main` and require the `validate` check.

## Local run
    pip install -r scripts/requirements.txt
    python scripts/deploy.py --check     # offline
    python scripts/deploy.py --plan      # needs AWS creds and REDSHIFT_* env vars
