#!/usr/bin/env python3
"""Redshift migration runner (Redshift Data API).

Layout
  migrations/V###__name.sql   versioned, applied once, checksum-locked
  views/<schema>/<view>.sql   repeatable, redeployed when the file changes,
                              each file holds one CREATE VIEW statement
  views/order.txt             deploy order (dependencies first), lines like
                              analytics/vw_customer_orders

Views go through admin_utils.sp_deploy_view, so grants survive a recreate.

Env: AWS_REGION, REDSHIFT_DATABASE, and either REDSHIFT_WORKGROUP (serverless)
     or REDSHIFT_CLUSTER_ID, plus REDSHIFT_SECRET_ARN or REDSHIFT_DB_USER.

Usage
  deploy.py --check     offline: validate files and manifest
  deploy.py --plan      connect and print what would run
  deploy.py             apply
"""
import argparse
import hashlib
import os
import re
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MIGRATIONS = ROOT / "migrations"
VIEWS = ROOT / "views"
NAME_RE = re.compile(r"^[a-z_][a-z0-9_]*$")
MIG_RE = re.compile(r"^V(\d+)__[A-Za-z0-9_]+\.sql$")


# ---------------------------------------------------------------- files
def checksum(text: str) -> str:
    return hashlib.sha256(text.replace("\r\n", "\n").encode()).hexdigest()


def split_sql(text: str):
    """Split on ';' outside of '...' strings, $$...$$ bodies and comments."""
    stmts, buf, i, n = [], [], 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("--", i):
            j = text.find("\n", i)
            j = n if j == -1 else j
            buf.append(text[i:j]); i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j == -1 else j + 2
            buf.append(text[i:j]); i = j
        elif text.startswith("$$", i):
            j = text.find("$$", i + 2)
            if j == -1:
                raise ValueError("unterminated $$ block")
            buf.append(text[i:j + 2]); i = j + 2
        elif c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and text[j + 1:j + 2] == "'":
                    j += 2
                elif text[j] == "'":
                    break
                else:
                    j += 1
            buf.append(text[i:j + 1]); i = j + 1
        elif c == ";":
            s = "".join(buf).strip()
            if s:
                stmts.append(s)
            buf = []; i += 1
        else:
            buf.append(c); i += 1
    s = "".join(buf).strip()
    # drop a trailing chunk that is only comments
    if re.sub(r"--[^\n]*|/\*.*?\*/", "", s, flags=re.S).strip():
        stmts.append(s)
    return stmts


def lit(s: str) -> str:
    """SQL string literal (Redshift treats backslash as an escape)."""
    return "'" + s.replace("\\", "\\\\").replace("'", "''") + "'"


def load_migrations():
    out = []
    for p in sorted(MIGRATIONS.glob("V*.sql"), key=lambda p: int(MIG_RE.match(p.name).group(1))
                    if MIG_RE.match(p.name) else -1):
        if not MIG_RE.match(p.name):
            sys.exit(f"Bad migration name: {p.name} (expected V###__name.sql)")
        out.append((p.name, p.read_text()))
    versions = [int(MIG_RE.match(n).group(1)) for n, _ in out]
    if len(versions) != len(set(versions)):
        sys.exit("Duplicate migration version numbers")
    return out


def load_views():
    order_file = VIEWS / "order.txt"
    if not order_file.exists():
        sys.exit("views/order.txt is missing")
    listed = [l.strip() for l in order_file.read_text().splitlines()
              if l.strip() and not l.startswith("#")]
    on_disk = {f"{p.parent.name}/{p.stem}" for p in VIEWS.glob("*/*.sql")}
    if set(listed) != on_disk:
        sys.exit("views/order.txt and view files differ: "
                 f"missing from manifest={sorted(on_disk - set(listed))}, "
                 f"missing on disk={sorted(set(listed) - on_disk)}")
    if len(listed) != len(set(listed)):
        sys.exit("Duplicate entries in views/order.txt")
    out = []
    for entry in listed:
        schema, view = entry.split("/")
        if not (NAME_RE.match(schema) and NAME_RE.match(view)):
            sys.exit(f"Use lower-case snake_case names: {entry}")
        ddl = (VIEWS / schema / f"{view}.sql").read_text().strip().rstrip(";").strip()
        if not re.match(r"(?is)^create\s+(or\s+replace\s+)?view\s", ddl) or len(split_sql(ddl)) != 1:
            sys.exit(f"{entry}.sql must contain exactly one CREATE VIEW statement")
        out.append((schema, view, ddl))
    return out


# ------------------------------------------------------------ Data API
class Redshift:
    def __init__(self):
        import boto3
        self.client = boto3.client("redshift-data", region_name=os.environ.get("AWS_REGION"))
        self.target = {"Database": os.environ["REDSHIFT_DATABASE"]}
        if os.environ.get("REDSHIFT_WORKGROUP"):
            self.target["WorkgroupName"] = os.environ["REDSHIFT_WORKGROUP"]
        else:
            self.target["ClusterIdentifier"] = os.environ["REDSHIFT_CLUSTER_ID"]
        if os.environ.get("REDSHIFT_SECRET_ARN"):
            self.target["SecretArn"] = os.environ["REDSHIFT_SECRET_ARN"]
        elif os.environ.get("REDSHIFT_DB_USER"):
            self.target["DbUser"] = os.environ["REDSHIFT_DB_USER"]

    def _wait(self, stmt_id):
        delay = 0.5
        while True:
            d = self.client.describe_statement(Id=stmt_id)
            if d["Status"] in ("FINISHED", "FAILED", "ABORTED"):
                if d["Status"] != "FINISHED":
                    raise RuntimeError(d.get("Error", d["Status"]))
                return d
            time.sleep(delay)
            delay = min(delay * 1.5, 5)

    def run(self, sql):
        return self._wait(self.client.execute_statement(Sql=sql, **self.target)["Id"])

    def run_batch(self, sqls):
        """All statements in one transaction."""
        return self._wait(self.client.batch_execute_statement(Sqls=sqls, **self.target)["Id"])

    def query(self, sql):
        d = self.run(sql)
        if not d.get("HasResultSet"):
            return []
        res = self.client.get_statement_result(Id=d["Id"])
        return [[next(iter(f.values())) for f in row] for row in res["Records"]]


BOOTSTRAP = [
    "CREATE SCHEMA IF NOT EXISTS admin_utils",
    """CREATE TABLE IF NOT EXISTS admin_utils.schema_migrations (
        filename   VARCHAR(256) NOT NULL,
        kind       VARCHAR(16)  NOT NULL,
        checksum   VARCHAR(64)  NOT NULL,
        applied_at TIMESTAMP    DEFAULT GETDATE(),
        applied_by VARCHAR(128) DEFAULT current_user
    )""",
]


def record(filename, kind, digest):
    return [
        f"DELETE FROM admin_utils.schema_migrations WHERE filename = {lit(filename)}",
        "INSERT INTO admin_utils.schema_migrations (filename, kind, checksum) "
        f"VALUES ({lit(filename)}, {lit(kind)}, {lit(digest)})",
    ]


# ----------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser()
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--check", action="store_true", help="offline validation only")
    g.add_argument("--plan", action="store_true", help="show pending work, change nothing")
    args = ap.parse_args()

    migrations, views = load_migrations(), load_views()
    for _, text in migrations:
        split_sql(text)  # parse check
    print(f"Validated {len(migrations)} migrations and {len(views)} views")
    if args.check:
        return

    rs = Redshift()
    for s in BOOTSTRAP:
        rs.run(s)
    applied = {r[0]: r[1] for r in rs.query("SELECT filename, checksum FROM admin_utils.schema_migrations")}

    pending = []
    for name, text in migrations:
        digest = checksum(text)
        if name in applied:
            if applied[name] != digest:
                sys.exit(f"Applied migration {name} was modified. Add a new migration instead.")
            continue
        pending.append(("migration", name, text, digest))
    for schema, view, ddl in views:
        name = f"views/{schema}/{view}.sql"
        digest = checksum(ddl)
        if applied.get(name) != digest:
            pending.append(("view", name, (schema, view, ddl), digest))

    if not pending:
        print("Nothing to deploy")
        return
    for kind, name, _, _ in pending:
        print(f"  pending {kind}: {name}")
    if args.plan:
        return

    for kind, name, payload, digest in pending:
        print(f"Applying {name} ...", flush=True)
        if kind == "migration":
            sqls = split_sql(payload)
        else:
            schema, view, ddl = payload
            sqls = [f"CALL admin_utils.sp_deploy_view({lit(schema)}, {lit(view)}, {lit(ddl)})"]
        rs.run_batch(sqls + record(name, kind, digest))
        print("  done")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as e:
        sys.exit(f"Redshift error: {e}")
