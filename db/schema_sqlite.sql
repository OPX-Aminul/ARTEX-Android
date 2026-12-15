-- SQLite schema for ARTEX. GENERATED from db/schema.sql and db/migrations/*.sql
-- by db/tools/convert_sqlite_schema.py. Do not edit by hand.
-- Triggers, PL/pgSQL functions and DO blocks are intentionally absent;
-- see docs/SQLITE-PORT.md for what replaces them in Go.

-- ARTEX PostgreSQL schema (single source of truth)
-- Idempotent: safe to run repeatedly (IF NOT EXISTS / OR REPLACE / DROP TRIGGER IF EXISTS).

-- =====================================================================
-- 0. Common: updated_at trigger
-- =====================================================================


-- Safe text→TEXT conversion: invalid values return NULL instead of raising 22P02.
-- assets.ip is free text (the agent / asset API may write a hostname into it), so a
-- bare a.ip cast would let one dirty row break the whole company-attribution
-- recompute statement. Callers use try_inet(...) IS NULL to find those rows and warn.
-- pg_input_is_valid is not used because it needs PG16+; older existing databases must work.


-- =====================================================================
-- A. Asset layer: companies / assets / company_scope
-- =====================================================================

CREATE TABLE IF NOT EXISTS companies (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    name       TEXT NOT NULL,
    nkey       TEXT NOT NULL UNIQUE,
    logo       TEXT,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_companies_nkey ON companies(nkey);

CREATE TABLE IF NOT EXISTS assets (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    type            TEXT NOT NULL CHECK (type IN (
                        'root_domain','ip','subdomain','app','service','endpoint'
                    )),
    company_id      BIGINT REFERENCES companies(id) ON DELETE SET NULL,
    -- explicit: caller/user selected the company; scope: derived from company_scope.
    -- Existing installations are conservatively migrated as explicit so a scope
    -- rebuild can never erase a historical manual association.
    company_source  TEXT NOT NULL DEFAULT 'explicit'
                    CHECK (company_source IN ('explicit','scope')),
    task_ids        TEXT NOT NULL DEFAULT '[]',
    domain          TEXT,
    root_domain     TEXT,
    ip              TEXT,
    c_segment       TEXT,
    port            INTEGER CHECK (port BETWEEN 1 AND 65535),
    icp             TEXT,
    bound_domains   TEXT  NOT NULL DEFAULT '[]',
    open_ports      TEXT NOT NULL DEFAULT '[]',
    record_type     TEXT,
    record_value    TEXT,
    bundle_id       TEXT,
    app_name        TEXT,
    category        TEXT,
    app_description TEXT,
    app_icp         TEXT,
    url             TEXT,
    service_type    TEXT CHECK (service_type IN ('http','other')),
    service_name    TEXT,
    favicon_mmh3    TEXT,
    status_code     INTEGER,
    content_length  BIGINT,
    page_title      TEXT,
    technologies    TEXT  NOT NULL DEFAULT '[]',
    auth            TEXT NOT NULL DEFAULT '[]',
    method          TEXT,
    params          TEXT NOT NULL DEFAULT '[]',
    extra           TEXT   NOT NULL DEFAULT '{}',
    created_at      TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    last_seen       TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at      TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_av2_root_domain  ON assets(domain) WHERE type = 'root_domain';

CREATE UNIQUE INDEX IF NOT EXISTS uq_av2_ip           ON assets(ip)     WHERE type = 'ip';

CREATE UNIQUE INDEX IF NOT EXISTS uq_av2_subdomain    ON assets(domain, COALESCE(record_type,'')) WHERE type = 'subdomain';

CREATE UNIQUE INDEX IF NOT EXISTS uq_av2_app_bundle   ON assets(bundle_id) WHERE type = 'app' AND bundle_id IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_av2_app_name     ON assets(app_name)  WHERE type = 'app' AND bundle_id IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_av2_service_http ON assets(url) WHERE type = 'service' AND service_type = 'http';

CREATE UNIQUE INDEX IF NOT EXISTS uq_av2_service_other
    ON assets(COALESCE(domain,''), COALESCE(ip,''), port, service_name) WHERE type = 'service' AND service_type = 'other';

CREATE UNIQUE INDEX IF NOT EXISTS uq_av2_endpoint     ON assets(url, method) WHERE type = 'endpoint';

CREATE INDEX IF NOT EXISTS idx_av2_company      ON assets(company_id)       WHERE company_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_av2_company_type ON assets(company_id, type) WHERE company_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_av2_domain       ON assets(domain)      WHERE domain IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_av2_root_domain  ON assets(root_domain) WHERE root_domain IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_av2_ip           ON assets(ip)          WHERE ip IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_av2_last_seen    ON assets(last_seen DESC);

CREATE INDEX IF NOT EXISTS idx_av2_type_seen    ON assets(type, last_seen DESC);

UPDATE assets SET company_source = 'explicit' WHERE company_source IS NULL;

CREATE TABLE IF NOT EXISTS company_scope (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    company_id BIGINT NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
    kind       TEXT NOT NULL CHECK (kind IN ('domain','ip','TEXT','icp','keyword')),
    domain     TEXT,
    net        TEXT,
    value      TEXT,
    raw        TEXT NOT NULL,
    reason     TEXT,
    -- true only for operator-entered rules; only those reach task_scope_egress
    -- (migration 0025 adds it on existing installations).
    approved_by_operator BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    CONSTRAINT uq_sv2_domain UNIQUE (company_id, domain),
    CONSTRAINT uq_sv2_net    UNIQUE (company_id, net),
    CONSTRAINT ck_company_scope_payload CHECK (
        (kind = 'domain' AND domain IS NOT NULL AND net IS NULL AND value IS NULL)
        OR (kind IN ('ip','TEXT') AND domain IS NULL AND net IS NOT NULL AND value IS NULL)
        OR (kind IN ('icp','keyword') AND domain IS NULL AND net IS NULL AND value IS NOT NULL)
    )
);

CREATE INDEX IF NOT EXISTS idx_sv2_domain  ON company_scope(domain)   WHERE kind = 'domain';

CREATE UNIQUE INDEX IF NOT EXISTS uq_sv2_value ON company_scope(company_id, kind, value) WHERE kind IN ('icp','keyword');

CREATE INDEX IF NOT EXISTS idx_sv2_icp ON company_scope(value) WHERE kind = 'icp';

CREATE INDEX IF NOT EXISTS idx_sv2_company ON company_scope(company_id);

-- =====================================================================
-- B. Reasoning exploration layer
-- =====================================================================
CREATE TABLE IF NOT EXISTS explorations (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    description TEXT,
    goal        TEXT NOT NULL,
    status      TEXT NOT NULL DEFAULT 'open'
                  CHECK (status IN ('open','achieved','failed')),
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- cold-digest (§2.3): per-task planner round counter — bumped once each time the
-- planner wakes and processes a round. Drives the ≥R cold-node debounce (measured in
-- this exploration's own rounds, not global node ids or wall-clock).
ALTER TABLE explorations ADD COLUMN round_no BIGINT NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS exploration_nodes (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    exploration_id BIGINT NOT NULL REFERENCES explorations(id) ON DELETE CASCADE,
    kind           TEXT NOT NULL,
    payload        TEXT NOT NULL DEFAULT '{}',
    priority       INT  NOT NULL DEFAULT 0,
    state          TEXT NOT NULL DEFAULT 'open',
    origin         TEXT,
    owner          TEXT,
    blocked_reason TEXT,
    delete_reason  TEXT,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    completed_at   TIMESTAMP,
    CONSTRAINT ck_node_kind CHECK (kind IN ('begin','goal','intent','fact','finding','hint','digest')),
    CONSTRAINT ck_node_state CHECK (
        (kind='begin'   AND state IN ('open')) OR
        (kind='intent'  AND state IN ('open','running','paused','done','blocked','exhausted','stopped','deleted')) OR
        (kind='goal'    AND state IN ('open','met','abandoned')) OR
        (kind='fact'    AND state IN ('confirmed','dismissed','origin')) OR
        (kind='finding' AND state IN ('confirmed','dismissed')) OR
        (kind='hint'    AND state IN ('active','consumed')) OR
        (kind='digest'  AND state IN ('active','superseded'))
    )
);

-- cold-digest (§2.3/§5.3): content_version bumps on any change that could alter a
-- digest body (summary/state/confidence); cold_since_round stamps the planner round
-- a node most recently went from "has a live downstream branch" to none (NULL = hot).
ALTER TABLE exploration_nodes ADD COLUMN content_version  INT    NOT NULL DEFAULT 0;

ALTER TABLE exploration_nodes ADD COLUMN cold_since_round BIGINT;

-- Intent claim lease: unclaim_token is the fencing token of the current claim (fresh
-- per claim, cleared when the claim is settled or taken over); last_heartbeat_at is
-- the claimer's latest heartbeat. A running intent whose heartbeat is older than
-- db.IntentClaimTTL may be taken over. Both are NULL on rows claimed before these
-- columns existed, which counts as expired.
ALTER TABLE exploration_nodes ADD COLUMN last_heartbeat_at TIMESTAMP;

ALTER TABLE exploration_nodes ADD COLUMN unclaim_token     TEXT;

-- ck_node_kind: existing installs predate the 'digest' kind — recreate to allow it.

-- ck_node_state: recreate when it lacks the 'paused' (older), 'superseded' (digest rev),
-- or 'deleted' (intent soft-delete rev) branches.

CREATE INDEX IF NOT EXISTS idx_expnodes_part     ON exploration_nodes(exploration_id, kind);

CREATE INDEX IF NOT EXISTS idx_expnodes_frontier ON exploration_nodes(exploration_id, priority DESC)
    WHERE kind='intent' AND state='open';

CREATE TABLE IF NOT EXISTS exploration_edges (
    exploration_id BIGINT NOT NULL REFERENCES explorations(id) ON DELETE CASCADE,
    src_id         BIGINT NOT NULL REFERENCES exploration_nodes(id) ON DELETE CASCADE,
    dst_id         BIGINT NOT NULL REFERENCES exploration_nodes(id) ON DELETE CASCADE,
    rel            TEXT NOT NULL,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (exploration_id, src_id, rel, dst_id),
    CONSTRAINT ck_edge_noself CHECK (src_id <> dst_id),
    CONSTRAINT ck_edge_rel CHECK (rel IN ('spawns','derived_from','yields','proves','covers'))
);

CREATE INDEX IF NOT EXISTS idx_expedges_src ON exploration_edges(src_id, rel);

CREATE INDEX IF NOT EXISTS idx_expedges_dst ON exploration_edges(dst_id, rel);

-- cold-digest (§1): the 'covers' relation (digest→member) postdates shipped installs,
-- whose rel CHECK is an inline auto-named constraint. Find and recreate it as ck_edge_rel.


CREATE TABLE IF NOT EXISTS exploration_anchors (
    node_id   BIGINT NOT NULL REFERENCES exploration_nodes(id) ON DELETE CASCADE,
    asset_id  BIGINT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    PRIMARY KEY (node_id, asset_id)
);

CREATE INDEX IF NOT EXISTS idx_anchor_asset ON exploration_anchors(asset_id);

-- task_constraints: operator-authored operation constraints (allow/deny) for a task.
-- Extracted by the goals decomposer at round 0 (from goal/description), editable at
-- runtime by the main agent + the overview "Constraint Management" page. Injected into the planner/worker system
-- prompt each round (config-gated) to keep exploration within the operator's boundary.
CREATE TABLE IF NOT EXISTS task_constraints (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    exploration_id BIGINT NOT NULL REFERENCES explorations(id) ON DELETE CASCADE,
    kind           TEXT NOT NULL CHECK (kind IN ('allow','deny')),
    text           TEXT NOT NULL,
    origin         TEXT,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_task_constraints_exp ON task_constraints(exploration_id);

CREATE TABLE IF NOT EXISTS activity (
    id                 INTEGER PRIMARY KEY AUTOINCREMENT,
    exploration_id     BIGINT NOT NULL REFERENCES explorations(id) ON DELETE CASCADE,
    node_id            BIGINT REFERENCES exploration_nodes(id) ON DELETE SET NULL,
    worker             TEXT,
    kind               TEXT,
    tool               TEXT,
    tool_use_id        TEXT,
    is_error           BOOLEAN NOT NULL DEFAULT false,
    summary            TEXT,
    detail             TEXT,
    metadata           TEXT NOT NULL DEFAULT '{}',
    input_tokens       INTEGER,
    output_tokens      INTEGER,
    cache_read_tokens  INTEGER,
    cache_write_tokens INTEGER,
    created_at         TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- main_seg segments the main-agent session into resettable conversations: a new
-- main session bumps the segment so its transcript + activity start clean while the
-- task's graph/assets/goal are untouched. NULL == legacy rows == segment 0 (the
-- original session). Only worker='mainagent' rows carry it.
ALTER TABLE activity ADD COLUMN main_seg INTEGER;

CREATE INDEX IF NOT EXISTS idx_act_node  ON activity(exploration_id, node_id, id);

CREATE INDEX IF NOT EXISTS idx_act_since ON activity(exploration_id, id);

CREATE INDEX IF NOT EXISTS idx_act_tool_call ON activity(exploration_id, tool_use_id, id)
  WHERE kind IN ('tool_use', 'tool_result');

-- Main/Plan history pages filter by worker (both carry NULL node_id, so idx_act_node
-- can't distinguish them); this covers reverse pagination of those sessions.
CREATE INDEX IF NOT EXISTS idx_act_worker ON activity(exploration_id, worker, id);

-- Main-session pages filter by segment on top of worker='mainagent'; this partial
-- index covers reverse pagination within one segment.
CREATE INDEX IF NOT EXISTS idx_act_main_seg ON activity(exploration_id, main_seg, id)
    WHERE worker='mainagent';

-- Task-list polls aggregate result usage and find the latest event repeatedly.
-- Cover the token columns for index-only aggregation and the timestamp order for
-- per-exploration latest-activity lookups.
CREATE INDEX IF NOT EXISTS idx_act_result_usage ON activity(exploration_id)
    
    WHERE kind='result';

CREATE INDEX IF NOT EXISTS idx_act_latest ON activity(exploration_id, created_at DESC);

-- main_sessions records the resettable main-agent conversation segments of a task.
-- Segment 0 (the original session) is implicit and never stored; this table holds
-- only the extra segments created by "New Session" (seq >= 1). The current segment is
-- MAX(seq) or 0. Each segment gets its own transcript file + activity slice; the
-- task's exploration graph/assets/goal are shared and never reset.
CREATE TABLE IF NOT EXISTS main_sessions (
    exploration_id BIGINT NOT NULL REFERENCES explorations(id) ON DELETE CASCADE,
    seq            INTEGER NOT NULL,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (exploration_id, seq)
);

-- =====================================================================
-- C. LLM profiles
-- =====================================================================
CREATE TABLE IF NOT EXISTS settings (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    updated_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE TABLE IF NOT EXISTS llm_profiles (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    name             TEXT NOT NULL UNIQUE,
    format           TEXT NOT NULL CHECK (format IN ('openai','anthropic','openai-responses','ollama','bedrock-gateway')),
    base_url         TEXT,
    proxy            TEXT,
    model            TEXT NOT NULL,
    api_key          TEXT,
    api_key_hint     TEXT,
    rate_per_second  DOUBLE PRECISION NOT NULL DEFAULT 0,
    rate_per_minute  DOUBLE PRECISION NOT NULL DEFAULT 0,
    context_window_k INTEGER NOT NULL DEFAULT 0,
    -- Thinking params are split into two independent fields: thinking_type=thinking toggle (''/disabled/enabled),
    -- reasoning_effort=thinking effort (''/low/medium/high/xhigh/max); the two are independent.
    reasoning_effort TEXT NOT NULL DEFAULT '',
    thinking_type    TEXT NOT NULL DEFAULT '',
    is_default       BOOLEAN NOT NULL DEFAULT false,
    -- Rotation (failover) parameters, see the LLM rotation design doc:
    --   priority     ordering; larger values are picked earlier; the active profile (is_default) always leads the chain, regardless of this value.
    --   pool_exclude true=not a failover target (can still be explicitly bound by an agent/task).
    priority         INTEGER NOT NULL DEFAULT 0,
    pool_exclude     BOOLEAN NOT NULL DEFAULT false,
    -- streaming=true (default) uses streaming SSE; false uses true non-streaming (stream:false, one-shot JSON).
    streaming        BOOLEAN NOT NULL DEFAULT true,
    -- Output cap (tokens) for a single reply. 0=do not send the field; the server default decides — preserves existing behavior.
    -- Different from context_window_k (total model capacity, used only locally for the compression threshold): this value is sent with the request.
    max_tokens       INTEGER NOT NULL DEFAULT 0,
    -- Which request field name carries the output cap; only applies to format='openai':
    --   ''                      = max_tokens (default, compatible with most gateways)
    --   'max_completion_tokens' = the new field; OpenAI reasoning models (o-series/GPT-5) only accept it,
    --                             sending max_tokens is rejected with unsupported_parameter.
    -- anthropic (max_tokens required) and openai-responses (max_output_tokens) carry their own field names and are unaffected by this value.
    max_tokens_field TEXT NOT NULL DEFAULT '',
    -- Custom session header: when non-empty, every request carries an HTTP header of this name whose value is the current session id
    -- (chat session/worker intent). For gateways that do prompt caching/sticky routing by a session-id header. ''=do not send.
    session_header_key TEXT NOT NULL DEFAULT '',
    -- Custom User-Agent: when non-empty, every outbound LLM request overrides the User-Agent header with this value. ''=do not override (keep the default UA).
    user_agent       TEXT NOT NULL DEFAULT '',
    custom_headers   TEXT NOT NULL DEFAULT '',
    -- Retry overrides: attempts 0=use global default / -1=disable / >0=use this value; interval 0=use default exponential backoff / >0=fixed milliseconds.
    -- The three groups correspond to connect retry, empty-response retry, and same-provider safe-window retry; see the ALTER comment below.
    retry_connect_attempts    INTEGER NOT NULL DEFAULT 0,
    retry_connect_interval_ms INTEGER NOT NULL DEFAULT 0,
    retry_empty_attempts      INTEGER NOT NULL DEFAULT 0,
    retry_empty_interval_ms   INTEGER NOT NULL DEFAULT 0,
    retry_stream_attempts     INTEGER NOT NULL DEFAULT 0,
    retry_stream_interval_ms  INTEGER NOT NULL DEFAULT 0,
    created_at       TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at       TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_llm_one_default ON llm_profiles(is_default) WHERE is_default;

-- Rotation order/exclusion flags; backfills old databases. Default 0 / false = every profile joins the rotation.
ALTER TABLE llm_profiles ADD COLUMN priority     INTEGER NOT NULL DEFAULT 0;

-- Custom session header name; backfills old databases. Default '' = do not send; old configs behave unchanged.
ALTER TABLE llm_profiles ADD COLUMN session_header_key TEXT NOT NULL DEFAULT '';

-- Custom User-Agent; backfills old databases. Default '' = do not override (keep the default UA); old configs behave unchanged.
ALTER TABLE llm_profiles ADD COLUMN user_agent TEXT NOT NULL DEFAULT '';

-- NULL marks only the first migration: preserve explicit modes on later startups.
ALTER TABLE llm_profiles ADD COLUMN session_header_mode TEXT
    CHECK (session_header_mode IN ('auto','custom','off'));

UPDATE llm_profiles SET session_header_mode=CASE WHEN trim(session_header_key)='' THEN 'off' ELSE 'custom' END
    WHERE session_header_mode IS NULL;

ALTER TABLE llm_profiles ADD COLUMN session_recovery_mode TEXT NOT NULL DEFAULT 'off'
    CHECK (session_recovery_mode IN ('auto','off'));

ALTER TABLE llm_profiles ADD COLUMN prompt_cache_key_mode TEXT NOT NULL DEFAULT 'off'
    CHECK (prompt_cache_key_mode IN ('auto','session','off'));

-- Per-profile retry overrides (see the LLM retry design doc). Each of the three groups is a pair of
-- "attempts + fixed interval" with unified semantics: attempts 0=use the global default, -1=disable this layer's
-- retry, >0=use this value; interval 0=use this layer's default exponential backoff, >0=use this fixed millisecond
-- interval. All default to 0, so old databases/old configs behave as before.
--   connect = connect retry (SDK doStream: connection reset/timeout/429/5xx, before the stream starts)
--   empty   = empty response retry (SDK: completed without any content block, openai format only)
--   stream  = same-provider safe-window retry (this project's task_llm: replay of a broken stream before output was delivered)
ALTER TABLE llm_profiles ADD COLUMN retry_connect_attempts    INTEGER NOT NULL DEFAULT 0;

-- The thinking toggle field thinking_type was split out of the old single reasoning_effort semantic in one pass.
-- schema.sql runs at every startup, so the migration must run only once: backfill only when the column does not
-- exist yet, otherwise every startup would overwrite combinations the user set manually later. Old reasoning_effort semantics:
--   'off'                    → explicitly off  → thinking_type='disabled', effort cleared
--   'low/medium/high/max'    → on + effort     → thinking_type='enabled', effort kept
--   ''                       → not sent        → both empty (default)


-- LLM rotation breaker state: after a profile fails repeatedly (insufficient balance / invalid key / rate limited) it
-- enters cooldown, and rotation skips it during the cooldown. The in-memory state is authoritative; persisting here
-- only keeps the cooldown window across restarts — on load, only rows not yet expired (open_until > now) are taken;
-- expired rows naturally return to "normal" and wait for the next call's half-open probe.
CREATE TABLE IF NOT EXISTS llm_profile_health (
    profile_id  BIGINT PRIMARY KEY REFERENCES llm_profiles(id) ON DELETE CASCADE,
    fails       INTEGER NOT NULL DEFAULT 0,  -- current consecutive failure count (reset on success)
    trips       INTEGER NOT NULL DEFAULT 0,  -- cumulative breaker trips, used for cooldown exponential backoff
    open_until  TIMESTAMP,                 -- cooldown deadline; NULL/expired = not tripped
    last_error  TEXT NOT NULL DEFAULT '',
    last_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- =====================================================================
-- D. Task layer
-- =====================================================================
-- Global task categories are intentionally independent from task templates.
-- Deleting a category only moves its tasks back to the uncategorized bucket.
CREATE TABLE IF NOT EXISTS task_categories (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    name       TEXT NOT NULL,
    nkey       TEXT NOT NULL UNIQUE,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_task_categories_name ON task_categories(name, id);

CREATE TABLE IF NOT EXISTS tasks (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    name           TEXT NOT NULL DEFAULT '',
    category_id    BIGINT REFERENCES task_categories(id) ON DELETE SET NULL,
    description    TEXT NOT NULL,
    goal           TEXT NOT NULL,
    exploration_id BIGINT NOT NULL UNIQUE
                     REFERENCES explorations(id) ON DELETE RESTRICT,
    status         TEXT NOT NULL DEFAULT 'created'
                     CHECK (status IN ('created','running','paused','done','failed','timeout')),
    paused         BOOLEAN NOT NULL DEFAULT false,
    queued         BOOLEAN NOT NULL DEFAULT false,
    queued_at      TIMESTAMP,
    queue_mode     TEXT NOT NULL DEFAULT '',
    llm_profile_id BIGINT REFERENCES llm_profiles(id) ON DELETE SET NULL,
    active_llm_profile_id BIGINT REFERENCES llm_profiles(id) ON DELETE SET NULL,
    llm_chain_revision BIGINT NOT NULL DEFAULT 0,
    llm_rotate     BOOLEAN NOT NULL DEFAULT false,
    company_id     BIGINT REFERENCES companies(id) ON DELETE SET NULL,
    parent_ref     TEXT,
    timeout_seconds INTEGER NOT NULL DEFAULT 0,
    plan_heartbeat_seconds INTEGER NOT NULL DEFAULT 300,
    plan_quiet_mode BOOLEAN NOT NULL DEFAULT true,
    coverage_enabled BOOLEAN NOT NULL DEFAULT true,
    pinned_at      TIMESTAMP,
    first_run_at   TIMESTAMP,
    deadline_at    TIMESTAMP,
    archived_at    TIMESTAMP,
    deleted_at     TIMESTAMP,
    completed_at   TIMESTAMP,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_tasks_alive  ON tasks(created_at DESC) WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks(status)          WHERE deleted_at IS NULL;

-- Approval gate for asset targets, opt-in per task; backfills old databases. false (default) = no gate, behaviour unchanged.
ALTER TABLE tasks ADD COLUMN target_gate BOOLEAN NOT NULL DEFAULT false;

ALTER TABLE tasks ADD COLUMN target_gate_opt_out BOOLEAN NOT NULL DEFAULT false;

-- Turbo mode, per task: its approval requests are accepted automatically and recorded as decided by
-- turbo. false (default) = every request waits for an operator. Also added by migration 0031.
ALTER TABLE tasks ADD COLUMN turbo BOOLEAN NOT NULL DEFAULT false;

-- Pause freeze for the task timeout budget: stamped when a task is paused; on
-- admission out of the paused state deadline_at is shifted forward by the paused
-- interval (now() - paused_at) so pause time does not consume the timeout (#1).
ALTER TABLE tasks ADD COLUMN paused_at TIMESTAMP;

CREATE INDEX IF NOT EXISTS idx_tasks_category ON tasks(category_id, created_at DESC)
    WHERE deleted_at IS NULL AND category_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_tasks_pinned ON tasks(pinned_at DESC)
    WHERE deleted_at IS NULL AND pinned_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_tasks_archived ON tasks(archived_at DESC)
    WHERE archived_at IS NOT NULL;

-- Cold task archives retain only compact metadata in PostgreSQL. The complete
-- task payload lives in a versioned .tar.zst package under data/archives/tasks.
-- task_id stays unique so an operation can be retried safely after a restart.
CREATE TABLE IF NOT EXISTS task_archives (
    id                         INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id                    BIGINT NOT NULL UNIQUE REFERENCES tasks(id) ON DELETE CASCADE,
    state                      TEXT NOT NULL DEFAULT 'archive_queued' CHECK (state IN (
                                   'archive_queued','archiving','archive_failed','ready',
                                   'restore_queued','restoring','restore_failed',
                                   'delete_queued','deleting','delete_failed'
                               )),
    phase                      TEXT NOT NULL DEFAULT 'queued',
    progress                   INTEGER NOT NULL DEFAULT 0 CHECK (progress BETWEEN 0 AND 100),
    error                      TEXT NOT NULL DEFAULT '',
    warnings                   TEXT NOT NULL DEFAULT '[]',
    format_version             INTEGER NOT NULL DEFAULT 2,
    archive_path               TEXT NOT NULL DEFAULT '',
    sha256                     TEXT NOT NULL DEFAULT '',
    original_size              BIGINT NOT NULL DEFAULT 0,
    compressed_size            BIGINT NOT NULL DEFAULT 0,
    task_name                  TEXT NOT NULL DEFAULT '',
    task_description           TEXT NOT NULL DEFAULT '',
    task_goal                  TEXT NOT NULL DEFAULT '',
    original_status            TEXT NOT NULL DEFAULT '',
    category_id_snapshot       BIGINT,
    category_name_snapshot     TEXT NOT NULL DEFAULT '',
    source_task_ids            TEXT NOT NULL DEFAULT '[]',
    remaining_timeout_seconds  BIGINT NOT NULL DEFAULT 0,
    data_counts                TEXT NOT NULL DEFAULT '{}',
    aggregate_stats            TEXT NOT NULL DEFAULT '{}',
    archived_at                TIMESTAMP,
    requested_at               TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    created_at                 TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at                 TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_task_archives_state ON task_archives(state, requested_at, id);

CREATE INDEX IF NOT EXISTS idx_task_archives_archived ON task_archives(archived_at DESC, id DESC);

-- Reusable task description/goal presets. nkey is the normalized, case-insensitive
-- identity used to reject visually equivalent duplicate names.
CREATE TABLE IF NOT EXISTS task_templates (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    name        TEXT NOT NULL,
    nkey        TEXT NOT NULL UNIQUE,
    description TEXT NOT NULL,
    goal        TEXT NOT NULL,
    -- Preset task category; cleared when the category is deleted (same as tasks.category_id, non-blocking).
    category_id     BIGINT REFERENCES task_categories(id) ON DELETE SET NULL,
    -- Preset snapshot of task-level intercept/allow rules (AssetInterceptRuleInput array); poured into the new task when the template is applied.
    intercept_rules TEXT NOT NULL DEFAULT '[]',
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_task_templates_updated ON task_templates(updated_at DESC, id DESC);

-- Direct, read-only task context inheritance. Relations are intentionally not
-- recursive: a task sees only the source tasks explicitly chosen at creation.
CREATE TABLE IF NOT EXISTS task_relations (
    task_id        BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    source_task_id BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (task_id, source_task_id),
    CONSTRAINT ck_task_relation_not_self CHECK (task_id <> source_task_id)
);

CREATE INDEX IF NOT EXISTS idx_task_relations_source ON task_relations(source_task_id);

-- Task/asset provenance supplements the legacy assets.task_ids association. The
-- array remains the compatibility source for existing query and cleanup paths;
-- this relation records how each association was obtained for operator review.
CREATE TABLE IF NOT EXISTS task_asset_links (
    task_id        BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    asset_id       BIGINT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    source         TEXT NOT NULL DEFAULT 'system',
    source_summary TEXT NOT NULL DEFAULT '',
    source_node_id BIGINT REFERENCES exploration_nodes(id) ON DELETE SET NULL,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (task_id, asset_id)
);

CREATE INDEX IF NOT EXISTS idx_task_asset_links_asset ON task_asset_links(asset_id, task_id);

CREATE INDEX IF NOT EXISTS idx_task_asset_links_node ON task_asset_links(source_node_id)
    WHERE source_node_id IS NOT NULL;

-- Ordered task-level LLM failover chain. A quota-exhausted entry is skipped
-- until the user saves/resets the chain, which clears all failure state.
CREATE TABLE IF NOT EXISTS task_llm_profiles (
    task_id          BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    profile_id       BIGINT NOT NULL REFERENCES llm_profiles(id) ON DELETE CASCADE,
    position         INTEGER NOT NULL CHECK (position >= 0),
    status           TEXT NOT NULL DEFAULT 'ready'
                       CHECK (status IN ('ready','quota_exhausted')),
    last_error       TEXT,
    exhausted_at     TIMESTAMP,
    created_at       TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at       TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (task_id, profile_id),
    UNIQUE (task_id, position)
);

CREATE INDEX IF NOT EXISTS idx_task_llm_profiles_order ON task_llm_profiles(task_id, position);

CREATE INDEX IF NOT EXISTS idx_task_llm_profiles_profile ON task_llm_profiles(profile_id, task_id);

CREATE INDEX IF NOT EXISTS idx_tasks_llm_profile ON tasks(llm_profile_id) WHERE llm_profile_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_tasks_active_llm_profile ON tasks(active_llm_profile_id) WHERE active_llm_profile_id IS NOT NULL;

-- One-time-compatible backfill: old pinned tasks become one-entry chains. A user
-- can still clear the chain later because the update path also clears the legacy
-- llm_profile_id column, preventing this block from re-adding it on restart.
INSERT INTO task_llm_profiles(task_id, profile_id, position)
SELECT t.id, t.llm_profile_id, 0
FROM tasks t
WHERE t.llm_profile_id IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM task_llm_profiles x WHERE x.task_id=t.id)
ON CONFLICT DO NOTHING;

UPDATE tasks AS t SET active_llm_profile_id = t.llm_profile_id
WHERE t.active_llm_profile_id IS NULL
  AND t.llm_profile_id IS NOT NULL
  AND EXISTS (SELECT 1 FROM task_llm_profiles x WHERE x.task_id=t.id AND x.profile_id=t.llm_profile_id);

-- Task test scope (the asset-coverage denominator; coverage scope, not enforced).
--   Auto-filled (source='auto'): insertAssets' top level adds a conservative scope per asset type explicitly
--     inserted by the worker (root_domain→root_domain, subdomain/service/endpoint→subdomain(host), ip→ip);
--     side-effect-derived assets do not enter the scope (the hook sits at the handler top level; derivation is internal to the db layer).
--   Agent-filled (source='agent'): add_task_scope adds company/root_domain/subdomain/ip.
-- Coverage = among assets matching active rows (denominator), the share anchored by fact nodes (numerator).
-- An auto row is active only under a declared (non-auto) domain or IP root of the same task (declaredScopeFilter in task_scope.go).
CREATE TABLE IF NOT EXISTS task_scope (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id     BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    kind        TEXT NOT NULL CHECK (kind IN ('company','root_domain','subdomain','ip','TEXT','icp','keyword')),
    company_id  BIGINT REFERENCES companies(id) ON DELETE CASCADE,  -- kind='company'
    domain      TEXT,          -- root_domain / subdomain
    net         TEXT,          -- ip / TEXT
    value       TEXT,          -- icp / keyword
    source      TEXT NOT NULL DEFAULT 'auto' CHECK (source IN ('auto','agent','manual')),
    reason      TEXT,
    expanded    BOOLEAN NOT NULL DEFAULT FALSE,
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

ALTER TABLE task_scope ADD COLUMN approved_by_operator BOOLEAN NOT NULL DEFAULT FALSE;

-- Dedup: the same scope entry is stored only once per task (auto-fill bulk inserts rely on it for idempotence).
DROP INDEX IF EXISTS uq_task_scope;

CREATE UNIQUE INDEX IF NOT EXISTS uq_task_scope_v2 ON task_scope(
    task_id, kind, COALESCE(domain,''), COALESCE(net,''), COALESCE(company_id,0), COALESCE(value,''));

CREATE INDEX IF NOT EXISTS idx_ts_domain  ON task_scope(domain) WHERE kind IN ('root_domain','subdomain');

CREATE INDEX IF NOT EXISTS idx_ts_company ON task_scope(company_id) WHERE kind = 'company';

-- Egress materialized from an operator-approved company grant. The sandbox
-- proxy reads this table, not live company inventory, so writes the planner can
-- make later (add_company_scope, attributed assets) cannot widen an approval.
CREATE TABLE IF NOT EXISTS task_scope_egress (
    task_id    BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    kind       TEXT NOT NULL CHECK (kind IN ('domain','TEXT')),
    value      TEXT NOT NULL,
    company_id BIGINT REFERENCES companies(id) ON DELETE CASCADE,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (task_id, kind, value)
);

CREATE INDEX IF NOT EXISTS idx_task_scope_egress_company ON task_scope_egress(company_id);

-- =====================================================================
-- E. Agents / prompt templates / variable catalog
-- =====================================================================
CREATE TABLE IF NOT EXISTS agents (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    key               TEXT NOT NULL UNIQUE CHECK (key REGEXP '^[a-z][a-z0-9_]*$'),
    name              TEXT NOT NULL,
    description       TEXT,
    role              TEXT NOT NULL,
    builtin           BOOLEAN NOT NULL DEFAULT true,
    enabled           BOOLEAN NOT NULL DEFAULT true,
    llm_profile_id    BIGINT REFERENCES llm_profiles(id) ON DELETE SET NULL,
    current_prompt_id BIGINT,
    max_turns         INTEGER NOT NULL DEFAULT 0,
    run_seconds       INTEGER NOT NULL DEFAULT 1200,
    web_search        BOOLEAN NOT NULL DEFAULT false,
    interactive_shell BOOLEAN NOT NULL DEFAULT false,
    wrapup_prompt     TEXT NOT NULL DEFAULT '',
    wrapup_max_turns  INTEGER NOT NULL DEFAULT 0,
    task_timeout_wrapup_prompt    TEXT NOT NULL DEFAULT '',
    task_timeout_wrapup_max_turns INTEGER NOT NULL DEFAULT 0,
    trigger_run_mode     TEXT    NOT NULL DEFAULT 'serial'  CHECK (trigger_run_mode IN ('serial','parallel')),
    trigger_merge_mode   TEXT    NOT NULL DEFAULT 'all' CHECK (trigger_merge_mode IN ('by_task','all','none')),
    trigger_max_parallel INTEGER NOT NULL DEFAULT 5,
    created_at        TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at        TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    CONSTRAINT agents_role_ck CHECK (role IN ('goals','main','planner','worker','assistant'))
);

CREATE INDEX IF NOT EXISTS idx_agents_llm_profile ON agents(llm_profile_id) WHERE llm_profile_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS agent_prompts (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_id      BIGINT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
    version       INT NOT NULL,
    template_text TEXT NOT NULL,
    note          TEXT,
    updated_by    TEXT,
    created_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (agent_id, version)
);

-- Circular foreign key: agents.current_prompt_id → agent_prompts.id (must be added after both tables exist)


CREATE TABLE IF NOT EXISTS agent_prompt_vars (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_id    BIGINT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
    var_name    TEXT NOT NULL,
    description TEXT,
    example     TEXT,
    source      TEXT NOT NULL CHECK (source IN ('exploration','runtime','distilled')),
    UNIQUE (agent_id, var_name)
);

-- =====================================================================
-- F. MCP servers
-- =====================================================================
CREATE TABLE IF NOT EXISTS mcp_servers (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    name        TEXT NOT NULL UNIQUE,
    transport   TEXT NOT NULL CHECK (transport IN ('stdio','http','sse')),
    command     TEXT,
    args        TEXT NOT NULL DEFAULT '[]',
    env         TEXT NOT NULL DEFAULT '{}',
    url         TEXT,
    enabled     BOOLEAN NOT NULL DEFAULT true,
    insecure    BOOLEAN NOT NULL DEFAULT false,  -- http: skip TLS certificate verification (self-signed cert scenario, issue #108)
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- Per-server request timeout for remote MCP transports, in seconds (default 120). Analysis
-- servers whose tools legitimately run minutes (e.g. binary reverse engineering) need room
-- beyond the default without forcing every other server to wait as long.
ALTER TABLE mcp_servers ADD COLUMN timeout_seconds INT NOT NULL DEFAULT 120;

-- Connect health: updated on every connect attempt (discovery, refresh, per-agent-run
-- wiring). NULL = never attempted. The WHERE-deduped update avoids write amplification.
ALTER TABLE mcp_servers ADD COLUMN last_connect_at TIMESTAMP;

ALTER TABLE mcp_servers ADD COLUMN last_connect_ok BOOLEAN;

ALTER TABLE mcp_servers ADD COLUMN last_connect_err TEXT;

-- Default data-source placeholder: the ScopeSentry asset sync MCP (address and auth left empty, disabled).
-- Lets the "Asset Sync" page detect whether a data source is configured; the user fills in url and X-API-Key on the page before enabling it.
-- Inserted only when missing; never overwrites a server the user has configured/enabled (schema.sql runs Exec at every startup).
INSERT INTO mcp_servers (name, transport, url, env, enabled)
VALUES ('ScopeSentry', 'http', NULL, '{"X-API-Key":""}', false)
ON CONFLICT (name) DO NOTHING;

CREATE TABLE IF NOT EXISTS mcp_tools_cache (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    server_id     BIGINT NOT NULL REFERENCES mcp_servers(id) ON DELETE CASCADE,
    tool_name     TEXT NOT NULL,
    description   TEXT,
    schema        TEXT,
    discovered_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (server_id, tool_name)
);

-- =====================================================================
-- G. Visibility: agent × mcp / skill
-- =====================================================================
CREATE TABLE IF NOT EXISTS agent_visibility (
    agent_id      BIGINT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
    resource_kind TEXT   NOT NULL CHECK (resource_kind IN ('mcp')),
    resource_id   BIGINT NOT NULL,
    mcp_tool_name TEXT   NOT NULL DEFAULT '',
    enabled       BOOLEAN NOT NULL DEFAULT true,
    created_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (agent_id, resource_kind, resource_id, mcp_tool_name)
);

CREATE INDEX IF NOT EXISTS idx_vis_resource ON agent_visibility(resource_kind, resource_id);

CREATE TABLE IF NOT EXISTS agent_skill_visibility (
    agent_id   BIGINT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
    skill_name TEXT   NOT NULL,
    enabled    BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (agent_id, skill_name)
);

CREATE INDEX IF NOT EXISTS idx_askv_skill ON agent_skill_visibility(skill_name);

-- Skill call ledger (see db/skill_usage.go). One row per Skill() call; dimensions only, no content.
-- Deliberately no foreign keys: stats must survive task/conversation deletion (same as llm_usage), and a skill
-- itself is just a directory name on the filesystem with no corresponding table.
CREATE TABLE IF NOT EXISTS skill_usage (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    ts             TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    skill          TEXT NOT NULL,
    agent_key      TEXT,
    task_id        BIGINT,
    exploration_id BIGINT,
    intent_id      BIGINT,
    session_id     TEXT,
    args_len       INTEGER NOT NULL DEFAULT 0,
    -- false = the model named a skill that does not exist (a miss). These rows are kept too: they reflect
    -- a "wanted but missing" gap and inform which skills to add.
    found          BOOLEAN NOT NULL DEFAULT true
);

CREATE INDEX IF NOT EXISTS idx_skill_usage_skill ON skill_usage(skill, ts DESC);

CREATE INDEX IF NOT EXISTS idx_skill_usage_task  ON skill_usage(task_id);

-- Tool call ledger (see db/tool_usage.go). One row per actual CoreTool.Call; attribution dimensions only,
-- no tool arguments or return content. Deliberately no foreign keys, so stats survive task, session, or custom tool deletion.
CREATE TABLE IF NOT EXISTS tool_usage (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    ts             TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    tool_key       TEXT NOT NULL,
    agent_key      TEXT,
    task_id        BIGINT,
    exploration_id BIGINT,
    intent_id      BIGINT,
    session_id     TEXT
);

CREATE INDEX IF NOT EXISTS idx_tool_usage_tool ON tool_usage(tool_key, ts DESC);

CREATE INDEX IF NOT EXISTS idx_tool_usage_task ON tool_usage(task_id);

-- =====================================================================
-- H. Built-in tool catalog
-- =====================================================================
CREATE TABLE IF NOT EXISTS tools (
    key         TEXT PRIMARY KEY,
    system      BOOLEAN NOT NULL DEFAULT true,
    description TEXT    NOT NULL DEFAULT '',
    schema      TEXT   NOT NULL DEFAULT '{}',
    agents      TEXT   NOT NULL DEFAULT '[]',
    enabled     BOOLEAN NOT NULL DEFAULT true,
    kind        TEXT    NOT NULL DEFAULT 'builtin',
    exec        TEXT   NOT NULL DEFAULT '{}',
    deferred    BOOLEAN NOT NULL DEFAULT false,
    updated_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- =====================================================================
-- I. Sessions (chat page)
-- =====================================================================
CREATE TABLE IF NOT EXISTS conversations (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_key      TEXT NOT NULL,
    title          TEXT NOT NULL DEFAULT '',
    llm_profile_id BIGINT REFERENCES llm_profiles(id) ON DELETE SET NULL,
    pinned_at      TIMESTAMP,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- Approval gate for asset targets, opt-in per conversation (a chat has no task). false (default) = no gate.
ALTER TABLE conversations ADD COLUMN target_gate BOOLEAN NOT NULL DEFAULT false;

CREATE INDEX IF NOT EXISTS idx_conversations_llm_profile ON conversations(llm_profile_id) WHERE llm_profile_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_conversations_pinned ON conversations(pinned_at DESC) WHERE pinned_at IS NOT NULL;

CREATE TABLE IF NOT EXISTS conversation_activities (
    id                 INTEGER PRIMARY KEY AUTOINCREMENT,
    conversation_id    BIGINT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    worker             TEXT,
    kind               TEXT,
    tool               TEXT,
    tool_use_id        TEXT,
    is_error           BOOLEAN NOT NULL DEFAULT false,
    summary            TEXT,
    detail             TEXT,
    input_tokens       INTEGER,
    output_tokens      INTEGER,
    cache_read_tokens  INTEGER,
    cache_write_tokens INTEGER,
    created_at         TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_conv_act ON conversation_activities(conversation_id, id);

CREATE INDEX IF NOT EXISTS idx_conv_act_tool_call ON conversation_activities(conversation_id, tool_use_id, id)
  WHERE kind IN ('tool_use', 'tool_result');

-- =====================================================================
-- J. Agent triggers
-- =====================================================================
CREATE TABLE IF NOT EXISTS agent_triggers (
    id                          INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_key                   TEXT NOT NULL,
    enabled                     BOOLEAN NOT NULL DEFAULT true,
    interval_sec                INTEGER NOT NULL DEFAULT 0,
    on_finding                  BOOLEAN NOT NULL DEFAULT false,
    on_goal_met                 BOOLEAN NOT NULL DEFAULT false,
    on_task_timeout             BOOLEAN NOT NULL DEFAULT false,
    on_tool_call                BOOLEAN NOT NULL DEFAULT false,
    on_task_create              BOOLEAN NOT NULL DEFAULT false,
    interval_message            TEXT NOT NULL DEFAULT '',
    finding_message             TEXT NOT NULL DEFAULT '',
    goal_message                TEXT NOT NULL DEFAULT '',
    task_timeout_message        TEXT NOT NULL DEFAULT '',
    tool_call_message           TEXT NOT NULL DEFAULT '',
    task_create_message         TEXT NOT NULL DEFAULT '',
    tool_names                  TEXT NOT NULL DEFAULT '',
    last_fire                   TIMESTAMP,
    created_at                  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at                  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_agent_triggers_agent ON agent_triggers(agent_key);

CREATE TABLE IF NOT EXISTS scheduler_state (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL DEFAULT ''
);

-- =====================================================================
-- K. Interception rules
-- =====================================================================
CREATE TABLE IF NOT EXISTS intercept_rules (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    name            TEXT NOT NULL,
    enabled         BOOLEAN NOT NULL DEFAULT true,
    priority        INTEGER NOT NULL DEFAULT 0,
    match_target    TEXT NOT NULL CHECK (match_target IN ('tool_name', 'tool_input')),
    match_type      TEXT NOT NULL CHECK (match_type IN ('string', 'regex', 'argv')),
    pattern         TEXT NOT NULL,
    action          TEXT NOT NULL CHECK (action IN ('allow', 'deny', 'ask')),
    message         TEXT NOT NULL DEFAULT '',
    timeout_enabled BOOLEAN NOT NULL DEFAULT true,
    timeout_seconds INTEGER NOT NULL DEFAULT 60,
    timeout_action  TEXT    NOT NULL DEFAULT 'deny',
    created_at      TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at      TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE TABLE IF NOT EXISTS intercept_pending (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    rule_id         BIGINT REFERENCES intercept_rules(id) ON DELETE SET NULL,
    conversation_id BIGINT REFERENCES conversations(id) ON DELETE CASCADE,
    task_id         TEXT,
    agent_name      TEXT NOT NULL DEFAULT '',
    tool_name       TEXT NOT NULL,
    tool_input      TEXT NOT NULL DEFAULT '{}',
    status          TEXT NOT NULL DEFAULT 'pending'
                        CHECK (status IN ('pending', 'allowed', 'denied', 'timeout')),
    -- Decision reason: the rule message when a rule hits; the model's short reason (with the [model] prefix) for an LLM fallback decision.
    reason          TEXT NOT NULL DEFAULT '',
    decided_at      TIMESTAMP,
    created_at      TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_intercept_pending_status ON intercept_pending(status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_intercept_pending_task   ON intercept_pending(task_id, created_at DESC);

-- Detail payloads are lazy-loaded; NULL preserves the meaning of legacy history.
ALTER TABLE intercept_pending ADD COLUMN audit TEXT;

ALTER TABLE intercept_pending ADD COLUMN decision_source TEXT NOT NULL DEFAULT '';

UPDATE intercept_pending SET decision_source=CASE WHEN rule_id IS NOT NULL THEN 'rule'
 WHEN reason LIKE '[Model]%' THEN 'model' ELSE 'unknown' END WHERE decision_source='';

-- Judge decisions were stored as 'unknown' because the readers expected a capitalized
-- prefix while the judge wrote '[model]' (and '[模型]' before e233c02). Idempotent:
-- once corrected no row matches the WHERE clause again.
UPDATE intercept_pending SET decision_source='model'
 WHERE decision_source='unknown' AND rule_id IS NULL
   AND (reason LIKE '[model]%' OR reason LIKE '[模型]%');

-- Actor that settled the request: '' (pending, or decided before this column
-- existed) | human | rule | model | system | turbo (accepted automatically for
-- a task in Turbo mode, migration 0031). No backfill: readers fall back to
-- decision_source for legacy rows instead of rewriting history.
ALTER TABLE intercept_pending ADD COLUMN decided_by TEXT NOT NULL DEFAULT '';

-- Target approval requests. target_key = '<host>:<port>' of the asset target the row asks for;
-- NULL = classic ask (and every row that predates the column). At most one open request per
-- scope (task or conversation) and target: concurrent calls to one host share one row.
ALTER TABLE intercept_pending ADD COLUMN target_key TEXT;

CREATE UNIQUE INDEX IF NOT EXISTS uq_intercept_pending_target
    ON intercept_pending (COALESCE(task_id,''), COALESCE(conversation_id,0), target_key)
    WHERE status = 'pending' AND target_key IS NOT NULL;

-- Target pins: host + port approved by a human for one task or one conversation, with the
-- addresses shown at approval time. Written only by the decide endpoint. No foreign keys on
-- task_id, conversation_id and intercept_id: a pin outlives its task, its conversation and its
-- request row as history (revoked, never deleted). status and revoked_reason carry no CHECK
-- (validated in Go, same convention as findings.status).
CREATE TABLE IF NOT EXISTS target_pins (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id         BIGINT,
    conversation_id BIGINT,
    host            TEXT NOT NULL,                  -- normalised name, IP literal or TEXT
    port            INTEGER NOT NULL DEFAULT 0,     -- 0 = port not declared: covers every port of the host
    version         INTEGER NOT NULL DEFAULT 1,
    pinned_ips      TEXT NOT NULL DEFAULT '[]',   -- canonical, sorted
    resolver        TEXT NOT NULL DEFAULT '',
    resolved_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    status          TEXT NOT NULL DEFAULT 'active', -- active | superseded | revoked
    intercept_id    BIGINT,                         -- the request row that carried the click
    decided_by      TEXT NOT NULL DEFAULT '',       -- approver: subject of the session token
    decided_from    TEXT NOT NULL DEFAULT '',       -- remote address of the click
    -- Approved while the upstream egress proxy was set: the proxy chooses the address, so the
    -- pin covers the name only and its addresses are not compared. Stays true if the proxy is
    -- removed later; enforcing addresses again takes a new approval.
    name_only_effective BOOLEAN NOT NULL DEFAULT false,
    revoked_at      TIMESTAMP,
    revoked_reason  TEXT NOT NULL DEFAULT '',       -- operator | task_deleted | conversation_deleted
    created_at      TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_target_pins_active
    ON target_pins (COALESCE(task_id,0), COALESCE(conversation_id,0), host, port)
    WHERE status = 'active';

CREATE INDEX IF NOT EXISTS idx_target_pins_scope ON target_pins (task_id, conversation_id, status);

-- Append-only history of the target-gate exemption list (settings key target_gate_exempt_hosts).
CREATE TABLE IF NOT EXISTS target_gate_exemption_log (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    changed_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    changed_by  TEXT NOT NULL DEFAULT '',
    before      TEXT,
    after       TEXT,
    digest      TEXT NOT NULL DEFAULT ''
);

-- =====================================================================
-- L. Finding persistence
-- =====================================================================
CREATE TABLE IF NOT EXISTS findings (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id     BIGINT REFERENCES tasks(id) ON DELETE SET NULL,
    node_id     BIGINT REFERENCES exploration_nodes(id) ON DELETE SET NULL,
    vulnclass   TEXT NOT NULL DEFAULT '',
    -- Vulnerability name (human-readable title); when empty the frontend falls back to vulnclass. severity values:
    -- critical / high / medium / low (no CHECK; like status, validated by a server-side whitelist).
    name        TEXT NOT NULL DEFAULT '',
    severity    TEXT NOT NULL DEFAULT '',
    summary     TEXT NOT NULL DEFAULT '',
    evidence    TEXT NOT NULL DEFAULT '',
    worker      TEXT NOT NULL DEFAULT '',
    asset_ids   TEXT NOT NULL DEFAULT '[]',
    -- Disposition status: pending / in_progress / confirmed / resolved / fixed /
    -- false_positive / ignored / duplicate / risk_accepted.
    -- No CHECK on the values: old databases rely on the ALTER below to add the column and a CHECK cannot be
    -- backfilled, so a server-side whitelist validates uniformly.
    status      TEXT NOT NULL DEFAULT 'pending',
    -- Detailed vulnerability report (Markdown); empty by default, read/shown only on the detail page, kept out of list APIs to avoid payload bloat.
    report      TEXT NOT NULL DEFAULT '',
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

ALTER TABLE findings ADD COLUMN status TEXT NOT NULL DEFAULT 'pending';

ALTER TABLE findings ADD COLUMN report TEXT NOT NULL DEFAULT '';

CREATE INDEX IF NOT EXISTS idx_findings_task ON findings(task_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_findings_time ON findings(created_at DESC);

CREATE INDEX IF NOT EXISTS idx_findings_status ON findings(status, created_at DESC);

-- Manual retests are independent sessions; the verdict is stored separately from the original finding's disposition status.
CREATE TABLE IF NOT EXISTS finding_retests (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    finding_id BIGINT NOT NULL REFERENCES findings(id) ON DELETE CASCADE,
    conversation_id BIGINT UNIQUE REFERENCES conversations(id) ON DELETE SET NULL,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','running','completed','failed','stopped')),
    verdict TEXT NOT NULL DEFAULT '' CHECK (verdict IN ('','reproduced','fixed','inconclusive')),
    notes TEXT NOT NULL DEFAULT '',
    snapshot TEXT NOT NULL,
    summary TEXT NOT NULL DEFAULT '',
    evidence TEXT NOT NULL DEFAULT '',
    error TEXT NOT NULL DEFAULT '',
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    started_at TIMESTAMP,
    finished_at TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_finding_retests_history ON finding_retests(finding_id, id DESC);

CREATE UNIQUE INDEX IF NOT EXISTS idx_finding_retests_active ON finding_retests(finding_id)
    WHERE status IN ('pending','running');

-- Deleting a conversation keeps the retest record while releasing any unfinished retest occupancy.




ALTER TABLE findings ADD COLUMN evidence_version BIGINT NOT NULL DEFAULT 0;

ALTER TABLE findings ADD COLUMN report_evidence_version BIGINT NOT NULL DEFAULT 0;

-- Machine-checked proof state (S1). Separate from status (human disposition). Existing rows stay
-- unverified / POE 0: history is never auto-verified. Values validated server-side, no CHECK.
-- verification_status: verified / unverified / blocked / not_assessed / false_positive.
ALTER TABLE findings ADD COLUMN poe_level SMALLINT NOT NULL DEFAULT 0;

ALTER TABLE findings ADD COLUMN verification_status TEXT NOT NULL DEFAULT 'unverified';

ALTER TABLE findings ADD COLUMN verification_note TEXT NOT NULL DEFAULT '';

-- Reporter-supplied reasoning, both optional (empty = not given): counterevidence is what was
-- tested and did not work; confidence_rationale is why the conclusion holds.
ALTER TABLE findings ADD COLUMN counterevidence TEXT NOT NULL DEFAULT '';

ALTER TABLE findings ADD COLUMN confidence_rationale TEXT NOT NULL DEFAULT '';

-- Report stage after triage (none / submitted / accepted / rejected / duplicate).
-- Separate from status so a finding can be confirmed and submitted at once; RSI
-- lessons still read status. Server whitelist, no CHECK (same as status).
ALTER TABLE findings ADD COLUMN report_state TEXT NOT NULL DEFAULT 'none';

CREATE INDEX IF NOT EXISTS idx_findings_report_state ON findings (report_state, created_at DESC);

CREATE TABLE IF NOT EXISTS traffic_evidence_snapshots (
    id TEXT PRIMARY KEY,
    source_traffic_id TEXT NOT NULL,
    captured_at BIGINT NOT NULL,
    url TEXT NOT NULL,
    method TEXT NOT NULL,
    status INTEGER NOT NULL,
    content_type TEXT NOT NULL DEFAULT '',
    req_head TEXT NOT NULL,
    resp_head TEXT NOT NULL,
    req_hash TEXT NOT NULL,
    resp_hash TEXT NOT NULL,
    req_len BIGINT NOT NULL,
    resp_len BIGINT NOT NULL,
    unreferenced_at TIMESTAMP,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE TABLE IF NOT EXISTS finding_traffic_bindings (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    finding_id BIGINT NOT NULL REFERENCES findings(id) ON DELETE CASCADE,
    snapshot_id TEXT NOT NULL REFERENCES traffic_evidence_snapshots(id),
    role TEXT NOT NULL DEFAULT 'supporting',
    note TEXT NOT NULL DEFAULT '',
    position INTEGER NOT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE(finding_id, snapshot_id)
);

CREATE INDEX IF NOT EXISTS idx_finding_traffic_order ON finding_traffic_bindings(finding_id, position, id);

CREATE INDEX IF NOT EXISTS idx_finding_traffic_snapshot ON finding_traffic_bindings(snapshot_id);

-- =====================================================================
-- M. Backend log persistence
-- =====================================================================
CREATE TABLE IF NOT EXISTS server_logs (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    level      TEXT NOT NULL DEFAULT 'info',
    tag        TEXT NOT NULL DEFAULT '',
    text       TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS idx_server_logs_id ON server_logs(id DESC);

-- Independent /btw history and the latest provider-ready main checkpoint.
CREATE TABLE IF NOT EXISTS side_question_sessions (
    session_key TEXT PRIMARY KEY,
    conversation_id BIGINT REFERENCES conversations(id) ON DELETE CASCADE,
    task_id BIGINT REFERENCES tasks(id) ON DELETE CASCADE,
    exploration_id BIGINT REFERENCES explorations(id) ON DELETE CASCADE,
    intent_id BIGINT REFERENCES exploration_nodes(id) ON DELETE CASCADE,
    run_id BIGINT NOT NULL,
    version BIGINT NOT NULL,
    snapshot TEXT NOT NULL,
    generation BIGINT NOT NULL DEFAULT 0,
    CHECK ((conversation_id IS NOT NULL AND task_id IS NULL AND exploration_id IS NULL AND intent_id IS NULL)
        OR (conversation_id IS NULL AND task_id IS NOT NULL AND exploration_id IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS idx_side_sessions_conv ON side_question_sessions(conversation_id);

CREATE INDEX IF NOT EXISTS idx_side_sessions_task ON side_question_sessions(task_id);

CREATE INDEX IF NOT EXISTS idx_side_sessions_exp ON side_question_sessions(exploration_id);

CREATE INDEX IF NOT EXISTS idx_side_sessions_intent ON side_question_sessions(intent_id);

CREATE TABLE IF NOT EXISTS side_question_requests (
    id TEXT PRIMARY KEY,
    ordinal INTEGER UNIQUE,
    session_key TEXT NOT NULL REFERENCES side_question_sessions(session_key) ON DELETE CASCADE,
    generation BIGINT NOT NULL,
    client_id TEXT NOT NULL,
    question TEXT NOT NULL,
    answer TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL CHECK(status IN ('running','completed','failed','cancelled','interrupted')),
    error TEXT NOT NULL DEFAULT '',
    model TEXT NOT NULL,
    snapshot_at TIMESTAMP NOT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    sequence BIGINT NOT NULL DEFAULT 0,
    usage TEXT NOT NULL DEFAULT '{}',
    UNIQUE(session_key,generation,client_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_side_request_running ON side_question_requests(session_key) WHERE status='running';

CREATE INDEX IF NOT EXISTS idx_side_requests_history ON side_question_requests(session_key,ordinal DESC);

-- Additive v3 archive fields; old archives restore these as empty objects.
ALTER TABLE side_question_sessions ADD COLUMN memory TEXT NOT NULL DEFAULT '{}';

ALTER TABLE side_question_requests ADD COLUMN context_info TEXT NOT NULL DEFAULT '{}';

-- =====================================================================
-- Asset interception rules (global blacklist)
-- Independent from §K command interception (intercept_rules): intercept_rules matches tool names/input text,
-- while this table matches "target assets" — exact/fuzzy domains, IPs, URLs, and TEXT ranges.
-- Rules only; the concrete match/intercept logic is implemented elsewhere.
-- Eight kinds:
--   exact_domain / exact_ip / exact_url  —— exact match
--   domain_suffix                        —— a domain and its subdomains (label boundary)
--   fuzzy_domain / fuzzy_ip / fuzzy_url  —— fuzzy match
--   TEXT                                 —— TEXT range
-- =====================================================================
CREATE TABLE IF NOT EXISTS asset_intercept_rules (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    enabled     BOOLEAN NOT NULL DEFAULT true,
    kind        TEXT NOT NULL CHECK (kind IN (
                    'exact_domain', 'exact_ip', 'exact_url', 'domain_suffix',
                    'fuzzy_domain', 'fuzzy_ip', 'fuzzy_url',
                    'TEXT')),
    pattern     TEXT NOT NULL,
    note        TEXT NOT NULL DEFAULT '',
    builtin     BOOLEAN NOT NULL DEFAULT false,
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_asset_intercept_enabled ON asset_intercept_rules(enabled);

-- =====================================================================
-- Task-level asset intercept/allow rules
-- Same shape as the global asset_intercept_rules (kind/pattern/note/enabled), but keyed by task_id
-- and cascade-deleted with the task; entered at task creation, editable in task details.
-- action: 'block'=intercept (forbid testing)  'allow'=allow (whitelist).
-- Enforcement: match against interception rules (global ∪ task block) first; a hit forbids the test.
-- If nothing hits and the task has enabled allow rules, some allow rule must hit to permit the test,
-- otherwise "testing not allowed".
-- =====================================================================
CREATE TABLE IF NOT EXISTS task_intercept_rules (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id     BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    enabled     BOOLEAN NOT NULL DEFAULT true,
    action      TEXT NOT NULL DEFAULT 'block' CHECK (action IN ('block','allow')),
    kind        TEXT NOT NULL CHECK (kind IN (
                    'exact_domain', 'exact_ip', 'exact_url', 'domain_suffix',
                    'fuzzy_domain', 'fuzzy_ip', 'fuzzy_url',
                    'TEXT')),
    pattern     TEXT NOT NULL,
    note        TEXT NOT NULL DEFAULT '',
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_task_intercept_task ON task_intercept_rules(task_id);

-- Backfills old databases (an earlier revision created this table without the action column): add the column (with IF NOT EXISTS).
-- Per-task test accounts (#3): user-declared (e.g. a program-provided alias
-- account) or agent-registered and recorded so they are not forgotten. Passwords
-- are local-only, same trust domain as captured traffic evidence; the UI masks
-- them by default.
CREATE TABLE IF NOT EXISTS task_credentials (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id    BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    domain     TEXT NOT NULL,
    username   TEXT NOT NULL,
    password   TEXT NOT NULL DEFAULT '',
    source     TEXT NOT NULL DEFAULT 'user' CHECK (source IN ('user','agent')),
    note       TEXT NOT NULL DEFAULT '',
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (task_id, domain, username)
);

-- =====================================================================
-- M. Finding IM delivery
--
-- The three tables are deliberately separate; the core reason is **blast radius**: the transaction that writes a
-- finding (RecordFindingTx, holding the task row lock) is only allowed one blind INSERT — it does not read the
-- channel table and does not evaluate the user's filter rules. Otherwise one misconfigured webhook filter could
-- pollute/abort the transaction and the finding would never be stored.
--
--   notification_channels   channel instance config (mutable, holds credentials, UI-managed)
--   notification_events     event facts (blind-inserted inside the finding-write transaction, with render snapshot)
--   notification_deliveries delivery jobs (produced by fan-out outside the transaction, carrying state/retry/batch)
-- =====================================================================

-- Channel instance: any number of instances per kind (e.g. one DingTalk bot each for the "incident group" and the "daily group").
-- kind values are validated by a server-side whitelist, no CHECK: same as findings.status,
-- adding a channel kind later must not require a schema change.
CREATE TABLE IF NOT EXISTS notification_channels (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    name         TEXT NOT NULL,
    -- dingtalk DingTalk / feishu Feishu (Lark) / wecom WeCom (WeChat Work) / webhook generic / telegram / email
    kind         TEXT NOT NULL,
    enabled      BOOLEAN NOT NULL DEFAULT true,
    -- Credentials (encrypted at rest by db/secrets.go, masked when echoed to the UI; see notify.MaskConfig).
    -- The six channel kinds differ wildly in fields, so one TEXT column + strict per-kind validation on the Go
    -- side avoids a pile of NULL columns per channel:
    --   dingtalk {webhook,secret}
    --   feishu   {webhook,secret}
    --   wecom    {webhook}
    --   webhook  {url,method,content_type,headers{},body_template}
    --   telegram {bot_token,chat_id,base_url}
    --   email    {host,port,username,password,from,to[],tls}
    config       TEXT NOT NULL DEFAULT '{}',
    -- Delivery timing: realtime pushes on hit / digest joins a batch aggregated into one message per the global period.
    mode         TEXT NOT NULL DEFAULT 'realtime',
    -- Filter conditions; every field is optional (absent = no filtering):
    --   min_severity       ''|low|medium|high|critical
    --   task_ids/asset_ids empty array = unrestricted; non-empty requires a non-empty intersection
    --   vulnclass_include/exclude keyword arrays (case-insensitive substring); empty include = accept all
    --   on_status_change   bool, only meaningful in realtime mode
    filter       TEXT NOT NULL DEFAULT '{}',
    -- Per-minute delivery cap; 0 = unlimited. Default 20 matches DingTalk/WeCom official hard limits.
    -- Over-limit messages are not dropped, only deferred to the next tick.
    rate_per_min INTEGER NOT NULL DEFAULT 20,
    created_at   TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at   TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- Event facts. Written in the **same transaction** by RecordFindingTx / status-change transactions, keeping "finding
-- persisted" and "delivery job exists" atomically consistent — there is no window where the commit succeeds but the
-- message was never queued and is lost forever.
-- The snapshot is deliberately redundant: a finding may later be renamed/re-leveled/re-statused, and a push should
-- reflect "the moment it happened"; fan-out and rendering also avoid re-reading findings/tasks/assets.
-- Events do not cascade-delete when the finding is deleted: consistent with the findings table's "survives task deletion" semantics.
CREATE TABLE IF NOT EXISTS notification_events (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    -- finding_created | finding_status_changed
    kind       TEXT NOT NULL,
    finding_id BIGINT NOT NULL,
    snapshot   TEXT NOT NULL,
    -- fan-out idempotence marker: the dispatcher picks undispatched events by this column and sets it true when done.
    -- A column instead of row deletion, so delivery history can trace back to the event.
    fanned_out BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_notification_events_pending
    ON notification_events(id) WHERE NOT fanned_out;

-- Delivery job: one event × one enabled channel = one row. Fan-out happens outside the transaction, so a channel
-- enabled later does not backfill history (same semantics as agent_triggers' "late-enabled triggers do not backfill
-- history", avoiding a flood of historical backlog the moment a channel is enabled).
-- channel_id cascades: once the channel config is gone, its delivery history is meaningless.
CREATE TABLE IF NOT EXISTS notification_deliveries (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    event_id    BIGINT NOT NULL REFERENCES notification_events(id) ON DELETE CASCADE,
    channel_id  BIGINT NOT NULL REFERENCES notification_channels(id) ON DELETE CASCADE,
    -- pending awaiting send / sent sent / failed retries exhausted (manual resend allowed) / skipped channel disabled or batch cancelled
    -- pending awaiting send / sending claimed by a dispatcher (lease not expired) / sent sent /
    -- failed retries exhausted or permanent failure (manual resend allowed) / skipped channel disabled. No CHECK on values,
    -- same as findings.status, validated by a server-side whitelist.
    state       TEXT NOT NULL DEFAULT 'pending',
    attempts    INTEGER NOT NULL DEFAULT 0,
    -- Doubles as "next claimable time" and "lease expiry": claiming pushes it into the future, which constitutes the
    -- lease, so "lease not expired" and "not yet retry time" share one condition expression — no extra lease_until
    -- column needed. sending rows left by a crashed process are reclaimed by the next round once the lease expires.
    next_attempt_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    last_error  TEXT NOT NULL DEFAULT '',
    -- Shared by one batch in digest mode; always NULL in realtime. The whole batch is rendered into one message and marked sent together.
    batch_id    BIGINT,
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    sent_at     TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_notification_deliveries_due
    ON notification_deliveries(next_attempt_at) WHERE state='pending';

CREATE INDEX IF NOT EXISTS idx_notification_deliveries_history
    ON notification_deliveries(id DESC);

CREATE INDEX IF NOT EXISTS idx_notification_deliveries_batch
    ON notification_deliveries(batch_id) WHERE batch_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_notification_deliveries_channel
    ON notification_deliveries(channel_id, id DESC);

-- Cost ledger (#70): optional per-profile pricing, EUR per 1M tokens. NULL/0 = unset;
-- usage aggregations compute cost only when at least one price is set.
ALTER TABLE llm_profiles ADD COLUMN price_input_per_m NUMERIC(12,6);

ALTER TABLE llm_profiles ADD COLUMN price_output_per_m NUMERIC(12,6);

ALTER TABLE llm_profiles ADD COLUMN price_cache_read_per_m NUMERIC(12,6);

ALTER TABLE llm_profiles ADD COLUMN price_cache_write_per_m NUMERIC(12,6);

-- =====================================================================
-- RSI lesson library (shadow mode)
-- Deterministic, evidence-gated lessons extracted from closed tasks. A
-- lesson exists only when it has a cue, an action, and at least one
-- evidence row; support is the number of distinct evidence sources, so
-- re-running extraction is idempotent. Pattern from harness2 (Google
-- Research, Apache-2.0, arXiv 2610.14224): no lesson without evidence.
-- =====================================================================
CREATE TABLE IF NOT EXISTS rsi_lessons (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    dedupe_key  TEXT NOT NULL UNIQUE,
    -- positive = a confirmed outcome worth reusing; negative = do not repeat;
    -- caution = recheck before reporting (version or retest sensitive).
    kind        TEXT NOT NULL CHECK (kind IN ('positive','negative','caution')),
    cue         TEXT NOT NULL,
    action      TEXT NOT NULL,
    category_id BIGINT REFERENCES task_categories(id) ON DELETE SET NULL,
    company_id  BIGINT REFERENCES companies(id) ON DELETE SET NULL,
    status      TEXT NOT NULL DEFAULT 'candidate'
                CHECK (status IN ('candidate','adopted','retired')),
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_rsi_lessons_scope ON rsi_lessons(company_id, category_id, status);

CREATE INDEX IF NOT EXISTS idx_rsi_lessons_kind  ON rsi_lessons(kind, updated_at DESC);

-- Live evidence is unique per (lesson, source) via uq_rsi_lesson_evidence_live,
-- making repeated extraction idempotent without inflating support. Withdrawn
-- rows keep withdrawn_at set for history; re-confirming inserts a new live row.
CREATE TABLE IF NOT EXISTS rsi_lesson_evidence (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    lesson_id    BIGINT NOT NULL REFERENCES rsi_lessons(id) ON DELETE CASCADE,
    source_kind  TEXT NOT NULL,
    source_id    BIGINT NOT NULL,
    detail       TEXT NOT NULL DEFAULT '',
    withdrawn_at TIMESTAMP
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_rsi_lesson_evidence_live
    ON rsi_lesson_evidence(lesson_id, source_kind, source_id)
    WHERE withdrawn_at IS NULL;

-- What was shown to which task, and in which mode (shadow = logged but not
-- injected; inject = appended to the planner/worker system prompt).
CREATE TABLE IF NOT EXISTS rsi_lesson_usage (
    lesson_id BIGINT NOT NULL REFERENCES rsi_lessons(id) ON DELETE CASCADE,
    task_id   BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    mode      TEXT NOT NULL CHECK (mode IN ('shadow','inject')),
    shown_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (lesson_id, task_id, mode)
);

-- Coverage ledger (agent_reported layer, see db/coverage_ledger.go): what a worker
-- examined, ruled out or left open, per (task, surface, risk_area). One current row
-- per key; every write is also appended to coverage_ledger_history. A risk class with
-- no row is unexamined, never clean. Rows exist only for tasks with coverage_enabled.
CREATE TABLE IF NOT EXISTS coverage_ledger (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id     BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    surface     TEXT NOT NULL,
    risk_area   TEXT NOT NULL,  -- stored lower-case, matched against goal vulnclass
    outcome     TEXT NOT NULL
                CHECK (outcome IN ('reported','no_issue_found','ruled_out','not_applicable','needs_follow_up')),
    evidence    TEXT NOT NULL DEFAULT '',
    reason      TEXT NOT NULL DEFAULT '',
    worker      TEXT NOT NULL DEFAULT '',
    intent_id   BIGINT,
    updated_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (task_id, surface, risk_area)
);

CREATE TABLE IF NOT EXISTS coverage_ledger_history (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id     BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    surface     TEXT NOT NULL,
    risk_area   TEXT NOT NULL,
    outcome     TEXT NOT NULL,
    evidence    TEXT NOT NULL DEFAULT '',
    reason      TEXT NOT NULL DEFAULT '',
    worker      TEXT NOT NULL DEFAULT '',
    intent_id   BIGINT,
    recorded_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_coverage_ledger_history_task ON coverage_ledger_history(task_id, id);

-- Why the current run ended ('' = normal, 'budget' = run-budget wrap-up). Per run:
-- written with the guarded terminal status, cleared when the task moves back to a
-- non-terminal state (revive), so an earlier run's reason never marks a later one.
ALTER TABLE tasks ADD COLUMN end_reason TEXT NOT NULL DEFAULT '';

-- Active-SLAM coverage mode and frontier columns (mirrors migration 0030 for pre-migration schema tests).
ALTER TABLE tasks ADD COLUMN task_mode TEXT NOT NULL DEFAULT 'goal';

ALTER TABLE tasks ADD COLUMN coverage_profile TEXT NOT NULL DEFAULT '';

ALTER TABLE tasks ADD COLUMN coverage_risk_classes TEXT NOT NULL DEFAULT '[]';

ALTER TABLE coverage_ledger ADD COLUMN actor TEXT NOT NULL DEFAULT '';

ALTER TABLE coverage_ledger_history ADD COLUMN actor TEXT NOT NULL DEFAULT '';

CREATE TABLE IF NOT EXISTS coverage_frontier (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id       BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    surface       TEXT NOT NULL,
    risk_area     TEXT NOT NULL,
    actor         TEXT NOT NULL DEFAULT '',
    state         TEXT NOT NULL DEFAULT 'untested',
    asset_id      BIGINT,
    intent_id     BIGINT,
    evidence      TEXT NOT NULL DEFAULT '',
    waiver_reason TEXT NOT NULL DEFAULT '',
    waived_by     TEXT NOT NULL DEFAULT '',
    updated_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (task_id, surface, risk_area, actor)
);

CREATE INDEX IF NOT EXISTS idx_coverage_frontier_task_state ON coverage_frontier(task_id, state, risk_area, surface);

CREATE INDEX IF NOT EXISTS idx_coverage_frontier_task_asset ON coverage_frontier(task_id, state, asset_id);

CREATE TABLE IF NOT EXISTS llm_records (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    ts            TIMESTAMP DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    model         TEXT,
    profile_name  TEXT,
    session_id    TEXT,
    task_id       TEXT,
    worker        TEXT,
    latency_ms    INTEGER,
    input_tokens  INTEGER,
    output_tokens INTEGER,
    cache_read    INTEGER,
    cache_write   INTEGER,
    status        TEXT,
    error         TEXT,
    request_body  TEXT,
    response_body TEXT,
    raw_request   TEXT,
    raw_response  TEXT
);

CREATE INDEX IF NOT EXISTS idx_llm_records_ts ON llm_records(ts);

CREATE INDEX IF NOT EXISTS idx_llm_records_session ON llm_records(session_id);

CREATE TABLE IF NOT EXISTS llm_usage (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    ts             TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    task_id        TEXT,
    exploration_id BIGINT,
    worker         TEXT,
    model          TEXT,
    profile_name   TEXT,
    latency_ms     INTEGER,
    input_tokens   INTEGER NOT NULL DEFAULT 0,
    output_tokens  INTEGER NOT NULL DEFAULT 0,
    cache_read     INTEGER NOT NULL DEFAULT 0,
    cache_write    INTEGER NOT NULL DEFAULT 0,
    status         TEXT
);

CREATE INDEX IF NOT EXISTS idx_llm_usage_task  ON llm_usage(task_id);

CREATE INDEX IF NOT EXISTS idx_llm_usage_model ON llm_usage(task_id, model);

CREATE INDEX IF NOT EXISTS idx_llm_usage_exp   ON llm_usage(exploration_id);

-- The coverage target CTE (contextCoverageCTE / covTargetCTE / scopeTargetCTE)
-- joins assets to task_scope on an OR of per-kind predicates. PostgreSQL plans it
-- as one BitmapOr probe of task_scope per asset. Every branch had an index except
-- kind='icp', which fell back to uq_task_scope_v2 with only "kind = 'icp'" as the
-- index condition (task_id is the leading column), so each probe walked the
-- whole unique index: about 70% of the buffer hits of the coverage-graph query on
-- a 3,000-asset task scoped by 800 subdomains. This partial index makes the icp
-- probe an equality lookup on value.
CREATE INDEX IF NOT EXISTS idx_ts_icp ON task_scope(value) WHERE kind = 'icp';

-- UsageDaily and JudgeUsageStats (db/llm_usage.go) filter llm_usage on
-- ts >= now() - interval; the dashboard polls UsageDaily every 15 seconds.
-- llm_usage is an append-only ledger that gains a row per LLM call and is never
-- purged, so without an index on ts those queries scan the whole table.
--
-- This is a plain (non-concurrent) CREATE INDEX: migrations run in a
-- transaction, where CONCURRENTLY is not allowed. It is safe here because
-- db.Open applies migrations at startup, before the HTTP server listens, so the
-- SHARE lock it takes blocks no agent call or request in flight.
--
-- For an exceptionally large ledger, build the same index online before the
-- upgrade, outside a transaction:
--   CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_llm_usage_ts ON llm_usage(ts);
-- This migration then finds it and does nothing.
CREATE INDEX IF NOT EXISTS idx_llm_usage_ts ON llm_usage(ts);

-- Rewrite rules of the capture proxy. Global configuration: the table is not
-- part of a task archive.
--
-- matchers and actions are sealed at rest by db/secrets.go (two JSON secret
-- columns): a row holds {"__artex_enc":"enc:v1:..."} in each, and an empty
-- object stays in clear. Migrations run before InitSecrets, which checks the
-- key against these columns and encrypts any plaintext row it finds.
--
-- Execution order is priority ascending, then id ascending: the highest
-- priority applies last. A rule is created disabled.
CREATE TABLE IF NOT EXISTS traffic_rewrite_rules (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    name       TEXT NOT NULL,
    enabled    BOOLEAN NOT NULL DEFAULT false,
    phase      TEXT NOT NULL CHECK (phase IN ('request', 'response')),
    priority   INTEGER NOT NULL DEFAULT 0,
    matchers   TEXT NOT NULL,
    actions    TEXT NOT NULL,
    note       TEXT NOT NULL DEFAULT '',
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- Activities that could not be inserted (the exploration row was missing, or
-- the write failed after retries) are kept here and replayed into activity
-- once the parent row accepts them. No foreign key: the row has to survive
-- the missing exploration that caused the original failure.
CREATE TABLE IF NOT EXISTS activity_outbox (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    exploration_id BIGINT NOT NULL,
    payload TEXT NOT NULL,
    last_error TEXT,
    attempts INT NOT NULL DEFAULT 0,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS activity_outbox_exploration_idx
    ON activity_outbox (exploration_id, id);

CREATE INDEX IF NOT EXISTS idx_findings_report_state ON findings (report_state, created_at DESC);

-- Provenance flag on evidence snapshots recording whether the capture proxy
-- applied at least one rewrite rule to the bound exchange, and which rule IDs
-- were applied. Excluded from the content-addressed snapshot ID.
ALTER TABLE traffic_evidence_snapshots ADD COLUMN rewritten boolean NOT NULL DEFAULT false;

ALTER TABLE traffic_evidence_snapshots ADD COLUMN rewrite_rule_ids TEXT NOT NULL DEFAULT '[]';

-- Opt-in per-call LLM context size telemetry (ARTEX_CONTEXT_TELEMETRY=1).
-- Records only byte sizes, counts, token usage, and metadata — never any
-- prompt, tool, or message content.
CREATE TABLE IF NOT EXISTS llm_context (
    id                       INTEGER PRIMARY KEY AUTOINCREMENT,
    ts                       TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    task_id                  TEXT,
    worker                   TEXT,
    model                    TEXT,
    profile                  TEXT,
    tool_count               INTEGER NOT NULL DEFAULT 0,
    message_count            INTEGER NOT NULL DEFAULT 0,
    system_static_bytes      BIGINT NOT NULL DEFAULT 0,
    system_dynamic_bytes     BIGINT NOT NULL DEFAULT 0,
    tools_bytes              BIGINT NOT NULL DEFAULT 0,
    messages_user_bytes      BIGINT NOT NULL DEFAULT 0,
    messages_assistant_bytes BIGINT NOT NULL DEFAULT 0,
    messages_other_bytes     BIGINT NOT NULL DEFAULT 0,
    tool_result_bytes        BIGINT NOT NULL DEFAULT 0,
    last_message_bytes       BIGINT NOT NULL DEFAULT 0,
    input_tokens             INTEGER NOT NULL DEFAULT 0,
    output_tokens            INTEGER NOT NULL DEFAULT 0,
    cache_read               INTEGER NOT NULL DEFAULT 0,
    cache_write              INTEGER NOT NULL DEFAULT 0,
    status                   TEXT NOT NULL DEFAULT 'ok'
);

CREATE INDEX IF NOT EXISTS idx_llm_context_ts           ON llm_context(ts);

CREATE INDEX IF NOT EXISTS idx_llm_context_task         ON llm_context(task_id);

CREATE INDEX IF NOT EXISTS idx_llm_context_worker_model ON llm_context(worker, model);

-- Partial covering indexes proved via EXPLAIN (ANALYZE, BUFFERS) on seeded
-- production-shaped tables (P3.6 dashboard & usage query hygiene):
--
-- 1. idx_act_result_created: TokenDailyAll (db/exploration.go) aggregates
--    activity WHERE kind='result' AND created_at >= now() - interval. The
--    existing idx_act_result_usage is keyed on exploration_id, so date-bounded
--    global daily rollups previously fell back to a bitmap heap scan across all
--    result rows (~100x fewer shared buffers with an index-only scan).
-- 2. idx_conv_act_result: ConversationTokenSummaries (db/conversation.go,
--    polled every 5s by the dashboard) left-joins conversation_activities on
--    (conversation_id) WHERE kind='result'. Without a partial index on
--    kind='result', every poll sequentially scans the entire
--    conversation_activities table (~65x fewer shared buffers).
-- 3. idx_llm_usage_judge_ts: JudgeUsageStats (db/llm_usage.go) filters
--    llm_usage WHERE worker='judge' (all-time and recent window). Judge rows
--    are a small fraction of the append-only ledger; a partial covering index
--    turns both queries into index-only scans (~60-80x fewer shared buffers).
--
-- Plain CREATE INDEX (migrations run in a transaction at startup before the
-- HTTP server listens). Very large installs can pre-build them online with
-- CREATE INDEX CONCURRENTLY IF NOT EXISTS before upgrading.

CREATE INDEX IF NOT EXISTS idx_act_result_created
    ON activity(created_at)
    
    WHERE kind = 'result';

CREATE INDEX IF NOT EXISTS idx_conv_act_result
    ON conversation_activities(conversation_id)
    
    WHERE kind = 'result';

CREATE INDEX IF NOT EXISTS idx_llm_usage_judge_ts
    ON llm_usage(ts)
    
    WHERE worker = 'judge';

-- Constrained Go tampering hooks of the capture proxy (P4.2). Global
-- configuration: neither table is part of a task archive.
--
-- source (TEXT) and matchers (TEXT) on BOTH traffic_tamper_hooks and
-- traffic_tamper_hook_versions are sealed at rest by db/secrets.go because a
-- hook can carry a hardcoded secret (for example an HMAC signing key).
--
-- Execution order is priority ascending, then id ascending. A hook is always
-- created disabled (enabled = false).
CREATE TABLE IF NOT EXISTS traffic_tamper_hooks (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    name          TEXT NOT NULL,
    enabled       BOOLEAN NOT NULL DEFAULT false,
    phase         TEXT NOT NULL CHECK (phase IN ('request', 'response')),
    priority      INTEGER NOT NULL DEFAULT 0,
    matchers      TEXT NOT NULL DEFAULT '{}',
    source        TEXT NOT NULL,
    source_sha256 TEXT NOT NULL,
    version       INTEGER NOT NULL DEFAULT 1,
    note          TEXT NOT NULL DEFAULT '',
    created_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE TABLE IF NOT EXISTS traffic_tamper_hook_versions (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    hook_id       BIGINT NOT NULL REFERENCES traffic_tamper_hooks(id) ON DELETE CASCADE,
    version       INTEGER NOT NULL,
    name          TEXT NOT NULL,
    phase         TEXT NOT NULL CHECK (phase IN ('request', 'response')),
    priority      INTEGER NOT NULL DEFAULT 0,
    matchers      TEXT NOT NULL DEFAULT '{}',
    source        TEXT NOT NULL,
    source_sha256 TEXT NOT NULL,
    note          TEXT NOT NULL DEFAULT '',
    created_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (hook_id, version)
);

CREATE INDEX IF NOT EXISTS idx_tamper_hook_versions_hook ON traffic_tamper_hook_versions(hook_id, version DESC);

CREATE UNIQUE INDEX IF NOT EXISTS uq_rsi_lesson_evidence_live
    ON rsi_lesson_evidence(lesson_id, source_kind, source_id)
    WHERE withdrawn_at IS NULL;

-- Inbound chat bridges (issue #5): an operator drives ARTEX from a chat app.
-- One row per transport kind ('telegram' first). Global configuration: not
-- part of a task archive.
--
-- config is sealed at rest by db/secrets.go (it holds the bot token) and
-- masked in API responses. allowed_chats is the allowlist of chat ids, a JSON
-- array of strings. Only listed chats are served; an empty list serves none
-- and only tells each chat its ID. poll_offset is the transport's update
-- cursor, committed before an update is acted on so a restart never replays
-- a command.
--
-- config_version grows on every save. The poller writes its cursor only for
-- the version it read, so a cursor of the old bot can never land on a row
-- whose token was just replaced. updated_at is the time of the last save,
-- set by SaveChatBridge rather than a trigger, so cursor writes leave it alone.
CREATE TABLE IF NOT EXISTS chat_bridges (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    kind           TEXT NOT NULL UNIQUE,
    enabled        BOOLEAN NOT NULL DEFAULT false,
    config         TEXT NOT NULL DEFAULT '{}',
    allowed_chats  TEXT NOT NULL DEFAULT '[]',
    poll_offset    BIGINT NOT NULL DEFAULT 0,
    config_version BIGINT NOT NULL DEFAULT 1,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- Chat bridge, part 2 (issue #5): per-user access in groups, and the task each
-- chat works on.
--
-- allowed_users lists the user ids that may use the bot inside an allowed
-- group chat, a JSON array of strings. A group is a shared space: without
-- this list everyone added to an allowed group, now or later, would get the
-- control the bot gives over tasks. A private chat needs no entry, because
-- its chat id is the user. An empty list refuses every group message.
ALTER TABLE chat_bridges ADD COLUMN allowed_users TEXT NOT NULL DEFAULT '[]';

-- chat_bridge_chats keeps the task a chat selected with /task, so the
-- selection survives a restart. Deleting the task or the bridge removes it.
CREATE TABLE IF NOT EXISTS chat_bridge_chats (
    kind       TEXT NOT NULL REFERENCES chat_bridges(kind) ON DELETE CASCADE,
    chat_id    TEXT NOT NULL,
    task_id    BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    updated_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (kind, chat_id)
);

CREATE INDEX IF NOT EXISTS chat_bridge_chats_task_idx ON chat_bridge_chats(task_id);

-- Chat bridge (issue #5): what may leave ARTEX as free-form text.
--
-- share_text off (the default) keeps every message the bot sends to fixed
-- wording, titles, statuses, counts and links: a main-agent answer is
-- announced with a link instead of relayed, and an unnamed task is not shown
-- by its description. On, the bot also sends filtered excerpts of free-form
-- text. The filter masks common credential shapes but cannot know every one,
-- which is why sending them is a per-bridge opt-in.
ALTER TABLE chat_bridges ADD COLUMN share_text BOOLEAN NOT NULL DEFAULT false;

-- Chat bridge, part 3 (issue #5): approval requests pushed to chats with
-- Allow and Block buttons.
--
-- One row per (chat, pending request). nonce_hash is the SHA-256 of the
-- one-time nonce carried in the buttons' callback data. The nonce itself is
-- never stored, so reading this table does not give a usable button press. A
-- press counts once, only from the chat and message it was sent to, and only
-- before expires_at. closed_at records when the buttons stopped working, and
-- closed_by why: the user who pressed, "decided" when ARTEX decided first,
-- "expired", or "send-failed".
CREATE TABLE IF NOT EXISTS chat_bridge_approvals (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    kind         TEXT NOT NULL REFERENCES chat_bridges(kind) ON DELETE CASCADE,
    chat_id      TEXT NOT NULL,
    pending_id   BIGINT NOT NULL REFERENCES intercept_pending(id) ON DELETE CASCADE,
    nonce_hash   TEXT NOT NULL UNIQUE,
    message_id   TEXT NOT NULL DEFAULT '',
    message_text TEXT NOT NULL DEFAULT '',
    expires_at   TIMESTAMP NOT NULL,
    closed_at    TIMESTAMP,
    closed_by    TEXT NOT NULL DEFAULT '',
    created_at   TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (kind, chat_id, pending_id)
);

CREATE INDEX IF NOT EXISTS chat_bridge_approvals_open_idx ON chat_bridge_approvals(kind) WHERE closed_at IS NULL;

-- The chat type decides whether a chat can act on a push: a group needs at
-- least one allowed user to press the buttons. Rows written before this
-- migration have no type and count as groups.
ALTER TABLE chat_bridge_chats ADD COLUMN chat_type TEXT NOT NULL DEFAULT '';

-- Planner round outcomes, independent of task completion. A failed planning
-- round keeps the unmet goal and survives a restart without an infinite loop:
-- db/planner_progress.go counts failed cycles on unchanged input and moves the
-- task to needs_attention after MaxPlanningFailures.
--
-- This DDL used to run from schema.sql on every boot. A database that already
-- ran that version has the table, possibly with the earlier state constraint
-- (without 'retrying'); the constraint is replaced once here.
--
-- Numbered 0021, after 0020 on main: migrations are append-only and applied in
-- version order, so this file must land after every lower-numbered one.
CREATE TABLE IF NOT EXISTS planner_progress (
    exploration_id BIGINT PRIMARY KEY REFERENCES explorations(id) ON DELETE CASCADE,
    state TEXT NOT NULL CHECK(state IN ('active','waiting','stalled','needs_attention','retrying')),
    reason TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    failures INTEGER NOT NULL DEFAULT 0,
    next_check_at TIMESTAMP,
    updated_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

-- Operator-approved company grants are materialized at approval time.
--
-- task_scope.kind='company' records that the operator approved a company; the
-- concrete domains and CIDRs that grant used to be recomputed from live
-- company_scope and company-attributed assets on every run. The planner can
-- write both (add_company_scope), so one approval followed by a scope write
-- silently widened the task's sandbox egress.
--
-- task_scope_egress freezes the inventory the approval covered. The sandbox
-- proxy reads only this table for company scope; later inventory changes need a
-- new operator decision (re-approving the company refreshes the snapshot).
CREATE TABLE IF NOT EXISTS task_scope_egress (
    task_id    BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    kind       TEXT NOT NULL CHECK (kind IN ('domain','TEXT')),
    value      TEXT NOT NULL,
    company_id BIGINT REFERENCES companies(id) ON DELETE CASCADE,
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    PRIMARY KEY (task_id, kind, value)
);

CREATE INDEX IF NOT EXISTS idx_task_scope_egress_company ON task_scope_egress(company_id);

-- Task/session badges aggregate only unresolved approvals, without loading history.
-- Covers both the task filter and agent grouping; settled rows never enter this index.
CREATE INDEX IF NOT EXISTS idx_intercept_pending_task_agent
    ON intercept_pending (task_id, agent_name) WHERE status = 'pending';

-- Proxy pool: stored candidates for the global egress proxy (#545). Global
-- configuration: the table is not part of a task archive.
--
-- An entry only ever chooses the existing global proxy; it adds no egress path
-- of its own. This migration stores entries; nothing activates one yet.
--
-- address is sealed at rest by db/secrets.go (AAD "proxy_pool.address"): it may
-- carry user:pass. Because sealing is randomized, uniqueness is enforced on
-- address_hash, an HMAC of the normalized address under a sub-key of the secret
-- key (db/proxy_pool.go), recomputed when the key is rotated.
--
-- At most one entry is active, and the active entry is enabled.
-- egress_ip, last_check_at and last_check_ok are written by the health check;
-- NULL means never checked.
CREATE TABLE IF NOT EXISTS proxy_pool (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    label         TEXT NOT NULL CHECK (length(trim(label)) > 0),
    address       TEXT NOT NULL,
    address_hash  TEXT NOT NULL,
    enabled       BOOLEAN NOT NULL DEFAULT true,
    active        BOOLEAN NOT NULL DEFAULT false,
    egress_ip     TEXT,
    last_check_at TIMESTAMP,
    last_check_ok BOOLEAN,
    created_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    CONSTRAINT proxy_pool_address_hash_key UNIQUE (address_hash),
    CONSTRAINT proxy_pool_active_enabled CHECK (NOT active OR enabled)
);

CREATE UNIQUE INDEX IF NOT EXISTS proxy_pool_one_active ON proxy_pool ((true)) WHERE active;

-- User accounts, identity-provider links and server-side sessions (#790,
-- phase 2, storage only).
--
-- Nothing reads these tables yet: login still accepts only the ARTEX account,
-- checks the bcrypt hash in settings (auth.password_hash) and issues tokens
-- with subject "ARTEX". A later change moves login and session checks onto
-- these tables.
--
-- Every CHECK constraint is named, so a later migration can ALTER or DROP it
-- by name. Tables that later record a user id (approvals, audit) should
-- reference users(id) without ON DELETE CASCADE (RESTRICT or SET NULL): a
-- deleted user must not take its history with it.

CREATE TABLE IF NOT EXISTS users (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    -- Stored as typed; uniqueness is case-insensitive (uq_users_username_lower),
    -- so "Alice" and "alice" cannot both exist.
    -- TODO(#790): normalise to Unicode NFC once SCIM/LDAP provisioning
    -- writes usernames, so look-alike forms cannot both exist.
    username       TEXT NOT NULL
                   CONSTRAINT users_username_nonblank CHECK (trim(username) <> '')
                   CONSTRAINT users_username_limits
                   CHECK (length(username) <= 128 AND username NOT REGEXP '[[:cntrl:]]'),
    display_name   TEXT NOT NULL DEFAULT '',
    email          TEXT,
    -- bcrypt hash. NULL for a user who signs in only through an identity
    -- provider: such a user has no local password (users_password_local_only).
    password_hash  TEXT,
    -- Where the account comes from. Only 'local' is written today.
    source         TEXT NOT NULL DEFAULT 'local'
                   CONSTRAINT users_source_valid
                   CHECK (source IN ('local', 'oidc', 'saml', 'ldap', 'scim')),
    -- The break-glass account signs in with its local password even when SSO
    -- is enforced, so it must be a local account.
    is_break_glass BOOLEAN NOT NULL DEFAULT FALSE
                   CONSTRAINT users_break_glass_local
                   CHECK (NOT is_break_glass OR source = 'local'),
    disabled_at    TIMESTAMP,
    created_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at     TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    last_login_at  TIMESTAMP,
    -- Only a local account has a local password: an account from an identity
    -- provider must not gain a second way in.
    CONSTRAINT users_password_local_only CHECK (password_hash IS NULL OR source = 'local')
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_users_username_lower ON users (lower(username));

-- Links a user to an account at an identity provider (OIDC, SAML, LDAP, SCIM).
-- provider_id names the configured provider, subject is the provider's stable
-- id for the account (OIDC "sub", SAML NameID, LDAP objectGUID, SCIM id).
-- A login through a provider finds the user by (provider_id, subject) only.
-- An identity is never linked to an existing user by matching email or
-- username: either can be set by whoever controls the provider account, so
-- that would let a provider account take over a local one.
CREATE TABLE IF NOT EXISTS user_identities (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id     BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    provider_id TEXT NOT NULL CONSTRAINT user_identities_provider_nonblank CHECK (provider_id <> ''),
    subject     TEXT NOT NULL CONSTRAINT user_identities_subject_nonblank CHECK (subject <> ''),
    created_at  TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    CONSTRAINT uq_user_identities_provider_subject UNIQUE (provider_id, subject)
);

CREATE INDEX IF NOT EXISTS idx_user_identities_user ON user_identities (user_id);

-- One row per issued session token. id is the token's jti. A session is valid
-- while revoked_at IS NULL, expires_at > now() and its user is not disabled;
-- revoked rows are kept until they expire so a revoked token is still
-- recognised as revoked. A token whose row is missing is invalid.
--
-- client_ip is TEXT, not TEXT: it holds what the server saw as the peer, which
-- is not always an IP address (a Unix socket listener has none).
CREATE TABLE IF NOT EXISTS user_sessions (
    id           TEXT PRIMARY KEY CONSTRAINT user_sessions_id_nonblank CHECK (id <> ''),
    user_id      BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at   TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    expires_at   TIMESTAMP NOT NULL,
    last_seen_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    revoked_at   TIMESTAMP,
    user_agent   TEXT NOT NULL DEFAULT ''
                 CONSTRAINT user_sessions_user_agent_len CHECK (octet_length(user_agent) <= 512),
    client_ip    TEXT NOT NULL DEFAULT ''
                 CONSTRAINT user_sessions_client_ip_len CHECK (octet_length(client_ip) <= 64)
);

CREATE INDEX IF NOT EXISTS idx_user_sessions_user ON user_sessions (user_id);

CREATE INDEX IF NOT EXISTS idx_user_sessions_expires ON user_sessions (expires_at);

CREATE TABLE IF NOT EXISTS coverage_frontier (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id       BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    surface       TEXT NOT NULL,
    risk_area     TEXT NOT NULL,
    actor         TEXT NOT NULL DEFAULT '',
    state         TEXT NOT NULL DEFAULT 'untested'
                  CONSTRAINT coverage_frontier_state_valid
                  CHECK (state IN ('untested', 'running', 'verified_clean', 'vulnerable', 'waived', 'out_of_scope')),
    asset_id      BIGINT,
    intent_id     BIGINT,
    evidence      TEXT NOT NULL DEFAULT '',
    waiver_reason TEXT NOT NULL DEFAULT '',
    waived_by     TEXT NOT NULL DEFAULT '',
    updated_at    TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (task_id, surface, risk_area, actor)
);

CREATE INDEX IF NOT EXISTS idx_coverage_frontier_task_state
    ON coverage_frontier(task_id, state, risk_area, surface);

-- Display-only memory candidates. Deliberately separate from exploration_nodes:
-- these records must not enter graph_overview, list_facts or planner triggers.
CREATE TABLE IF NOT EXISTS task_dreamer_batches (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    task_id BIGINT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    input_hash TEXT NOT NULL CHECK (input_hash REGEXP '^[0-9a-f]{64}$'),
    payload JSON NOT NULL CHECK (json_type(payload) = 'object'),
    created_at TIMESTAMP NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    UNIQUE (task_id, input_hash)
);

CREATE INDEX IF NOT EXISTS task_dreamer_batches_page ON task_dreamer_batches(task_id, id DESC);

-- Marking cells running matches intents by task/state/asset_id. Keep that
-- update index separate from the risk/surface ordering used by summaries.
CREATE INDEX IF NOT EXISTS idx_coverage_frontier_task_asset
    ON coverage_frontier(task_id, state, asset_id);
