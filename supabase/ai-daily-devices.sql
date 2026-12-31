-- 记住这台设备 + 设备列表（2026-12-31）
alter table public.ad_sessions add column if not exists id uuid not null default gen_random_uuid();
alter table public.ad_sessions add column if not exists remember boolean not null default false;
create unique index if not exists ad_sessions_id_key on public.ad_sessions(id);

-- 记住的设备：180 天，每次使用顺延；没勾选的：1 天
create or replace function public._ad_new_session(p_label text, p_remember boolean default false) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare t text := 'ads_' || encode(extensions.gen_random_bytes(32), 'hex');
begin
  delete from ad_sessions where expires_at < now();
  insert into ad_sessions (token_hash, label, remember, expires_at)
  values (_ad_hash(t), left(coalesce(p_label, ''), 80), coalesce(p_remember, false),
          now() + case when coalesce(p_remember, false) then interval '180 days' else interval '1 day' end);
  return t;
end $$;
drop function if exists public._ad_new_session(text);

create or replace function public._ad_check(p_session text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  update ad_sessions
     set last_seen = now(),
         expires_at = case when remember then greatest(expires_at, now() + interval '180 days') else expires_at end
   where token_hash = _ad_hash(coalesce(p_session, '')) and expires_at > now();
  if not found then
    raise exception 'not_signed_in' using errcode = '28000';
  end if;
end $$;

drop function if exists public.ad_login(text, text);
create or replace function public.ad_login(p_password text, p_label text default null, p_remember boolean default false) returns json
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
  return json_build_object('session', _ad_new_session(p_label, p_remember));
end $$;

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
  return json_build_object('session', _ad_new_session(p_label, false));
end $$;

-- 设备列表（不返回令牌）
create or replace function public.ad_devices_list(p_session text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  return coalesce((select json_agg(json_build_object(
      'id', id, 'label', label, 'remember', remember, 'created_at', created_at,
      'last_seen', last_seen, 'expires_at', expires_at,
      'current', token_hash = _ad_hash(p_session)) order by last_seen desc)
    from ad_sessions where expires_at > now()), '[]'::json);
end $$;

-- 让某台设备退出
create or replace function public.ad_device_revoke(p_session text, p_id uuid) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  delete from ad_sessions where id = p_id;
  return json_build_object('ok', found);
end $$;

revoke all on function public._ad_new_session(text, boolean), public._ad_check(text) from public, anon, authenticated;
revoke all on function public.ad_login(text, text, boolean), public.ad_devices_list(text),
  public.ad_device_revoke(text, uuid) from public;
grant execute on function public.ad_login(text, text, boolean), public.ad_claim(text, text, text),
  public.ad_devices_list(text), public.ad_device_revoke(text, uuid) to anon, authenticated;

-- 已登录的这台设备直接设为「记住」（不用重新登录）
create or replace function public.ad_device_remember(p_session text, p_label text default null) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  update ad_sessions set remember = true, expires_at = now() + interval '180 days',
         label = coalesce(nullif(left(coalesce(p_label, ''), 80), ''), label)
   where token_hash = _ad_hash(p_session);
  return json_build_object('ok', true);
end $$;
revoke all on function public.ad_device_remember(text, text) from public;
grant execute on function public.ad_device_remember(text, text) to anon, authenticated;
