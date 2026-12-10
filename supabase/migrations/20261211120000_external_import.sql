-- ============================================================
-- 外部からの課題の取り込み
-- 大学のポータルなど River の外から集めた課題を、利用者本人の権限で登録するための入口。
--
-- 1. lecture_tasks に外部 ID（external_source, external_id）を足す。講義ごとに一意。
--    削除した課題にも外部 ID は残るので、取り込みは消された課題を作り直さない。
-- 2. 個人トークン（import_tokens）。平文は作ったときに一度だけ返し、保存するのは sha256 だけ。
--    設定画面から create / list / revoke の RPC で扱う。表は直接読み書きできない。
-- 3. 取り込み RPC（import_list_lectures, import_upsert_tasks）。トークンで本人を決める。
--    anon キーのまま呼べる。できることは River の画面と同じ範囲にとどめる:
--      - 本人が参加中の講義の課題だけを追加・編集できる（画面の RLS と同じ条件）
--      - 変えるのは課題の共有項目と、本人の状態（todo / in_progress → submitted）だけ
--      - 削除・講義の設定・参加者・ほかの人の状態には触れない
--    中で auth.uid() がトークンの持ち主を返すようにするので、既存のトリガーは
--    操作履歴と通知（task_added / task_due_changed）を画面から操作したときと同じ形で残す。
-- ============================================================

-- ------------------------------------------------------------
-- 上限値
-- ------------------------------------------------------------
create or replace function limit_import_tokens_per_user() returns integer
  language sql immutable as $$ select 5 $$;

create or replace function limit_import_batch_size() returns integer
  language sql immutable as $$ select 200 $$;

-- ------------------------------------------------------------
-- 1. 外部 ID
-- ------------------------------------------------------------
alter table lecture_tasks add column external_source text;
alter table lecture_tasks add column external_id text;

alter table lecture_tasks add constraint lecture_tasks_external_pair
  check ((external_source is null) = (external_id is null));
alter table lecture_tasks add constraint lecture_tasks_external_source_format
  check (external_source is null or external_source ~ '^[a-z0-9][a-z0-9_-]{0,31}$');
alter table lecture_tasks add constraint lecture_tasks_external_id_length
  check (external_id is null or char_length(external_id) between 1 and 200);

create unique index lecture_tasks_external_idx
  on lecture_tasks (lecture_id, external_source, external_id)
  where external_id is not null;

-- ------------------------------------------------------------
-- 2. 個人トークン
-- ------------------------------------------------------------
create table import_tokens (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid references auth.users(id) on delete cascade not null,
  name         text not null check (char_length(name) between 1 and 50),
  token_hash   bytea not null unique,
  -- 一覧で見分けるための先頭部分（rvt_ と16進数8桁）。これだけでは使えない
  token_prefix text not null,
  created_at   timestamptz not null default now(),
  last_used_at timestamptz,
  expires_at   timestamptz,
  revoked_at   timestamptz
);

create index import_tokens_user_idx on import_tokens (user_id) where revoked_at is null;

-- ポリシーを作らないので、クライアントからは直接読み書きできない（下の RPC だけを通す）
alter table import_tokens enable row level security;

-- 新しいトークンを作る。平文を返すのはこの1回だけ
create or replace function create_import_token(p_name text, p_expires_in_days integer default null)
returns table (id uuid, token text, token_prefix text, name text, created_at timestamptz, expires_at timestamptz)
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_name text := btrim(coalesce(p_name, ''));
  v_token text;
  v_row import_tokens;
begin
  if v_user is null then raise exception 'not authenticated'; end if;
  if exists (select 1 from user_suspensions s where s.user_id = v_user) then
    raise exception 'account suspended';
  end if;
  if char_length(v_name) < 1 or char_length(v_name) > 50 then
    raise exception 'invalid token name';
  end if;
  if p_expires_in_days is not null and (p_expires_in_days < 1 or p_expires_in_days > 366) then
    raise exception 'invalid token expiry';
  end if;
  if (select count(*) from import_tokens t
       where t.user_id = v_user and t.revoked_at is null
         and (t.expires_at is null or t.expires_at > now())) >= limit_import_tokens_per_user() then
    raise exception 'too many import tokens';
  end if;

  -- 推測できない乱数。gen_random_uuid() は 122 ビットの乱数を含むので3つつなげて64桁にする
  v_token := 'rvt_' || left(
    replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '')
      || replace(gen_random_uuid()::text, '-', ''),
    64);

  insert into import_tokens (user_id, name, token_hash, token_prefix, expires_at)
    values (v_user, v_name, sha256(convert_to(v_token, 'UTF8')), left(v_token, 12),
      case when p_expires_in_days is null then null else now() + make_interval(days => p_expires_in_days) end)
    returning * into v_row;

  return query select v_row.id, v_token, v_row.token_prefix, v_row.name, v_row.created_at, v_row.expires_at;
end;
$$;

-- 自分のトークンの一覧（ハッシュは返さない）
create or replace function list_import_tokens()
returns table (id uuid, name text, token_prefix text, created_at timestamptz,
               last_used_at timestamptz, expires_at timestamptz, revoked_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select t.id, t.name, t.token_prefix, t.created_at, t.last_used_at, t.expires_at, t.revoked_at
  from import_tokens t
  where t.user_id = auth.uid()
  order by t.revoked_at is not null, t.created_at desc;
$$;

-- トークンを取り消す。取り消したトークンは二度と使えない
create or replace function revoke_import_token(p_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  update import_tokens set revoked_at = now()
    where id = p_id and user_id = auth.uid() and revoked_at is null;
  if not found then
    raise exception 'import token not found';
  end if;
end;
$$;

-- トークンを確かめて持ち主を返す。取り込み RPC の中からだけ呼ぶ（利用者には公開しない）
create or replace function import_token_user(p_token text)
returns uuid
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_user uuid;
begin
  if p_token is null or p_token !~ '^rvt_[0-9a-f]{64}$' then
    raise exception 'invalid import token' using errcode = '28000';
  end if;

  select t.id, t.user_id into v_id, v_user
    from import_tokens t
    where t.token_hash = sha256(convert_to(p_token, 'UTF8'))
      and t.revoked_at is null
      and (t.expires_at is null or t.expires_at > now());
  if v_id is null then
    raise exception 'invalid import token' using errcode = '28000';
  end if;

  -- 利用停止中の人・アカウントを止められている人は使えない
  if exists (select 1 from user_suspensions s where s.user_id = v_user)
     or exists (select 1 from auth.users u where u.id = v_user and u.banned_until > now()) then
    raise exception 'account suspended' using errcode = '28000';
  end if;

  update import_tokens set last_used_at = now() where id = v_id;
  return v_user;
end;
$$;

-- ------------------------------------------------------------
-- 3. 取り込み RPC
-- ------------------------------------------------------------

-- 本人が参加中の講義。取り込み側で科目名を照合するのに使う
create or replace function import_list_lectures(p_token text)
returns table (id uuid, title text, year integer, term text, professor text)
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_user uuid := import_token_user(p_token);
begin
  return query
    select l.id, l.title, l.year, l.term, l.professor
    from lecture_participants lp
    join lectures l on l.id = lp.lecture_id
    where lp.user_id = v_user and lp.status = 'active' and l.archived_at is null
    order by lp."order", l.title;
end;
$$;

-- 課題をまとめて登録・更新する。1件ずつ結果を返し、1件の失敗で全体は止めない。
--
-- p_source: 取り込み元の名前。英小文字・数字・_・- で32文字まで（例: 'kitnavi'）
-- p_items:  次の形のオブジェクトの配列（200件まで）
--   lecture_id     必須。本人が参加中の講義
--   external_id    必須。取り込み元での課題の ID。講義ごとに一意
--   title, due_date, due_time, start_date, description, url
--                  課題の共有項目。新しく作るときは title と due_date が必須。
--                  既にある課題は、渡したキーのうち値が違うものだけを更新する（渡さないキーは変えない）
--   submitted      true なら、本人の状態が todo か in_progress のときだけ submitted にする
--   only_existing  true なら新しく作らない（提出済みの反映だけをしたいとき）
--   match_title    false なら手順3の名前での照合をしない。既定は true
--   claim_task_id  外部 ID を付けずに作った自分の課題を引き継ぐときに、その課題の id
--
-- 1件の処理の順:
--   1. 同じ講義・同じ取り込み元・同じ外部 ID の課題があれば、それを更新する。削除済みなら何もしない（deleted）
--   2. なければ claim_task_id の課題（本人が作った外部 ID なしの課題）に外部 ID を付けて引き継ぐ（claimed）
--   3. なければ同じ講義で名前が同じ課題を探し、共有項目は変えずに結びつける（matched）。
--      手で入れた課題と重複させないため。この取り込み元の別の外部 ID を持つ課題は対象にしない
--   4. それでもなければ新しく作る（created）。only_existing なら作らない（not_found）
--
-- p_dry_run: true なら最後まで処理して結果を返し、変更はすべて取り消す（試し実行用）。
--            このとき created の task_id は実在しない
--
-- 結果: { external_id, result, task_id, title, due_date, due_time, start_date, deleted, status,
--         changed: [変えた項目], before: {変えた項目の元の値}, submitted: 今回提出済みにしたか, error }
--         title 以下は処理したあとの River の課題の値。matched なら手入力の課題の値をそのまま返す
create or replace function import_upsert_tasks(p_token text, p_source text, p_items jsonb, p_dry_run boolean default false)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_user uuid := import_token_user(p_token);
  v_item jsonb;
  v_out jsonb := '[]'::jsonb;
  v_lecture uuid;
  v_ext text;
  v_task lecture_tasks;
  v_found boolean;
  v_result text;
  v_changed text[];
  v_before jsonb;
  v_submitted boolean;
  v_status text;
  -- 適用後の共有項目
  n_title text;
  n_due date;
  n_time text;
  n_start date;
  n_desc text;
  n_url text;
begin
  if p_source is null or p_source !~ '^[a-z0-9][a-z0-9_-]{0,31}$' then
    raise exception 'invalid import source';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' then
    raise exception 'items must be an array';
  end if;
  if jsonb_array_length(p_items) > limit_import_batch_size() then
    raise exception 'too many items';
  end if;

  -- この取引の間だけ auth.uid() をトークンの持ち主にする。既存のトリガーが
  -- 操作履歴の actor と通知の宛先（本人を除く）を画面から操作したときと同じに扱うため
  -- auth.uid() は request.jwt.claim.sub を先に、request.jwt.claims の sub を次に見るので両方をそろえる
  perform set_config('request.jwt.claim.sub', v_user::text, true);
  perform set_config('request.jwt.claims',
    (coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb
      || jsonb_build_object('sub', v_user))::text,
    true);

  -- 試し実行では、この塊の変更を最後に例外で取り消す（結果を入れた v_out は残る）
  begin
  for v_item in select value from jsonb_array_elements(p_items) loop
    v_ext := null;
    begin
      if jsonb_typeof(v_item) <> 'object' then
        raise exception 'item must be an object';
      end if;
      v_lecture := (v_item ->> 'lecture_id')::uuid;
      v_ext := v_item ->> 'external_id';
      if v_lecture is null then raise exception 'lecture_id is required'; end if;
      if v_ext is null or char_length(v_ext) < 1 or char_length(v_ext) > 200 then
        raise exception 'invalid external_id';
      end if;
      if not is_active_lecture_participant(v_lecture, v_user) then
        raise exception 'not a participant of this lecture';
      end if;

      -- 渡された項目を検査する
      if v_item ? 'title' and (v_item ->> 'title' is null or btrim(v_item ->> 'title') = ''
                               or char_length(v_item ->> 'title') > 300) then
        raise exception 'invalid title';
      end if;
      if v_item ? 'due_date' and v_item ->> 'due_date' is null then
        raise exception 'invalid due_date';
      end if;
      if v_item ->> 'due_time' is not null and v_item ->> 'due_time' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' then
        raise exception 'invalid due_time';
      end if;
      if char_length(v_item ->> 'description') > 10000 then raise exception 'invalid description'; end if;
      if char_length(v_item ->> 'url') > 2048 then raise exception 'invalid url'; end if;

      v_result := null;
      v_changed := '{}';
      v_before := '{}'::jsonb;
      v_submitted := false;

      -- 1. 外部 ID で探す（削除済みも含める）
      select * into v_task from lecture_tasks t
        where t.lecture_id = v_lecture and t.external_source = p_source and t.external_id = v_ext
        for update;
      v_found := found;

      -- 2. 外部 ID を付けずに作った自分の課題を引き継ぐ
      if not v_found and nullif(v_item ->> 'claim_task_id', '') is not null then
        select * into v_task from lecture_tasks t
          where t.id = (v_item ->> 'claim_task_id')::uuid
            and t.lecture_id = v_lecture and t.created_by = v_user and t.external_id is null
          for update;
        if found then
          update lecture_tasks set external_source = p_source, external_id = v_ext
            where id = v_task.id
            returning * into v_task;
          v_found := true;
          v_result := 'claimed';
        end if;
      end if;

      if v_found and v_task.deleted_at is not null then
        -- River で消された課題は作り直さない・変えない
        v_result := 'deleted';

      elsif v_found then
        -- 1・2: 渡された項目のうち違うものだけを更新する
        n_title := case when v_item ? 'title' then btrim(v_item ->> 'title') else v_task.title end;
        n_due   := case when v_item ? 'due_date' then (v_item ->> 'due_date')::date else v_task.due_date end;
        n_time  := case when v_item ? 'due_time' then v_item ->> 'due_time' else v_task.due_time end;
        n_start := case when v_item ? 'start_date' then (v_item ->> 'start_date')::date else v_task.start_date end;
        n_desc  := case when v_item ? 'description' then v_item ->> 'description' else v_task.description end;
        n_url   := case when v_item ? 'url' then v_item ->> 'url' else v_task.url end;
        -- 発生日は締切より前のときだけ持つ（画面と同じ）
        if n_start is not null and n_start >= n_due then n_start := null; end if;

        if n_title is distinct from v_task.title then
          v_changed := array_append(v_changed, 'title');
          v_before := v_before || jsonb_build_object('title', v_task.title);
        end if;
        if n_due is distinct from v_task.due_date then
          v_changed := array_append(v_changed, 'due_date');
          v_before := v_before || jsonb_build_object('due_date', v_task.due_date);
        end if;
        if n_time is distinct from v_task.due_time then
          v_changed := array_append(v_changed, 'due_time');
          v_before := v_before || jsonb_build_object('due_time', v_task.due_time);
        end if;
        if n_start is distinct from v_task.start_date then
          v_changed := array_append(v_changed, 'start_date');
          v_before := v_before || jsonb_build_object('start_date', v_task.start_date);
        end if;
        if n_desc is distinct from v_task.description then
          v_changed := array_append(v_changed, 'description');
          v_before := v_before || jsonb_build_object('description', v_task.description);
        end if;
        if n_url is distinct from v_task.url then
          v_changed := array_append(v_changed, 'url');
          v_before := v_before || jsonb_build_object('url', v_task.url);
        end if;

        if cardinality(v_changed) > 0 then
          update lecture_tasks
            set title = n_title, due_date = n_due, due_time = n_time, start_date = n_start,
                description = n_desc, url = n_url, updated_at = now()
            where id = v_task.id
            returning * into v_task;
        end if;
        v_result := coalesce(v_result, case when cardinality(v_changed) > 0 then 'updated' else 'unchanged' end);

      else
        -- 3. 名前が同じ課題と結びつける（共有項目は変えない）
        if coalesce((v_item ->> 'match_title')::boolean, true) and v_item ->> 'title' is not null then
          select * into v_task from lecture_tasks t
            where t.lecture_id = v_lecture and t.deleted_at is null
              and t.external_source is distinct from p_source
              and normalize_lecture_title(t.title) = normalize_lecture_title(v_item ->> 'title')
            order by (t.due_date = (v_item ->> 'due_date')::date) desc nulls last, t.created_at
            limit 1;
          if found then
            v_result := 'matched';
          end if;
        end if;

        -- 4. 新しく作る
        if v_result is null then
          if coalesce((v_item ->> 'only_existing')::boolean, false) then
            v_result := 'not_found';
          else
            if v_item ->> 'title' is null then raise exception 'title is required'; end if;
            if v_item ->> 'due_date' is null then raise exception 'due_date is required'; end if;
            n_due := (v_item ->> 'due_date')::date;
            n_start := (v_item ->> 'start_date')::date;
            if n_start is not null and n_start >= n_due then n_start := null; end if;

            insert into lecture_tasks (lecture_id, title, start_date, due_date, due_time, description, url,
                                       created_by, external_source, external_id)
              values (v_lecture, btrim(v_item ->> 'title'), n_start, n_due, v_item ->> 'due_time',
                      v_item ->> 'description', v_item ->> 'url', v_user, p_source, v_ext)
              returning * into v_task;
            v_result := 'created';
          end if;
        end if;
      end if;

      -- 本人の状態を提出済みにする（まだ手を付けていない・取り組み中のときだけ）
      if v_task.id is not null and v_task.deleted_at is null
         and coalesce((v_item ->> 'submitted')::boolean, false) then
        update task_user_state set status = 'submitted', updated_at = now()
          where task_id = v_task.id and user_id = v_user and status in ('todo', 'in_progress');
        v_submitted := found;
      end if;

      v_status := null;
      if v_task.id is not null then
        select s.status into v_status from task_user_state s
          where s.task_id = v_task.id and s.user_id = v_user;
      end if;

      v_out := v_out || jsonb_build_object(
        'external_id', v_ext,
        'result', v_result,
        'task_id', v_task.id,
        'title', v_task.title,
        'due_date', v_task.due_date,
        'due_time', v_task.due_time,
        'start_date', v_task.start_date,
        'deleted', v_task.deleted_at is not null,
        'status', v_status,
        'changed', to_jsonb(v_changed),
        'before', v_before,
        'submitted', v_submitted
      );
      v_task := null;
    exception when others then
      v_out := v_out || jsonb_build_object('external_id', coalesce(v_ext, v_item ->> 'external_id'),
                                           'result', 'error', 'error', sqlerrm);
      v_task := null;
    end;
  end loop;

  if coalesce(p_dry_run, false) then
    raise exception 'dry run' using errcode = 'RVDRY';
  end if;
  exception when sqlstate 'RVDRY' then
    null;  -- 試し実行: ここまでの変更は取り消され、結果だけが残る
  end;

  return v_out;
end;
$$;

-- ------------------------------------------------------------
-- 権限
-- Supabase は public の関数を既定で anon / authenticated に公開するので、明示的に絞る
-- ------------------------------------------------------------
revoke execute on function import_token_user(text) from public, anon, authenticated;

revoke execute on function create_import_token(text, integer) from public, anon;
revoke execute on function list_import_tokens() from public, anon;
revoke execute on function revoke_import_token(uuid) from public, anon;
grant execute on function create_import_token(text, integer) to authenticated;
grant execute on function list_import_tokens() to authenticated;
grant execute on function revoke_import_token(uuid) to authenticated;

-- 取り込み RPC はトークンで本人を確かめるので、anon キーだけで呼べる
grant execute on function import_list_lectures(text) to anon, authenticated;
grant execute on function import_upsert_tasks(text, text, jsonb, boolean) to anon, authenticated;

revoke all on table import_tokens from anon, authenticated;
