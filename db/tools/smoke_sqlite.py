#!/usr/bin/env python3
"""Smoke test for a running ARTEX server on SQLite.

Usage: python3 db/tools/smoke_sqlite.py <base-url> <server-log>
Reads the one-time setup token from the log, initializes the admin password,
logs in and exercises the main read/write API routes.
"""
import json, re, sys, time, urllib.request, urllib.error, http.cookiejar

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:18787"
LOG = sys.argv[2] if len(sys.argv) > 2 else "/tmp/artex-run2.log"

cj = http.cookiejar.CookieJar()
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))
TOKEN = {"v": ""}


def log_token():
    for _ in range(30):
        try:
            t = open(LOG).read()
            m = re.search(r"Setup token for the /setup page: ([0-9a-f]+)", t)
            if m:
                return m.group(1)
        except FileNotFoundError:
            pass
        time.sleep(0.5)
    return None


def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    headers = {"Content-Type": "application/json"}
    if TOKEN["v"]:
        headers["Authorization"] = "Bearer " + TOKEN["v"]
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=headers)
    try:
        with op.open(req, timeout=30) as r:
            return r.status, r.read().decode(errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")
    except Exception as e:
        return -1, str(e)


def check(method, path, body=None, ok=(200, 201)):
    st, raw = call(method, path, body)
    good = st in ok
    mark = "OK  " if good else "FAIL"
    print(f"{mark} {st} {method} {path} :: {raw[:150].replace(chr(10), ' ')}")
    return good, raw


fails = 0
tok = log_token()
if tok:
    st, raw = call("POST", "/api/auth/init", {"password": "SmokeTest123!", "setup_token": tok})
    print("init", st, raw[:120])
st, raw = call("POST", "/api/auth/login", {"username": "artex", "password": "SmokeTest123!"})
print("login", st)
if st == 200:
    try:
        TOKEN["v"] = json.loads(raw).get("token", "")
    except Exception:
        pass
if st != 200:
    print("LOGIN FAILED")
    sys.exit(1)

gets = [
    "/api/health", "/api/ready", "/api/auth/status", "/api/stats",
    "/api/agents", "/api/tools", "/api/skills", "/api/settings", "/api/llm/profiles", "/api/llm",
    "/api/tasks", "/api/companies", "/api/assets", "/api/assets/counts",
    "/api/task-categories", "/api/task-templates", "/api/task-archives",
    "/api/exploration/findings", "/api/exploration/findings/stats", "/api/exploration/findings/groups",
    "/api/exploration/activity", "/api/exploration/frontier", "/api/exploration/intents",
    "/api/exploration/nodes", "/api/exploration/graph", "/api/exploration/tokens",
    "/api/conversations", "/api/commands", "/api/commands/stats",
    "/api/intercept/rules", "/api/intercept/pending", "/api/intercept/history",
    "/api/notify/channels", "/api/notify/deliveries", "/api/notify/meta",
    "/api/traffic", "/api/traffic/hosts", "/api/traffic/hooks", "/api/traffic/rewrite-rules",
    "/api/target-gate/posture", "/api/target-gate/exemptions",
    "/api/proxy-pool", "/api/mcp", "/api/audit", "/api/llm/records", "/api/llm/records/by-model?task=1",
    "/api/llm/records/tasks", "/api/tokens/usage", "/api/tokens/daily", "/api/tokens/conversations",
    "/api/skill-gaps", "/api/skills/missing", "/api/chat-bridges", "/api/logs", "/api/logs/history",
]
for p in gets:
    good, _ = check("GET", p)
    if not good:
        fails += 1

good, raw = check("POST", "/api/tasks", {"description": "SQLite smoke task",
                                         "goal": "Verify the SQLite backend works end to end [targetless]: every API route must answer without a SQL error and the task list must stay readable.",
                                         "timeout_seconds": 120})
if not good:
    fails += 1
tid = None
try:
    j = json.loads(raw)
    tid = j.get("id") or (j.get("task") or {}).get("id")
except Exception:
    pass
tid = int(tid) if tid is not None else None
print("task id:", tid)
if tid:
    for p in [f"/api/tasks/{tid}", f"/api/tasks/{tid}/scope", f"/api/tasks/{tid}/outcome",
              f"/api/tasks/{tid}/goals", f"/api/tasks/{tid}/constraints", f"/api/tasks/{tid}/credentials",
              f"/api/tasks/{tid}/coverage", f"/api/tasks/{tid}/coverage/frontier", f"/api/tasks/{tid}/egress",
              f"/api/tasks/{tid}/lessons", f"/api/tasks/{tid}/target-pins",
              f"/api/tasks/{tid}/llm/resolution", f"/api/tasks/{tid}/intercept-rules"]:
        good, _ = check("GET", p)
        if not good:
            fails += 1
    good, _ = check("PATCH", f"/api/tasks/{tid}", {"name": "renamed smoke"})
    if not good:
        fails += 1
    good, _ = check("GET", "/api/tasks")
    if not good:
        fails += 1

# Write paths: company, assets (all upsert types), task-asset attach, coverage.
good, raw = check("POST", "/api/companies", {"name": "Smoke Co", "scope": [{"value": "example.com"}]})
if not good:
    fails += 1
good, raw = check("POST", "/api/assets", {"task_id": tid, "assets": [
    {"type": "root_domain", "domain": "example.com"},
    {"type": "ip", "ip": "93.184.216.34", "bound_domains": ["example.com"],
     "open_ports": [{"port": 443, "service": "https"}]},
    {"type": "subdomain", "domain": "www.example.com", "record_type": "A",
     "record_value": ["93.184.216.34"]},
    {"type": "service", "url": "https://www.example.com/", "technologies": ["nginx"],
     "status_code": 200, "service_ip": "93.184.216.34"},
    {"type": "service", "domain": "www.example.com", "port": 22, "service_name": "ssh"},
    {"type": "endpoint", "url": "https://www.example.com/login", "method": "POST",
     "params": [{"location": "body", "name": "user"}]},
    {"type": "app", "app_name": "Example App", "bundle_id": "com.example.app"},
]})
if not good:
    fails += 1
print("assets insert:", raw[:300])
for p in ["/api/assets", "/api/assets/counts", "/api/companies", "/api/assets?task_id=%s" % tid]:
    good, _ = check("GET", p)
    if not good:
        fails += 1
if tid:
    # upsert again to exercise the ON CONFLICT update paths (array merges)
    good, raw = check("POST", "/api/assets", {"task_id": tid, "assets": [
        {"type": "root_domain", "domain": "example.com", "icp": "Example Ltd"},
        {"type": "ip", "ip": "93.184.216.34", "bound_domains": ["www.example.com"],
         "open_ports": [{"port": 22, "service": "ssh"}, {"port": 443, "service": ""}]},
        {"type": "subdomain", "domain": "www.example.com", "record_type": "A",
         "record_value": ["93.184.216.34", "93.184.216.35"]},
        {"type": "service", "url": "https://www.example.com/", "technologies": ["nginx", "php"],
         "auth": [{"type": "form"}]},
        {"type": "service", "domain": "www.example.com", "port": 22, "service_name": "ssh",
         "auth": [{"type": "password"}]},
        {"type": "endpoint", "url": "https://www.example.com/login", "method": "POST",
         "params": [{"location": "query", "name": "next"}]},
        {"type": "app", "app_name": "Example App", "bundle_id": "com.example.app", "category": "tools"},
    ]})
    if not good:
        fails += 1
    good, raw2 = check("POST", f"/api/tasks/{tid}/assets", {"scope": [{"value": "example.com"}]})
    if not good:
        fails += 1
    for p in [f"/api/tasks/{tid}/coverage", "/api/exploration/findings/stats", "/api/companies"]:
        good, _ = check("GET", p)
        if not good:
            fails += 1

print("FAILS:", fails)
