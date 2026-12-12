begin;

alter table ryzo_ai204.attempts
  add column provider text,
  add column model text,
  add column reservation_id uuid unique,
  add column actual_tokens integer check (actual_tokens > 0);

create table ryzo_ai204.provider_limits (
  provider text primary key check (provider in ('groq', 'google')),
  tokens_24h integer not null check (tokens_24h > 0),
  tokens_60s integer not null check (tokens_60s > 0),
  requests_24h integer not null check (requests_24h > 0),
  requests_60s integer not null check (requests_60s > 0),
  cooldown_until timestamptz
);
create table ryzo_ai204.models (
  provider text not null references ryzo_ai204.provider_limits(provider),
  model text not null,
  free_verified boolean not null default false,
  primary key (provider, model)
);
alter table ryzo_ai204.provider_limits enable row level security;
alter table ryzo_ai204.models enable row level security;
revoke all on ryzo_ai204.provider_limits, ryzo_ai204.models from public, anon, authenticated;

-- Disabled until the operator verifies the account tier and limits.
insert into ryzo_ai204.provider_limits values
  ('groq', 160000, 7000, 800, 20, null),
  ('google', 160000, 7000, 800, 20, null);
insert into ryzo_ai204.models(provider, model) values
  ('groq', 'openai/gpt-oss-20b'),
  ('groq', 'openai/gpt-oss-120b'),
  ('groq', 'qwen/qwen3.8-27b'),
  ('google', 'gemini-3.5-flash-lite'),
  ('google', 'gemini-4-hydrogen');

CREATE OR REPLACE FUNCTION public.ryzo_ai_attempt204(p_user_id uuid, p_tokens integer)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s ryzo_ai204.settings%ROWTYPE;
  t timestamptz;
  day_tokens bigint;
  minute_tokens bigint;
  day_requests bigint;
  minute_requests bigint;
  user_tokens bigint;
  is_admin boolean;
begin
  if p_user_id is null or p_tokens is null or p_tokens not between 1 and 7000 then return 'invalid'; end if;
  perform pg_advisory_xact_lock(204, 1);
  select * into strict s from ryzo_ai204.settings where id;
  t:=clock_timestamp();
  if s.paused then return 'paused'; end if;
  delete from ryzo_ai204.attempts where reserved_at<=t-interval '24 hours';
  select coalesce(sum(coalesce(actual_tokens,tokens)),0),count(*),
         coalesce(sum(coalesce(actual_tokens,tokens)) filter(where reserved_at>t-interval '35 seconds'),0),
         count(*) filter(where reserved_at>t-interval '35 seconds'),
         coalesce(sum(coalesce(actual_tokens,tokens)) filter(where user_id=p_user_id),0)
    into day_tokens,day_requests,minute_tokens,minute_requests,user_tokens
    from ryzo_ai204.attempts;
  select exists(select 1 from public.ryzo_admins where user_id=p_user_id) into is_admin;
  if day_tokens+p_tokens>s.tokens_24h or day_requests>=s.requests_24h then return 'day'; end if;
  if not is_admin and user_tokens+p_tokens>s.user_tokens_24h then return 'user'; end if;
  if p_tokens>s.tokens_60s then return 'too_large'; end if;
  if minute_tokens+p_tokens>s.tokens_60s or minute_requests>=s.requests_60s then return 'minute'; end if;
  insert into ryzo_ai204.attempts(user_id,reserved_at,tokens) values(p_user_id,t,p_tokens);
  return 'ok';
end
$function$;

create function public.ryzo_ai_reserve205(
  p_user_id uuid, p_provider text, p_model text, p_tokens integer, p_reservation_id uuid
) returns text
language plpgsql security definer set search_path = ''
as $$
declare
  g ryzo_ai204.provider_limits%rowtype;
  t timestamptz;
  decision text;
  day_tokens bigint;
  minute_tokens bigint;
  day_requests bigint;
  minute_requests bigint;
  reserved_id bigint;
begin
  if p_user_id is null or p_tokens is null or p_tokens not between 1 and 7000
     or p_reservation_id is null then return 'invalid'; end if;
  perform pg_advisory_xact_lock(204, 1);
  -- A duplicate must never authorize a second outbound call.
  if exists (select 1 from ryzo_ai204.attempts where reservation_id = p_reservation_id) then
    return 'duplicate';
  end if;
  select l.* into g from ryzo_ai204.provider_limits l
    join ryzo_ai204.models m using (provider)
    where m.provider = p_provider and m.model = p_model and m.free_verified;
  if not found then return 'disabled'; end if;
  t := clock_timestamp();
  if g.cooldown_until > t then return 'cooldown'; end if;
  if p_tokens > g.tokens_60s or p_tokens > g.tokens_24h then return 'too_large'; end if;
  -- Legacy attempts have no provider label. Include them in either group during rollover.
  select coalesce(sum(coalesce(actual_tokens,tokens)), 0), count(*),
         coalesce(sum(greatest(tokens, actual_tokens)) filter (where reserved_at > t - interval '60 seconds'), 0),
         count(*) filter (where reserved_at > t - interval '60 seconds')
    into day_tokens, day_requests, minute_tokens, minute_requests
    from ryzo_ai204.attempts
    where reserved_at > t - interval '24 hours' and (provider = p_provider or provider is null);
  if day_requests >= g.requests_24h then return 'provider_day'; end if;
  if day_tokens + p_tokens > g.tokens_24h then return 'provider_tokens'; end if;
  if minute_requests >= g.requests_60s then return 'provider_minute'; end if;
  if minute_tokens + p_tokens > g.tokens_60s then return 'provider_tokens'; end if;

  decision := public.ryzo_ai_attempt204(p_user_id, p_tokens);
  if decision <> 'ok' then return decision; end if;
  reserved_id := currval(pg_get_serial_sequence('ryzo_ai204.attempts', 'id'));
  update ryzo_ai204.attempts set
    provider = p_provider, model = p_model, reservation_id = p_reservation_id
    where id = reserved_id;
  if not found then raise exception 'Attempt reservation missing'; end if;
  return 'ok';
end;
$$;

create function public.ryzo_ai_finish205(
  p_reservation_id uuid, p_actual_tokens integer, p_cooldown_seconds integer
) returns void
language plpgsql security definer set search_path = ''
as $$
declare
  attempt_provider text;
begin
  perform pg_advisory_xact_lock(204, 1);
  select provider into attempt_provider from ryzo_ai204.attempts
    where reservation_id = p_reservation_id;
  if not found then return; end if;
  if p_actual_tokens > 0 then
    update ryzo_ai204.attempts set actual_tokens = p_actual_tokens
      where reservation_id = p_reservation_id and actual_tokens is null;
  end if;
  if p_cooldown_seconds > 0 then
    update ryzo_ai204.provider_limits
      set cooldown_until = greatest(cooldown_until, clock_timestamp() +
        make_interval(secs => least(86400, p_cooldown_seconds)))
      where provider = attempt_provider;
  end if;
end;
$$;

revoke all on function public.ryzo_ai_reserve205(uuid,text,text,integer,uuid),
  public.ryzo_ai_finish205(uuid,integer,integer) from public, anon, authenticated;
grant execute on function public.ryzo_ai_reserve205(uuid,text,text,integer,uuid),
  public.ryzo_ai_finish205(uuid,integer,integer) to service_role;

commit;
