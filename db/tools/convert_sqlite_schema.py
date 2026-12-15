#!/usr/bin/env python3
"""Convert db/schema.sql (PostgreSQL) into db/schema_sqlite.sql.

The output is a fresh-install SQLite schema. PostgreSQL-only objects that
SQLite cannot run are dropped here (see docs/SQLITE-PORT.md):
  - PL/pgSQL functions, DO blocks, triggers (moved to Go or dropped)
  - GIN/GiST indexes
  - ALTER TABLE ... ALTER COLUMN / ADD CONSTRAINT
The script is deterministic; re-run it after editing schema.sql.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "db" / "schema.sql"
OUT = ROOT / "db" / "schema_sqlite.sql"

CAST_TYPES = (
    r"text|jsonb|json|bigint|int|integer|boolean|bool|timestamptz|timestamp|"
    r"double precision|float8|float|real|numeric|decimal|inet|cidr|uuid|regclass|"
    r"text\[\]|bigint\[\]|int\[\]|integer\[\]|jsonb\[\]"
)
CAST_RE = re.compile(r"::\s*(?:" + CAST_TYPES + r")\b(\[\])?", re.IGNORECASE)

ARRAY_TYPES = r"(?:BIGINT|INT|INTEGER|TEXT|JSONB)\[\]"


def strip_pg_blocks(sql: str) -> str:
    # DO $$ ... $$;
    sql = re.sub(r"DO\s+\$\$.*?\$\$[^;]*;", "", sql, flags=re.S | re.I)
    # CREATE OR REPLACE FUNCTION ... $$ ... $$ [LANGUAGE plpgsql];
    sql = re.sub(
        r"CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\b.*?\$\$.*?\$\$[^;]*;",
        "",
        sql,
        flags=re.S | re.I,
    )
    # Triggers.
    sql = re.sub(r"DROP\s+TRIGGER\s+IF\s+EXISTS\s+[^;]*;", "", sql, flags=re.I)
    sql = re.sub(r"CREATE\s+TRIGGER\b.*?EXECUTE\s+(?:FUNCTION|PROCEDURE)\s+[^;]*;", "", sql, flags=re.S | re.I)
    return sql


def split_statements(sql: str):
    """Split on ';' outside single-quoted strings and line comments."""
    out, buf, i, n = [], [], 0, len(sql)
    in_str = False
    while i < n:
        c = sql[i]
        if in_str:
            buf.append(c)
            if c == "'":
                if i + 1 < n and sql[i + 1] == "'":
                    buf.append("'")
                    i += 1
                else:
                    in_str = False
            i += 1
            continue
        if c == "'":
            in_str = True
            buf.append(c)
            i += 1
            continue
        if c == "-" and i + 1 < n and sql[i + 1] == "-":
            j = sql.find("\n", i)
            if j == -1:
                j = n
            buf.append(sql[i:j + 1])
            i = j + 1
            continue
        if c == ";":
            out.append("".join(buf).strip())
            buf = []
            i += 1
            continue
        buf.append(c)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        out.append(tail)
    return [s for s in out if s]


SKIP_PATTERNS = [
    r"\bUSING\s+(?:GIN|GIST|BRIN|HASH|SPGIST)\b",
    r"\bCROSS\s+JOIN\s+LATERAL\b",
    r"\bALTER\s+TABLE\s+\S+\s+ALTER\s+COLUMN\b",
    r"\bALTER\s+TABLE\s+\S+\s+ADD\s+CONSTRAINT\b",
    r"\bDROP\s+CONSTRAINT\s+IF\s+EXISTS\b",
]


def convert_statement(stmt: str) -> str:
    # Statements that only carry Postgres semantics.
    for pat in SKIP_PATTERNS:
        if re.search(pat, stmt, flags=re.I):
            return ""

    # Array columns -> JSON text, and their '{}/'[]' defaults -> '[]'.
    # The JSON decltype lets the SQLite driver hand these columns back as
    # []byte, which is what database/sql needs for json.RawMessage scans.
    stmt = re.sub(
        r"\b(\w+)(\s+)" + ARRAY_TYPES + r"((?:\s+[^,\n]*?)?\s+DEFAULT\s+)'(?:\{\}|\[\])'",
        r"\1\2JSON\3'[]'",
        stmt,
        flags=re.I,
    )
    stmt = re.sub(r"\b" + ARRAY_TYPES, "JSON", stmt, flags=re.I)

    # Column types.
    stmt = re.sub(r"\bBIGSERIAL\s+PRIMARY\s+KEY\b", "INTEGER PRIMARY KEY AUTOINCREMENT", stmt, flags=re.I)
    stmt = re.sub(r"\bSERIAL\s+PRIMARY\s+KEY\b", "INTEGER PRIMARY KEY AUTOINCREMENT", stmt, flags=re.I)
    stmt = re.sub(r"\bBIGSERIAL\b", "INTEGER", stmt, flags=re.I)
    stmt = re.sub(r"\bTIMESTAMPTZ\b", "TIMESTAMP", stmt, flags=re.I)
    stmt = re.sub(r"\bTIMESTAMP\s+WITH\s+TIME\s+ZONE\b", "TIMESTAMP", stmt, flags=re.I)
    stmt = re.sub(r"\bJSONB\b", "JSON", stmt, flags=re.I)
    stmt = re.sub(r"\bCIDR\b", "TEXT", stmt, flags=re.I)
    stmt = re.sub(r"\bINET\b", "TEXT", stmt, flags=re.I)

    # now() default cannot run in a SQLite column DEFAULT -> fixed literal time.
    stmt = re.sub(
        r"\bDEFAULT\s+now\(\)",
        "DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))",
        stmt,
        flags=re.I,
    )
    # PostgreSQL casts in defaults / expressions.
    stmt = CAST_RE.sub("", stmt)

    # INCLUDE (...) on an index is PG-only.
    stmt = re.sub(r"\bINCLUDE\s*\([^)]*\)", "", stmt, flags=re.I)
    # PG regex match operators: x ~ 're' -> x REGEXP 're'; x !~ 're' -> x NOT REGEXP 're'
    stmt = re.sub(r"(\S+)\s+!~\s+'", r"\1 NOT REGEXP '", stmt)
    stmt = re.sub(r"(\S+)\s+~\s+'", r"\1 REGEXP '", stmt)
    # JSON function renames handled by SQLite's built-in JSON1.
    stmt = re.sub(r"\bjsonb?_typeof\s*\(", "json_type(", stmt, flags=re.I)
    # btrim(a) -> trim(a) (SQLite builtin).
    stmt = re.sub(r"\bbtrim\s*\(", "trim(", stmt, flags=re.I)

    # UPDATE tbl alias SET -> UPDATE tbl AS alias SET (SQLite wants AS).
    stmt = re.sub(r"\bUPDATE\s+(\w+)\s+(\w+)\s+SET\b", r"UPDATE \1 AS \2 SET", stmt, flags=re.I)

    # ALTER TABLE ADD COLUMN: SQLite has no IF NOT EXISTS.
    stmt = re.sub(
        r"\bALTER\s+TABLE\s+(\w+)\s+ADD\s+COLUMN\s+IF\s+NOT\s+EXISTS\b",
        r"ALTER TABLE \1 ADD COLUMN",
        stmt,
        flags=re.I,
    )
    return stmt.strip()


def table_columns(stmt: str):
    """Return (table, columns) for a CREATE TABLE statement, else (None, None)."""
    m = re.match(r"\s*(?:--[^\n]*\n\s*)*CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?(\w+)\s*\(", stmt, flags=re.I)
    if not m:
        return None, None
    body = stmt[m.end() - 1:]
    depth, end = 0, len(body)
    for i, ch in enumerate(body):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                end = i
                break
    inner = body[1:end]
    depth, cur, parts = 0, [], []
    for ch in inner:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append("".join(cur)); cur = []
        else:
            cur.append(ch)
    parts.append("".join(cur))
    cols = set()
    for part in parts:
        part = re.sub(r"--[^\n]*", "", part).strip()
        toks = part.split()
        if not toks:
            continue
        w = toks[0].lower()
        if w in ("constraint", "primary", "unique", "check", "foreign", "exclude"):
            continue
        cols.add(w)
    return m.group(1).lower(), cols


DDL_RE = re.compile(r"^\s*(?:--[^\n]*\n\s*)*(CREATE\s+(?:UNIQUE\s+)?(?:TABLE|INDEX)|ALTER\s+TABLE\b)", re.I)


def convert_stream(stmts, columns, out, ddl_only):
    for st in stmts:
        t, cols = table_columns(st)
        if t is not None:
            columns.setdefault(t, set()).update(cols)
        am = re.search(r"\bALTER\s+TABLE\s+(\w+)\s+ADD\s+COLUMN\s+(?:IF\s+NOT\s+EXISTS\s+)?(\w+)", st, flags=re.I)
        if am:
            tbl, col = am.group(1).lower(), am.group(2).lower()
            if col in columns.setdefault(tbl, set()):
                continue
            columns[tbl].add(col)
        if ddl_only:
            if not DDL_RE.match(st):
                continue
            # Only ADD COLUMN alters are DDL we can carry over.
            if re.match(r"^\s*(?:--[^\n]*\n\s*)*ALTER\s+TABLE", st, flags=re.I) and not am:
                continue
        conv = convert_statement(st)
        if conv:
            out.append(conv)


def main() -> int:
    sql = strip_pg_blocks(SRC.read_text())
    columns = {}
    out = []
    convert_stream(split_statements(sql), columns, out, ddl_only=False)
    mig_dir = ROOT / "db" / "migrations"
    for path in sorted(mig_dir.glob("*.sql")):
        msql = strip_pg_blocks(path.read_text())
        convert_stream(split_statements(msql), columns, out, ddl_only=True)
    header = (
        "-- SQLite schema for ARTEX. GENERATED from db/schema.sql and db/migrations/*.sql\n"
        "-- by db/tools/convert_sqlite_schema.py. Do not edit by hand.\n"
        "-- Triggers, PL/pgSQL functions and DO blocks are intentionally absent;\n"
        "-- see docs/SQLITE-PORT.md for what replaces them in Go.\n\n"
    )
    OUT.write_text(header + ";\n\n".join(out) + ";\n")
    print(f"wrote {OUT} ({len(out)} statements)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
