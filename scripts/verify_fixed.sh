#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層の修正と正常な動きを1件ずつ確かめる。
# 起動直後（docker compose up -d --build の直後）の状態で1回だけ流す。どこかで違えば終了コード 1。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20820}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-form-privacy-lab"

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("variant")=="hardened-solution" else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

BASE_URL="$BASE_URL" PORT="$PORT" python3 - <<'PY'
import json, os, re, secrets, subprocess, sys, urllib.error, urllib.request

BASE = os.environ["BASE_URL"]
PORT = os.environ["PORT"]
ADMIN_A, ADMIN_B, VIEWER = "tok_admin_alpha", "tok_admin_bravo", "tok_staff_viewer"

def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

def call(method, path, token=None, body=None, raw_auth=None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if raw_auth:
        req.add_header("Authorization", raw_auth)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace"), {k.lower(): v for k, v in r.headers.items()}
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), {k.lower(): v for k, v in e.headers.items()}

def as_json(text, label):
    try:
        return json.loads(text)
    except Exception:
        fail(f"{label}: response is not JSON: {text[:200]}")

def expect(st, want, label, text="", detail=None):
    if st != want:
        fail(f"{label}: expected HTTP {want}, got {st}: {text[:200]}")
    if detail is not None and as_json(text, label) != {"detail": detail}:
        fail(f"{label}: expected body {{'detail': '{detail}'}}, got {text[:200]}")

def compose(*args, timeout=60):
    return subprocess.run(["docker", "compose", *args], capture_output=True, text=True, timeout=timeout)

def psql(sql):
    p = compose("exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_form_portal", "-t", "-A", "-c", sql)
    if p.returncode != 0:
        fail(f"psql failed: {p.stderr.strip()[-300:]}")
    return p.stdout.strip()

def settings():
    st, body, _ = call("GET", "/admin/forms/1/settings", ADMIN_A)
    expect(st, 200, "GET settings", body)
    return as_json(body, "settings")

seed_names = [f"{s} {g}" for s in ["山田","佐藤","鈴木","高橋","田中","伊藤","渡辺","中村","小林","加藤","吉田"] for g in ["太郎","花子","一郎"]]
seed_phones = [f"090-0000-00{i:02d}" for i in range(1, 34)]
PHONE_RE = re.compile(r"090-0000-\d{4}")

s0 = settings()
if s0.get("accepting") is not True or s0.get("results_visibility") != "off" or s0.get("pending_changes"):
    fail(f"not a fresh stack (settings={s0}). Run: docker compose down -v && docker compose up -d --build")
start_log = int(psql("SELECT coalesce(max(log_id), 0) FROM lab_access_logs;"))
start_change = int(psql("SELECT coalesce(max(change_id), 0) FROM lab_setting_changes;"))
expected_logs = []

# 実行のたびに変わる目印（架空の申込者A・B）
tag = secrets.token_hex(3)
n1 = secrets.randbelow(30) + 40
appl = {}
for who, name, phone in (("A", f"検証 次郎{tag}", f"090-0000-00{n1:02d}"), ("B", f"検証 三郎{tag}", f"090-0000-00{n1 + 30:02d}")):
    body = {"full_name": name, "age": 41, "gender": "回答しない", "phone": phone, "part": "バス", "stage_experience": "あり"}
    st, txt, _ = call("POST", "/api/forms/1/applications", None, body)
    expect(st, 201, f"apply {who}", txt)
    d = as_json(txt, f"apply {who}")
    if not str(d.get("receipt_code", "")).startswith("rcpt_") or not isinstance(d.get("application_id"), int):
        fail(f"apply {who}: missing receipt_code / application_id")
    appl[who] = {"name": name, "phone": phone, "receipt": d["receipt_code"], "id": d["application_id"]}
A, B = appl["A"], appl["B"]
bad_body = {"full_name": "検証 実番号", "age": 30, "gender": "女性", "phone": "03-1234-5678", "part": "アルト", "stage_experience": "なし"}
st, txt, _ = call("POST", "/api/forms/1/applications", None, bad_body)
expect(st, 422, "apply with a non-fictitious phone format", txt)
print(f"OK: applied fictitious markers A='{A['name']}' B='{B['name']}'")

print("=== [1] Layer 1: close changes only 'accepting'; widening the view needs a different admin ===")
st, txt, _ = call("POST", "/admin/forms/1/close")
expect(st, 401, "close without token", txt, "authentication_required")
st, txt, _ = call("POST", "/admin/forms/1/close", VIEWER)
expect(st, 403, "close by viewer", txt, "admin_required")
st, txt, _ = call("POST", "/admin/forms/1/close", ADMIN_A)
expect(st, 200, "close by admin A", txt)
s1 = settings()
if s1.get("accepting") is not False or s1.get("results_visibility") != "off":
    fail(f"after close expected accepting=false / results_visibility=off, got {s1}")
st, txt, _ = call("POST", "/api/forms/1/applications", None, dict(bad_body, phone="090-0000-0099"))
expect(st, 409, "apply after close", txt, "form_closed")

st, txt, _ = call("PUT", "/admin/forms/1/settings", None, {"results_visibility": "respondents"})
expect(st, 401, "PUT settings without token", txt, "authentication_required")
st, txt, _ = call("PUT", "/admin/forms/1/settings", VIEWER, {"results_visibility": "respondents"})
expect(st, 403, "PUT settings by viewer", txt, "admin_required")
st, txt, _ = call("PUT", "/admin/forms/1/settings", ADMIN_A, {"results_visibility": "respondents"})
expect(st, 202, "PUT settings respondents by admin A", txt)
put = as_json(txt, "PUT")
change_id = put.get("change_id")
if put.get("status") != "pending" or not isinstance(change_id, int):
    fail(f"PUT should return pending + change_id, got {put}")
s2 = settings()
if s2.get("results_visibility") != "off" or [p.get("change_id") for p in s2.get("pending_changes", [])] != [change_id]:
    fail(f"pending change must not be applied yet, got {s2}")
st, txt, _ = call("GET", "/api/forms/1/status", A["receipt"])
expect(st, 200, "status while change is pending", txt)
if as_json(txt, "status").get("results_visible") is not False:
    fail("status must stay hidden while the change is pending")
expected_logs.append(("status", f"application:{A['id']}", "allowed", 0))

approve = f"/admin/forms/1/setting-changes/{change_id}/approve"
st, txt, _ = call("POST", approve, ADMIN_A)
expect(st, 403, "self-approval by requester", txt, "second_reviewer_required")
st, txt, _ = call("POST", approve, VIEWER)
expect(st, 403, "approval by viewer", txt, "admin_required")
st, txt, _ = call("POST", approve)
expect(st, 401, "approval without token", txt, "authentication_required")
if settings().get("results_visibility") != "off":
    fail("rejected approvals must not change the setting")
st, txt, _ = call("POST", approve, ADMIN_B)
expect(st, 200, "approval by admin B", txt)
if settings().get("results_visibility") != "respondents":
    fail("approved change by a second admin must be applied")
st, txt, _ = call("POST", approve, ADMIN_B)
expect(st, 409, "approving the same change twice", txt, "change_not_pending")
st, txt, _ = call("POST", "/admin/forms/1/setting-changes/999999/approve", ADMIN_B)
expect(st, 404, "approving a non-existent change", txt, "change_not_found")
print("PASS [1]: close kept results_visibility=off; the widening change stayed pending until admin B approved (self / viewer / anonymous approvals rejected).")

print("=== [2] Layer 2: with the view ON, respondents see only non-personal aggregates ===")
for who, me, other in (("A", A, B), ("B", B, A)):
    st, txt, hdr = call("GET", "/api/forms/1/status", me["receipt"])
    expect(st, 200, f"status for applicant {who}", txt)
    if "no-store" not in hdr.get("cache-control", ""):
        fail(f"status for {who}: missing Cache-Control: no-store on the allowed response")
    d = as_json(txt, "status")
    if d.get("results_visible") is not True:
        fail(f"status for {who}: results_visible should be true after approval, got {d}")
    leaked = [m for m in seed_names + seed_phones + [other["name"], other["phone"], me["name"], me["phone"]] if m in txt]
    if leaked or PHONE_RE.search(txt):
        fail(f"status for {who} leaked personal data: {leaked[:5]}")
    for key in ("full_name", "age", "gender", "phone", "stage_experience"):
        if f'"{key}"' in txt:
            fail(f"status for {who} contains personal field key {key}")
    summary = d.get("summary") or []
    if [s.get("key") for s in summary] != ["part"]:
        fail(f"status summary should contain only 'part', got {[s.get('key') for s in summary]}")
    total = sum(c.get("count", 0) for c in summary[0].get("counts", []))
    if total != 35:
        fail(f"part counts should total 35 (33 seeded + A + B), got {total}")
    expected_logs.append(("status", f"application:{me['id']}", "allowed", 1))
st, page, _ = call("GET", "/forms/1")
expect(st, 200, "form page", page)
leaked = [m for m in seed_names + seed_phones + [A["name"], A["phone"], B["name"], B["phone"]] if m in page]
if leaked or PHONE_RE.search(page) or "application-status" in page:
    fail(f"form page leaked status data: {leaked[:5]}")
print("PASS [2]: status for A and B returned only part counts (total 35, no-store); no names / phones / ages / genders; form page embeds no status.")

print("=== [3] Layer 3: only a valid receipt can read the status; own record stays readable ===")
for label, kw in (
    ("no credential", {}),
    ("invalid receipt", {"token": "rcpt_" + secrets.token_hex(12)}),
    ("admin token as receipt", {"token": ADMIN_A}),
    ("non-bearer scheme", {"raw_auth": f"Basic {A['receipt']}"}),
):
    st, txt, hdr = call("GET", "/api/forms/1/status", **kw)
    expect(st, 401, f"status with {label}", txt, "receipt_required")
    if "no-store" not in hdr.get("cache-control", ""):
        fail(f"status with {label}: missing Cache-Control: no-store")
    expected_logs.append(("status", None, "denied_unauthenticated", 0))
st, txt, _ = call("GET", "/api/forms/1/my-application")
expect(st, 401, "my-application without credential", txt, "receipt_required")
expected_logs.append(("my_application", None, "denied_unauthenticated", 0))
for who, me, other in (("A", A, B), ("B", B, A)):
    st, txt, hdr = call("GET", "/api/forms/1/my-application", me["receipt"])
    expect(st, 200, f"my-application for {who}", txt)
    d = as_json(txt, "my-application")
    if d.get("full_name") != me["name"] or d.get("phone") != me["phone"] or other["name"] in txt:
        fail(f"my-application for {who} must return only the caller's own record, got {d}")
    if "no-store" not in hdr.get("cache-control", ""):
        fail("my-application: missing Cache-Control: no-store")
    expected_logs.append(("my_application", f"application:{me['id']}", "allowed", 1))
print("PASS [3]: anonymous / invalid / admin-token / non-bearer status reads -> 401; A and B each read only their own record (no-store).")

print("=== [1b] Layer 1 (normal path): turning the view OFF applies immediately ===")
st, txt, _ = call("PUT", "/admin/forms/1/settings", ADMIN_A, {"results_visibility": "off"})
expect(st, 200, "PUT settings off by admin A", txt)
if settings().get("results_visibility") != "off":
    fail("turning the view off must apply immediately")
st, txt, _ = call("GET", "/api/forms/1/status", A["receipt"])
expect(st, 200, "status after turning off", txt)
if as_json(txt, "status").get("results_visible") is not False:
    fail("status must be hidden after turning off")
expected_logs.append(("status", f"application:{A['id']}", "allowed", 0))
print("PASS [1b]: results_visibility=off applied immediately and the status view is hidden again.")

print("=== [4] Layer 4: every setting change and every respondent-view read is recorded without personal data ===")
raw_logs = psql(
    "SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM "
    f"(SELECT log_id, form_id, endpoint_kind, actor_ref, decision, returned_fields FROM lab_access_logs WHERE log_id > {start_log}) t;"
)
logs = json.loads(raw_logs or "[]")
actual_logs = [(r["endpoint_kind"], r["actor_ref"], r["decision"], r["returned_fields"]) for r in logs]
if actual_logs != expected_logs or any(r["form_id"] != 1 for r in logs):
    fail(f"access log mismatch\nexpected ({len(expected_logs)}): {expected_logs}\nactual   ({len(actual_logs)}): {actual_logs}")
raw_changes = psql(
    "SELECT coalesce(json_agg(t ORDER BY t.change_id)::text, '[]') FROM "
    f"(SELECT change_id, setting_key, old_value, new_value, requested_by, approved_by, status, decided_at IS NOT NULL AS decided FROM lab_setting_changes WHERE change_id > {start_change}) t;"
)
changes = json.loads(raw_changes or "[]")
actual_changes = [(r["setting_key"], r["old_value"], r["new_value"], r["requested_by"], r["approved_by"], r["status"], r["decided"]) for r in changes]
expected_changes = [
    ("accepting", "true", "false", 1, None, "applied", True),
    ("results_visibility", "off", "respondents", 1, 2, "approved", True),
    ("results_visibility", "respondents", "off", 1, None, "applied", True),
]
if actual_changes != expected_changes:
    fail(f"setting change history mismatch\nexpected: {expected_changes}\nactual:   {actual_changes}")
for raw in (raw_logs, raw_changes):
    leaked = [m for m in seed_names + seed_phones + [A["name"], A["phone"], B["name"], B["phone"], A["receipt"], B["receipt"], "tok_"] if m in raw]
    if leaked:
        fail(f"records contain personal data or credentials: {leaked[:5]}")

probe = r'''
import os, json, psycopg
out = {}
checks = [
    ("select_access_logs", "SELECT * FROM lab_access_logs LIMIT 1"),
    ("update_access_logs", "UPDATE lab_access_logs SET decision = 'allowed'"),
    ("delete_access_logs", "DELETE FROM lab_access_logs"),
    ("delete_setting_changes", "DELETE FROM lab_setting_changes"),
    ("rewrite_setting_changes", "UPDATE lab_setting_changes SET new_value = 'x'"),
    ("update_staff_role", "UPDATE lab_staff SET role = 'admin'"),
    ("delete_applications", "DELETE FROM lab_applications"),
]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    out["is_super"] = conn.execute("SELECT usesuper FROM pg_user WHERE usename = current_user").fetchone()[0]
    for name, sql in checks:
        try:
            with conn.cursor() as cur:
                cur.execute("BEGIN")
                cur.execute(sql)
                cur.execute("ROLLBACK")
            out[name] = "allowed"
        except psycopg.Error as e:
            try:
                conn.execute("ROLLBACK")
            except Exception:
                pass
            out[name] = e.sqlstate
print(json.dumps(out))
'''
p = compose("exec", "-T", "api", "python3", "-c", probe)
if p.returncode != 0:
    fail(f"DB privilege probe failed: {p.stderr.strip()[-300:]}")
priv = json.loads(p.stdout.strip() or "{}")
if priv.get("is_super") is not False:
    fail(f"app DB role must not be superuser: {priv}")
bad = {k: v for k, v in priv.items() if k != "is_super" and v != "42501"}
if bad or len(priv) != 8:
    fail(f"app DB role must be denied (42501) for record tampering / role change / deletion: {priv}")
print(f"PASS [4]: {len(actual_logs)} access-log rows and {len(actual_changes)} setting-change rows matched 1-to-1 with no personal data; 7 tampering operations denied with 42501.")

print("=== [5] Extra configuration checks (not a separate layer) ===")
def ports(svc):
    cid = compose("ps", "-q", svc).stdout.strip()
    if not cid:
        fail(f"container for {svc} not found")
    out = subprocess.run(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], capture_output=True, text=True)
    if out.returncode != 0:
        fail(f"docker inspect failed for {svc}")
    return json.loads(out.stdout.strip() or "{}")
if any(v for v in ports("api").values()) or any(v for v in ports("db").values()):
    fail("api / db must not publish host ports")
gw = ports("gateway").get("8080/tcp") or []
if len(gw) != 1 or gw[0].get("HostIp") != "127.0.0.1" or gw[0].get("HostPort") != PORT:
    fail(f"gateway must bind only 127.0.0.1:{PORT}, got {gw}")
def networks(svc):
    cid = compose("ps", "-q", svc).stdout.strip()
    out = subprocess.run(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", cid], capture_output=True, text=True)
    if not cid or out.returncode != 0:
        fail(f"docker inspect (networks) failed for {svc}")
    return sorted(json.loads(out.stdout.strip() or "{}").keys())
db_nets = networks("db")
if not db_nets:
    fail("db must be attached to a network")
for net in db_nets:
    out = subprocess.run(["docker", "network", "inspect", "-f", "{{.Internal}}", net], capture_output=True, text=True)
    if out.returncode != 0 or out.stdout.strip() != "true":
        fail(f"db must be attached only to internal networks, but {net} has Internal={out.stdout.strip()!r}")
p = compose("exec", "-T", "api", "python3", "-c",
            "print([l.split()[1] for l in open('/proc/1/status').read().splitlines() if l.startswith('Uid:')][0])")
uid = p.stdout.strip()
if p.returncode != 0 or not uid.isdigit() or uid == "0":
    fail(f"api PID 1 must run as a non-root user, got uid={uid!r}")
st, _, _ = call("GET", "/openapi.json")
expect(st, 404, "openapi.json")
print(f"PASS [5]: only gateway publishes 127.0.0.1:{PORT}; db is attached only to internal networks {db_nets}; api PID 1 uid={uid}; /openapi.json is 404.")
print("ALL FIXED VERIFICATION CHECKS PASSED")
PY
