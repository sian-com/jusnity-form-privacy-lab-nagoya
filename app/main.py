"""教材用の架空申込フォーム（solution：多層修正済み）。

実在するフォームサービスや団体のシステムを写したものではありません。
層1 設定操作：締切は受付の終了だけ。表示を広げる変更は別の管理者の承認が要る。
層2 表示機能：申込者向けの表示に個人情報の項目を出さない（個人に結び付かない集計だけ）。
層3 閲覧者の権限：申込状況は受付番号を持つ申込者だけが見られる。
層4 記録：設定変更（締切を含む）の履歴と、申込者向け画面の閲覧記録を残す（個人情報・受付番号は入れない）。
"""
import hashlib
import html
import os
import secrets
from typing import Literal

import psycopg
from fastapi import FastAPI, Header
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-form-privacy-lab"
VARIANT = "hardened-solution"

# 申込者向けに集計してよい項目（is_personal = FALSE かつここに載っているものだけ）。
# 列名を SQL に埋め込むため、許可した固定の列名だけを使う。
AGGREGATABLE_COLUMNS = {"part"}

app = FastAPI(title="lab form portal", docs_url=None, redoc_url=None, openapi_url=None)


class ApplicationIn(BaseModel):
    full_name: str = Field(min_length=1, max_length=40)
    age: int = Field(ge=1, le=120)
    gender: Literal["女性", "男性", "回答しない"]
    # 教材なので架空番号の形（090-0000-00xx）だけを受け付ける
    phone: str = Field(pattern=r"^090-0000-00[0-9]{2}$")
    part: Literal["ソプラノ", "アルト", "テノール", "バス"]
    stage_experience: Literal["あり", "なし"]


class SettingIn(BaseModel):
    results_visibility: Literal["off", "respondents"]


def db():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def bearer(authorization: str | None) -> str | None:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    tok = authorization[len("Bearer "):].strip()
    return tok or None


def no_store(resp: JSONResponse) -> JSONResponse:
    resp.headers["Cache-Control"] = "no-store"
    return resp


def err(status: int, detail: str) -> JSONResponse:
    return no_store(JSONResponse({"detail": detail}, status_code=status))


def find_staff(conn, authorization):
    tok = bearer(authorization)
    if not tok:
        return None
    return conn.execute(
        "SELECT staff_id, role FROM lab_staff WHERE token_sha256 = %s", (sha256_hex(tok),)
    ).fetchone()


def find_applicant(conn, form_id: int, authorization):
    tok = bearer(authorization)
    if not tok or not tok.startswith("rcpt_"):
        return None
    return conn.execute(
        "SELECT application_id, full_name, age, gender, phone, part, stage_experience "
        "FROM lab_applications WHERE form_id = %s AND receipt_sha256 = %s",
        (form_id, sha256_hex(tok)),
    ).fetchone()


def load_form(conn, form_id: int):
    return conn.execute(
        "SELECT form_id, title, accepting, results_visibility FROM lab_forms WHERE form_id = %s", (form_id,)
    ).fetchone()


def log_access(conn, form_id: int, kind: str, actor_ref: str | None, decision: str, returned_fields: int) -> None:
    # 個人情報・受付番号は入れない（申込番号だけ）
    conn.execute(
        "INSERT INTO lab_access_logs (form_id, endpoint_kind, actor_ref, decision, returned_fields) VALUES (%s, %s, %s, %s, %s)",
        (form_id, kind, actor_ref, decision, returned_fields),
    )


def public_summary(conn, form_id: int) -> list[dict]:
    """申込者向けの集計：個人情報でない項目の、値ごとの人数だけ。"""
    fields = conn.execute(
        "SELECT field_key, label FROM lab_form_fields WHERE form_id = %s AND is_personal = FALSE ORDER BY sort_order",
        (form_id,),
    ).fetchall()
    out = []
    for f in fields:
        col = f["field_key"]
        if col not in AGGREGATABLE_COLUMNS:
            continue
        rows = conn.execute(
            f"SELECT {col} AS value, count(*) AS n FROM lab_applications WHERE form_id = %s GROUP BY {col} ORDER BY {col}",
            (form_id,),
        ).fetchall()
        out.append({"key": col, "label": f["label"], "counts": [{"value": r["value"], "count": r["n"]} for r in rows]})
    return out


def record_change(conn, form_id, key, old, new, requested_by, approved_by, status):
    return conn.execute(
        "INSERT INTO lab_setting_changes (form_id, setting_key, old_value, new_value, requested_by, approved_by, status, decided_at) "
        "VALUES (%s, %s, %s, %s, %s, %s, %s, CASE WHEN %s THEN now() ELSE NULL END) RETURNING change_id",
        (form_id, key, str(old), str(new), requested_by, approved_by, status, status != "pending"),
    ).fetchone()["change_id"]


def require_admin(conn, authorization):
    staff = find_staff(conn, authorization)
    if not staff:
        return None, err(401, "authentication_required")
    if staff["role"] != "admin":
        return None, err(403, "admin_required")
    return staff, None


@app.get("/ready")
def ready():
    with db() as conn:
        conn.execute("SELECT 1").fetchone()
    return {"service": SERVICE_ID, "variant": VARIANT}


@app.get("/forms/{form_id}", response_class=HTMLResponse)
def form_page(form_id: int):
    # フォーム画面には申込状況を埋め込まない（申込状況は受付番号で API から確認する）
    with db() as conn:
        form = load_form(conn, form_id)
        if not form:
            return HTMLResponse("<h1>not found</h1>", status_code=404)
        body = (
            "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
            f"<title>{html.escape(form['title'])}</title></head><body>"
            f"<h1>{html.escape(form['title'])}</h1>"
            + ("<p>受付中です。</p>" if form["accepting"] else "<p>受付を終了しました。</p>")
            + "<p>申込内容の確認は、申込時にお知らせした受付番号で行えます。</p></body></html>"
        )
        return HTMLResponse(body, headers={"Cache-Control": "no-store"})


@app.post("/api/forms/{form_id}/applications")
def apply(form_id: int, body: ApplicationIn):
    with db() as conn:
        form = load_form(conn, form_id)
        if not form:
            return err(404, "form_not_found")
        if not form["accepting"]:
            return err(409, "form_closed")
        receipt = "rcpt_" + secrets.token_hex(12)
        row = conn.execute(
            "INSERT INTO lab_applications (form_id, receipt_sha256, full_name, age, gender, phone, part, stage_experience) "
            "VALUES (%s, %s, %s, %s, %s, %s, %s, %s) RETURNING application_id",
            (form_id, sha256_hex(receipt), body.full_name, body.age, body.gender, body.phone, body.part, body.stage_experience),
        ).fetchone()
        return no_store(JSONResponse({"application_id": row["application_id"], "receipt_code": receipt}, status_code=201))


@app.get("/api/forms/{form_id}/status")
def application_status(form_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        form = load_form(conn, form_id)
        if not form:
            return err(404, "form_not_found")
        me = find_applicant(conn, form_id, authorization)
        if not me:
            log_access(conn, form_id, "status", None, "denied_unauthenticated", 0)
            return err(401, "receipt_required")
        visible = form["results_visibility"] == "respondents"
        summary = public_summary(conn, form_id) if visible else []
        log_access(conn, form_id, "status", f"application:{me['application_id']}", "allowed", len(summary))
        return no_store(JSONResponse({
            "form_id": form_id,
            "accepting": form["accepting"],
            "results_visible": visible,
            "summary": summary,
        }))


@app.get("/api/forms/{form_id}/my-application")
def my_application(form_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        me = find_applicant(conn, form_id, authorization)
        if not me:
            log_access(conn, form_id, "my_application", None, "denied_unauthenticated", 0)
            return err(401, "receipt_required")
        log_access(conn, form_id, "my_application", f"application:{me['application_id']}", "allowed", 1)
        return no_store(JSONResponse(dict(me)))


@app.get("/admin/forms/{form_id}/settings")
def get_settings(form_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        staff = find_staff(conn, authorization)
        if not staff:
            return err(401, "authentication_required")
        form = load_form(conn, form_id)
        if not form:
            return err(404, "form_not_found")
        pending = conn.execute(
            "SELECT change_id, setting_key, new_value, requested_by FROM lab_setting_changes "
            "WHERE form_id = %s AND status = 'pending' ORDER BY change_id",
            (form_id,),
        ).fetchall()
        return no_store(JSONResponse({
            "form_id": form_id,
            "accepting": form["accepting"],
            "results_visibility": form["results_visibility"],
            "pending_changes": [dict(p) for p in pending],
        }))


@app.post("/admin/forms/{form_id}/close")
def close_form(form_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        staff, denied = require_admin(conn, authorization)
        if denied:
            return denied
        form = load_form(conn, form_id)
        if not form:
            return err(404, "form_not_found")
        # 締切は受付の終了だけ。表示設定には触れない。受付を止める方向の変更なので即時に反映し、履歴に残す。
        with conn.transaction():
            conn.execute("UPDATE lab_forms SET accepting = FALSE WHERE form_id = %s", (form_id,))
            record_change(conn, form_id, "accepting", str(form["accepting"]).lower(), "false",
                          staff["staff_id"], None, "applied")
        form = load_form(conn, form_id)
        return no_store(JSONResponse({"form_id": form_id, "accepting": form["accepting"],
                                      "results_visibility": form["results_visibility"]}))


@app.put("/admin/forms/{form_id}/settings")
def put_settings(form_id: int, body: SettingIn, authorization: str | None = Header(default=None)):
    with db() as conn:
        staff, denied = require_admin(conn, authorization)
        if denied:
            return denied
        form = load_form(conn, form_id)
        if not form:
            return err(404, "form_not_found")
        if body.results_visibility == "off":
            # 表示を止める方向の変更はすぐに反映する（止めるのを待たせない）
            with conn.transaction():
                conn.execute("UPDATE lab_forms SET results_visibility = 'off' WHERE form_id = %s", (form_id,))
                cid = record_change(conn, form_id, "results_visibility", form["results_visibility"], "off",
                                    staff["staff_id"], None, "applied")
            return no_store(JSONResponse({"change_id": cid, "status": "applied"}))
        # 表示を広げる変更は、別の管理者が承認するまで反映しない
        cid = record_change(conn, form_id, "results_visibility", form["results_visibility"], body.results_visibility,
                            staff["staff_id"], None, "pending")
        return no_store(JSONResponse({"change_id": cid, "status": "pending"}, status_code=202))


@app.post("/admin/forms/{form_id}/setting-changes/{change_id}/approve")
def approve_change(form_id: int, change_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        staff, denied = require_admin(conn, authorization)
        if denied:
            return denied
        ch = conn.execute(
            "SELECT change_id, setting_key, new_value, requested_by, status FROM lab_setting_changes "
            "WHERE change_id = %s AND form_id = %s",
            (change_id, form_id),
        ).fetchone()
        if not ch or ch["setting_key"] != "results_visibility":
            return err(404, "change_not_found")
        if ch["status"] != "pending":
            return err(409, "change_not_pending")
        if ch["requested_by"] == staff["staff_id"]:
            return err(403, "second_reviewer_required")
        with conn.transaction():
            upd = conn.execute(
                "UPDATE lab_setting_changes SET status = 'approved', approved_by = %s, decided_at = now() "
                "WHERE change_id = %s AND status = 'pending'",
                (staff["staff_id"], change_id),
            )
            if upd.rowcount != 1:
                return err(409, "change_not_pending")
            conn.execute("UPDATE lab_forms SET results_visibility = %s WHERE form_id = %s", (ch["new_value"], form_id))
        return no_store(JSONResponse({"change_id": change_id, "status": "approved"}))
