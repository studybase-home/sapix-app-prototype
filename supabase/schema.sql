-- =====================================================================
-- SAPIX対策アプリ 独立サイト版 Supabase スキーマ
-- 設計書: ~/workspace/sapix-app/supabase-schema-design.md（2026-11-29）
-- プロジェクト: sapix-app (ref: ojuhkndnxwwjwlkxzirb, Northeast Asia / Tokyo)
-- 適用方法: Supabaseダッシュボードの SQL Editor に貼って実行する。
-- 内容: テーブル39件、インデックス、ビュー3件、RLSポリシー、Storageバケット5件。
-- 含まないもの: RPC（apply_client_op / set_photo_verdict / submit_read_quiz /
--   exchange_coin_item）はフェーズ2接続実装で別途作成する。
-- 秘密情報（APIキー・パスワード）はこのファイルに含まれない。
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 共通: updated_at 自動更新トリガー関数
-- ---------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- ロール判定ヘルパー関数（app_role / is_parent / is_child_or_parent）は
-- profiles テーブルに依存するため、第9章（RLS）の直前で定義する。

-- =====================================================================
-- 1. 認証・設定
-- =====================================================================

-- 1. profiles（Supabase Authと1対1）
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  role text not null check (role in ('child', 'parent', 'operator')),
  display_name text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.profiles
  for each row execute function public.set_updated_at();

-- 2. settings（キー・バリュー設定）
create table public.settings (
  key text primary key,
  value text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.settings
  for each row execute function public.set_updated_at();

-- =====================================================================
-- 2. マスタ（テスト・成績・教材・問題）
-- =====================================================================

-- 3. tests（SAPIXテスト）
create table public.tests (
  id bigint generated always as identity primary key,
  legacy_id bigint unique,
  name text not null,
  test_date date not null,
  range_text text not null default '',
  note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_tests_test_date on public.tests (test_date);
create trigger trg_set_updated_at before update on public.tests
  for each row execute function public.set_updated_at();

-- 4. scores（テストの教科別成績）
create table public.scores (
  id bigint generated always as identity primary key,
  test_id bigint not null references public.tests (id),
  subject text not null check (subject in ('算数', '国語', '理科', '社会')),
  score numeric not null,
  max_score numeric,
  average_score numeric,
  deviation numeric,
  note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_scores_test_id on public.scores (test_id);
create trigger trg_set_updated_at before update on public.scores
  for each row execute function public.set_updated_at();

-- 5. test_advices（作戦の書。テスト1件に1文書）
create table public.test_advices (
  id bigint generated always as identity primary key,
  test_id bigint not null unique references public.tests (id),
  title text not null,
  body text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.test_advices
  for each row execute function public.set_updated_at();

-- 6. materials（教材ユニット）
create table public.materials (
  id bigint generated always as identity primary key,
  legacy_id bigint unique,
  week_label text not null default '',
  subject text not null,
  material_type text not null,
  title text not null,
  problem_count int not null check (problem_count >= 0),
  difficulty text not null default '基礎' check (difficulty in ('基礎', '標準', '★★★')),
  note text not null default '',
  new_ack_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_materials_subject_week on public.materials (subject, week_label);
create trigger trg_set_updated_at before update on public.materials
  for each row execute function public.set_updated_at();

-- 7. material_problem_difficulties（問題番号ごとの難易度上書き）
create table public.material_problem_difficulties (
  id bigint generated always as identity primary key,
  material_id bigint not null references public.materials (id),
  problem_no int not null,
  difficulty text not null default '基礎' check (difficulty in ('基礎', '標準', '★★★')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (material_id, problem_no)
);
create trigger trg_set_updated_at before update on public.material_problem_difficulties
  for each row execute function public.set_updated_at();

-- 8. material_problems（教材の問題文）
create table public.material_problems (
  id bigint generated always as identity primary key,
  material_id bigint not null references public.materials (id),
  problem_no int not null,
  prompt text not null,
  answer text not null default '',
  explanation text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (material_id, problem_no)
);
create trigger trg_set_updated_at before update on public.material_problems
  for each row execute function public.set_updated_at();

-- 9. items（練習問題）
create table public.items (
  id bigint generated always as identity primary key,
  legacy_id bigint unique,
  subject text not null,
  category text not null,
  title text not null,
  prompt text not null,
  answer text not null default '',
  explanation text not null default '',
  choices jsonb,
  week_label text not null default '',
  difficulty text not null default '基礎' check (difficulty in ('基礎', '標準', '★★★')),
  test_id bigint references public.tests (id),
  sort_order int not null default 0,
  new_ack_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_items_subject_category_week on public.items (subject, category, week_label);
create index idx_items_test_id on public.items (test_id);
create trigger trg_set_updated_at before update on public.items
  for each row execute function public.set_updated_at();

-- 10. item_figures（問題への図。実体はStorage item-figures）
create table public.item_figures (
  id bigint generated always as identity primary key,
  item_id bigint not null references public.items (id) on delete cascade,
  storage_path text not null,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_item_figures_item_id on public.item_figures (item_id);
create trigger trg_set_updated_at before update on public.item_figures
  for each row execute function public.set_updated_at();

-- 11. kiso_patterns（基礎トレ集計期間のラベル）
create table public.kiso_patterns (
  id bigint generated always as identity primary key,
  period_start date not null unique,
  label text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.kiso_patterns
  for each row execute function public.set_updated_at();

-- 12. kiso_problems（基礎トレの問題文。参照用）
create table public.kiso_problems (
  id bigint generated always as identity primary key,
  record_date date not null,
  problem_no int not null check (problem_no between 1 and 10),
  prompt text not null,
  answer text not null default '',
  explanation text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (record_date, problem_no)
);
create trigger trg_set_updated_at before update on public.kiso_problems
  for each row execute function public.set_updated_at();

-- 13. read_quizzes（「テキストを読む」理解確認クイズ定義）
create table public.read_quizzes (
  id bigint generated always as identity primary key,
  subject text not null check (subject in ('理科', '社会')),
  week_label text not null,
  title text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (subject, week_label)
);
create trigger trg_set_updated_at before update on public.read_quizzes
  for each row execute function public.set_updated_at();

-- 14. read_quiz_questions（理解確認クイズの問題）
-- answer（正解）はサーバー側だけが持つ。取得RPCでは返さない。
create table public.read_quiz_questions (
  id bigint generated always as identity primary key,
  quiz_id bigint not null references public.read_quizzes (id) on delete cascade,
  sort_order int not null default 0,
  prompt text not null,
  choices jsonb not null default '[]'::jsonb,
  answer text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_read_quiz_questions_quiz_id on public.read_quiz_questions (quiz_id);
create trigger trg_set_updated_at before update on public.read_quiz_questions
  for each row execute function public.set_updated_at();

-- 15. homework_items（宿題セットの項目定義）
create table public.homework_items (
  id bigint generated always as identity primary key,
  legacy_id bigint unique,
  subject text not null,
  name text not null,
  step_no int,
  is_heading boolean not null default false,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.homework_items
  for each row execute function public.set_updated_at();

-- 16. material_slots（教材の枠。授業日×教材種別）
create table public.material_slots (
  id bigint generated always as identity primary key,
  slot_key text not null unique,
  lesson_date date not null,
  d_number text not null default '',
  subject text not null,
  slot_kind text not null,
  title text not null default '',
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_material_slots_lesson_date on public.material_slots (lesson_date);
create trigger trg_set_updated_at before update on public.material_slots
  for each row execute function public.set_updated_at();

-- 17. slot_scans（教材枠のスキャン状況。行が無い枠＝「まだ」）
create table public.slot_scans (
  id bigint generated always as identity primary key,
  slot_id bigint not null unique references public.material_slots (id),
  status text not null default 'full' check (status in ('partial', 'full')),
  note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.slot_scans
  for each row execute function public.set_updated_at();

-- 18. stumbling_notes（つまずきポイント）
create table public.stumbling_notes (
  id bigint generated always as identity primary key,
  legacy_id bigint unique,
  point_key text not null unique,
  subject text not null default '',
  place text not null default '',
  title text not null default '',
  weak_point text not null default '',
  teaching_point text not null default '',
  explanation text not null default '',
  source text not null default 'record' check (source in ('record', 'observation')),
  memo text not null default '',
  on_hold boolean not null default false,
  print_id text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.stumbling_notes
  for each row execute function public.set_updated_at();

-- =====================================================================
-- 3. 記録
-- =====================================================================

-- 19. item_attempts（項目の○×試行履歴。追記型）
create table public.item_attempts (
  id bigint generated always as identity primary key,
  item_id bigint not null references public.items (id),
  status text not null check (status in ('correct', 'wrong')),
  critical boolean not null default false,
  mistake_type text check (mistake_type is null or mistake_type in ('計算ミス', '式が立てられない', '知識不足', '読み違い')),
  attempted_on date not null,
  client_op_id text unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_item_attempts_item_date on public.item_attempts (item_id, attempted_on);
create index idx_item_attempts_attempted_on on public.item_attempts (attempted_on);
create trigger trg_set_updated_at before update on public.item_attempts
  for each row execute function public.set_updated_at();

-- 20. material_records（教材の問題番号ごとの○×。上書き型）
create table public.material_records (
  id bigint generated always as identity primary key,
  material_id bigint not null references public.materials (id),
  problem_no int not null,
  status text not null check (status in ('correct', 'wrong')),
  critical boolean not null default false,
  mistake_type text check (mistake_type is null or mistake_type in ('計算ミス', '式が立てられない', '知識不足', '読み違い')),
  recorded_on date not null,
  client_op_id text unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (material_id, problem_no)
);
create trigger trg_set_updated_at before update on public.material_records
  for each row execute function public.set_updated_at();

-- 21. kiso_records（基礎トレの○×。日付×番号、上書き型）
create table public.kiso_records (
  id bigint generated always as identity primary key,
  record_date date not null,
  problem_no int not null check (problem_no between 1 and 10),
  status text not null check (status in ('correct', 'wrong')),
  critical boolean not null default false,
  client_op_id text unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (record_date, problem_no)
);
create trigger trg_set_updated_at before update on public.kiso_records
  for each row execute function public.set_updated_at();

-- 22. homework_checks（宿題チェック。授業日×項目、上書き型）
-- item_id にはFKを付けない（宿題セットから項目が削除されても過去のチェックを残す）。
create table public.homework_checks (
  id bigint generated always as identity primary key,
  lesson_date date not null,
  item_id bigint not null,
  done boolean not null default false,
  client_op_id text unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (lesson_date, item_id)
);
create trigger trg_set_updated_at before update on public.homework_checks
  for each row execute function public.set_updated_at();

-- 23. review_states（ふくしゅう。間隔反復の階段状態）
create table public.review_states (
  id bigint generated always as identity primary key,
  problem_key text not null unique,
  stage int not null default 0 check (stage between 0 and 4),
  last_date date not null,
  streak int not null default 0,
  graduated boolean not null default false,
  graduated_on date,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_review_states_graduated_last on public.review_states (graduated, last_date);
create trigger trg_set_updated_at before update on public.review_states
  for each row execute function public.set_updated_at();

-- 24. read_quiz_attempts（理解確認クイズの挑戦状態）
create table public.read_quiz_attempts (
  id bigint generated always as identity primary key,
  unit_key text not null unique,
  attempts int not null default 0,
  last_correct int not null default 0,
  total int not null default 0,
  passed boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.read_quiz_attempts
  for each row execute function public.set_updated_at();

-- 25. teach_records（「教えた」記録。台帳転記印つき）
create table public.teach_records (
  id bigint generated always as identity primary key,
  note_id bigint not null references public.stumbling_notes (id),
  teacher text not null check (teacher in ('父', '母')),
  taught_on date not null,
  exported_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_teach_records_note_id on public.teach_records (note_id);
create trigger trg_set_updated_at before update on public.teach_records
  for each row execute function public.set_updated_at();

-- 26. support_messages（援軍メッセージ）
create table public.support_messages (
  id bigint generated always as identity primary key,
  message text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.support_messages
  for each row execute function public.set_updated_at();

-- =====================================================================
-- 4. 写真・確認フロー
-- =====================================================================

-- 27. unit_declarations（学習単位ごとの「やった」宣言／「読んだ」報告）
create table public.unit_declarations (
  id bigint generated always as identity primary key,
  unit_key text not null unique,
  unit_label text not null default '',
  declared_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.unit_declarations
  for each row execute function public.set_updated_at();

-- 28. proof_photos（確認用写真と判定結果。実体はStorage proof-photos）
-- 判定の書き戻し（status・宣言列・verified_at）は service_role のみ（RLSポリシー参照）。
-- marking_errors / wrong_problems は「再判定で渡されなかった場合は上書きしない」
-- 運用を RPC（set_photo_verdict）側で維持する。
create table public.proof_photos (
  id bigint generated always as identity primary key,
  unit_key text not null,
  unit_label text not null default '',
  storage_path text not null,
  status text not null default 'pending' check (status in ('pending', 'verified', 'unchecked', 'unverifiable')),
  note text not null default '',
  kiso_marks jsonb,
  kakunin_full boolean not null default false,
  kakunin_progress int not null default 0,
  marking_errors jsonb not null default '[]'::jsonb,
  wrong_problems jsonb not null default '[]'::jsonb,
  marks jsonb,
  verified_at timestamptz,
  seen_at timestamptz,
  parent_ack_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_proof_photos_status_created on public.proof_photos (status, created_at);
create index idx_proof_photos_unit_key on public.proof_photos (unit_key);
create trigger trg_set_updated_at before update on public.proof_photos
  for each row execute function public.set_updated_at();

-- 29. item_photos（項目に紐づく練習写真。実体はStorage item-photos）
create table public.item_photos (
  id bigint generated always as identity primary key,
  item_id bigint references public.items (id),
  storage_path text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_item_photos_item_id on public.item_photos (item_id);
create trigger trg_set_updated_at before update on public.item_photos
  for each row execute function public.set_updated_at();

-- 30. slot_photos（教材枠への写真。実体はStorage slot-photos）
create table public.slot_photos (
  id bigint generated always as identity primary key,
  slot_id bigint not null references public.material_slots (id),
  storage_path text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index idx_slot_photos_slot_id on public.slot_photos (slot_id);
create trigger trg_set_updated_at before update on public.slot_photos
  for each row execute function public.set_updated_at();

-- =====================================================================
-- 5. 依頼（processed_at が入るまで未処理）
-- =====================================================================

-- 31. mail_import_requests（メール取り込み依頼）
create table public.mail_import_requests (
  id bigint generated always as identity primary key,
  requested_at timestamptz not null default now(),
  processed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.mail_import_requests
  for each row execute function public.set_updated_at();

-- 32. scan_update_requests（スキャン更新依頼）
create table public.scan_update_requests (
  id bigint generated always as identity primary key,
  requested_at timestamptz not null default now(),
  processed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.scan_update_requests
  for each row execute function public.set_updated_at();

-- 33. homework_check_requests（「Museに確認してもらう」依頼）
-- homework_item_id にはFKを付けない（項目が削除されても依頼を残す）。
create table public.homework_check_requests (
  id bigint generated always as identity primary key,
  homework_item_id bigint not null,
  item_name text not null default '',
  subject text not null default '',
  lesson_date date not null,
  requested_at timestamptz not null default now(),
  processed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.homework_check_requests
  for each row execute function public.set_updated_at();

-- =====================================================================
-- 6. ゲーム（保存するのは算出で再現できないものだけ）
-- =====================================================================

-- 34. coin_events（コイン出入り台帳。残高＝amount合計。行は消さない）
create table public.coin_events (
  id bigint generated always as identity primary key,
  amount int not null,
  kind text not null check (kind in ('review_correct', 'graduate_bonus', 'quest_chest', 'exchange', 'points_convert')),
  ref_key text not null unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.coin_events
  for each row execute function public.set_updated_at();

-- 35. owned_accessories（コイン交換で入手した装備）
create table public.owned_accessories (
  id bigint generated always as identity primary key,
  item_key text not null unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.owned_accessories
  for each row execute function public.set_updated_at();

-- 36. monster_companions（仲間になったモンスター）
create table public.monster_companions (
  id bigint generated always as identity primary key,
  date date not null unique,
  monster_index int not null,
  monster_color text not null,
  collected_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.monster_companions
  for each row execute function public.set_updated_at();

-- 37. monster_missed（取り逃がしたモンスター）
create table public.monster_missed (
  id bigint generated always as identity primary key,
  date date not null unique,
  monster_index int not null,
  monster_color text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.monster_missed
  for each row execute function public.set_updated_at();

-- 38. quest_day_snapshots（クエスト達成の日次観測スナップショット）
create table public.quest_day_snapshots (
  id bigint generated always as identity primary key,
  date date not null unique,
  cleared boolean not null default false,
  monster_index int not null,
  monster_color text not null,
  stage int,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger trg_set_updated_at before update on public.quest_day_snapshots
  for each row execute function public.set_updated_at();

-- =====================================================================
-- 7. 同期
-- =====================================================================

-- 39. applied_client_ops（オフライン後送の冪等台帳）
-- クライアントからの直接アクセスは不可（RLSポリシーなし）。RPC内部でのみ使う。
create table public.applied_client_ops (
  op_id text primary key,
  action text not null,
  result_json jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

-- =====================================================================
-- 8. 読み取り用ビュー（モニター・台帳同期の差分取得用）
-- security_invoker = true で、呼び出し側のRLSを尊重する。
-- =====================================================================

-- item_attempts に項目の教科・カテゴリ・週ラベル・タイトルを付けたもの
create view public.v_recent_attempts with (security_invoker = true) as
select
  a.id,
  a.item_id,
  a.status,
  a.critical,
  a.mistake_type,
  a.attempted_on,
  a.client_op_id,
  a.created_at,
  i.subject,
  i.category,
  i.week_label,
  i.title
from public.item_attempts a
join public.items i on i.id = a.item_id;

-- unit_key ごとの写真ロールアップ
create view public.v_proof_photo_summary with (security_invoker = true) as
select
  unit_key,
  max(unit_label) as unit_label,
  count(*) as total_count,
  count(*) filter (where status = 'pending') as pending_count,
  count(*) filter (where status = 'verified') as verified_count,
  max(created_at) as latest_at
from public.proof_photos
group by unit_key;

-- kiso_records の日別集計
create view public.v_kiso_daily with (security_invoker = true) as
select
  record_date,
  count(*) as total_count,
  count(*) filter (where status = 'correct') as correct_count,
  count(*) filter (where status = 'wrong') as wrong_count,
  count(*) filter (where critical) as critical_count
from public.kiso_records
group by record_date;

-- =====================================================================
-- ロール判定ヘルパー（RLSポリシーから使う）
-- profiles を security definer で読むため、RLS再帰を避けられる。
-- SQL言語関数は作成時に参照テーブルを検証するため、profiles の作成後に置く。
-- ---------------------------------------------------------------------
create or replace function public.app_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select role from public.profiles where id = auth.uid()
$$;

create or replace function public.is_parent()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(public.app_role() = 'parent', false)
$$;

create or replace function public.is_child_or_parent()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(public.app_role() in ('child', 'parent'), false)
$$;

-- =====================================================================
-- 9. RLS（Row Level Security）
-- 方針（設計書 第6章）:
-- - 全テーブルでRLSを有効化し、anon にはポリシーを付けない（読み書き不可）。
-- - 読み取り: authenticated の全roleに select を許可（出し分けは画面側）。
-- - 記録の書き込み: child / parent。実際の記録経路は後送RPC apply_client_op
--   （security definer）に寄せる前提で、直接書き込みも当面は許可する
--   （RPC限定にするかはフェーズ2接続実装時に確定する未確定事項）。
-- - マスタの書き込み: parent のみ（運用登録は service_role）。
-- - 判定の書き戻し: service_role のみ（RLSをバイパスするためポリシー不要）。
-- - coin_events / owned_accessories: 書き込みポリシーなし（RPC経由のみ）。
-- - applied_client_ops: ポリシーなし（RPC内部専用）。
-- =====================================================================

alter table public.profiles enable row level security;
alter table public.settings enable row level security;
alter table public.tests enable row level security;
alter table public.scores enable row level security;
alter table public.test_advices enable row level security;
alter table public.materials enable row level security;
alter table public.material_problem_difficulties enable row level security;
alter table public.material_problems enable row level security;
alter table public.items enable row level security;
alter table public.item_figures enable row level security;
alter table public.kiso_patterns enable row level security;
alter table public.kiso_problems enable row level security;
alter table public.read_quizzes enable row level security;
alter table public.read_quiz_questions enable row level security;
alter table public.homework_items enable row level security;
alter table public.material_slots enable row level security;
alter table public.slot_scans enable row level security;
alter table public.stumbling_notes enable row level security;
alter table public.item_attempts enable row level security;
alter table public.material_records enable row level security;
alter table public.kiso_records enable row level security;
alter table public.homework_checks enable row level security;
alter table public.review_states enable row level security;
alter table public.read_quiz_attempts enable row level security;
alter table public.teach_records enable row level security;
alter table public.support_messages enable row level security;
alter table public.unit_declarations enable row level security;
alter table public.proof_photos enable row level security;
alter table public.item_photos enable row level security;
alter table public.slot_photos enable row level security;
alter table public.mail_import_requests enable row level security;
alter table public.scan_update_requests enable row level security;
alter table public.homework_check_requests enable row level security;
alter table public.coin_events enable row level security;
alter table public.owned_accessories enable row level security;
alter table public.monster_companions enable row level security;
alter table public.monster_missed enable row level security;
alter table public.quest_day_snapshots enable row level security;
alter table public.applied_client_ops enable row level security;

-- ---- 読み取り: authenticated 全role（全テーブル共通） ----
create policy "select_authenticated" on public.profiles for select to authenticated using (true);
create policy "select_authenticated" on public.settings for select to authenticated using (true);
create policy "select_authenticated" on public.tests for select to authenticated using (true);
create policy "select_authenticated" on public.scores for select to authenticated using (true);
create policy "select_authenticated" on public.test_advices for select to authenticated using (true);
create policy "select_authenticated" on public.materials for select to authenticated using (true);
create policy "select_authenticated" on public.material_problem_difficulties for select to authenticated using (true);
create policy "select_authenticated" on public.material_problems for select to authenticated using (true);
create policy "select_authenticated" on public.items for select to authenticated using (true);
create policy "select_authenticated" on public.item_figures for select to authenticated using (true);
create policy "select_authenticated" on public.kiso_patterns for select to authenticated using (true);
create policy "select_authenticated" on public.kiso_problems for select to authenticated using (true);
create policy "select_authenticated" on public.read_quizzes for select to authenticated using (true);
create policy "select_authenticated" on public.read_quiz_questions for select to authenticated using (true);
create policy "select_authenticated" on public.homework_items for select to authenticated using (true);
create policy "select_authenticated" on public.material_slots for select to authenticated using (true);
create policy "select_authenticated" on public.slot_scans for select to authenticated using (true);
create policy "select_authenticated" on public.stumbling_notes for select to authenticated using (true);
create policy "select_authenticated" on public.item_attempts for select to authenticated using (true);
create policy "select_authenticated" on public.material_records for select to authenticated using (true);
create policy "select_authenticated" on public.kiso_records for select to authenticated using (true);
create policy "select_authenticated" on public.homework_checks for select to authenticated using (true);
create policy "select_authenticated" on public.review_states for select to authenticated using (true);
create policy "select_authenticated" on public.read_quiz_attempts for select to authenticated using (true);
create policy "select_authenticated" on public.teach_records for select to authenticated using (true);
create policy "select_authenticated" on public.support_messages for select to authenticated using (true);
create policy "select_authenticated" on public.unit_declarations for select to authenticated using (true);
create policy "select_authenticated" on public.proof_photos for select to authenticated using (true);
create policy "select_authenticated" on public.item_photos for select to authenticated using (true);
create policy "select_authenticated" on public.slot_photos for select to authenticated using (true);
create policy "select_authenticated" on public.mail_import_requests for select to authenticated using (true);
create policy "select_authenticated" on public.scan_update_requests for select to authenticated using (true);
create policy "select_authenticated" on public.homework_check_requests for select to authenticated using (true);
create policy "select_authenticated" on public.coin_events for select to authenticated using (true);
create policy "select_authenticated" on public.owned_accessories for select to authenticated using (true);
create policy "select_authenticated" on public.monster_companions for select to authenticated using (true);
create policy "select_authenticated" on public.monster_missed for select to authenticated using (true);
create policy "select_authenticated" on public.quest_day_snapshots for select to authenticated using (true);
-- applied_client_ops は select ポリシーも付けない（クライアント直接アクセス不可）。

-- ---- profiles: 自分の行だけ更新可 ----
create policy "update_own" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

-- ---- settings: 書き込みは parent のみ ----
create policy "insert_parent" on public.settings for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.settings for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.settings for delete to authenticated using (public.is_parent());

-- ---- マスタ: 書き込みは parent のみ ----
create policy "insert_parent" on public.tests for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.tests for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.tests for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.scores for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.scores for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.scores for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.test_advices for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.test_advices for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.test_advices for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.materials for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.materials for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.materials for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.material_problem_difficulties for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.material_problem_difficulties for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.material_problem_difficulties for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.material_problems for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.material_problems for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.material_problems for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.items for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.items for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.items for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.item_figures for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.item_figures for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.item_figures for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.kiso_patterns for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.kiso_patterns for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.kiso_patterns for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.kiso_problems for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.kiso_problems for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.kiso_problems for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.read_quizzes for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.read_quizzes for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.read_quizzes for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.read_quiz_questions for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.read_quiz_questions for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.read_quiz_questions for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.homework_items for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.homework_items for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.homework_items for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.material_slots for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.material_slots for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.material_slots for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.slot_scans for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.slot_scans for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.slot_scans for delete to authenticated using (public.is_parent());
create policy "insert_parent" on public.stumbling_notes for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.stumbling_notes for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.stumbling_notes for delete to authenticated using (public.is_parent());

-- ---- 記録: 書き込みは child / parent ----
create policy "insert_child_parent" on public.item_attempts for insert to authenticated with check (public.is_child_or_parent());
create policy "update_child_parent" on public.item_attempts for update to authenticated using (public.is_child_or_parent()) with check (public.is_child_or_parent());
create policy "delete_child_parent" on public.item_attempts for delete to authenticated using (public.is_child_or_parent());
create policy "insert_child_parent" on public.material_records for insert to authenticated with check (public.is_child_or_parent());
create policy "update_child_parent" on public.material_records for update to authenticated using (public.is_child_or_parent()) with check (public.is_child_or_parent());
create policy "insert_child_parent" on public.kiso_records for insert to authenticated with check (public.is_child_or_parent());
create policy "update_child_parent" on public.kiso_records for update to authenticated using (public.is_child_or_parent()) with check (public.is_child_or_parent());
create policy "insert_child_parent" on public.homework_checks for insert to authenticated with check (public.is_child_or_parent());
create policy "update_child_parent" on public.homework_checks for update to authenticated using (public.is_child_or_parent()) with check (public.is_child_or_parent());
create policy "insert_child_parent" on public.review_states for insert to authenticated with check (public.is_child_or_parent());
create policy "update_child_parent" on public.review_states for update to authenticated using (public.is_child_or_parent()) with check (public.is_child_or_parent());
create policy "insert_child_parent" on public.read_quiz_attempts for insert to authenticated with check (public.is_child_or_parent());
create policy "update_child_parent" on public.read_quiz_attempts for update to authenticated using (public.is_child_or_parent()) with check (public.is_child_or_parent());

-- ---- teach_records: 書き込みは parent（押し間違い取消しの delete を含む） ----
create policy "insert_parent" on public.teach_records for insert to authenticated with check (public.is_parent());
create policy "update_parent" on public.teach_records for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.teach_records for delete to authenticated using (public.is_parent());

-- ---- support_messages: 作成・削除は parent ----
create policy "insert_parent" on public.support_messages for insert to authenticated with check (public.is_parent());
create policy "delete_parent" on public.support_messages for delete to authenticated using (public.is_parent());

-- ---- unit_declarations: 宣言は child / parent ----
create policy "insert_child_parent" on public.unit_declarations for insert to authenticated with check (public.is_child_or_parent());
create policy "update_child_parent" on public.unit_declarations for update to authenticated using (public.is_child_or_parent()) with check (public.is_child_or_parent());

-- ---- proof_photos: 挿入は child / parent、更新・削除は parent ----
-- 判定列（status等）の書き戻しは service_role が行う（ポリシーの対象外）。
-- parent の update は seen_at / parent_ack_at の更新用。列単位の制限は
-- RLSでは行えないため、アプリ側はこの2列だけを更新する運用とする。
create policy "insert_child_parent" on public.proof_photos for insert to authenticated with check (public.is_child_or_parent());
create policy "update_parent" on public.proof_photos for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "delete_parent" on public.proof_photos for delete to authenticated using (public.is_parent());

-- ---- item_photos / slot_photos ----
create policy "insert_child_parent" on public.item_photos for insert to authenticated with check (public.is_child_or_parent());
create policy "delete_parent" on public.item_photos for delete to authenticated using (public.is_parent());
create policy "insert_child_parent" on public.slot_photos for insert to authenticated with check (public.is_child_or_parent());
create policy "delete_parent" on public.slot_photos for delete to authenticated using (public.is_parent());

-- ---- 依頼: 作成は child / parent、処理印の更新は parent ----
create policy "insert_child_parent" on public.mail_import_requests for insert to authenticated with check (public.is_child_or_parent());
create policy "update_parent" on public.mail_import_requests for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "insert_child_parent" on public.scan_update_requests for insert to authenticated with check (public.is_child_or_parent());
create policy "update_parent" on public.scan_update_requests for update to authenticated using (public.is_parent()) with check (public.is_parent());
create policy "insert_child_parent" on public.homework_check_requests for insert to authenticated with check (public.is_child_or_parent());
create policy "update_parent" on public.homework_check_requests for update to authenticated using (public.is_parent()) with check (public.is_parent());

-- ---- ゲームの状態保存: 書き込みは child / parent ----
-- coin_events / owned_accessories は書き込みポリシーを付けない（RPC経由のみ）。
create policy "insert_child_parent" on public.monster_companions for insert to authenticated with check (public.is_child_or_parent());
create policy "insert_child_parent" on public.monster_missed for insert to authenticated with check (public.is_child_or_parent());
create policy "insert_child_parent" on public.quest_day_snapshots for insert to authenticated with check (public.is_child_or_parent());
create policy "update_child_parent" on public.quest_day_snapshots for update to authenticated using (public.is_child_or_parent()) with check (public.is_child_or_parent());

-- =====================================================================
-- 10. Storage（設計書 第4章）
-- バケットは全て private（public = false）。表示は署名付きURLでのみ行う。
-- 1枚8MB上限を file_size_limit に置く。
-- =====================================================================

insert into storage.buckets (id, name, public, file_size_limit)
values
  ('proof-photos', 'proof-photos', false, 8388608),
  ('slot-photos', 'slot-photos', false, 8388608),
  ('item-photos', 'item-photos', false, 8388608),
  ('item-figures', 'item-figures', false, 8388608),
  ('app-assets', 'app-assets', false, 8388608)
on conflict (id) do nothing;

-- ---- storage.objects ポリシー ----
-- select / insert: authenticated のみ。update / delete: parent のみ
-- （service_role はRLSをバイパスする）。

-- proof-photos
create policy "storage_select_proof-photos" on storage.objects for select to authenticated using (bucket_id = 'proof-photos');
create policy "storage_insert_proof-photos" on storage.objects for insert to authenticated with check (bucket_id = 'proof-photos');
create policy "storage_update_proof-photos" on storage.objects for update to authenticated using (bucket_id = 'proof-photos' and public.is_parent()) with check (bucket_id = 'proof-photos' and public.is_parent());
create policy "storage_delete_proof-photos" on storage.objects for delete to authenticated using (bucket_id = 'proof-photos' and public.is_parent());

-- slot-photos
create policy "storage_select_slot-photos" on storage.objects for select to authenticated using (bucket_id = 'slot-photos');
create policy "storage_insert_slot-photos" on storage.objects for insert to authenticated with check (bucket_id = 'slot-photos');
create policy "storage_update_slot-photos" on storage.objects for update to authenticated using (bucket_id = 'slot-photos' and public.is_parent()) with check (bucket_id = 'slot-photos' and public.is_parent());
create policy "storage_delete_slot-photos" on storage.objects for delete to authenticated using (bucket_id = 'slot-photos' and public.is_parent());

-- item-photos
create policy "storage_select_item-photos" on storage.objects for select to authenticated using (bucket_id = 'item-photos');
create policy "storage_insert_item-photos" on storage.objects for insert to authenticated with check (bucket_id = 'item-photos');
create policy "storage_update_item-photos" on storage.objects for update to authenticated using (bucket_id = 'item-photos' and public.is_parent()) with check (bucket_id = 'item-photos' and public.is_parent());
create policy "storage_delete_item-photos" on storage.objects for delete to authenticated using (bucket_id = 'item-photos' and public.is_parent());

-- item-figures
create policy "storage_select_item-figures" on storage.objects for select to authenticated using (bucket_id = 'item-figures');
create policy "storage_insert_item-figures" on storage.objects for insert to authenticated with check (bucket_id = 'item-figures');
create policy "storage_update_item-figures" on storage.objects for update to authenticated using (bucket_id = 'item-figures' and public.is_parent()) with check (bucket_id = 'item-figures' and public.is_parent());
create policy "storage_delete_item-figures" on storage.objects for delete to authenticated using (bucket_id = 'item-figures' and public.is_parent());

-- app-assets（アプリ画像。読み取りも authenticated のみ。公開バケットにはしない）
create policy "storage_select_app-assets" on storage.objects for select to authenticated using (bucket_id = 'app-assets');
create policy "storage_insert_app-assets" on storage.objects for insert to authenticated with check (bucket_id = 'app-assets');
create policy "storage_update_app-assets" on storage.objects for update to authenticated using (bucket_id = 'app-assets' and public.is_parent()) with check (bucket_id = 'app-assets' and public.is_parent());
create policy "storage_delete_app-assets" on storage.objects for delete to authenticated using (bucket_id = 'app-assets' and public.is_parent());

-- =====================================================================
-- 以上。RPC（apply_client_op / set_photo_verdict / submit_read_quiz /
-- exchange_coin_item）はフェーズ2接続実装で別ファイルにて作成する。
-- =====================================================================
