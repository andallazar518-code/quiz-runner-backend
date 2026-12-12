-- Staged migration: do not deploy until account limits and regression tests are verified.
-- All player/global protections remain; Groq and Google short-window tokens are independent.
-- Groq 7,000/60 seconds and 200,000/24 hours are conservative local controls based on
-- published free-plan limits, not proof of account-specific quota. Google retains 7,000/35 seconds.
CREATE OR REPLACE FUNCTION public.ryzo_ai_reserve210(
 p_user_id uuid, p_tokens integer, p_reservation_id uuid, p_provider text, p_model text
) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare
 s ryzo_ai204.settings%ROWTYPE;
 t timestamptz;
 day_tokens bigint;
 day_requests bigint;
 minute_requests bigint;
 user_tokens bigint;
 provider_tokens bigint;
 provider_day_tokens bigint;
 is_admin boolean;
 window_seconds integer;
begin
 if p_reservation_id is null or p_user_id is null or p_tokens is null or p_tokens not between 1 and 7000
 or p_provider is null or p_model is null or not (
 (p_provider='groq' and p_model='openai/gpt-oss-20b')
 or (p_provider='google' and p_model in ('gemini-3.5-flash-lite','gemini-4-hydrogen','gemma-4-31b-it'))
 ) then return 'invalid'; end if;
 perform pg_advisory_xact_lock(204,1);
 if exists(select 1 from ryzo_ai204.attempts where reservation_id=p_reservation_id) then return 'invalid'; end if;
 select * into strict s from ryzo_ai204.settings where id;
 t:=clock_timestamp();
 if s.paused then return 'paused'; end if;
 delete from ryzo_ai204.attempts where reserved_at<=t-interval '24 hours';
 window_seconds:=case when p_provider='groq' then 60 else 35 end;
 select coalesce(sum(coalesce(actual_tokens,tokens)),0),count(*),
 count(*) filter(where reserved_at>t-interval '35 seconds'),
 coalesce(sum(coalesce(actual_tokens,tokens)) filter(where user_id=p_user_id),0),
 coalesce(sum(coalesce(actual_tokens,tokens)) filter(where (provider=p_provider or provider is null)
    and reserved_at>t-make_interval(secs=>window_seconds)),0),
 coalesce(sum(coalesce(actual_tokens,tokens)) filter(where provider=p_provider),0)
 into day_tokens,day_requests,minute_requests,user_tokens,provider_tokens,provider_day_tokens
 from ryzo_ai204.attempts;
 select exists(select 1 from public.ryzo_admins where user_id=p_user_id) into is_admin;
 if (s.tokens_24h>0 and day_tokens+p_tokens>s.tokens_24h) or day_requests>=s.requests_24h then return 'day'; end if;
 if not is_admin and user_tokens+p_tokens>s.user_tokens_24h then return 'user'; end if;
 if p_tokens>s.tokens_60s then return 'too_large'; end if;
 if minute_requests>=s.requests_60s then return 'minute'; end if;
 if p_provider='groq' and provider_day_tokens+p_tokens>200000 then return 'provider_day'; end if;
 if provider_tokens+p_tokens>s.tokens_60s then return 'provider_minute'; end if;
 insert into ryzo_ai204.attempts(user_id,reserved_at,tokens,reservation_id,provider,model)
 values(p_user_id,t,p_tokens,p_reservation_id,p_provider,p_model);
 return 'ok';
end
$function$;
REVOKE ALL ON FUNCTION public.ryzo_ai_reserve210(uuid,integer,uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ryzo_ai_reserve210(uuid,integer,uuid,text,text) TO service_role;
