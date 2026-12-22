-- Apply after ryzo_provider_quota220. Keeps earlier RPCs intact for backend rollback.
set local lock_timeout = '5s';

create function public.ryzo_ai_reserve221(
    p_user_id uuid, p_tokens integer, p_input_tokens integer, p_reservation_id uuid,
    p_provider text, p_model text, p_new_generation boolean, p_question_count integer
) returns text
language plpgsql
security definer
set search_path to ''
as $function$
declare decision text;
begin
    if p_new_generation is null or p_question_count is null or p_question_count not between 1 and 30 then
        return 'invalid';
    end if;

    -- Both functions operate on the same transaction. Internal 220 obtains
    -- (204,1); the generation reservation then obtains 56001202, if needed.
    -- The exception block is a subtransaction and rolls back the attempt
    -- insert if the generation reservation is refused.
    begin
        decision := public.ryzo_ai_reserve220(p_user_id,p_tokens,p_input_tokens,p_reservation_id,p_provider,p_model);
        if decision is distinct from 'ok' then return coalesce(decision,'unavailable'); end if;

        if p_new_generation then
            if public.reserve_ai_generation(p_user_id,p_question_count) is distinct from true then
                raise exception 'Generation reservation refused' using errcode = 'RYG21';
            end if;
        end if;
        return 'ok';
    exception when sqlstate 'RYG21' then
        return 'generation';
    end;
end;
$function$;

revoke all on function public.ryzo_ai_reserve221(uuid,integer,integer,uuid,text,text,boolean,integer)
    from public, anon, authenticated;
grant execute on function public.ryzo_ai_reserve221(uuid,integer,integer,uuid,text,text,boolean,integer)
    to service_role;
notify pgrst, 'reload schema';
