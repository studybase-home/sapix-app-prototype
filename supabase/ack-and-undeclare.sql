-- =====================================================================
-- ack-and-undeclare.sql
-- 追加SQL: 結果パネルの「確認した」のサーバー保存（K5）と、
-- 宿題ボード「報告を取り消す」のサーバー反映（undeclare op）
--
-- 前提: supabase-schema.sql / supabase-rpc.sql / undo-rpc.sql を
-- 適用済みのこと。本ファイルの内容は次の2つだけ:
-- 1. 新規RPC ack_photo_results（proof_photos.parent_ack_at の設定）
-- 2. apply_client_op の再定義（action 'undeclare_unit' の追加。
--    それ以外の処理・戻り値・写真判定の優先ルールは現行定義と同一）
--
-- 適用方法: このファイル全体を Supabase の SQL Editor で実行する。
--
-- 注意（apply_client_op の正本の所在）: apply_client_op の正本は
-- ~/workspace/sapix-app/supabase-rpc.sql だが、本ファイル適用後は
-- 本ファイルの定義が実効になる。supabase-rpc.sql を再適用すると
-- undeclare_unit が消えるため、その場合は本ファイルも再適用する
-- こと。create or replace では既存の実行権限は引き継がれるため、
-- apply_client_op の grant は本ファイルでは付け直さない。
-- =====================================================================

-- =====================================================================
-- 1. ack_photo_results(p_photo_ids bigint[]) -> jsonb
--
-- 結果パネルの「確認した」: 判定済み写真を確認済みにし、パネルから
-- 消えるようにする。現行アプリの ackPhotoResults の移植で、意味論は
-- 現行と同一:
-- - proof_photos.parent_ack_at を now() で設定する。対象は、渡された
--   id のうち parent_ack_at がまだ NULL の行だけ。判定内容
--   （status / marks / marking_errors 等）と、判定から取り込まれた
--   記録には一切触れない。
-- - 冪等: 確認済みの id を再送しても何も変わらず、エラーにもなら
--   ない。戻り値の acked は「今回新たに確認済みにした件数」。
-- - id の検証は現行の入力検証に合わせる（1〜50件・正の整数のみ）。
--   51件以上ある場合はクライアント側で50件ずつに分けて呼ぶこと。
-- - 呼び出し権限は他の記録系RPCと同じ（assert_recording_caller:
--   child / parent / service_role。SQLエディタからの直接実行も可）。
--
-- 戻り値: {ok: true, acked: <今回確認済みにした件数>}
-- =====================================================================
create or replace function public.ack_photo_results(
  p_photo_ids bigint[]
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_acked int := 0;
  v_id bigint;
begin
  perform public.assert_recording_caller();

  if p_photo_ids is null
     or coalesce(array_length(p_photo_ids, 1), 0) = 0 then
    raise exception 'photo_ids が必要です';
  end if;
  if array_length(p_photo_ids, 1) > 50 then
    raise exception 'photo_ids は50件までです';
  end if;
  foreach v_id in array p_photo_ids loop
    if v_id is null or v_id <= 0 then
      raise exception 'photo_ids は正の整数だけです';
    end if;
  end loop;

  update public.proof_photos
  set parent_ack_at = now()
  where id = any (p_photo_ids)
    and parent_ack_at is null;
  get diagnostics v_acked = row_count;

  return jsonb_build_object('ok', true, 'acked', v_acked);
end;
$$;

revoke execute on function public.ack_photo_results(bigint[]) from public;
grant execute on function public.ack_photo_results(bigint[])
  to authenticated, service_role;

-- =====================================================================
-- 2. apply_client_op の再定義（undeclare_unit の追加）
--
-- 現行定義（supabase-rpc.sql）からの変更は次の2か所だけ:
-- (a) action のホワイトリストへ 'undeclare_unit' を追加。
-- (b) declare_unit 分岐の後ろへ undeclare_unit 分岐を追加。
--     payload: {unit_key}
--     現行 undeclareUnitDone と同じく、unit_declarations の当該
--     unit_key の行を削除する（無ければ何もしない）。戻り値は
--     {applied: <行を消したか>, action, deletedDeclarations,
--      unitKey}。op の冪等は apply_client_op 共通の仕組み
--     （applied_client_ops）で担保される。
--
-- 既知の制限: undo_client_op は undeclare_unit の取り消しに対応して
-- いない（unknown_action を返す。宣言を戻したい場合は declare_unit
-- を送り直す）。また、本SQLの適用前にクライアントが undeclare_unit
-- を送ると「未知の action」エラーになり、クライアント側の恒久エラー
-- 判定でキューから外れるため、クライアントの配線は本SQLの適用後に
-- 行うこと。
-- =====================================================================
create or replace function public.apply_client_op(
  p_op_id text,
  p_action text,
  p_payload jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inserted boolean;
  v_result jsonb;
  -- record_item_attempt / set_material_record / set_kiso_record 共通
  v_status text;
  v_critical boolean;
  v_mistake_type text;
  v_date date;
  v_item_id bigint;
  v_attempt_id bigint;
  v_material_id bigint;
  v_problem_no int;
  v_record_id bigint;
  v_existing public.material_records%rowtype;
  v_existing_found boolean;
  v_lesson_date date;
  v_done boolean;
  v_problem_key text;
  v_unit_key text;
  v_decl_id bigint;
  v_graduated boolean;
begin
  perform public.assert_recording_caller();

  if p_op_id is null or length(p_op_id) = 0 then
    raise exception 'op_id が必要です';
  end if;
  if p_action not in (
    'record_item_attempt', 'set_material_record', 'set_kiso_record',
    'set_homework_check', 'record_review_result', 'declare_unit',
    'undeclare_unit'
  ) then
    raise exception '未知の action です: %', p_action;
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'payload は JSON オブジェクトで送ってください';
  end if;

  -- 冪等の核: 先に台帳へ仮登録する。同時実行の同一 op は、この挿入の
  -- 競合待ちで直列化される。
  insert into public.applied_client_ops (op_id, action, result_json)
  values (p_op_id, p_action, '{}'::jsonb)
  on conflict (op_id) do nothing
  returning true into v_inserted;

  if v_inserted is null then
    select result_json into v_result
    from public.applied_client_ops
    where op_id = p_op_id;
    return v_result;
  end if;

  if p_action = 'record_item_attempt' then
    v_item_id := (p_payload->>'item_id')::bigint;
    v_status := p_payload->>'status';
    v_critical := coalesce((p_payload->>'critical')::boolean, false);
    v_mistake_type := p_payload->>'mistake_type';
    v_date := (p_payload->>'attempted_on')::date;
    if v_item_id is null or v_status is null or v_date is null then
      raise exception 'record_item_attempt には item_id / status / attempted_on が必要です';
    end if;
    if v_status not in ('correct', 'wrong') then
      raise exception 'status が不正です: %', v_status;
    end if;
    if not exists (select 1 from public.items where id = v_item_id) then
      raise exception 'その問題が見つかりません: %', v_item_id;
    end if;

    -- 写真判定の優先: 判定対象日以降の判定行がある項目は、古い自己申告を
    -- 後から積まない。
    if exists (
      select 1 from public.item_attempts
      where item_id = v_item_id
        and client_op_id like 'verdict:%'
        and attempted_on >= v_date
    ) then
      v_result := jsonb_build_object(
        'applied', false,
        'reason', 'verdict_priority',
        'action', p_action,
        'itemId', v_item_id,
        'attemptedOn', v_date
      );
    else
      insert into public.item_attempts
        (item_id, status, critical, mistake_type, attempted_on, client_op_id)
      values
        (v_item_id, v_status, v_critical, v_mistake_type, v_date, p_op_id)
      returning id into v_attempt_id;
      perform public.apply_review_transition(
        'item:' || v_item_id, v_status, v_date);
      v_result := jsonb_build_object(
        'applied', true,
        'action', p_action,
        'attemptId', v_attempt_id,
        'itemId', v_item_id,
        'attemptedOn', v_date
      );
    end if;

  elsif p_action = 'set_material_record' then
    v_material_id := (p_payload->>'material_id')::bigint;
    v_problem_no := (p_payload->>'problem_no')::int;
    v_status := p_payload->>'status';
    v_critical := coalesce((p_payload->>'critical')::boolean, false);
    v_mistake_type := p_payload->>'mistake_type';
    v_date := (p_payload->>'recorded_on')::date;
    if v_material_id is null or v_problem_no is null
       or v_status is null or v_date is null then
      raise exception 'set_material_record には material_id / problem_no / status / recorded_on が必要です';
    end if;
    if v_status not in ('correct', 'wrong') then
      raise exception 'status が不正です: %', v_status;
    end if;
    if not exists (select 1 from public.materials where id = v_material_id) then
      raise exception 'その教材が見つかりません: %', v_material_id;
    end if;

    select * into v_existing from public.material_records
    where material_id = v_material_id and problem_no = v_problem_no;
    v_existing_found := found;

    if v_existing_found
       and v_existing.client_op_id like 'verdict:%'
       and v_date <= v_existing.recorded_on then
      -- 写真判定の優先: 判定日以前の自己申告では上書きしない。
      v_result := jsonb_build_object(
        'applied', false,
        'reason', 'verdict_priority',
        'action', p_action,
        'materialId', v_material_id,
        'problemNo', v_problem_no,
        'recordedOn', v_date
      );
    else
      insert into public.material_records
        (material_id, problem_no, status, critical, mistake_type,
         recorded_on, client_op_id)
      values
        (v_material_id, v_problem_no, v_status, v_critical, v_mistake_type,
         v_date, p_op_id)
      on conflict (material_id, problem_no) do update
        set status = excluded.status,
            critical = excluded.critical,
            mistake_type = excluded.mistake_type,
            recorded_on = excluded.recorded_on,
            client_op_id = excluded.client_op_id
      returning id into v_record_id;
      perform public.apply_review_transition(
        'material:' || v_material_id || ':' || v_problem_no,
        v_status, v_date);
      v_result := jsonb_build_object(
        'applied', true,
        'action', p_action,
        'recordId', v_record_id,
        'materialId', v_material_id,
        'problemNo', v_problem_no,
        'recordedOn', v_date
      );
    end if;

  elsif p_action = 'set_kiso_record' then
    v_date := (p_payload->>'record_date')::date;
    v_problem_no := (p_payload->>'problem_no')::int;
    v_status := p_payload->>'status';
    v_critical := coalesce((p_payload->>'critical')::boolean, false);
    if v_date is null or v_problem_no is null or v_status is null then
      raise exception 'set_kiso_record には record_date / problem_no / status が必要です';
    end if;
    if v_status not in ('correct', 'wrong') then
      raise exception 'status が不正です: %', v_status;
    end if;
    if v_problem_no < 1 or v_problem_no > 10 then
      raise exception 'problem_no は 1〜10 です: %', v_problem_no;
    end if;

    if exists (
      select 1 from public.kiso_records
      where record_date = v_date and problem_no = v_problem_no
        and client_op_id like 'verdict:%'
    ) then
      -- 写真判定の優先: その (日付, 番号) は判定の値が正。
      v_result := jsonb_build_object(
        'applied', false,
        'reason', 'verdict_priority',
        'action', p_action,
        'recordDate', v_date,
        'problemNo', v_problem_no
      );
    else
      insert into public.kiso_records
        (record_date, problem_no, status, critical, client_op_id)
      values
        (v_date, v_problem_no, v_status, v_critical, p_op_id)
      on conflict (record_date, problem_no) do update
        set status = excluded.status,
            critical = excluded.critical,
            client_op_id = excluded.client_op_id
      returning id into v_record_id;
      v_result := jsonb_build_object(
        'applied', true,
        'action', p_action,
        'recordId', v_record_id,
        'recordDate', v_date,
        'problemNo', v_problem_no
      );
    end if;

  elsif p_action = 'set_homework_check' then
    v_lesson_date := (p_payload->>'lesson_date')::date;
    v_item_id := (p_payload->>'item_id')::bigint;
    v_done := (p_payload->>'done')::boolean;
    if v_lesson_date is null or v_item_id is null or v_done is null then
      raise exception 'set_homework_check には lesson_date / item_id / done が必要です';
    end if;
    -- homework_checks.item_id には FK を付けない（項目が削除されても
    -- 過去のチェックを残す現行仕様）ため、存在確認はしない。
    insert into public.homework_checks
      (lesson_date, item_id, done, client_op_id)
    values
      (v_lesson_date, v_item_id, v_done, p_op_id)
    on conflict (lesson_date, item_id) do update
      set done = excluded.done,
          client_op_id = excluded.client_op_id
    returning id into v_record_id;
    v_result := jsonb_build_object(
      'applied', true,
      'action', p_action,
      'recordId', v_record_id,
      'lessonDate', v_lesson_date,
      'itemId', v_item_id,
      'done', v_done
    );

  elsif p_action = 'record_review_result' then
    v_problem_key := p_payload->>'problem_key';
    v_status := p_payload->>'status';
    v_date := (p_payload->>'date')::date;
    if v_problem_key is null or v_status is null or v_date is null then
      raise exception 'record_review_result には problem_key / status / date が必要です';
    end if;
    if v_status not in ('correct', 'wrong') then
      raise exception 'status が不正です: %', v_status;
    end if;
    if v_problem_key !~ '^(item:[0-9]+|material:[0-9]+:[0-9]+)$' then
      raise exception 'problem_key の形が不正です: %', v_problem_key;
    end if;
    perform public.apply_review_transition(v_problem_key, v_status, v_date);
    select graduated into v_graduated from public.review_states
    where problem_key = v_problem_key;
    v_result := jsonb_build_object(
      'applied', true,
      'action', p_action,
      'problemKey', v_problem_key,
      'date', v_date,
      'graduated', coalesce(v_graduated, false)
    );

  elsif p_action = 'declare_unit' then
    v_unit_key := p_payload->>'unit_key';
    if v_unit_key is null or length(v_unit_key) = 0 then
      raise exception 'declare_unit には unit_key が必要です';
    end if;
    insert into public.unit_declarations (unit_key, unit_label)
    values (v_unit_key, coalesce(p_payload->>'unit_label', ''))
    on conflict (unit_key) do nothing
    returning id into v_decl_id;
    if v_decl_id is null then
      select id into v_decl_id from public.unit_declarations
      where unit_key = v_unit_key;
      v_result := jsonb_build_object(
        'applied', false,
        'reason', 'already_declared',
        'action', p_action,
        'declarationId', v_decl_id,
        'unitKey', v_unit_key
      );
    else
      v_result := jsonb_build_object(
        'applied', true,
        'action', p_action,
        'declarationId', v_decl_id,
        'unitKey', v_unit_key
      );
    end if;

  elsif p_action = 'undeclare_unit' then
    v_unit_key := p_payload->>'unit_key';
    if v_unit_key is null or length(v_unit_key) = 0 then
      raise exception 'undeclare_unit には unit_key が必要です';
    end if;
    -- 現行 undeclareUnitDone と同じく、その単位の宣言行を削除する
    -- （宣言が無ければ何もしない。宣言したのが誰かは問わない）。
    delete from public.unit_declarations
    where unit_key = v_unit_key;
    get diagnostics v_decl_id = row_count;
    v_result := jsonb_build_object(
      'applied', v_decl_id > 0,
      'action', p_action,
      'deletedDeclarations', v_decl_id,
      'unitKey', v_unit_key
    );
  end if;

  update public.applied_client_ops
  set result_json = v_result
  where op_id = p_op_id;

  return v_result;
end;
$$;
