-- =====================================================================
-- SAPIX対策アプリ 独立サイト版 Supabase RPC
-- 設計書: ~/workspace/sapix-app/supabase-schema-design.md（2026-11-29）第5章・第7章
-- 前提: supabase-schema.sql（テーブル39件・RLS・ヘルパー関数）を適用済みのこと。
-- 適用方法: Supabaseダッシュボードの SQL Editor に貼って実行する。
-- 内容: RPC 4件（apply_client_op / set_photo_verdict / submit_read_quiz /
--   exchange_coin_item）と、その内部で使うヘルパー関数。
-- 仕様の正本は現行アプリ server/src/actions.ts の実装であり、本ファイルは
-- そのセマンティクスを SQL へ移植したもの（読み取り参照のみで移植）。
-- 秘密情報（APIキー・パスワード）はこのファイルに含まれない。
-- =====================================================================

-- =====================================================================
-- ヘルパー1: コイン交換カタログ（現行 COIN_ITEM_CATALOG の key / price /
-- series の写し。全37点。名前・説明・アイコンはクライアント側の定数が
-- 正本であり、ここには交換可否の判定に必要な列だけを持つ。
-- カタログを変更したら、この関数も合わせて直すこと）
-- =====================================================================
create or replace function public.coin_item_catalog()
returns table (item_key text, price int, series int)
language sql
immutable
as $$
  select item_key, price, series from (values
    -- シリーズ1（6点）
    ('slime-hat', 10, 1), ('star-cloak', 30, 1), ('feather-boots', 40, 1),
    ('sparkle-sword', 50, 1), ('rainbow-shield', 60, 1), ('magic-lantern', 100, 1),
    -- シリーズ2（13点）
    ('energy-cap', 20, 2), ('speed-shoes', 35, 2), ('rainbow-cloak', 45, 2),
    ('flame-sword', 70, 2), ('gem-shield', 90, 2), ('moon-lantern', 120, 2),
    ('gold-crown', 150, 2), ('diamond-boots', 180, 2), ('sun-lantern', 200, 2),
    ('hero-cloak', 250, 2), ('dragon-sword', 300, 2), ('golden-shield', 500, 2),
    ('hylian-shield', 600, 2),
    -- シリーズ3（10点）
    ('clover-hat', 60, 3), ('warm-scarf', 110, 3), ('ice-sword', 160, 3),
    ('star-shield', 220, 3), ('wind-boots', 280, 3), ('festival-lantern', 350, 3),
    ('wizard-hat', 450, 3), ('galaxy-cloak', 600, 3), ('thunder-sword', 750, 3),
    ('crystal-shield', 900, 3),
    -- シリーズ4（8点）
    ('flame-cloak', 200, 4), ('ice-lantern', 400, 4), ('angel-boots', 550, 4),
    ('diamond-crown', 700, 4), ('magma-sword', 850, 4), ('legend-shield', 1000, 4),
    ('rainbow-lantern', 1200, 4), ('champion-crown', 1500, 4)
  ) as t (item_key, price, series);
$$;

-- =====================================================================
-- ヘルパー2: 解放済みシリーズ番号（現行 unlockedCoinSeries の移植）
-- シリーズ1は常時解放。シリーズN（2以上）は、シリーズN-1のアイテムを
-- 全部所持しているときに解放される。
-- =====================================================================
create or replace function public.unlocked_coin_series(p_owned_keys text[])
returns int
language plpgsql
immutable
as $$
declare
  v_unlocked int := 1;
  v_max_series int;
begin
  select max(series) into v_max_series from public.coin_item_catalog();
  while v_unlocked < v_max_series loop
    if exists (
      select 1 from public.coin_item_catalog() c
      where c.series = v_unlocked
        and not (c.item_key = any (coalesce(p_owned_keys, array[]::text[])))
    ) then
      exit;
    end if;
    v_unlocked := v_unlocked + 1;
  end loop;
  return v_unlocked;
end;
$$;

-- =====================================================================
-- ヘルパー3: コイン残高（coin_events の amount 合計）
-- =====================================================================
create or replace function public.coin_balance()
returns int
language sql
stable
as $$
  select coalesce(sum(amount), 0)::int from public.coin_events;
$$;

-- =====================================================================
-- ヘルパー4: コイン付与（現行 awardCoins の移植。ref_key の一意制約で
-- 二重付与を黙って防ぐ）
-- =====================================================================
create or replace function public.award_coins(
  p_amount int,
  p_kind text,
  p_ref_key text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.coin_events (amount, kind, ref_key)
  values (p_amount, p_kind, p_ref_key)
  on conflict (ref_key) do nothing;
end;
$$;

-- =====================================================================
-- ヘルパー5: ふくしゅう階段の遷移＋コイン付与（現行 transitionReview /
-- applyReviewResult の移植）
-- 間隔は段階ごとに 翌日／3日／7日／14日／30日（段階0〜4）。
-- - wrong: キュー外・卒業済みは階段0から入り直す。同日の再実施は階段を
--   動かさず連続正解数だけリセット。それ以外は階段を1つ戻す。
-- - correct: キュー外・卒業済み・同日中（date <= last_date）は対象外。
--   間隔を空けた正解で連続正解数+1し、2回連続で卒業、それ以外は階段+1。
-- - コイン: 階段が実際に進む正解（キュー内・未卒業・日付が前進）で
--   review_correct +1枚、卒業したら graduate_bonus +5枚。ref_key は
--   review:<key>:<日付> / graduate:<key>:<日付>（一意制約が二重ガード）。
-- =====================================================================
create or replace function public.apply_review_transition(
  p_key text,
  p_status text,
  p_date date
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_prev public.review_states%rowtype;
  v_found boolean := false;
  v_streak int;
begin
  if p_status not in ('correct', 'wrong') then
    raise exception 'status が不正です: %', p_status;
  end if;

  select * into v_prev from public.review_states
  where problem_key = p_key limit 1;
  v_found := found;

  if p_status = 'wrong' then
    if not v_found then
      insert into public.review_states
        (problem_key, stage, last_date, streak, graduated, graduated_on)
      values (p_key, 0, p_date, 0, false, null)
      on conflict (problem_key) do update
        set stage = 0, last_date = excluded.last_date, streak = 0,
            graduated = false, graduated_on = null;
    elsif v_prev.graduated then
      update public.review_states
        set stage = 0, last_date = p_date, streak = 0,
            graduated = false, graduated_on = null
        where id = v_prev.id;
    elsif p_date = v_prev.last_date then
      update public.review_states
        set streak = 0
        where id = v_prev.id;
    else
      update public.review_states
        set stage = greatest(0, v_prev.stage - 1), last_date = p_date,
            streak = 0, graduated = false, graduated_on = null
        where id = v_prev.id;
    end if;
    return;
  end if;

  -- correct: キュー外・卒業済みは対象外。同日中の解き直しは進めない。
  if not v_found or v_prev.graduated then
    return;
  end if;
  if p_date <= v_prev.last_date then
    return;
  end if;

  v_streak := v_prev.streak + 1;
  if v_streak >= 2 then
    update public.review_states
      set last_date = p_date, streak = v_streak,
          graduated = true, graduated_on = p_date
      where id = v_prev.id;
    perform public.award_coins(1, 'review_correct', 'review:' || p_key || ':' || p_date);
    perform public.award_coins(5, 'graduate_bonus', 'graduate:' || p_key || ':' || p_date);
  else
    update public.review_states
      set stage = least(v_prev.stage + 1, 4), last_date = p_date,
          streak = v_streak
      where id = v_prev.id;
    perform public.award_coins(1, 'review_correct', 'review:' || p_key || ':' || p_date);
  end if;
end;
$$;

-- =====================================================================
-- ヘルパー6: 宿題項目の判定種別（現行 homeworkJudgeKind の移植。
-- 移行0012で投入された項目は id で判定し、それ以外は 教科|名前 で判定）
-- =====================================================================
create or replace function public.homework_judge_kind(
  p_item_id bigint,
  p_subject text,
  p_name text
)
returns text
language sql
immutable
as $$
  select coalesce(
    case p_item_id
      when 4 then 'kanji'
      when 5 then 'kotobaNavi'
      when 6 then 'kotonohaOrAdventure'
      when 7 then 'rikaPoint'
      when 14 then 'shakaiStep'
      when 15 then 'shakaiKakunin'
    end,
    case p_subject || '|' || p_name
      when '算数|A教材の復習ページ' then 'sansuAReview'
      when '算数|A教材の計算力コンテスト' then 'sansuAContest'
      when '算数|B教材の復習ページ' then 'sansuBReview'
      when '算数|B教材のステップ①②③' then 'sansuBSteps'
      when '国語|デイリーチェックの直し' then 'photoItem'
      when '国語|読解メソッド' then 'photoItem'
      when '国語|読解演習' then 'photoItem'
      when '社会|残っているページ' then 'photoItem'
      when '国語|漢字の学習' then 'kanji'
      when '国語|漢字の練習' then 'kanji'
      when '国語|言葉ナビ' then 'kotobaNavi'
      when '国語|コトノハ／知の冒険' then 'kotonohaOrAdventure'
      when '国語|コトノハ' then 'kotonohaOrAdventure'
      when '理科|ポイントチェック' then 'rikaPoint'
      when '理科|確認問題を解く' then 'rikaKakunin'
      when '理科|確認問題' then 'rikaKakunin'
      when '社会|デイリーステップを解く' then 'shakaiStep'
      when '社会|デイリーステップ' then 'shakaiStep'
      when '社会|確認問題を解く' then 'shakaiKakunin'
      when '社会|確認問題' then 'shakaiKakunin'
      when '理科|テキストを読む' then 'readText'
      when '社会|テキストを読む' then 'readText'
    end
  );
$$;

-- =====================================================================
-- ヘルパー7: RPCの呼び出し権限チェック
-- JWTが無い（SQLエディタ等の直接実行）場合は許可する。JWTがある場合は
-- child / parent ロール、または service_role（運用）だけを許可する。
-- =====================================================================
create or replace function public.assert_recording_caller()
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if auth.role() is not null
     and auth.role() <> 'service_role'
     and not public.is_child_or_parent() then
    raise exception 'この操作を行う権限がありません';
  end if;
end;
$$;

-- =====================================================================
-- RPC 1: apply_client_op（設計書 第5章。オフライン後送の冪等適用）
--
-- apply_client_op(p_op_id text, p_action text, p_payload jsonb) -> jsonb
--
-- 処理（1トランザクション）:
-- 1. applied_client_ops へ (p_op_id, p_action) を挿入試行する。既に同じ
--    op_id があれば何も適用せず、保存済みの result_json をそのまま返す
--    （冪等の核。再送・二重タップ・復帰時の再送で記録とコインが二重に
--    ならない）。適用先の記録行には client_op_id = p_op_id を残す。
-- 2. 日付は payload の attempted_on / recorded_on（答えた日）で数え、
--    適用日（now）では数えない。
-- 3. 写真判定の○×は自己申告より優先する（判定の取り込み行は
--    client_op_id が 'verdict:' で始まる）:
--    - item_attempts（追記型）: 同じ項目に attempted_on が op の日付以降の
--      判定行があれば、古い自己申告は追加しない（最新の試行が正になる
--      集計で、後から積まれた自己申告が判定を上書きしてしまうため）。
--    - kiso_records（上書き型）: 判定行がある (日付, 番号) は上書きしない。
--    - material_records（上書き型）: 判定行があり、op の recorded_on が
--      判定行の recorded_on 以前なら上書きしない。
-- 4. ふくしゅう階段の遷移とコイン付与は、現行アプリと同じく全ての記録
--    経路（項目の○×・教材の○×）から apply_review_transition を通す。
--
-- action と payload の形:
-- - record_item_attempt:
--     {item_id, status ('correct'|'wrong'), critical?, mistake_type?,
--      attempted_on 'YYYY-MM-DD'}
-- - set_material_record:
--     {material_id, problem_no, status, critical?, mistake_type?,
--      recorded_on 'YYYY-MM-DD'}
-- - set_kiso_record:
--     {record_date 'YYYY-MM-DD', problem_no (1..10), status, critical?}
-- - set_homework_check:
--     {lesson_date 'YYYY-MM-DD', item_id, done (bool)}
-- - record_review_result:
--     {problem_key ('item:<id>' | 'material:<id>:<番号>'), status, date}
--     ※ ふくしゅう画面からの実施専用。階段遷移とコイン付与だけを行い、
--       ○×記録そのものは record_item_attempt / set_material_record で送る
--       （同じ結果を両方で送っても、日付ガードと ref_key 一意で二重に
--        進んだり二重に付いたりしない）。
-- - declare_unit:
--     {unit_key, unit_label?}（宣言は最初の1回だけ記録する）
--
-- 戻り値: 適用結果の JSON。重複 op の場合は保存済みの結果をそのまま
-- 返す（呼び出し側は初回と同じ結果を受け取る）。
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
    'set_homework_check', 'record_review_result', 'declare_unit'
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
  end if;

  update public.applied_client_ops
  set result_json = v_result
  where op_id = p_op_id;

  return v_result;
end;
$$;

-- =====================================================================
-- RPC 2: set_photo_verdict（設計書 第7章。写真判定の書き戻し）
-- service_role 専用（判定は運用側＝Muse だけが行う）。
--
-- 現行 setPhotoVerified の移植。引数（p_marking_errors / p_wrong_problems
-- を除く）は現行の引数と1対1に対応する:
-- - p_kiso_marks: {"1": "correct", ...}（基礎トレ写真。kiso:<日付> 単位）
-- - p_item_marks: {"<itemId>": "correct"|"wrong", ...}（全ての単位で可）
-- - p_material_marks: {"<問題番号>": "correct"|"wrong", ...}
--   （material:<id> 単位）
-- - p_kakunin_full / p_kakunin_progress: 理科「確認問題を解く」専用の
--   宣言。判定のたびに書き直される（再判定で省略すれば宣言は消える）。
-- - p_marking_errors / p_wrong_problems: 渡されたときだけ保存する。
--   省略（NULL）した再判定では保存済みの値を保持し、空の配列 [] を渡すと
--   明示的に消える（設計書 第2-4章の運用）。
--
-- 取り込み規則（現行どおり）:
-- - 取り込む記録の日付は、写真をアップした日（JST）。
-- - 基礎トレは kiso_records へ上書き（★は写真から読めないので保持）。
-- - 項目は item_attempts へ追記し、ふくしゅう階段へ反映する。取り込んだ
--   行の client_op_id は 'verdict:<写真id>:...' とし、apply_client_op の
--   判定優先ルール（自己申告より優先）の目印にする。
-- - 教材は material_records へ上書き（★は保持、間違いの型は × のままなら
--   保持し ○ になったら消す）し、ふくしゅう階段へ反映する。
-- - 理科デイリーステップ（step_no を持つ宿題項目）の写真が verified に
--   なったら、そのステップの宿題チェックを連動させる。ただし、その単位の
--   「最新の verified 判定」に marking_errors がある間は完了にせず、
--   付いていたチェックも外す（2026-11-25 の決定）。
-- - itemsMissing（期待したのに○×が付かなかった項目）は、期待集合が
--   特定できる単位だけ算出する: scope: 単位＝その範囲の全項目、社会
--   「デイリーステップを解く」＝対象テキストのデイリーステップ項目、
--   国語「デイリーチェックの直し」＝対象テキストの漢字項目。対象テキスト
--   の週番号は material_slots の d_number から引く（現行の LESSON_DAYS
--   定数の代替。枠が無い日は期待集合を算出しない）。
--
-- 戻り値: 現行の応答と同じ形（取り込み件数と、間違い・未確認の一覧）。
-- =====================================================================
create or replace function public.set_photo_verdict(
  p_photo_id bigint,
  p_status text,
  p_note text default '',
  p_kiso_marks jsonb default null,
  p_item_marks jsonb default null,
  p_material_marks jsonb default null,
  p_kakunin_full boolean default null,
  p_kakunin_progress int default null,
  p_marking_errors jsonb default null,
  p_wrong_problems jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_photo public.proof_photos%rowtype;
  v_recorded_on date;
  -- 宿題項目ユニット（homework:<授業日>:<項目id>）の解釈
  v_hw_match text[];
  v_hw_date date;
  v_hw_item_id bigint;
  v_hw_item public.homework_items%rowtype;
  v_hw_item_found boolean := false;
  v_kind text;
  -- 基礎トレ
  v_kiso_imported int := 0;
  v_kiso_missing int[] := '{}';
  v_kiso_wrong int[] := '{}';
  v_kiso_obj jsonb := '{}'::jsonb;
  v_kiso_date date;
  -- 項目
  v_items_imported int := 0;
  v_items_missing bigint[] := '{}';
  v_items_wrong bigint[] := '{}';
  v_items_obj jsonb := '{}'::jsonb;
  v_expected_ids bigint[];
  v_marked_ids bigint[] := '{}';
  -- 教材
  v_materials_imported int := 0;
  v_materials_missing int[] := '{}';
  v_materials_wrong int[] := '{}';
  v_materials_obj jsonb := '{}'::jsonb;
  v_material_id bigint;
  v_material public.materials%rowtype;
  v_material_found boolean := false;
  -- ループ用
  v_key text;
  v_val text;
  v_no int;
  v_item_id bigint;
  -- 理科デイリーステップのチェック連動
  v_latest_id bigint;
  v_latest_errors jsonb;
  v_eff_errors jsonb;
  v_step_done boolean;
  -- 宣言
  v_kakunin_full boolean;
  v_kakunin_progress int;
  -- 写真行へ残す marks 全量
  v_marks jsonb;
begin
  -- 判定の書き戻しは service_role のみ（JWTが無い直接実行は許可）。
  if coalesce(auth.role(), 'service_role') <> 'service_role' then
    raise exception '写真判定の書き戻しは運用（service_role）だけが行えます';
  end if;

  if p_status not in ('verified', 'unchecked', 'unverifiable') then
    raise exception 'status が不正です: %', p_status;
  end if;
  if p_kakunin_progress is not null
     and (p_kakunin_progress < 0 or p_kakunin_progress > 30) then
    raise exception 'kakunin_progress は 0〜30 です: %', p_kakunin_progress;
  end if;
  if p_marking_errors is not null
     and jsonb_typeof(p_marking_errors) <> 'array' then
    raise exception 'marking_errors は JSON 配列で渡してください';
  end if;
  if p_wrong_problems is not null
     and jsonb_typeof(p_wrong_problems) <> 'array' then
    raise exception 'wrong_problems は JSON 配列で渡してください';
  end if;
  if p_kiso_marks is not null and jsonb_typeof(p_kiso_marks) <> 'object' then
    raise exception 'kiso_marks は JSON オブジェクトで渡してください';
  end if;
  if p_item_marks is not null and jsonb_typeof(p_item_marks) <> 'object' then
    raise exception 'item_marks は JSON オブジェクトで渡してください';
  end if;
  if p_material_marks is not null
     and jsonb_typeof(p_material_marks) <> 'object' then
    raise exception 'material_marks は JSON オブジェクトで渡してください';
  end if;

  select * into v_photo from public.proof_photos where id = p_photo_id;
  if not found then
    raise exception 'その写真が見つかりません';
  end if;

  -- 取り込む記録の日付は、写真をアップした日（JST）にする。
  v_recorded_on := (v_photo.created_at at time zone 'Asia/Tokyo')::date;

  -- 宿題項目ユニットの解釈
  v_hw_match := regexp_match(
    v_photo.unit_key, '^homework:(\d{4}-\d{2}-\d{2}):(\d+)$');
  if v_hw_match is not null then
    v_hw_date := v_hw_match[1]::date;
    v_hw_item_id := v_hw_match[2]::bigint;
    select * into v_hw_item from public.homework_items
    where id = v_hw_item_id;
    v_hw_item_found := found;
    if v_hw_item_found then
      v_kind := public.homework_judge_kind(
        v_hw_item.id, v_hw_item.subject, v_hw_item.name);
    end if;
  end if;

  -- ---- 基礎トレ: 読み取った○×をその日の kiso_records に取り込む ----
  if v_photo.unit_key like 'kiso:%' and p_kiso_marks is not null then
    if substring(v_photo.unit_key from 6) !~ '^\d{4}-\d{2}-\d{2}$' then
      raise exception '基礎トレの単位キーの日付が不正です';
    end if;
    v_kiso_date := substring(v_photo.unit_key from 6)::date;
    for v_key, v_val in
      select key, value from jsonb_each_text(p_kiso_marks)
    loop
      if v_key !~ '^\d+$' or v_val not in ('correct', 'wrong') then
        continue;
      end if;
      v_no := v_key::int;
      if v_no < 1 or v_no > 10 then
        continue;
      end if;
      v_kiso_obj := v_kiso_obj || jsonb_build_object(v_key, v_val);
      if v_val = 'wrong' then
        v_kiso_wrong := v_kiso_wrong || v_no;
      end if;
      insert into public.kiso_records
        (record_date, problem_no, status, critical, client_op_id)
      values
        (v_kiso_date, v_no, v_val, false,
         'verdict:' || p_photo_id || ':kiso:' || v_no)
      on conflict (record_date, problem_no) do update
        set status = excluded.status,
            client_op_id = excluded.client_op_id;
      v_kiso_imported := v_kiso_imported + 1;
    end loop;
    select array_agg(n order by n) into v_kiso_missing
    from generate_series(1, 10) as n
    where not (v_kiso_obj ? n::text);
    v_kiso_missing := coalesce(v_kiso_missing, '{}');
  end if;

  -- ---- 項目ごとの○×を item_attempts に取り込む（単位の種類は問わない） ----
  if p_item_marks is not null then
    -- 期待集合（特定できる単位だけ）
    v_expected_ids := null;
    if v_photo.unit_key like 'scope:%' then
      select array_agg(id) into v_expected_ids
      from public.items
      where subject = split_part(substring(v_photo.unit_key from 7), '|', 1)
        and category = split_part(substring(v_photo.unit_key from 7), '|', 2)
        and week_label = split_part(substring(v_photo.unit_key from 7), '|', 3);
    elsif v_hw_item_found and v_kind in ('shakaiStep', 'photoItem') then
      declare
        v_d_number text;
        v_src_nn int;
        v_target_subject text;
        v_target_category text;
        v_prefix text;
      begin
        select d_number into v_d_number from public.material_slots
        where lesson_date = v_hw_date and d_number <> ''
        limit 1;
        if v_d_number is not null
           and v_d_number ~ '\d+' then
          v_src_nn := (regexp_match(v_d_number, '\d+'))[1]::int - 1;
        end if;
        if v_src_nn is not null then
          if v_kind = 'shakaiStep' then
            v_target_subject := '社会';
            v_target_category := 'デイリーステップ';
            v_prefix := '440-' || v_src_nn;
          elsif v_kind = 'photoItem'
                and v_hw_item.name like '%直し%' then
            v_target_subject := '国語';
            v_target_category := '漢字';
            v_prefix := '42A-' || v_src_nn;
          end if;
          if v_prefix is not null then
            select array_agg(id) into v_expected_ids
            from public.items
            where subject = v_target_subject
              and category = v_target_category
              and (week_label = v_prefix
                   or week_label like v_prefix || ' %');
          end if;
        end if;
      end;
    end if;

    for v_key, v_val in
      select key, value from jsonb_each_text(p_item_marks)
    loop
      if v_key !~ '^\d+$' or v_val not in ('correct', 'wrong') then
        continue;
      end if;
      v_item_id := v_key::bigint;
      if not exists (select 1 from public.items where id = v_item_id) then
        continue;
      end if;
      v_marked_ids := v_marked_ids || v_item_id;
      v_items_obj := v_items_obj || jsonb_build_object(v_key, v_val);
      if v_val = 'wrong' then
        v_items_wrong := v_items_wrong || v_item_id;
      end if;
      insert into public.item_attempts
        (item_id, status, critical, attempted_on, client_op_id)
      values
        (v_item_id, v_val, false, v_recorded_on,
         'verdict:' || p_photo_id || ':item:' || v_item_id)
      on conflict (client_op_id) do update
        set status = excluded.status,
            attempted_on = excluded.attempted_on;
      perform public.apply_review_transition(
        'item:' || v_item_id, v_val, v_recorded_on);
      v_items_imported := v_items_imported + 1;
    end loop;

    if v_expected_ids is not null then
      select array_agg(e order by e) into v_items_missing
      from unnest(v_expected_ids) as e
      where not (e = any (v_marked_ids));
      v_items_missing := coalesce(v_items_missing, '{}');
    end if;
  end if;

  -- ---- 教材: 問題ごとの○×を material_records に上書き取り込み ----
  if v_photo.unit_key like 'material:%' and p_material_marks is not null then
    if substring(v_photo.unit_key from 10) ~ '^\d+$' then
      v_material_id := substring(v_photo.unit_key from 10)::bigint;
      select * into v_material from public.materials
      where id = v_material_id;
      v_material_found := found;
    end if;
    if v_material_found then
      declare
        v_marked_nos int[] := '{}';
      begin
        for v_key, v_val in
          select key, value from jsonb_each_text(p_material_marks)
        loop
          if v_key !~ '^\d+$' or v_val not in ('correct', 'wrong') then
            continue;
          end if;
          v_no := v_key::int;
          if v_no < 1 or v_no > v_material.problem_count then
            continue;
          end if;
          v_marked_nos := v_marked_nos || v_no;
          v_materials_obj := v_materials_obj
            || jsonb_build_object(v_key, v_val);
          if v_val = 'wrong' then
            v_materials_wrong := v_materials_wrong || v_no;
          end if;
          insert into public.material_records
            (material_id, problem_no, status, critical, mistake_type,
             recorded_on, client_op_id)
          values
            (v_material_id, v_no, v_val, false, null, v_recorded_on,
             'verdict:' || p_photo_id || ':mat:' || v_no)
          on conflict (material_id, problem_no) do update
            set status = excluded.status,
                recorded_on = excluded.recorded_on,
                client_op_id = excluded.client_op_id,
                mistake_type = case
                  when excluded.status = 'wrong'
                    then public.material_records.mistake_type
                  else null
                end;
          perform public.apply_review_transition(
            'material:' || v_material_id || ':' || v_no,
            v_val, v_recorded_on);
          v_materials_imported := v_materials_imported + 1;
        end loop;
        select array_agg(n order by n) into v_materials_missing
        from generate_series(1, v_material.problem_count) as n
        where not (n = any (v_marked_nos));
        v_materials_missing := coalesce(v_materials_missing, '{}');
      end;
    end if;
  end if;

  -- ---- 理科デイリーステップ: verified になったらチェックを連動 ----
  -- その単位の「最新の verified 判定」に marking_errors がある間は
  -- 完了にしない（チェックを付けず、付いていれば外す）。
  if v_hw_item_found and v_hw_item.step_no is not null
     and p_status = 'verified' then
    v_eff_errors := coalesce(p_marking_errors, v_photo.marking_errors);
    select p.id, p.marking_errors into v_latest_id, v_latest_errors
    from public.proof_photos p
    where p.unit_key = v_photo.unit_key
      and (p.status = 'verified' or p.id = p_photo_id)
    order by p.id desc
    limit 1;
    if v_latest_id = p_photo_id then
      v_latest_errors := v_eff_errors;
    end if;
    v_step_done := v_latest_id is not null
      and jsonb_array_length(coalesce(v_latest_errors, '[]'::jsonb)) = 0;
    if v_step_done then
      insert into public.homework_checks
        (lesson_date, item_id, done, updated_at)
      values
        (v_hw_date, v_hw_item_id, true, v_photo.created_at)
      on conflict (lesson_date, item_id) do update
        set done = true
        where public.homework_checks.done = false;
    else
      update public.homework_checks
      set done = false
      where lesson_date = v_hw_date
        and item_id = v_hw_item_id
        and done = true;
    end if;
  end if;

  -- ---- 宣言（理科「確認問題を解く」専用。判定のたびに書き直す） ----
  v_kakunin_full := p_status = 'verified'
    and coalesce(p_kakunin_full, false)
    and coalesce(v_kind, '') = 'rikaKakunin';
  v_kakunin_progress := case
    when p_status = 'verified' and coalesce(v_kind, '') = 'rikaKakunin'
      then coalesce(p_kakunin_progress, 0)
    else 0
  end;

  -- ---- 写真の行へ判定を書き戻す ----
  v_marks := case
    when v_kiso_obj <> '{}'::jsonb
      or v_items_obj <> '{}'::jsonb
      or v_materials_obj <> '{}'::jsonb
    then jsonb_build_object(
      'kiso', v_kiso_obj, 'items', v_items_obj, 'materials', v_materials_obj)
    else null
  end;

  update public.proof_photos
  set status = p_status,
      note = coalesce(p_note, ''),
      kakunin_full = v_kakunin_full,
      kakunin_progress = v_kakunin_progress,
      -- marking_errors / wrong_problems は渡されたときだけ保存する。
      marking_errors = coalesce(p_marking_errors, marking_errors),
      wrong_problems = coalesce(p_wrong_problems, wrong_problems),
      kiso_marks = case
        when v_kiso_obj <> '{}'::jsonb then v_kiso_obj else null end,
      marks = v_marks,
      verified_at = now(),
      -- 新しい判定は、虎太郎側・おうちの人側のどちらでも未確認に戻す。
      seen_at = null,
      parent_ack_at = null
  where id = p_photo_id;

  return jsonb_build_object(
    'ok', true,
    'kisoImported', v_kiso_imported,
    'kisoMissing',
      (select coalesce(array_agg(x order by x), '{}')
       from unnest(v_kiso_missing) as x),
    'kisoWrong',
      (select coalesce(array_agg(x order by x), '{}')
       from unnest(v_kiso_wrong) as x),
    'itemsImported', v_items_imported,
    'itemsMissing',
      (select coalesce(array_agg(x order by x), '{}')
       from unnest(v_items_missing) as x),
    'itemsWrong',
      (select coalesce(array_agg(x order by x), '{}')
       from unnest(v_items_wrong) as x),
    'materialsImported', v_materials_imported,
    'materialsMissing',
      (select coalesce(array_agg(x order by x), '{}')
       from unnest(v_materials_missing) as x),
    'materialsWrong',
      (select coalesce(array_agg(x order by x), '{}')
       from unnest(v_materials_wrong) as x)
  );
end;
$$;

-- =====================================================================
-- RPC 3: submit_read_quiz（設計書 第7章。理解確認クイズの採点）
-- 現行 submitReadQuiz の移植。正解（read_quiz_questions.answer）は
-- サーバー側だけが持ち、この RPC は正解そのものを返さない（返すのは
-- 合否と正解数と、問題ごとの正誤だけ）。
--
-- 引数:
-- - p_unit_key: 「読んだ」報告の単位キー（read:<授業日>:<項目id>）。
--   宣言（unit_declarations）が無い単位では採点しない（現行どおり、
--   先に「読んだ！」報告が必要）。
-- - p_subject / p_week_label: 対象クイズの特定（read_quizzes の一意キー）。
--   週ラベルの接頭辞（例: 440-29）の解決は現行 readTextQuizContext と
--   同じ規則でクライアント側が行い、確定値を渡す。
-- - p_answers: [{"questionId": <id>, "choice": "<選んだ選択肢の文>"}]
--   （現行の引数と同じ形。全問への回答が必須）
--
-- 戻り値: {correctCount, total, passed, results: [{questionId, correct}]}
-- passed は「今回の挑戦で全問正解したか」。read_quiz_attempts.passed は
-- 一度合格したら合格のまま（現行どおり累積）で保持する。
-- =====================================================================
create or replace function public.submit_read_quiz(
  p_unit_key text,
  p_subject text,
  p_week_label text,
  p_answers jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_quiz public.read_quizzes%rowtype;
  v_total int;
  v_correct int := 0;
  v_results jsonb := '[]'::jsonb;
  v_passed_now boolean;
  v_existing public.read_quiz_attempts%rowtype;
  v_existing_found boolean;
  q record;
  v_choice text;
begin
  perform public.assert_recording_caller();

  if p_unit_key is null or length(p_unit_key) = 0 then
    raise exception 'unit_key が必要です';
  end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then
    raise exception 'answers は JSON 配列で送ってください';
  end if;

  if not exists (
    select 1 from public.unit_declarations where unit_key = p_unit_key
  ) then
    raise exception 'まず「読んだ！」と報告してから問題に答えてください';
  end if;

  select * into v_quiz from public.read_quizzes
  where subject = p_subject and week_label = p_week_label;
  if not found then
    raise exception 'このテキストのクイズはまだ登録されていません';
  end if;

  select count(*) into v_total from public.read_quiz_questions
  where quiz_id = v_quiz.id;
  if v_total = 0 then
    raise exception 'このテキストのクイズはまだ登録されていません';
  end if;
  if jsonb_array_length(p_answers) <> v_total then
    raise exception 'すべての問題に答えてから答え合わせをしてください';
  end if;

  for q in
    select id, answer from public.read_quiz_questions
    where quiz_id = v_quiz.id
    order by sort_order, id
  loop
    select a->>'choice' into v_choice
    from jsonb_array_elements(p_answers) as a
    where (a->>'questionId')::bigint = q.id
    limit 1;
    if v_choice is null then
      raise exception 'すべての問題に答えてから答え合わせをしてください';
    end if;
    v_results := v_results || jsonb_build_object(
      'questionId', q.id,
      'correct', v_choice = q.answer
    );
    if v_choice = q.answer then
      v_correct := v_correct + 1;
    end if;
  end loop;

  v_passed_now := v_correct = v_total;

  select * into v_existing from public.read_quiz_attempts
  where unit_key = p_unit_key;
  v_existing_found := found;
  if v_existing_found then
    update public.read_quiz_attempts
    set attempts = attempts + 1,
        last_correct = v_correct,
        total = v_total,
        passed = passed or v_passed_now
    where id = v_existing.id;
  else
    insert into public.read_quiz_attempts
      (unit_key, attempts, last_correct, total, passed)
    values
      (p_unit_key, 1, v_correct, v_total, v_passed_now);
  end if;

  return jsonb_build_object(
    'correctCount', v_correct,
    'total', v_total,
    'passed', v_passed_now,
    'results', v_results
  );
end;
$$;

-- =====================================================================
-- RPC 4: exchange_coin_item（設計書 第7章。コイン交換）
-- 現行 exchangeCoinItem の移植。残高確認＋coin_events 記録＋
-- owned_accessories 登録を1トランザクションで原子的に行う。
-- 失敗条件（現行どおり）: アイテムが無い／まだ解放されていないシリーズ
-- ／所持済み／残高不足。消費は ref_key 'exchange:<itemKey>' の一意制約で
-- 二重に引かれない。
--
-- 戻り値: {ok, balance, newlyUnlockedSeries}
-- newlyUnlockedSeries は、この交換で前シリーズがそろって新たに解放
-- されたシリーズ番号（無ければ null）。
-- =====================================================================
create or replace function public.exchange_coin_item(
  p_item_key text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item record;
  v_owned_keys text[];
  v_unlocked_before int;
  v_unlocked_after int;
  v_balance int;
begin
  perform public.assert_recording_caller();

  select * into v_item from public.coin_item_catalog()
  where item_key = p_item_key;
  if not found then
    raise exception 'そのアイテムはありません';
  end if;

  select array_agg(item_key) into v_owned_keys
  from public.owned_accessories;
  v_owned_keys := coalesce(v_owned_keys, array[]::text[]);

  if p_item_key = any (v_owned_keys) then
    raise exception 'もう持っているアイテムだよ';
  end if;

  v_unlocked_before := public.unlocked_coin_series(v_owned_keys);
  if v_item.series > v_unlocked_before then
    raise exception 'そのアイテムはまだ入荷していないよ';
  end if;

  v_balance := public.coin_balance();
  if v_balance < v_item.price then
    raise exception 'コインが足りないよ（あと%まい必要だよ）',
      (v_item.price - v_balance);
  end if;

  insert into public.owned_accessories (item_key)
  values (p_item_key)
  on conflict (item_key) do nothing;

  perform public.award_coins(
    -v_item.price, 'exchange', 'exchange:' || p_item_key);

  v_unlocked_after := public.unlocked_coin_series(
    v_owned_keys || p_item_key);

  return jsonb_build_object(
    'ok', true,
    'balance', public.coin_balance(),
    'newlyUnlockedSeries',
      case when v_unlocked_after > v_unlocked_before
        then v_unlocked_after else null end
  );
end;
$$;

-- =====================================================================
-- 権限（設計書 第6章）
-- - RPC は security definer で動き、coin_events / owned_accessories /
--   applied_client_ops への書き込みは RPC 経由だけに寄せる。
-- - apply_client_op / submit_read_quiz / exchange_coin_item は
--   authenticated（child / parent）と service_role（運用）が実行できる。
--   ロールの細かい判定は関数内の assert_recording_caller で行う。
-- - set_photo_verdict は service_role だけが実行できる（判定の書き戻し）。
-- - ヘルパー関数は RPC 内部からのみ使うため、直接実行は不可にする。
-- =====================================================================
revoke execute on function
  public.apply_client_op(text, text, jsonb) from public;
revoke execute on function
  public.set_photo_verdict(bigint, text, text, jsonb, jsonb, jsonb,
    boolean, int, jsonb, jsonb) from public;
revoke execute on function
  public.submit_read_quiz(text, text, text, jsonb) from public;
revoke execute on function
  public.exchange_coin_item(text) from public;

grant execute on function
  public.apply_client_op(text, text, jsonb) to authenticated, service_role;
grant execute on function
  public.submit_read_quiz(text, text, text, jsonb)
  to authenticated, service_role;
grant execute on function
  public.exchange_coin_item(text) to authenticated, service_role;
grant execute on function
  public.set_photo_verdict(bigint, text, text, jsonb, jsonb, jsonb,
    boolean, int, jsonb, jsonb) to service_role;

revoke execute on function public.coin_item_catalog() from public;
revoke execute on function public.unlocked_coin_series(text[]) from public;
revoke execute on function public.coin_balance() from public;
revoke execute on function public.award_coins(int, text, text) from public;
revoke execute on function
  public.apply_review_transition(text, text, date) from public;
revoke execute on function
  public.homework_judge_kind(bigint, text, text) from public;
revoke execute on function public.assert_recording_caller() from public;
