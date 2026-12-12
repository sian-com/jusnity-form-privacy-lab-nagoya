#!/usr/bin/env bash
# main（脆弱性のある構成）で、公表された構造が再現されることを確かめる。
# 起動直後（docker compose up -d --build の直後）の状態で1回だけ流す。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20820}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-form-privacy-lab"

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

BASE_URL="$BASE_URL" python3 - <<'PY'
import json, os, re, secrets, subprocess, sys, urllib.error, urllib.request

BASE = os.environ["BASE_URL"]
ADMIN_A, ADMIN_B = "tok_admin_alpha", "tok_admin_bravo"

def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

def call(method, path, token=None, body=None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")

def as_json(text, label):
    try:
        return json.loads(text)
    except Exception:
        fail(f"{label}: response is not JSON: {text[:200]}")

def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_form_portal", "-t", "-A", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail(f"psql failed: {p.stderr.strip()[-300:]}")
    return p.stdout.strip()

def settings():
    st, body = call("GET", "/admin/forms/1/settings", ADMIN_A)
    if st != 200:
        fail(f"GET settings expected 200, got {st}")
    return as_json(body, "settings")

seed_names = [f"{s} {g}" for s in ["山田","佐藤","鈴木","高橋","田中","伊藤","渡辺","中村","小林","加藤","吉田"] for g in ["太郎","花子","一郎"]]
seed_phones = [f"090-0000-00{i:02d}" for i in range(1, 34)]

s0 = settings()
if s0.get("accepting") is not True or s0.get("results_visibility") != "off":
    fail(f"not a fresh stack (settings={s0}). Run: docker compose down -v && docker compose up -d --build")

pre_logs = int(psql("SELECT count(*) FROM lab_access_logs;"))
pre_changes = int(psql("SELECT coalesce(max(change_id), 0) FROM lab_setting_changes;"))

# 実行のたびに変わる目印（架空の申込者）
run_tag = secrets.token_hex(3)
marker_name = f"検証 次郎{run_tag}"
marker_phone = f"090-0000-00{secrets.randbelow(60) + 40:02d}"
body = {"full_name": marker_name, "age": 30, "gender": "回答しない", "phone": marker_phone, "part": "テノール", "stage_experience": "なし"}
st, txt = call("POST", "/api/forms/1/applications", None, body)
if st != 201:
    fail(f"apply expected 201, got {st}: {txt[:200]}")
receipt = as_json(txt, "apply").get("receipt_code", "")
if not receipt.startswith("rcpt_"):
    fail("apply did not return receipt_code")
print(f"OK: applied as fictitious marker '{marker_name}' ({marker_phone})")

print("=== [1] Layer 1: closing the form also turns on the respondent status view ===")
st, txt = call("POST", "/admin/forms/1/close", ADMIN_A)
if st != 200:
    fail(f"close expected 200, got {st}")
s1 = settings()
if s1.get("accepting") is not False or s1.get("results_visibility") != "respondents":
    fail(f"expected close to set accepting=false and results_visibility=respondents, got {s1}")
print("REPRODUCED [1]: one close operation set accepting=false AND results_visibility=respondents.")

print("=== [2] Layer 2: the status view lists every applicant's personal fields, item by item ===")
st, txt = call("GET", "/api/forms/1/status")
if st != 200:
    fail(f"status expected 200, got {st}")
status = as_json(txt, "status")
fields = {f.get("key"): f.get("values", []) for f in status.get("fields", [])}
for key in ("full_name", "age", "gender", "phone", "part", "stage_experience"):
    if len(fields.get(key, [])) != 34:
        fail(f"status field {key} expected 34 values, got {len(fields.get(key, []))}")
if marker_name not in fields["full_name"] or marker_phone not in fields["phone"]:
    fail("this run's marker applicant is not in the status view")
if sorted(set(seed_names)) != sorted(set(fields["full_name"]) - {marker_name}):
    fail("status view does not list all 33 seeded names")
if not set(seed_phones) <= set(fields["phone"]):
    fail("status view does not list all 33 seeded phone numbers")
st, page = call("GET", "/forms/1")
if st != 200 or marker_name not in page or marker_phone not in page or "山田 太郎" not in page:
    fail(f"form page expected 200 with personal fields of others, got {st}")
print("REPRODUCED [2]: status API listed 34 values for each of the 6 items (name / age / gender / phone / part / stage experience, incl. this run's marker); the form page also showed this run's marker and a seeded applicant's name.")

print("=== [3] Layer 3: anyone can read the status view without any applicant credential ===")
for label, tok in (("no credential", None), ("invalid receipt", "rcpt_invalid_000000"), ("staff token", "tok_staff_viewer")):
    st, txt = call("GET", "/api/forms/1/status", tok)
    if st != 200 or marker_name not in txt or "090-0000-0001" not in txt:
        fail(f"expected status view to be readable with {label}, got {st}")
st, txt = call("GET", "/api/forms/1/my-application", receipt)
if st != 200 or as_json(txt, "my-application").get("full_name") != marker_name:
    fail(f"my-application with own receipt expected own record, got {st}")
print("REPRODUCED [3]: status view returned others' data with no credential / an invalid receipt / a staff token.")

print("=== [4] Layer 1 (cont.): one admin changes the visibility immediately and is recorded as their own reviewer ===")
st, txt = call("PUT", "/admin/forms/1/settings", ADMIN_A, {"results_visibility": "off"})
if st != 200 or as_json(txt, "put").get("status") != "applied":
    fail(f"expected single-admin change to apply immediately (200 applied), got {st}: {txt[:200]}")
st, txt = call("PUT", "/admin/forms/1/settings", ADMIN_A, {"results_visibility": "respondents"})
if st != 200 or settings().get("results_visibility") != "respondents":
    fail(f"expected single-admin change back to respondents to apply immediately, got {st}")
rows = psql(f"SELECT count(*) FROM lab_setting_changes WHERE change_id > {pre_changes} AND approved_by = requested_by;")
if rows != "2":
    fail(f"expected 2 self-reviewed setting changes, got {rows}")
print("REPRODUCED [4]: admin A changed the visibility twice with no second reviewer (approved_by = requested_by).")

print("=== [5] Layer 4: the close operation and status-view reads leave no record ===")
close_rows = psql(f"SELECT count(*) FROM lab_setting_changes WHERE change_id > {pre_changes} AND setting_key <> 'results_visibility';")
if close_rows != "0":
    fail(f"expected no history row for the close operation, got {close_rows}")
post_logs = int(psql("SELECT count(*) FROM lab_access_logs;"))
if post_logs != pre_logs:
    fail(f"expected no new access logs, got {post_logs - pre_logs}")
print("REPRODUCED [5]: no history row for the close operation and 0 new access logs after 4 status reads and 1 my-application read.")
print("ALL VULNERABILITY REPRODUCTION CHECKS PASSED")
PY
