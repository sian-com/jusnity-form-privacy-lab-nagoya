"""教材用の架空申込フォーム（main：脆弱性のある構成）。

実在するフォームサービスや団体のシステムを写したものではありません。
公式発表で公表された「締切の操作のときに申込状況を表示する設定にしてしまった」という
構造だけを、自作の小さなアプリで再現しています。
"""
import hashlib
import html
import os
import random
import secrets
from typing import Literal

import psycopg
from fastapi import FastAPI, Header
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-form-privacy-lab"
VARIANT = "vulnerable-main"

# 設定変更を2人目が確認してから反映するか（構成の既定値が false のまま）
REQUIRE_SECOND_REVIEW = os.environ.get("LAB_REQUIRE_SECOND_REVIEW", "false").strip().lower() == "true"

# 管理画面の「受付を締め切る」ボタンが送る設定一式。
# 締切と同時に「申込状況を申込者に表示する」も有効になってしまう。
CLOSE_PRESET = {"accepting": False, "results_visibility": "respondents"}

STATUS_COLUMNS = ("full_name", "age", "gender", "phone", "part", "stage_experience")

app = FastAPI(title="lab form portal")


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


def err(status: int, detail: str) -> JSONResponse:
    return JSONResponse({"detail": detail}, status_code=status)


def find_staff(conn, authorization):
    tok = bearer(authorization)
    if not tok:
        return None
    return conn.execute(
        "SELECT staff_id, role FROM lab_staff WHERE token_sha256 = %s", (sha256_hex(tok),)
    ).fetchone()


def find_applicant(conn, form_id: int, authorization):
    tok = bearer(authorization)
    if not tok:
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


def status_fields(conn, form_id: int) -> list[dict]:
    """申込状況：項目ごとに全申込者の値を集め、項目ごとに並びを混ぜて返す。"""
    fields = conn.execute(
        "SELECT field_key, label FROM lab_form_fields WHERE form_id = %s ORDER BY sort_order", (form_id,)
    ).fetchall()
    rows = conn.execute(
        "SELECT full_name, age, gender, phone, part, stage_experience FROM lab_applications WHERE form_id = %s",
        (form_id,),
    ).fetchall()
    out = []
    for f in fields:
        if f["field_key"] not in STATUS_COLUMNS:
            continue
        values = [str(r[f["field_key"]]) for r in rows]
        random.shuffle(values)
        out.append({"key": f["field_key"], "label": f["label"], "values": values})
    return out


@app.get("/ready")
def ready():
    with db() as conn:
        conn.execute("SELECT 1").fetchone()
    return {"service": SERVICE_ID, "variant": VARIANT}


@app.get("/forms/{form_id}", response_class=HTMLResponse)
def form_page(form_id: int):
    with db() as conn:
        form = load_form(conn, form_id)
        if not form:
            return HTMLResponse("<h1>not found</h1>", status_code=404)
        parts = [
            "<!doctype html><html lang='ja'><head><meta charset='utf-8'>",
            f"<title>{html.escape(form['title'])}</title></head><body>",
            f"<h1>{html.escape(form['title'])}</h1>",
            "<p>受付中です。</p>" if form["accepting"] else "<p>受付を終了しました。</p>",
        ]
        if form["results_visibility"] == "respondents":
            parts.append("<section id='application-status'><h2>申込状況</h2>")
            for f in status_fields(conn, form_id):
                parts.append(f"<h3>{html.escape(f['label'])}</h3><ul>")
                parts.extend(f"<li>{html.escape(v)}</li>" for v in f["values"])
                parts.append("</ul>")
            parts.append("</section>")
        parts.append("</body></html>")
        return HTMLResponse("".join(parts))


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
        return JSONResponse({"application_id": row["application_id"], "receipt_code": receipt}, status_code=201)


@app.get("/api/forms/{form_id}/status")
def application_status(form_id: int):
    # 申込者向けの申込状況。誰が見ているかを確かめず、記録も残さない。
    with db() as conn:
        form = load_form(conn, form_id)
        if not form:
            return err(404, "form_not_found")
        visible = form["results_visibility"] == "respondents"
        return {
            "form_id": form_id,
            "accepting": form["accepting"],
            "results_visible": visible,
            "fields": status_fields(conn, form_id) if visible else [],
        }


@app.get("/api/forms/{form_id}/my-application")
def my_application(form_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        me = find_applicant(conn, form_id, authorization)
        if not me:
            return err(401, "receipt_required")
        return dict(me)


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
        return {
            "form_id": form_id,
            "accepting": form["accepting"],
            "results_visibility": form["results_visibility"],
            "pending_changes": [dict(p) for p in pending],
        }


@app.post("/admin/forms/{form_id}/close")
def close_form(form_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        staff = find_staff(conn, authorization)
        if not staff:
            return err(401, "authentication_required")
        if staff["role"] != "admin":
            return err(403, "admin_required")
        if not load_form(conn, form_id):
            return err(404, "form_not_found")
        # 締切のつもりの操作で、表示設定まで一緒に書き換わる（履歴も残らない）
        conn.execute(
            "UPDATE lab_forms SET accepting = %s, results_visibility = %s WHERE form_id = %s",
            (CLOSE_PRESET["accepting"], CLOSE_PRESET["results_visibility"], form_id),
        )
        form = load_form(conn, form_id)
        return {"form_id": form_id, "accepting": form["accepting"], "results_visibility": form["results_visibility"]}


@app.put("/admin/forms/{form_id}/settings")
def put_settings(form_id: int, body: SettingIn, authorization: str | None = Header(default=None)):
    with db() as conn:
        staff = find_staff(conn, authorization)
        if not staff:
            return err(401, "authentication_required")
        if staff["role"] != "admin":
            return err(403, "admin_required")
        form = load_form(conn, form_id)
        if not form:
            return err(404, "form_not_found")
        if REQUIRE_SECOND_REVIEW:
            row = conn.execute(
                "INSERT INTO lab_setting_changes (form_id, setting_key, old_value, new_value, requested_by, status) "
                "VALUES (%s, 'results_visibility', %s, %s, %s, 'pending') RETURNING change_id",
                (form_id, form["results_visibility"], body.results_visibility, staff["staff_id"]),
            ).fetchone()
            return JSONResponse({"change_id": row["change_id"], "status": "pending"}, status_code=202)
        # 2人目の確認なしで即時に反映し、依頼者自身を確認者として記録する
        with conn.transaction():
            row = conn.execute(
                "INSERT INTO lab_setting_changes (form_id, setting_key, old_value, new_value, requested_by, approved_by, status, decided_at) "
                "VALUES (%s, 'results_visibility', %s, %s, %s, %s, 'applied', now()) RETURNING change_id",
                (form_id, form["results_visibility"], body.results_visibility, staff["staff_id"], staff["staff_id"]),
            ).fetchone()
            conn.execute(
                "UPDATE lab_forms SET results_visibility = %s WHERE form_id = %s", (body.results_visibility, form_id)
            )
        return {"change_id": row["change_id"], "status": "applied"}


@app.post("/admin/forms/{form_id}/setting-changes/{change_id}/approve")
def approve_change(form_id: int, change_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        staff = find_staff(conn, authorization)
        if not staff:
            return err(401, "authentication_required")
        if staff["role"] != "admin":
            return err(403, "admin_required")
        ch = conn.execute(
            "SELECT change_id, setting_key, new_value, requested_by, status FROM lab_setting_changes "
            "WHERE change_id = %s AND form_id = %s",
            (change_id, form_id),
        ).fetchone()
        if not ch or ch["setting_key"] != "results_visibility":
            return err(404, "change_not_found")
        if ch["status"] != "pending":
            return err(409, "change_not_pending")
        # 依頼者本人による承認も通ってしまう
        with conn.transaction():
            conn.execute(
                "UPDATE lab_setting_changes SET status = 'approved', approved_by = %s, decided_at = now() WHERE change_id = %s",
                (staff["staff_id"], change_id),
            )
            conn.execute(
                "UPDATE lab_forms SET results_visibility = %s WHERE form_id = %s", (ch["new_value"], form_id)
            )
        return {"change_id": change_id, "status": "approved"}
