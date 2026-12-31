-- 行程（机票、酒店、活动）单独一块，放在看板最下面（2026-12-31）
create table if not exists public.ad_trips (
  id          bigserial primary key,
  agent_id    uuid references public.ad_agents(id) on delete set null,
  agent       text not null default 'Claude',
  kind        text not null default 'other' check (kind in ('flight','hotel','train','car','event','other')),
  title       text not null,
  start_at    timestamptz not null,
  end_at      timestamptz,
  start_place text,
  end_place   text,
  start_tz    text,          -- IANA 时区，用来按当地时间显示
  end_tz      text,
  trip        text,          -- 同一趟旅行的名字，例如「1 月回温哥华」
  note        text,
  url         text,
  status      text not null default 'confirmed' check (status in ('confirmed','tentative','cancelled')),
  ref         text,          -- 预订码 / 确认号
  dedupe_key  text unique,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
alter table public.ad_trips enable row level security;
revoke all on public.ad_trips from public, anon, authenticated;

create or replace function public._ad_tz(p text) returns text
language sql immutable as $$ select case when p ~ '^[A-Za-z_]+(/[A-Za-z_\-]+){0,2}$' then left(p, 64) end $$;

-- agent 推送一条行程（ai-push 收到 "type":"trip" 时转到这里）
create or replace function public.ad_push_trip(p_token text, p_item jsonb) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare a ad_agents; v_id bigint; v_dup boolean := false;
        v_title text := left(trim(coalesce(p_item->>'title', '')), 300);
        v_kind  text := lower(coalesce(nullif(p_item->>'kind', ''), 'other'));
        v_stat  text := lower(coalesce(nullif(p_item->>'status', ''), 'confirmed'));
        v_url   text := nullif(trim(coalesce(p_item->>'url', '')), '');
        v_key   text := nullif(left(trim(coalesce(p_item->>'dedupe_key', '')), 200), '');
        v_start timestamptz; v_end timestamptz;
begin
  select * into a from ad_agents where token_hash = _ad_hash(coalesce(p_token, '')) and revoked_at is null;
  if not found then raise exception 'bad_token' using errcode = '28000'; end if;
  if v_title = '' then raise exception 'title_required'; end if;
  begin v_start := (p_item->>'start_at')::timestamptz; exception when others then v_start := null; end;
  if v_start is null then raise exception 'start_at_required'; end if;
  begin v_end := (p_item->>'end_at')::timestamptz; exception when others then v_end := null; end;
  if v_kind not in ('flight','hotel','train','car','event','other') then v_kind := 'other'; end if;
  if v_stat not in ('confirmed','tentative','cancelled') then v_stat := 'confirmed'; end if;
  if v_url is not null and (v_url !~* '^https?://' or char_length(v_url) > 1000) then v_url := null; end if;
  if (select count(*) from ad_trips where agent_id = a.id and created_at > now() - interval '1 day') >= 200 then
    raise exception 'daily_limit';
  end if;
  if v_key is not null then
    update ad_trips set kind = v_kind, title = v_title, start_at = v_start, end_at = v_end,
           start_place = left(p_item->>'start_place', 80), end_place = left(p_item->>'end_place', 80),
           start_tz = _ad_tz(p_item->>'start_tz'), end_tz = _ad_tz(p_item->>'end_tz'),
           trip = left(p_item->>'trip', 80), note = left(p_item->>'note', 2000), url = v_url, status = v_stat,
           ref = nullif(left(trim(coalesce(p_item->>'ref', '')), 80), ''),
           agent = a.name, agent_id = a.id, updated_at = now()
     where dedupe_key = v_key and (agent_id = a.id or agent_id is null)
     returning id into v_id;
    v_dup := found;
  end if;
  if v_id is null then
    insert into ad_trips (agent_id, agent, kind, title, start_at, end_at, start_place, end_place, start_tz, end_tz, trip, note, url, status, ref, dedupe_key)
    values (a.id, a.name, v_kind, v_title, v_start, v_end, left(p_item->>'start_place', 80), left(p_item->>'end_place', 80),
            _ad_tz(p_item->>'start_tz'), _ad_tz(p_item->>'end_tz'), left(p_item->>'trip', 80), left(p_item->>'note', 2000), v_url, v_stat,
            nullif(left(trim(coalesce(p_item->>'ref', '')), 80), ''), v_key)
    returning id into v_id;
  end if;
  update ad_agents set last_used = now(), push_count = push_count + 1 where id = a.id;
  return json_build_object('ok', true, 'id', v_id, 'updated', v_dup, 'agent', a.name, 'type', 'trip');
end $$;

-- 网页：列出行程（默认显示还没结束的 + 最近 2 天结束的）
create or replace function public.ad_trips_list(p_session text, p_past_days int default 2) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  return coalesce((select json_agg(row_to_json(t) order by t.start_at) from (
    select id, agent, kind, title, start_at, end_at, start_place, end_place, start_tz, end_tz, trip, note, url, status, ref
      from ad_trips
     where coalesce(end_at, start_at) > now() - make_interval(days => greatest(0, least(coalesce(p_past_days, 2), 60)))
  ) t), '[]'::json);
end $$;

create or replace function public.ad_trip_delete(p_session text, p_id bigint) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ad_check(p_session);
  delete from ad_trips where id = p_id;
  return json_build_object('ok', found);
end $$;

revoke all on function public.ad_push_trip(text, jsonb), public.ad_trips_list(text, int), public.ad_trip_delete(text, bigint) from public;
grant execute on function public.ad_push_trip(text, jsonb), public.ad_trips_list(text, int), public.ad_trip_delete(text, bigint) to anon, authenticated;
