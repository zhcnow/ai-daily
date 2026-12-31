-- 访客临时密码：只读看板，到期自动失效，可提前作废
create table if not exists ad_guest_codes (
  id uuid primary key default gen_random_uuid(),
  code_hash text unique not null,
  hint text,
  label text,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  revoked_at timestamptz,
  last_used_at timestamptz,
  uses int not null default 0
);
alter table ad_guest_codes enable row level security;
revoke all on ad_guest_codes from anon, authenticated;

alter table ad_sessions add column if not exists guest_id uuid references ad_guest_codes(id) on delete cascade;

-- 主人检查：访客会话一律不通过（所有写操作和设置都只认主人）
create or replace function _ad_check(p_session text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  update ad_sessions
     set last_seen = now(),
         expires_at = case when remember then greatest(expires_at, now() + interval '180 days') else expires_at end
   where token_hash = _ad_hash(coalesce(p_session, '')) and expires_at > now() and guest_id is null;
  if not found then
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
end $$;

-- 看的人是谁：owner / guest；无效就报错
create or replace function _ad_viewer(p_session text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare s record;
begin
  select ss.id, ss.guest_id, ss.expires_at into s from ad_sessions ss
   where ss.token_hash = _ad_hash(coalesce(p_session, '')) and ss.expires_at > now();
  if not found then raise exception 'not_signed_in' using errcode = '28000'; end if;
  if s.guest_id is null then
    perform _ad_check(p_session);
    return json_build_object('role', 'owner');
  end if;
  if not exists (select 1 from ad_guest_codes g where g.id = s.guest_id and g.revoked_at is null and g.expires_at > now()) then
    delete from ad_sessions where id = s.id;
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
  update ad_sessions set last_seen = now() where id = s.id;
  return json_build_object('role', 'guest', 'expires_at', s.expires_at);
end $$;

create or replace function _ad_guest_norm(p text) returns text
language sql immutable as $$ select upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g')) $$;

-- 登录：先认主人密码，不对再认访客码；失败只记一次
create or replace function ad_login(p_password text, p_label text default null, p_remember boolean default false) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare h text; g record; t text; n text;
begin
  if not _ad_rate_ok() then return json_build_object('error', 'too_many_tries'); end if;
  select pw_hash into h from ad_owner where id = 1;
  if h is not null and extensions.crypt(coalesce(p_password, ''), h) = h then
    return json_build_object('session', _ad_new_session(p_label, p_remember));
  end if;
  n := _ad_guest_norm(p_password);
  if length(n) >= 12 then
    select * into g from ad_guest_codes where code_hash = _ad_hash('guest:' || n);
    if found and g.revoked_at is null and g.expires_at > now() then
      t := 'ads_' || encode(extensions.gen_random_bytes(32), 'hex');
      delete from ad_sessions where expires_at < now();
      insert into ad_sessions (token_hash, label, remember, expires_at, guest_id)
      values (_ad_hash(t), left('访客 · ' || coalesce(p_label, ''), 80), false, g.expires_at, g.id);
      update ad_guest_codes set uses = uses + 1, last_used_at = now() where id = g.id;
      return json_build_object('session', t, 'guest', true, 'expires_at', g.expires_at);
    end if;
  end if;
  insert into ad_login_fails default values;
  delete from ad_login_fails where at < now() - interval '1 day';
  return json_build_object('error', 'bad_password');
end $$;

-- 生成访客码（只有主人能生成；明文只在这一次返回）
create or replace function ad_guest_create(p_session text, p_days int, p_count int default 1, p_label text default null) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare
  alpha constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  d int := greatest(1, least(coalesce(p_days, 2), 30));
  c int := greatest(1, least(coalesce(p_count, 1), 10));
  outv json[] := '{}';
  b bytea; code text; i int; k int; exp timestamptz := now() + make_interval(days => d);
begin
  perform _ad_check(p_session);
  for i in 1..c loop
    b := extensions.gen_random_bytes(12);
    code := '';
    for k in 0..11 loop
      code := code || substr(alpha, (get_byte(b, k) % 31) + 1, 1);
    end loop;
    insert into ad_guest_codes (code_hash, hint, label, expires_at)
    values (_ad_hash('guest:' || code), right(code, 4), left(nullif(trim(coalesce(p_label, '')), ''), 60), exp);
    outv := outv || json_build_object('code', substr(code,1,4) || '-' || substr(code,5,4) || '-' || substr(code,9,4), 'expires_at', exp);
  end loop;
  return array_to_json(outv);
end $$;

create or replace function ad_guests_list(p_session text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  delete from ad_guest_codes where expires_at < now() - interval '30 days';
  return coalesce((select json_agg(json_build_object(
      'id', g.id, 'hint', g.hint, 'label', g.label, 'created_at', g.created_at, 'expires_at', g.expires_at,
      'revoked_at', g.revoked_at, 'last_used_at', g.last_used_at, 'uses', g.uses,
      'active', g.revoked_at is null and g.expires_at > now(),
      'devices', (select count(*) from ad_sessions s where s.guest_id = g.id and s.expires_at > now()))
      order by (g.revoked_at is null and g.expires_at > now()) desc, g.created_at desc)
    from ad_guest_codes g), '[]'::json);
end $$;

create or replace function ad_guest_revoke(p_session text, p_id uuid) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  update ad_guest_codes set revoked_at = coalesce(revoked_at, now()) where id = p_id;
  delete from ad_sessions where guest_id = p_id;
  return json_build_object('ok', true);
end $$;

-- 设备列表只列主人自己的设备
create or replace function ad_devices_list(p_session text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  return coalesce((select json_agg(json_build_object(
      'id', id, 'label', label, 'remember', remember, 'created_at', created_at,
      'last_seen', last_seen, 'expires_at', expires_at,
      'current', token_hash = _ad_hash(p_session)) order by last_seen desc)
    from ad_sessions where expires_at > now() and guest_id is null), '[]'::json);
end $$;

-- 访客也能退出自己
create or replace function ad_logout(p_session text, p_all boolean default false) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v json := _ad_viewer(p_session);
begin
  if p_all and v->>'role' = 'owner' then delete from ad_sessions where true;
  else delete from ad_sessions where token_hash = _ad_hash(p_session); end if;
end $$;

-- 列表：访客只读，看不到链接
create or replace function ad_list(p_session text, p_view text default 'inbox', p_limit int default 300) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare r json; v json := _ad_viewer(p_session); g boolean := (v->>'role') = 'guest';
begin
  select json_build_object(
    'items', coalesce((select json_agg(x order by x.created_at desc) from (
        select id, created_at, updated_at, agent, title, body, priority, category,
               case when g then null else url end as url, tags, due_at, read_at, done_at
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
    'viewer', v,
    'now', now()
  ) into r;
  return r;
end $$;

-- 行程：访客看不到预订码、票号、邮件链接和备注
create or replace function ad_trips_list(p_session text, p_past_days int default 2) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare g boolean := (_ad_viewer(p_session)->>'role') = 'guest';
begin
  return coalesce((select json_agg(row_to_json(t) order by t.start_at) from (
    select id, agent, kind, title, start_at, end_at, start_place, end_place, start_tz, end_tz, trip,
           case when g then null else note end as note,
           case when g then null else url end as url, status,
           case when g then null else ref end as ref
      from ad_trips
     where coalesce(end_at, start_at) > now() - make_interval(days => greatest(0, least(coalesce(p_past_days, 2), 60)))
  ) t), '[]'::json);
end $$;

revoke all on function _ad_viewer(text), _ad_guest_norm(text), _ad_check(text) from public, anon, authenticated;
revoke all on function ad_guest_create(text,int,int,text), ad_guests_list(text), ad_guest_revoke(text,uuid) from public;
grant execute on function ad_guest_create(text,int,int,text), ad_guests_list(text), ad_guest_revoke(text,uuid),
  ad_login(text,text,boolean), ad_logout(text,boolean), ad_list(text,text,int), ad_trips_list(text,int), ad_devices_list(text) to anon, authenticated;
