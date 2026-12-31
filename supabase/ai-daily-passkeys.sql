-- Face ID / 通行密钥（WebAuthn）登录（2026-12-31）
create table if not exists public.ad_passkeys (
  id          text primary key,           -- credential id (base64url)
  public_key  text not null,              -- COSE 公钥 (base64url)
  counter     bigint not null default 0,
  transports  text[],
  label       text,
  created_at  timestamptz not null default now(),
  last_used   timestamptz
);
create table if not exists public.ad_wa_challenges (
  challenge  text primary key,
  kind       text not null check (kind in ('reg', 'login')),
  expires_at timestamptz not null
);
alter table public.ad_passkeys      enable row level security;
alter table public.ad_wa_challenges enable row level security;
revoke all on public.ad_passkeys, public.ad_wa_challenges from public, anon, authenticated;

-- ---- 只给 edge function（service_role）用 ----
create or replace function public.ad_wa_session_ok(p_session text) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session); return true;
exception when others then return false;
end $$;

create or replace function public.ad_wa_challenge_put(p_challenge text, p_kind text) returns void
language sql security definer set search_path = public as $$
  delete from ad_wa_challenges where expires_at < now();
  insert into ad_wa_challenges (challenge, kind, expires_at) values (p_challenge, p_kind, now() + interval '5 minutes');
$$;

create or replace function public.ad_wa_challenge_take(p_challenge text, p_kind text) returns boolean
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  delete from ad_wa_challenges where challenge = p_challenge and kind = p_kind and expires_at > now();
  get diagnostics n = row_count; return n = 1;
end $$;

create or replace function public.ad_wa_creds() returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', id, 'transports', transports)), '[]'::json) from ad_passkeys
$$;

create or replace function public.ad_wa_cred_get(p_id text) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('id', id, 'public_key', public_key, 'counter', counter, 'transports', transports)
    from ad_passkeys where id = p_id
$$;

create or replace function public.ad_wa_cred_add(p_id text, p_public_key text, p_counter bigint, p_transports text[], p_label text) returns void
language sql security definer set search_path = public as $$
  insert into ad_passkeys (id, public_key, counter, transports, label)
  values (p_id, p_public_key, coalesce(p_counter, 0), p_transports, left(coalesce(p_label, ''), 80))
  on conflict (id) do nothing;
$$;

-- 验证通过：更新计数并发一个「记住这台设备」的登录
create or replace function public.ad_wa_login(p_id text, p_counter bigint, p_label text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  update ad_passkeys set counter = greatest(counter, coalesce(p_counter, 0)), last_used = now() where id = p_id;
  if not found then return json_build_object('error', 'unknown_passkey'); end if;
  return json_build_object('session', _ad_new_session(p_label, true));
end $$;

create or replace function public.ad_wa_fail() returns boolean
language plpgsql security definer set search_path = public as $$
begin
  insert into ad_login_fails default values;
  return true;
end $$;

create or replace function public.ad_wa_rate_ok() returns boolean
language sql security definer set search_path = public as $$ select _ad_rate_ok() $$;

revoke all on function public.ad_wa_session_ok(text), public.ad_wa_challenge_put(text, text),
  public.ad_wa_challenge_take(text, text), public.ad_wa_creds(), public.ad_wa_cred_get(text),
  public.ad_wa_cred_add(text, text, bigint, text[], text), public.ad_wa_login(text, bigint, text),
  public.ad_wa_fail(), public.ad_wa_rate_ok() from public, anon, authenticated;
grant execute on function public.ad_wa_session_ok(text), public.ad_wa_challenge_put(text, text),
  public.ad_wa_challenge_take(text, text), public.ad_wa_creds(), public.ad_wa_cred_get(text),
  public.ad_wa_cred_add(text, text, bigint, text[], text), public.ad_wa_login(text, bigint, text),
  public.ad_wa_fail(), public.ad_wa_rate_ok() to service_role;

-- ---- 网页用（要登录）：列出 / 删除 Face ID ----
create or replace function public.ad_passkeys_list(p_session text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  return coalesce((select json_agg(json_build_object('id', id, 'label', label, 'created_at', created_at, 'last_used', last_used)
    order by created_at) from ad_passkeys), '[]'::json);
end $$;

create or replace function public.ad_passkey_delete(p_session text, p_id text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  delete from ad_passkeys where id = p_id;
  return json_build_object('ok', found);
end $$;

revoke all on function public.ad_passkeys_list(text), public.ad_passkey_delete(text, text) from public;
grant execute on function public.ad_passkeys_list(text), public.ad_passkey_delete(text, text) to anon, authenticated;
