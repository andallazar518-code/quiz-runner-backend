create table public.profiles(id uuid primary key,role text);
create table public.ryzo_community_access(user_id uuid primary key,platform_suspended boolean);
create table public.ryzo_community_settings(
 id integer primary key,platform_maintenance boolean,ai_student_limit integer,ai_teacher_limit integer,
 ai_global_limit integer,ai_question_limit integer
);
insert into public.ryzo_community_settings values(1,false,5,10,0,0);
create table public.ai_usage(
 user_id uuid not null,usage_date date not null,generation_count integer not null,
 questions_generated integer not null,updated_at timestamptz default now(),
 primary key(user_id,usage_date)
);
create table public.global_ai_usage(
 usage_date date primary key,generation_count integer not null,questions_requested integer not null,updated_at timestamptz default now()
);

-- Live generation-accounting functions as verified after shared caps removal.
CREATE OR REPLACE FUNCTION public.ryzo_reserve_ai_original(p_user_id uuid, p_question_count integer DEFAULT 10)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_role text;
  v_limit integer;
  v_date date := (now() at time zone 'UTC')::date;
  v_count integer;
  v_is_admin boolean;
  v_global_limit integer;
  v_question_limit integer;
begin
  if p_user_id is null
     or p_question_count is null
     or p_question_count not between 1 and 60 then
    return false;
  end if;

  select role into v_role from public.profiles where id = p_user_id;
  if not found then
    return false;
  end if;

  select exists(select 1 from public.ryzo_admins where user_id=p_user_id) into v_is_admin;
  v_limit := case
    when v_is_admin then 20
    when v_role = 'teacher' then 10
    else 5
  end;

  select ai_global_limit, ai_question_limit into v_global_limit, v_question_limit
  from public.ryzo_community_settings where id=1;
  if not found or v_global_limit is null or v_question_limit is null then
    return false;
  end if;

  begin
    insert into public.global_ai_usage as g (usage_date,generation_count,questions_requested)
    values (v_date,1,p_question_count)
    on conflict (usage_date)
    do update set
      generation_count = g.generation_count + 1,
      questions_requested = g.questions_requested + p_question_count,
      updated_at = now()
    where (v_global_limit = 0 or g.generation_count < v_global_limit)
      and (v_question_limit = 0 or g.questions_requested + p_question_count <= v_question_limit)
    returning generation_count into v_count;

    if v_count is null then
      return false;
    end if;

    v_count := null;

    insert into public.ai_usage as u (user_id,usage_date,generation_count,questions_generated)
    values (p_user_id,v_date,1,p_question_count)
    on conflict (user_id,usage_date)
    do update set
      generation_count = u.generation_count + 1,
      questions_generated = u.questions_generated + p_question_count,
      updated_at = now()
    where u.generation_count < v_limit
    returning generation_count into v_count;

    if v_count is null then
      raise exception 'Daily user limit reached' using errcode = 'PQR01';
    end if;

    return true;
  exception
    when sqlstate 'PQR01' then
      return false;
  end;
end;
$function$;

CREATE OR REPLACE FUNCTION public.reserve_ai_generation(p_user_id uuid, p_question_count integer)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  s public.ryzo_community_settings%rowtype;
  d date := (now() at time zone 'UTC')::date;
  r text;
  is_admin boolean;
  personal int;
  global_count int;
  global_questions int;
  personal_limit int;
begin
  if p_user_id is null or p_question_count is null or p_question_count not between 1 and 60 then
    return false;
  end if;

  perform pg_advisory_xact_lock(56001202);
  select * into s from public.ryzo_community_settings where id=1;

  if not found
     or s.platform_maintenance is null
     or s.ai_student_limit is null
     or s.ai_teacher_limit is null
     or s.ai_global_limit is null
     or s.ai_question_limit is null then
    return false;
  end if;

  if s.platform_maintenance
     or exists(select 1 from public.ryzo_community_access where user_id=p_user_id and platform_suspended) then
    return false;
  end if;

  select role into r from public.profiles where id=p_user_id;
  if r is null then
    return false;
  end if;

  select exists(select 1 from public.ryzo_admins where user_id=p_user_id) into is_admin;
  personal_limit := case
    when is_admin then 20
    when r='teacher' then s.ai_teacher_limit
    else s.ai_student_limit
  end;

  select generation_count into personal from public.ai_usage where user_id=p_user_id and usage_date=d;
  select generation_count,questions_requested into global_count,global_questions from public.global_ai_usage where usage_date=d;

  if coalesce(personal,0)>=personal_limit
     or (s.ai_global_limit > 0 and coalesce(global_count,0)>=s.ai_global_limit)
     or (s.ai_question_limit > 0 and coalesce(global_questions,0)+p_question_count>s.ai_question_limit) then
    return false;
  end if;

  return public.ryzo_reserve_ai_original(p_user_id,p_question_count);
end;
$function$;
revoke all on function public.ryzo_reserve_ai_original(uuid,integer) from public,anon,authenticated,service_role;
revoke all on function public.reserve_ai_generation(uuid,integer) from public,anon,authenticated;
grant execute on function public.reserve_ai_generation(uuid,integer) to service_role;
