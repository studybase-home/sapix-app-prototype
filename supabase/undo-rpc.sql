-- =====================================================================
-- undo-rpc.sql
-- 「もどす」用 RPC: undo_client_op
--
-- apply_client_op（supabase-rpc.sql）で適用したクライアント操作を、
-- client_op_id（op_id）を手がかりに1件だけ逆向きに取り消す。
--
-- 前提・設計方針:
-- - applied_client_ops には payload が保存されていないため、取り消しに
--   必要な元の payload はクライアントが保持して渡す（旧アプリの
--   「もどす」も、記録操作ごとに変更前の状態を一緒に積む方式だった）。
-- - ふくしゅう階段（review_states）の遷移は、適用前の状態が分からな
--   いと完全には戻せない。そのため、階段を戻す場合はクライアントが
--   p_options.prior_review に適用前の状態を渡す。prior_review が
--   null（キー自体が無かった）なら、行ごと削除して「無かった」状態に
--   戻す。graduated_on はクライアント側に無いため、卒業状態へ戻す
--   ときは last_date で代用する（表示・集計には使わない参考値）。
-- - コインは coin_events の ref_key で戻す。ふくしゅう正解・卒業の
--   付与は ref_key が review:<key>:<日付> / graduate:<key>:<日付> で
--   一意なので、その2行を消せば付与前に戻る。ポイント変換
--   （points_convert）は「変換済みは差し戻さない」現行ルールどおり
--   対象外。クエスト宝箱（quest_chest）も対象外。
-- - 上書き型（kiso_records / material_records / homework_checks）は、
--   その行の最後の書き手が取り消し対象 op のときだけ戻す。後の操作で
--   上書きされていたら superseded として失敗を返し、勝手に消さない。
--   適用前の値（p_options.prior）があれば復元し、無ければ行を消す。
-- - 取り消しは冪等: client_op_reversals に記録し、同じ op の再取り
--   消しは保存済み結果を返す。applied_client_ops の行は残す（同じ
--   op_id の再送が来ても再適用されないようにするため）。
-- - 写真判定（client_op_id が 'verdict:' で始まる行）は対象外。
--   そもそも applied_client_ops に無いので not_applied になる。
--
-- 適用方法: このファイル全体を Supabase の SQL Editor で実行する
-- （apply_client_op 等の既存RPCには触れない。追加だけ）。
-- =====================================================================

-- 取り消しの台帳（冪等用）
create table if not exists public.client_op_reversals (
  op_id text primary key,
  action text not null,
  result_json jsonb not null default '{}'::jsonb,
  undone_at timestamptz not null default now()
);
alter table public.client_op_reversals enable row level security;
-- ポリシーは付けない（RPC内部専用。applied_client_ops と同じ扱い）。

-- ---------------------------------------------------------------------
-- undo_client_op(p_op_id text, p_payload jsonb, p_options jsonb)
--
-- p_payload: 取り消す op の元の payload（apply_client_op に渡したもの）
-- p_options:
--   revert_review (boolean): ふくしゅう階段とコイン付与も戻すか。
--     1回の回答で record_item_attempt と record_review_result の2つの
--     op が積まれる場合、階段の取り消しは片方だけで行う（二重に戻さ
--     ない）ため、クライアントがどちらか1つにだけ true を付ける。
--   prior_review (object|null): revert_review のときの適用前の階段状態
--     {stage, streak, last_date ('YYYY-MM-DD'|null), graduated}。
--     null なら「そのキーの階段状態は無かった」として行を消す。
--   prior (object|null): 上書き型の適用前の値。
--     set_kiso_record: {status, critical}
--     set_material_record: {status, critical, mistake_type, recorded_on}
--     set_homework_check: {done}
--     null なら行を消す。
--
-- 戻り値:
--   {undone: true, action, ...}        取り消した
--   {undone: false, reason: 'not_applied'}  その op は適用されていない
--   {undone: false, reason: 'superseded'}   後の操作で上書きされている
-- ---------------------------------------------------------------------
create or replace function public.undo_client_op(
  p_op_id text,
  p_payload jsonb,
  p_options jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_action text;
  v_apply_result jsonb;
  v_existing_result jsonb;
  v_result jsonb;
  v_revert_review boolean := coalesce((p_options->>'revert_review')::boolean, false);
  v_prior_review jsonb := p_options->'prior_review';
  v_prior jsonb := p_options->'prior';
  v_key text;
  v_date date;
  v_deleted int := 0;
  v_row record;
begin
  perform public.assert_recording_caller();

  if p_op_id is null or length(p_op_id) = 0 then
    raise exception 'op_id が必要です';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'payload は JSON オブジェクトで送ってください';
  end if;
  if p_options is null then
    p_options := '{}'::jsonb;
    v_revert_review := false;
    v_prior_review := null;
    v_prior := null;
  end if;
  -- JSON の null は SQL の NULL へそろえる（「無かった」ことの表現）
  if v_prior_review = 'null'::jsonb then v_prior_review := null; end if;
  if v_prior = 'null'::jsonb then v_prior := null; end if;

  -- 冪等: 取り消し済みなら保存済みの結果を返す
  select result_json into v_existing_result
  from public.client_op_reversals
  where op_id = p_op_id;
  if found then
    return v_existing_result;
  end if;

  select action, result_json into v_action, v_apply_result
  from public.applied_client_ops
  where op_id = p_op_id;
  if not found then
    return jsonb_build_object('undone', false, 'reason', 'not_applied', 'opId', p_op_id);
  end if;

  if v_action = 'record_item_attempt' then
    -- 追記型: この op が積んだ試行行を消す（ポイントは試行から再計算
    -- されるため、これで適用前に戻る）
    delete from public.item_attempts
    where client_op_id = p_op_id;
    get diagnostics v_deleted = row_count;
    v_key := 'item:' || (p_payload->>'item_id');
    v_date := (p_payload->>'attempted_on')::date;

  elsif v_action = 'record_review_result' then
    v_key := p_payload->>'problem_key';
    v_date := (p_payload->>'date')::date;
    -- この action は階段遷移とコイン付与だけを行う（記録行は無い）。
    -- 階段の取り消しは revert_review の指定が無くてもこの op で行う。
    v_revert_review := true;

  elsif v_action = 'set_kiso_record' then
    v_date := (p_payload->>'record_date')::date;
    select * into v_row from public.kiso_records
    where record_date = v_date
      and problem_no = (p_payload->>'problem_no')::int;
    if not found then
      v_result := jsonb_build_object('undone', true, 'action', v_action,
        'note', 'already_absent');
    elsif v_row.client_op_id <> p_op_id then
      return jsonb_build_object('undone', false, 'reason', 'superseded',
        'opId', p_op_id, 'action', v_action);
    elsif v_prior is null then
      delete from public.kiso_records where id = v_row.id;
      v_result := jsonb_build_object('undone', true, 'action', v_action, 'restored', false);
    else
      update public.kiso_records
        set status = v_prior->>'status',
            critical = coalesce((v_prior->>'critical')::boolean, false),
            client_op_id = 'undo:' || p_op_id
        where id = v_row.id;
      v_result := jsonb_build_object('undone', true, 'action', v_action, 'restored', true);
    end if;

  elsif v_action = 'set_material_record' then
    select * into v_row from public.material_records
    where material_id = (p_payload->>'material_id')::bigint
      and problem_no = (p_payload->>'problem_no')::int;
    if not found then
      v_result := jsonb_build_object('undone', true, 'action', v_action,
        'note', 'already_absent');
    elsif v_row.client_op_id <> p_op_id then
      return jsonb_build_object('undone', false, 'reason', 'superseded',
        'opId', p_op_id, 'action', v_action);
    elsif v_prior is null then
      delete from public.material_records where id = v_row.id;
      v_result := jsonb_build_object('undone', true, 'action', v_action, 'restored', false);
    else
      update public.material_records
        set status = v_prior->>'status',
            critical = coalesce((v_prior->>'critical')::boolean, false),
            mistake_type = v_prior->>'mistake_type',
            recorded_on = coalesce((v_prior->>'recorded_on')::date, v_row.recorded_on),
            client_op_id = 'undo:' || p_op_id
        where id = v_row.id;
      v_result := jsonb_build_object('undone', true, 'action', v_action, 'restored', true);
    end if;
    -- 教材の○×も階段遷移を通しているため、revert_review 指定時は階段も戻す
    v_key := 'material:' || (p_payload->>'material_id') || ':' || (p_payload->>'problem_no');
    v_date := (p_payload->>'recorded_on')::date;

  elsif v_action = 'set_homework_check' then
    select * into v_row from public.homework_checks
    where lesson_date = (p_payload->>'lesson_date')::date
      and item_id = (p_payload->>'item_id')::bigint;
    if not found then
      v_result := jsonb_build_object('undone', true, 'action', v_action,
        'note', 'already_absent');
    elsif v_row.client_op_id <> p_op_id then
      return jsonb_build_object('undone', false, 'reason', 'superseded',
        'opId', p_op_id, 'action', v_action);
    elsif v_prior is null then
      delete from public.homework_checks where id = v_row.id;
      v_result := jsonb_build_object('undone', true, 'action', v_action, 'restored', false);
    else
      update public.homework_checks
        set done = coalesce((v_prior->>'done')::boolean, false),
            client_op_id = 'undo:' || p_op_id
        where id = v_row.id;
      v_result := jsonb_build_object('undone', true, 'action', v_action, 'restored', true);
    end if;

  elsif v_action = 'declare_unit' then
    -- 宣言は最初の1回だけ記録される。この op が作った宣言だけを消す。
    if coalesce((v_apply_result->>'applied')::boolean, false) then
      delete from public.unit_declarations
      where unit_key = p_payload->>'unit_key';
      get diagnostics v_deleted = row_count;
    end if;
    v_result := jsonb_build_object('undone', true, 'action', v_action,
      'deletedDeclarations', v_deleted);

  else
    return jsonb_build_object('undone', false, 'reason', 'unknown_action',
      'opId', p_op_id, 'action', v_action);
  end if;

  -- ふくしゅう階段とコイン付与の取り消し（対象 action で revert 指定時）
  if v_revert_review and v_key is not null and v_date is not null then
    -- コイン付与を取り消す（そのキー・その日の分だけ）
    delete from public.coin_events
    where ref_key in ('review:' || v_key || ':' || v_date,
                      'graduate:' || v_key || ':' || v_date);
    -- 階段状態を適用前へ戻す
    if v_prior_review is null or (v_prior_review->>'last_date') is null then
      delete from public.review_states where problem_key = v_key;
    else
      insert into public.review_states
        (problem_key, stage, last_date, streak, graduated, graduated_on)
      values (
        v_key,
        coalesce((v_prior_review->>'stage')::int, 0),
        (v_prior_review->>'last_date')::date,
        coalesce((v_prior_review->>'streak')::int, 0),
        coalesce((v_prior_review->>'graduated')::boolean, false),
        case when coalesce((v_prior_review->>'graduated')::boolean, false)
             then (v_prior_review->>'last_date')::date else null end
      )
      on conflict (problem_key) do update
        set stage = excluded.stage,
            last_date = excluded.last_date,
            streak = excluded.streak,
            graduated = excluded.graduated,
            graduated_on = excluded.graduated_on;
    end if;
  end if;

  if v_result is null then
    v_result := jsonb_build_object('undone', true, 'action', v_action,
      'deletedAttempts', v_deleted,
      'reviewReverted', (v_revert_review and v_key is not null));
  end if;

  insert into public.client_op_reversals (op_id, action, result_json)
  values (p_op_id, v_action, v_result)
  on conflict (op_id) do nothing;

  return v_result;
end;
$$;

revoke execute on function public.undo_client_op(text, jsonb, jsonb) from public;
grant execute on function public.undo_client_op(text, jsonb, jsonb)
  to authenticated, service_role;
