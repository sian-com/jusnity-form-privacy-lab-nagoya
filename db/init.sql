-- 教材用の架空データベース初期化スクリプト（solution：表ごと・列ごとの最小権限、追記専用の記録）
-- 登場する氏名・電話番号・フォームはすべて架空です。

CREATE ROLE lab_form_app WITH LOGIN PASSWORD 'lab_form_app_demo_pass' NOSUPERUSER NOCREATEDB NOCREATEROLE;
GRANT CONNECT ON DATABASE lab_form_portal TO lab_form_app;
GRANT USAGE ON SCHEMA public TO lab_form_app;

-- 管理画面の担当者（admin：設定変更できる／viewer：見るだけ）
CREATE TABLE lab_staff (
    staff_id INTEGER PRIMARY KEY,
    display_name TEXT NOT NULL,
    role TEXT NOT NULL CHECK (role IN ('admin', 'viewer')),
    token_sha256 TEXT NOT NULL UNIQUE CHECK (char_length(token_sha256) = 64)
);

INSERT INTO lab_staff (staff_id, display_name, role, token_sha256) VALUES
    (1, '架空担当者A', 'admin',  encode(sha256('tok_admin_alpha'::bytea), 'hex')),
    (2, '架空担当者B', 'admin',  encode(sha256('tok_admin_bravo'::bytea), 'hex')),
    (3, '架空閲覧担当C', 'viewer', encode(sha256('tok_staff_viewer'::bytea), 'hex'));

CREATE TABLE lab_forms (
    form_id INTEGER PRIMARY KEY,
    title TEXT NOT NULL,
    accepting BOOLEAN NOT NULL DEFAULT TRUE,
    -- off：申込者に申込状況を見せない／respondents：フォーム画面で申込状況を見せる
    results_visibility TEXT NOT NULL DEFAULT 'off' CHECK (results_visibility IN ('off', 'respondents'))
);

INSERT INTO lab_forms (form_id, title, accepting, results_visibility) VALUES
    (1, '架空ホール 合唱出演申込フォーム（教材用）', TRUE, 'off');

CREATE TABLE lab_form_fields (
    form_id INTEGER NOT NULL REFERENCES lab_forms(form_id),
    field_key TEXT NOT NULL,
    label TEXT NOT NULL,
    is_personal BOOLEAN NOT NULL,
    sort_order INTEGER NOT NULL,
    PRIMARY KEY (form_id, field_key)
);

INSERT INTO lab_form_fields (form_id, field_key, label, is_personal, sort_order) VALUES
    (1, 'full_name',        '氏名',             TRUE,  1),
    (1, 'age',              '年齢',             TRUE,  2),
    (1, 'gender',           '性別',             TRUE,  3),
    (1, 'phone',            '電話番号',         TRUE,  4),
    (1, 'part',             '希望パート',       FALSE, 5),
    (1, 'stage_experience', '舞台への出演経験', TRUE,  6);

CREATE TABLE lab_applications (
    application_id SERIAL PRIMARY KEY,
    form_id INTEGER NOT NULL REFERENCES lab_forms(form_id),
    receipt_sha256 TEXT NOT NULL UNIQUE CHECK (char_length(receipt_sha256) = 64),
    full_name TEXT NOT NULL,
    age INTEGER NOT NULL,
    gender TEXT NOT NULL,
    phone TEXT NOT NULL,
    part TEXT NOT NULL,
    stage_experience TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 架空の申込者33名（氏名は 11の姓 × 3の名、電話は 090-0000-0001〜0033）
INSERT INTO lab_applications (form_id, receipt_sha256, full_name, age, gender, phone, part, stage_experience)
SELECT
    1,
    encode(sha256((md5(random()::text || clock_timestamp()::text) || ':' || i)::bytea), 'hex'),
    (ARRAY['山田','佐藤','鈴木','高橋','田中','伊藤','渡辺','中村','小林','加藤','吉田'])[((i - 1) / 3) + 1]
        || ' ' || (ARRAY['太郎','花子','一郎'])[((i - 1) % 3) + 1],
    18 + (i * 7) % 50,
    (ARRAY['女性','男性','回答しない'])[(i % 3) + 1],
    '090-0000-00' || lpad(i::text, 2, '0'),
    (ARRAY['ソプラノ','アルト','テノール','バス'])[(i % 4) + 1],
    (ARRAY['あり','なし'])[(i % 2) + 1]
FROM generate_series(1, 33) AS i;

-- 設定変更の履歴（誰が依頼し誰が確認したか）
CREATE TABLE lab_setting_changes (
    change_id SERIAL PRIMARY KEY,
    form_id INTEGER NOT NULL REFERENCES lab_forms(form_id),
    setting_key TEXT NOT NULL,
    old_value TEXT NOT NULL,
    new_value TEXT NOT NULL,
    requested_by INTEGER NOT NULL REFERENCES lab_staff(staff_id),
    approved_by INTEGER REFERENCES lab_staff(staff_id),
    status TEXT NOT NULL CHECK (status IN ('pending', 'approved', 'applied')),
    requested_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    decided_at TIMESTAMPTZ
);

-- 申込者向け画面へのアクセス記録（アプリは INSERT だけ。読み取り・書き換え・削除はできない）
CREATE TABLE lab_access_logs (
    log_id BIGSERIAL PRIMARY KEY,
    form_id INTEGER NOT NULL,
    endpoint_kind TEXT NOT NULL,
    actor_ref TEXT,
    decision TEXT NOT NULL,
    returned_fields INTEGER NOT NULL DEFAULT 0,
    logged_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- アプリ接続ロールの権限（必要な表・列・操作だけ）
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
GRANT SELECT ON lab_staff, lab_forms, lab_form_fields TO lab_form_app;
GRANT UPDATE (accepting, results_visibility) ON lab_forms TO lab_form_app;
GRANT SELECT, INSERT ON lab_applications TO lab_form_app;
GRANT USAGE ON SEQUENCE lab_applications_application_id_seq TO lab_form_app;
-- 設定変更の履歴：追加と、承認に使う status / approved_by / decided_at の3列の更新だけ
-- （削除と、setting_key・old_value・new_value・requested_by などの書き換えは不可。
--   3列は承認済みの行でも DB の権限では更新できるため、二重承認はアプリ側で status = 'pending' の行だけを更新して防ぐ）
GRANT SELECT, INSERT ON lab_setting_changes TO lab_form_app;
GRANT UPDATE (status, approved_by, decided_at) ON lab_setting_changes TO lab_form_app;
GRANT USAGE ON SEQUENCE lab_setting_changes_change_id_seq TO lab_form_app;
-- アクセス記録：追記だけ
GRANT INSERT ON lab_access_logs TO lab_form_app;
GRANT USAGE ON SEQUENCE lab_access_logs_log_id_seq TO lab_form_app;
