# SQLite port: scope findings

This file records what the PostgreSQL -> SQLite port really touches. It is based
on a full scan of the imported source (base commit `79c6697c`).

## Size

| Item | Count |
|---|---|
| Non-test Go lines (whole engine) | ~146,000 |
| `db` package (non-test) | ~30,000 lines |
| `server` package (non-test) | ~47,000 lines |
| SQL sites with `$N` placeholders | ~2,000 |
| Tables in `db/schema.sql` | 59 |
| Numbered migrations | 33 |
| Non-test Go files importing `pgx` | 9 |

## PostgreSQL-only constructs used by the engine

Counted in non-test Go files:

| Construct | Uses | Why SQLite cannot run it as-is |
|---|---|---|
| `::type` casts | 1093 | SQLite has no `::`. Needs rewrite or stripping. |
| `= true` / `= false` | 1288 | Works only if columns stay 0/1 integers. |
| `RETURNING` | 179 | SQLite supports it (3.35+). OK. |
| `ON CONFLICT` | 92 | SQLite supports it. OK. |
| `FOR UPDATE` / `SKIP LOCKED` | 59 | SQLite has no row locks. Needs removal (single writer). |
| `jsonb_*` (`jsonb_set`, `jsonb_agg`, `jsonb_build_array`, `jsonb_typeof`) | 54 | SQLite JSON functions have different names and signatures. |
| `ILIKE` | 41 | SQLite `LIKE` is ASCII case-insensitive. Rewritable. |
| `= ANY(array_col)` | 37 | No array type in SQLite. Needs `json_each` rewrite. |
| `unnest(...)` (often `ARRAY(SELECT DISTINCT unnest(a \|\| b))`) | 31 | No array type. Every upsert that merges arrays needs a rewrite. |
| `generate_series(...)` | 16 | Not built in. Rewrite to recursive CTE or Go loop. |
| `pg_advisory_*lock` | 15 | No equivalent. Single writer makes it unneeded. |
| `DISTINCT ON (...)` | 8 | Needs window function rewrite. |
| `INTERVAL` | 7 | No interval type. Rewrite as datetime modifiers. |
| `GREATEST` / `LEAST` | 4 | SQLite `max()` / `min()` scalar functions. |
| `to_char`, `date_trunc` | 4 | Needs `strftime` rewrite. |
| `md5()`, `regexp` (`~`), `position(x in y)` | 14 | Need registered Go functions. |
| `string_agg`, `array_agg` | 4 | `group_concat` / JSON functions. |

## Schema items

In `db/schema.sql`:

- 43 `BIGSERIAL` columns -> `INTEGER PRIMARY KEY AUTOINCREMENT`.
- 34 `JSONB` columns (plus 4 `JSONB[]`) -> `TEXT` holding JSON.
- 109 `TIMESTAMPTZ` columns -> `TEXT` (ISO-8601 UTC).
- 4 `TEXT[]`, 6 `CIDR`, `BIGINT[]` columns.
- 22 triggers using `set_updated_at()` and a PL/pgSQL trigger
  `sync_task_asset_links()` that uses `unnest` and `= ANY`.
- 4 `CREATE OR REPLACE FUNCTION` (PL/pgSQL).
- 5 `DO $$ ... $$` blocks that read `pg_constraint` / `pg_get_constraintdef`.
- 17 `ALTER TABLE ... ADD COLUMN IF NOT EXISTS`.
- Partial indexes (`CREATE INDEX ... WHERE ...`) - SQLite supports them.

Migrations 0001..0033 also contain DDL, triggers and one `DO $$` block. They
must be flattened into one SQLite schema (there is no old SQLite database to
upgrade).

## What this means

A driver-level translation layer can cover `$N`, `::casts`, `ILIKE`, `now()`
and the lock keywords. It cannot cover arrays, `unnest`, `= ANY`,
`ARRAY(SELECT ...)`, `jsonb_agg`/`to_jsonb`, PL/pgSQL triggers and functions.
Those sites need real query rewrites, and each rewrite changes data shape
(arrays become JSON arrays; JSONB aggregation becomes Go code or JSON
functions).

Concrete list of extra work:

1. Schema rewrite to SQLite DDL (no triggers/functions/DO blocks).
2. Array columns: store as JSON text. Rewrite every upsert merge
   (`assets.go` alone has 10+), every `= ANY(col)`, every `unnest` join.
3. Move `sync_task_asset_links` trigger logic into Go.
4. Move `set_updated_at` triggers into SQLite triggers or Go writes.
5. Rewrite archive aggregation queries (`db/task_archives.go`) that build JSON
   objects with `to_jsonb`, `jsonb_agg`, `jsonb_object_agg`.
6. Rewrite `DISTINCT ON` queries (open_ports / auth / params dedup).
7. Replace `pgx` error-code checks (`pgconn.PgError`) with SQLite error codes
   (unique violation etc.).
8. Replace advisory locks and `FOR UPDATE` claim logic with a single-writer
   transaction.
9. Timestamp handling: driver must scan TEXT into `time.Time` and write
   `time.Time` as ISO-8601 UTC.
10. Boolean handling: driver must scan 0/1 into `bool`.
11. Verify every package: `go build ./...`, `go vet ./...`, then run the server
    against SQLite and smoke-test API calls.

## Status

Implemented in code:

- `db/tools/convert_sqlite_schema.py` generates `db/schema_sqlite.sql` (JSON
  columns for JSONB/arrays, TIMESTAMP, INTEGER PRIMARY KEY AUTOINCREMENT).
- `db/sqlcompat.go` + `db/sqlcompat_udf.go` implement the `artexsqlite` driver:
  placeholder/cast/ILIKE/lock rewrites, JSON column bytes and timestamp scan
  fixes, slice argument encoding, and scalar functions for arrays, JSON,
  inet, to_char/date_trunc, regexp_replace, try_inet and advisory locks.
- `assets.go`, `companies.go`, `tasks.go`, `exploration.go`, `task_outcome.go`,
  `lessons.go`, `task_archives.go`, `notification.go`, `tools.go`,
  `intent_schedule.go` and the server tool-schema upgrades were rewritten from
  PostgreSQL-only syntax (DISTINCT ON, LATERAL, ANY, unnest, `?` operator,
  `ON CONFLICT ON CONSTRAINT`, `WITH ... UPDATE`, interval, AT TIME ZONE).
- `db/tools/smoke_sqlite.py` runs the API smoke suite: startup, auth init/login,
  50+ GET routes, task create/patch, company create, all asset upsert types
  (including conflict-update merges), task-asset attach and coverage.
  It passes with 0 failures against a fresh SQLite file.

Not covered yet:

- `db/task_archives.go` archive aggregation still uses `to_jsonb`/`jsonb_agg`
  queries for the export snapshot; archive creation on SQLite is untested.
- Some rarely used report/planner queries may still contain PostgreSQL syntax.
- Triggers/functions from the PostgreSQL schema are not reimplemented; the
  matching writes were moved to Go where smoke tests touch them.
