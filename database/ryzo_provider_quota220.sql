-- Backward-compatible RYZO quota deployment. Old 208 RPCs/config are not modified.
-- Run transactionally. New service-only RPCs are inert until called by the new backend.
set local lock_timeout = '5s';
select pg_advisory_xact_lock(204, 1);
select pg_advisory_xact_lock(209, 1);

create table ryzo_ai204.optimized_settings220 (
    id boolean primary key default true check (id),
    requests_24h integer not null default 1600 check (requests_24h between 1 and 2400)
);
insert into ryzo_ai204.optimized_settings220 (id) values (true);
alter table ryzo_ai204.optimized_settings220 enable row level security;
revoke all on table ryzo_ai204.optimized_settings220 from public, anon, authenticated, service_role;

alter table ryzo_ai204.attempts
    drop constraint attempts_tokens_check,
    add constraint attempts_tokens_check check (tokens between 1 and 12000),
    add column input_tokens integer check (input_tokens is null or input_tokens between 1 and tokens),
    add column actual_input_tokens integer check (
        actual_input_tokens is null or
        (actual_tokens is not null and actual_input_tokens between 0 and actual_tokens)
    );

create index attempts_model_time220_idx on ryzo_ai204.attempts(provider, model, reserved_at);

create function public.ryzo_ai_reserve220(
    p_user_id uuid, p_tokens integer, p_input_tokens integer, p_reservation_id uuid,
    p_provider text, p_model text
) returns text
language plpgsql
security definer
set search_path to ''
as $function$
declare
    s ryzo_ai204.settings%rowtype;
    shared_limit integer;
    v_rpm integer;
    v_rpd integer;
    v_tpm integer;
    v_tpd integer;
    v_batch_max integer;
    t timestamptz;
    day_start timestamptz;
    minute_start timestamptz;
    player_tokens bigint;
    shared_day_tokens bigint;
    shared_minute_tokens bigint;
    shared_day_requests bigint;
    shared_minute_requests bigint;
    provider_day_requests bigint;
    provider_minute_requests bigint;
    provider_day_tokens bigint;
    provider_minute_tokens bigint;
    is_admin boolean;
begin
    if p_user_id is null or p_reservation_id is null or p_tokens is null
        or p_input_tokens is null or p_input_tokens < 1
        or p_tokens < 1 or p_input_tokens > p_tokens
        or p_provider is null or p_model is null then
        return 'invalid';
    end if;

    select q.rpm,q.rpd,q.tpm,q.tpd,q.batch_max
      into v_rpm,v_rpd,v_tpm,v_tpd,v_batch_max
    from (values
        ('groq',   'openai/gpt-oss-20b',       10,   100,   8000, 200000,  7000),
        ('google', 'gemini-3.5-flash-lite',    15,   500, 250000,      0, 12000),
        ('google', 'gemini-3.1-flash-lite',    15,   500, 250000,      0, 12000),
        ('google', 'gemini-4-hydrogen',         5,    20, 250000,      0, 12000),
        ('google', 'gemini-helium',             5,    20, 250000,      0, 12000),
        ('google', 'gemma-4-31b-it',           30, 14400,  16000,      0,  7000),
        ('google', 'gemma-4-26b-a4b-it',       30, 14400,  16000,      0,  7000),
        -- RYZO's own conservative allowance, not a claim about FreeAI limits.
        ('freeai', 'auto/chat:free',           10,   800,      0,      0,  7000)
    ) as q(provider,model,rpm,rpd,tpm,tpd,batch_max)
    where q.provider=p_provider and q.model=p_model;
    if not found then return 'invalid'; end if;
    if p_tokens > v_batch_max then return 'too_large'; end if;

    perform pg_advisory_xact_lock(204, 1);
    if exists(select 1 from ryzo_ai204.attempts a where a.reservation_id=p_reservation_id) then
        return 'invalid';
    end if;
    select * into s from ryzo_ai204.settings where id;
    if not found then return 'unavailable'; end if;
    select o.requests_24h into shared_limit from ryzo_ai204.optimized_settings220 o where o.id;
    if not found then return 'unavailable'; end if;
    if s.paused then return 'paused'; end if;

    t := clock_timestamp();
    minute_start := t-interval '60 seconds';
    day_start := case when p_provider='google'
        then date_trunc('day',t at time zone 'America/Los_Angeles') at time zone 'America/Los_Angeles'
        else t-interval '24 hours' end;

    -- Retain 26 hours for the Pacific 25-hour fall-back day. Existing 208 uses 24h.
    delete from ryzo_ai204.attempts a where a.reserved_at <= t-interval '26 hours';
    select coalesce(sum(coalesce(a.actual_tokens,a.tokens)),0), count(*),
           coalesce(sum(coalesce(a.actual_tokens,a.tokens)) filter(where a.reserved_at>t-interval '35 seconds'),0),
           count(*) filter(where a.reserved_at>t-interval '35 seconds'),
           coalesce(sum(coalesce(a.actual_tokens,a.tokens)) filter(where a.user_id=p_user_id),0)
      into shared_day_tokens,shared_day_requests,shared_minute_tokens,shared_minute_requests,player_tokens
    from ryzo_ai204.attempts a where a.reserved_at > t-interval '24 hours';
    select exists(select 1 from public.ryzo_admins a where a.user_id=p_user_id) into is_admin;
    if shared_day_requests>=shared_limit or
       (s.tokens_24h>0 and shared_day_tokens+p_tokens>s.tokens_24h) then return 'day'; end if;
    if not is_admin and player_tokens+p_tokens>s.user_tokens_24h then return 'user'; end if;
    if s.tokens_60s>0 and p_tokens>s.tokens_60s then return 'too_large'; end if;
    if shared_minute_requests>=s.requests_60s or
       (s.tokens_60s>0 and shared_minute_tokens+p_tokens>s.tokens_60s) then return 'minute'; end if;

    -- Legacy attempts without model metadata count conservatively against each model
    -- until they age out. Google budgets prompt input; Groq budgets combined tokens.
    select count(*) filter(where a.reserved_at>=day_start),
           count(*) filter(where a.reserved_at>minute_start),
           coalesce(sum(coalesce(a.actual_tokens,a.tokens)) filter(where a.reserved_at>=day_start),0),
           coalesce(sum(case when p_provider='google'
               then coalesce(a.actual_input_tokens,a.actual_tokens,a.input_tokens,a.tokens)
               else coalesce(a.actual_tokens,a.tokens) end) filter(where a.reserved_at>minute_start),0)
      into provider_day_requests,provider_minute_requests,provider_day_tokens,provider_minute_tokens
    from ryzo_ai204.attempts a
    where a.reserved_at>=least(day_start,minute_start)
      and ((a.provider=p_provider and a.model=p_model) or a.provider is null or a.model is null);
    if provider_day_requests>=v_rpd or
       (v_tpd>0 and provider_day_tokens+p_tokens>v_tpd) then return 'provider_day'; end if;
    if provider_minute_requests>=v_rpm or
       (v_tpm>0 and provider_minute_tokens+
        case when p_provider='google' then p_input_tokens else p_tokens end>v_tpm)
        then return 'provider_minute'; end if;

    insert into ryzo_ai204.attempts(user_id,reserved_at,tokens,input_tokens,reservation_id,provider,model)
    values(p_user_id,t,p_tokens,p_input_tokens,p_reservation_id,p_provider,p_model);
    return 'ok';
end;
$function$;

create function public.ryzo_ai_settle220(
    p_user_id uuid, p_reservation_id uuid, p_actual_tokens integer, p_actual_input_tokens integer
) returns boolean
language plpgsql
security definer
set search_path to ''
as $function$
begin
    if p_user_id is null or p_reservation_id is null or p_actual_tokens is null
        or p_actual_tokens<=0 or (p_actual_input_tokens is not null
            and p_actual_input_tokens not between 0 and p_actual_tokens) then
        return false;
    end if;
    perform pg_advisory_xact_lock(204, 1);
    update ryzo_ai204.attempts a
        set actual_tokens=p_actual_tokens,actual_input_tokens=p_actual_input_tokens
        where a.user_id=p_user_id and a.reservation_id=p_reservation_id
          and a.input_tokens is not null and a.actual_tokens is null;
    if found then return true; end if;
    return exists(select 1 from ryzo_ai204.attempts a
        where a.user_id=p_user_id and a.reservation_id=p_reservation_id
          and a.input_tokens is not null and a.actual_tokens=p_actual_tokens
          and a.actual_input_tokens is not distinct from p_actual_input_tokens);
end;
$function$;

alter table ryzo_ai204.quiz_checkpoints
    add column requested_count integer check (requested_count is null or requested_count between 1 and 30);

create function public.ryzo_quiz_checkpoint_put220(
    p_user_id uuid,p_cache_key text,p_items jsonb,p_requested_count integer
) returns boolean
language plpgsql
security definer
set search_path to ''
as $function$
declare t timestamptz;
begin
    if p_user_id is null or p_cache_key is null or p_cache_key !~ '^[0-9A-F]{64}$'
       or p_items is null or jsonb_typeof(p_items)<>'array'
       or p_requested_count is null or p_requested_count not between 1 and 30 then
        return false;
    end if;
    if jsonb_array_length(p_items) not between 1 and p_requested_count or octet_length(p_items::text)>98304 then
        return false;
    end if;
    if not exists(select 1 from auth.users u where u.id=p_user_id) then return false; end if;
    perform pg_advisory_xact_lock(209,1);
    t := clock_timestamp();
    delete from ryzo_ai204.quiz_checkpoints c where c.expires_at<=t;
    insert into ryzo_ai204.quiz_checkpoints(user_id,cache_key,items,expires_at,requested_count)
    values(p_user_id,p_cache_key,p_items,t+interval '2 hours',p_requested_count)
    on conflict(user_id,cache_key) do update set
        items=excluded.items,expires_at=excluded.expires_at,requested_count=excluded.requested_count
    where (quiz_checkpoints.requested_count is null or quiz_checkpoints.requested_count=excluded.requested_count)
      and (jsonb_array_length(quiz_checkpoints.items)<jsonb_array_length(excluded.items)
       or (quiz_checkpoints.requested_count is null and quiz_checkpoints.items=excluded.items));
    delete from ryzo_ai204.quiz_checkpoints c where (c.user_id,c.cache_key) in (
        select q.user_id,q.cache_key from ryzo_ai204.quiz_checkpoints q
        order by (q.requested_count is null or jsonb_array_length(q.items)<q.requested_count) desc,
                 q.expires_at desc,q.user_id,q.cache_key
        offset 128
    );
    return exists(select 1 from ryzo_ai204.quiz_checkpoints c
        where c.user_id=p_user_id and c.cache_key=p_cache_key and c.items=p_items and c.expires_at>t);
end;
$function$;

revoke all on function public.ryzo_ai_reserve220(uuid,integer,integer,uuid,text,text) from public,anon,authenticated;
revoke all on function public.ryzo_ai_settle220(uuid,uuid,integer,integer) from public,anon,authenticated;
revoke all on function public.ryzo_quiz_checkpoint_put220(uuid,text,jsonb,integer) from public,anon,authenticated;
grant execute on function public.ryzo_ai_reserve220(uuid,integer,integer,uuid,text,text) to service_role;
grant execute on function public.ryzo_ai_settle220(uuid,uuid,integer,integer) to service_role;
grant execute on function public.ryzo_quiz_checkpoint_put220(uuid,text,jsonb,integer) to service_role;

notify pgrst, 'reload schema';
