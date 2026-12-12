-- Staged change; apply only after backend retry protection is deployed and verified.
-- Zero disables the shared short-window token cap, not the 7,000-token batch maximum.
select pg_advisory_xact_lock(204,1);
alter table ryzo_ai204.settings drop constraint settings_tokens_60s_check;
alter table ryzo_ai204.settings add constraint settings_tokens_60s_check
check(tokens_60s=0 or tokens_60s between 1000 and 7000);
CREATE OR REPLACE FUNCTION public.ryzo_ai_reserve208(p_user_id uuid, p_tokens integer, p_reservation_id uuid)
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
  if p_reservation_id is null or p_user_id is null or p_tokens is null or p_tokens not between 1 and 7000 then return 'invalid'; end if;
  perform pg_advisory_xact_lock(204, 1);
  if exists(select 1 from ryzo_ai204.attempts where reservation_id=p_reservation_id) then return 'invalid'; end if;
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
  if (s.tokens_24h > 0 and day_tokens+p_tokens>s.tokens_24h) or day_requests>=s.requests_24h then return 'day'; end if;
  if not is_admin and user_tokens+p_tokens>s.user_tokens_24h then return 'user'; end if;
  if s.tokens_60s>0 and p_tokens>s.tokens_60s then return 'too_large'; end if;
  if (s.tokens_60s>0 and minute_tokens+p_tokens>s.tokens_60s) or minute_requests>=s.requests_60s then return 'minute'; end if;
  insert into ryzo_ai204.attempts(user_id,reserved_at,tokens,reservation_id) values(p_user_id,t,p_tokens,p_reservation_id);
  return 'ok';
end
$function$;
revoke all on function public.ryzo_ai_reserve208(uuid,integer,uuid) from public,anon,authenticated;
grant execute on function public.ryzo_ai_reserve208(uuid,integer,uuid) to service_role;
-- Enable only as a separate controlled update following successful live backend verification.
-- update ryzo_ai204.settings set tokens_60s=0 where id and tokens_60s=7000;
