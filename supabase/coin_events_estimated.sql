-- coin_events 推定行（本体SQLとは別ファイル）
-- 観測事実: 残高=15, ポイント変換累計=+702, 交換支出合計=-955
-- ふくしゅう正解・卒業ボーナス・宝箱の個別行は読み取りアクションに露出しないため、
-- 差額を1行の集約行として推定する。これを入れないと新環境の残高が一致しない。
begin;
insert into public.coin_events (amount, kind, ref_key) values (268, 'review_correct', 'review:legacy-aggregate-reconciliation');
commit;
