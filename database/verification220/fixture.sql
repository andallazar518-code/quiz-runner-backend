create role anon;
create role authenticated;
create role service_role;
create schema auth;
create table auth.users(id uuid primary key);
create table public.ryzo_admins(user_id uuid primary key);
create schema ryzo_ai204;
create table ryzo_ai204.settings(
 id boolean primary key check(id),
 paused boolean not null,
 tokens_24h integer not null check(tokens_24h=0 or tokens_24h between 1000 and 160000),
 tokens_60s integer not null check(tokens_60s=0 or tokens_60s between 1000 and 7000),
 requests_24h integer not null check(requests_24h between 1 and 800),
 requests_60s integer not null check(requests_60s between 1 and 20),
 user_tokens_24h integer not null check(user_tokens_24h between 1000 and 100000)
);
insert into ryzo_ai204.settings values(true,false,0,0,800,20,100000);
create table ryzo_ai204.attempts(
 id bigint generated always as identity primary key,
 user_id uuid not null, reserved_at timestamptz not null,
 tokens integer not null check(tokens between 1 and 7000),
 provider text, model text, reservation_id uuid unique,
 actual_tokens integer check(actual_tokens>0)
);
create index attempts_reserved_at_idx on ryzo_ai204.attempts(reserved_at);
create table ryzo_ai204.quiz_checkpoints(
 user_id uuid not null, cache_key text not null, items jsonb not null,
 expires_at timestamptz not null, primary key(user_id,cache_key)
);
create function public.ryzo_ai_reserve208(p_user_id uuid,p_tokens integer,p_reservation_id uuid)
returns text language plpgsql security definer set search_path to '' as $legacy$
begin
 if p_tokens not between 1 and 7000 then return 'invalid'; end if;
 if (select count(*) from ryzo_ai204.attempts where reserved_at>clock_timestamp()-interval '24 hours') >=
    (select requests_24h from ryzo_ai204.settings where id) then return 'day'; end if;
 insert into ryzo_ai204.attempts(user_id,tokens,reservation_id,reserved_at)
 values(p_user_id,p_tokens,p_reservation_id,clock_timestamp());
 return 'ok';
end;
$legacy$;
create function public.ryzo_quiz_checkpoint_get209(p_user_id uuid,p_cache_key text)
returns jsonb language sql security definer set search_path to '' as $legacy$
select jsonb_build_object('allowed',true,'items',coalesce(
    (select items from ryzo_ai204.quiz_checkpoints where user_id=p_user_id and cache_key=p_cache_key and expires_at>clock_timestamp()),'[]'::jsonb));
$legacy$;
