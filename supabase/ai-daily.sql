-- AI 每日看板（ai-daily）：只给 Tony 看的消息汇总板
-- 表名都以 ad_ 开头，和唱歌 / 掼蛋 / 搭子地图的表放在同一个 Supabase 项目里互不影响。
-- 安全：所有 ad_ 表都开了行级安全且不给 anon/authenticated 任何表权限，
-- 网页和 agent 只能通过下面几个函数进出：
--   * agent 推送：ad_push(推送钥匙, 内容)  —— 钥匙只存哈希
--   * 看板：先 ad_claim（第一次设密码）/ ad_login（之后登录）拿到会话钥匙，
--     其他看板函数都要带会话钥匙。密码用 bcrypt 存，会话钥匙只存哈希。

create table if not exists public.ad_owner (
  id            smallint primary key default 1 check (id = 1),
  pw_hash       text,
  claim_hash    text,
  claim_expires timestamptz,
  updated_at    timestamptz not null default now()
);

create table if not exists public.ad_sessions (
  token_hash text primary key,
  label      text,
  created_at timestamptz not null default now(),
  last_seen  timestamptz not null default now(),
  expires_at timestamptz not null
);

create table if not exists public.ad_login_fails (
  id bigint generated always as identity primary key,
  at timestamptz not null default now()
);

create table if not exists public.ad_agents (
  id         uuid primary key default gen_random_uuid(),
  name       text not null check (char_length(name) between 1 and 40),
  token_hash text not null unique,
  token_hint text not null,
  created_at timestamptz not null default now(),
  last_used  timestamptz,
  push_count bigint not null default 0,
  revoked_at timestamptz
);

create table if not exists public.ad_items (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  agent_id   uuid references public.ad_agents(id) on delete set null,
  agent      text not null,
  title      text not null check (char_length(title) between 1 and 300),
  body       text check (body is null or char_length(body) <= 8000),
  priority   text not null default 'normal' check (priority in ('urgent','high','normal','low')),
  category   text check (category is null or char_length(category) <= 40),
  url        text check (url is null or (char_length(url) <= 1000 and url ~* '^https?://')),
  tags       text[] check (tags is null or cardinality(tags) <= 10),
  due_at     timestamptz,
  dedupe_key text check (dedupe_key is null or char_length(dedupe_key) <= 200),
  read_at    timestamptz,
  done_at    timestamptz
);
create index if not exists ad_items_created_idx on public.ad_items (created_at desc);
create unique index if not exists ad_items_dedupe_idx on public.ad_items (agent_id, dedupe_key) where dedupe_key is not null;

alter table public.ad_owner       enable row level security;
alter table public.ad_sessions    enable row level security;
alter table public.ad_login_fails enable row level security;
alter table public.ad_agents      enable row level security;
alter table public.ad_items       enable row level security;
revoke all on public.ad_owner, public.ad_sessions, public.ad_login_fails, public.ad_agents, public.ad_items
  from anon, authenticated, public;

-- ---------------------------------------------------------------------
-- 内部工具
-- ---------------------------------------------------------------------
create or replace function public._ad_hash(p text) returns text
language sql immutable set search_path = public, extensions as $$
  select encode(extensions.digest(p, 'sha256'), 'hex')
$$;

create or replace function public._ad_new_session(p_label text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare t text := 'ads_' || encode(extensions.gen_random_bytes(32), 'hex');
begin
  delete from ad_sessions where expires_at < now();
  insert into ad_sessions (token_hash, label, expires_at)
  values (_ad_hash(t), left(coalesce(p_label, ''), 80), now() + interval '30 days');
  return t;
end $$;

create or replace function public._ad_check(p_session text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  update ad_sessions set last_seen = now()
   where token_hash = _ad_hash(coalesce(p_session, '')) and expires_at > now();
  if not found then
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
end $$;

create or replace function public._ad_rate_ok() returns boolean
language sql security definer set search_path = public as $$
  select (select count(*) from ad_login_fails where at > now() - interval '15 minutes') < 8
$$;

-- ---------------------------------------------------------------------
-- 登录
-- ---------------------------------------------------------------------
-- 看板是否已设过密码（网页用来决定显示「设密码」还是「登录」）
create or replace function public.ad_state() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('has_password', exists (select 1 from ad_owner where pw_hash is not null))
$$;

-- 第一次：用一次性开通码设密码。设好后开通码作废，之后只能用密码登录。
create or replace function public.ad_claim(p_code text, p_password text, p_label text default null) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare o ad_owner;
begin
  if not _ad_rate_ok() then return json_build_object('error', 'too_many_tries'); end if;
  select * into o from ad_owner where id = 1 for update;
  if o.pw_hash is not null then return json_build_object('error', 'already_set'); end if;
  if o.claim_hash is null or o.claim_expires < now()
     or o.claim_hash <> _ad_hash(upper(trim(coalesce(p_code, '')))) then
    insert into ad_login_fails default values;
    return json_build_object('error', 'bad_code');
  end if;
  if char_length(coalesce(p_password, '')) < 10 then return json_build_object('error', 'password_too_short'); end if;
  update ad_owner set pw_hash = extensions.crypt(p_password, extensions.gen_salt('bf', 10)),
         claim_hash = null, claim_expires = null, updated_at = now() where id = 1;
  return json_build_object('session', _ad_new_session(p_label));
end $$;

create or replace function public.ad_login(p_password text, p_label text default null) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare h text;
begin
  if not _ad_rate_ok() then return json_build_object('error', 'too_many_tries'); end if;
  select pw_hash into h from ad_owner where id = 1;
  if h is null or extensions.crypt(coalesce(p_password, ''), h) <> h then
    insert into ad_login_fails default values;
    delete from ad_login_fails where at < now() - interval '1 day';
    return json_build_object('error', 'bad_password');
  end if;
  return json_build_object('session', _ad_new_session(p_label));
end $$;

create or replace function public.ad_logout(p_session text, p_all boolean default false) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  if p_all then delete from ad_sessions where true;
  else delete from ad_sessions where token_hash = _ad_hash(p_session); end if;
end $$;

drop function if exists public.ad_change_password(text, text, text);
create function public.ad_change_password(p_session text, p_old text, p_new text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare h text;
begin
  perform _ad_check(p_session);
  if not _ad_rate_ok() then return json_build_object('error', 'too_many_tries'); end if;
  select pw_hash into h from ad_owner where id = 1;
  if extensions.crypt(coalesce(p_old, ''), h) <> h then
    insert into ad_login_fails default values;
    return json_build_object('error', 'bad_password');
  end if;
  if char_length(coalesce(p_new, '')) < 10 then return json_build_object('error', 'password_too_short'); end if;
  update ad_owner set pw_hash = extensions.crypt(p_new, extensions.gen_salt('bf', 10)), updated_at = now() where id = 1;
  delete from ad_sessions where token_hash <> _ad_hash(p_session);
  return json_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 看板读写
-- ---------------------------------------------------------------------
create or replace function public.ad_list(p_session text, p_view text default 'inbox', p_limit int default 300) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r json;
begin
  perform _ad_check(p_session);
  select json_build_object(
    'items', coalesce((select json_agg(x order by x.created_at desc) from (
        select id, created_at, updated_at, agent, title, body, priority, category, url, tags, due_at,
               read_at, done_at
          from ad_items
         where case p_view when 'done' then done_at is not null
                           when 'all'  then true
                           else done_at is null end
         order by created_at desc
         limit least(greatest(coalesce(p_limit, 300), 1), 1000)) x), '[]'::json),
    'counts', json_build_object(
        'inbox',  (select count(*) from ad_items where done_at is null),
        'unread', (select count(*) from ad_items where done_at is null and read_at is null),
        'urgent', (select count(*) from ad_items where done_at is null and priority in ('urgent','high')),
        'done',   (select count(*) from ad_items where done_at is not null)),
    'now', now()
  ) into r;
  return r;
end $$;

create or replace function public.ad_mark(p_session text, p_ids bigint[], p_action text) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
  perform _ad_check(p_session);
  if p_action = 'delete' then
    delete from ad_items where id = any(p_ids);
  else
    update ad_items set
      read_at = case p_action when 'read' then coalesce(read_at, now()) when 'unread' then null
                              when 'done' then coalesce(read_at, now()) else read_at end,
      done_at = case p_action when 'done' then coalesce(done_at, now()) when 'undone' then null else done_at end
     where id = any(p_ids)
       and p_action in ('read','unread','done','undone');
  end if;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.ad_agents_list(p_session text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  return coalesce((select json_agg(json_build_object('id', id, 'name', name, 'hint', token_hint,
            'created_at', created_at, 'last_used', last_used, 'push_count', push_count,
            'revoked', revoked_at is not null) order by revoked_at nulls first, created_at)
          from ad_agents), '[]'::json);
end $$;

-- 新建一个 agent 的推送钥匙。钥匙原文只在这次返回里出现一次，库里只存哈希。
create or replace function public.ad_agent_create(p_session text, p_name text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare t text := 'adk_' || encode(extensions.gen_random_bytes(24), 'hex');
        nm text := trim(coalesce(p_name, ''));
        aid uuid;
begin
  perform _ad_check(p_session);
  if char_length(nm) not between 1 and 40 then raise exception 'bad_name'; end if;
  if (select count(*) from ad_agents where revoked_at is null) >= 30 then raise exception 'too_many_agents'; end if;
  insert into ad_agents (name, token_hash, token_hint) values (nm, _ad_hash(t), right(t, 4)) returning id into aid;
  return json_build_object('id', aid, 'name', nm, 'token', t);
end $$;

create or replace function public.ad_agent_revoke(p_session text, p_id uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  update ad_agents set revoked_at = now() where id = p_id and revoked_at is null;
end $$;

-- ---------------------------------------------------------------------
-- agent 推送（不需要登录，只认推送钥匙）
-- p_item: {"title": "...", "body": "...", "priority": "urgent|high|normal|low",
--          "category": "...", "url": "https://...", "tags": ["..."], "due_at": "ISO 时间",
--          "dedupe_key": "同一件事用同一个 key，重复推送只会更新那一条"}
-- ---------------------------------------------------------------------
create or replace function public.ad_push(p_token text, p_item jsonb) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare a ad_agents;
        v_title text := left(trim(coalesce(p_item->>'title', '')), 300);
        v_body  text := nullif(left(coalesce(p_item->>'body', ''), 8000), '');
        v_pri   text := lower(coalesce(nullif(p_item->>'priority', ''), 'normal'));
        v_cat   text := nullif(left(trim(coalesce(p_item->>'category', '')), 40), '');
        v_url   text := nullif(trim(coalesce(p_item->>'url', '')), '');
        v_key   text := nullif(left(trim(coalesce(p_item->>'dedupe_key', '')), 200), '');
        v_tags  text[];
        v_due   timestamptz;
        v_id    bigint;
        v_dup   boolean := false;
begin
  select * into a from ad_agents where token_hash = _ad_hash(coalesce(p_token, '')) and revoked_at is null;
  if not found then raise exception 'bad_token' using errcode = '28000'; end if;
  if v_title = '' then raise exception 'title_required'; end if;
  if v_pri not in ('urgent','high','normal','low') then v_pri := 'normal'; end if;
  if v_url is not null and (v_url !~* '^https?://' or char_length(v_url) > 1000) then v_url := null; end if;
  if jsonb_typeof(p_item->'tags') = 'array' then
    select array_agg(left(t, 30)) into v_tags
      from (select jsonb_array_elements_text(p_item->'tags') t limit 10) s;
  end if;
  begin v_due := (p_item->>'due_at')::timestamptz; exception when others then v_due := null; end;
  if (select count(*) from ad_items where agent_id = a.id and created_at > now() - interval '1 day') >= 500 then
    raise exception 'daily_limit';
  end if;

  if v_key is not null then
    update ad_items set title = v_title, body = v_body, priority = v_pri, category = v_cat, url = v_url,
           tags = v_tags, due_at = v_due, updated_at = now(), agent = a.name
     where agent_id = a.id and dedupe_key = v_key
     returning id into v_id;
    v_dup := found;
  end if;
  if v_id is null then
    insert into ad_items (agent_id, agent, title, body, priority, category, url, tags, due_at, dedupe_key)
    values (a.id, a.name, v_title, v_body, v_pri, v_cat, v_url, v_tags, v_due, v_key)
    returning id into v_id;
  end if;
  update ad_agents set last_used = now(), push_count = push_count + 1 where id = a.id;
  return json_build_object('ok', true, 'id', v_id, 'updated', v_dup, 'agent', a.name);
end $$;

-- 权限：只开放这些函数，内部工具函数不对外
revoke all on function public._ad_hash(text), public._ad_new_session(text), public._ad_check(text),
  public._ad_rate_ok() from public, anon, authenticated;
revoke all on function public.ad_state(), public.ad_claim(text, text, text), public.ad_login(text, text),
  public.ad_logout(text, boolean), public.ad_change_password(text, text, text),
  public.ad_list(text, text, int), public.ad_mark(text, bigint[], text), public.ad_agents_list(text),
  public.ad_agent_create(text, text), public.ad_agent_revoke(text, uuid), public.ad_push(text, jsonb)
  from public;
grant execute on function public.ad_state(), public.ad_claim(text, text, text), public.ad_login(text, text),
  public.ad_logout(text, boolean), public.ad_change_password(text, text, text),
  public.ad_list(text, text, int), public.ad_mark(text, bigint[], text), public.ad_agents_list(text),
  public.ad_agent_create(text, text), public.ad_agent_revoke(text, uuid), public.ad_push(text, jsonb)
  to anon, authenticated;

insert into public.ad_owner (id) values (1) on conflict (id) do nothing;
