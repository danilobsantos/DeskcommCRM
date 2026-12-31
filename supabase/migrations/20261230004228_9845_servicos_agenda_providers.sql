-- manifest: Serviços da agenda aceitam uma preferência ordenada de usuários e profissionais externos; a disponibilidade cruza jornada, exceções, reservas e Google de cada candidato. A reserva coletiva grava um responsável único e as entradas seguintes, inclusive remarcações, o herdam. UUID legado continua significando usuário; providers seguem opt-in, protegidos no suporte e sem alterar reservas existentes.

-- ── Identidade profissional em serviços ────────────────────────────────────
revoke all on public.providers from anon, authenticated, service_role;
grant select, insert, update, delete on public.providers to authenticated, service_role;

drop policy if exists providers_write on public.providers;
create policy providers_write on public.providers
  using (
    public.fn_is_platform_admin_full()
    or ((organization_id in (select public.fn_user_org_ids()))
        and public.fn_role_at_least(organization_id, 'manager'))
  )
  with check (
    public.fn_is_platform_admin_full()
    or ((organization_id in (select public.fn_user_org_ids()))
        and public.fn_role_at_least(organization_id, 'manager'))
  );

create unique index if not exists providers_organization_id_id_key on public.providers(organization_id,id);
alter table public.calendar_service_professionals drop constraint if exists calendar_service_professionals_pkey;
alter table public.calendar_service_professionals alter column user_id drop not null;
alter table public.calendar_service_professionals add column if not exists provider_id uuid;
alter table public.calendar_service_professionals drop constraint if exists calendar_service_professionals_kind_valid;
alter table public.calendar_service_professionals add constraint calendar_service_professionals_kind_valid
  check ((user_id is not null) <> (provider_id is not null));
alter table public.calendar_service_professionals drop constraint if exists calendar_service_professional_provider_fk;
alter table public.calendar_service_professionals add constraint calendar_service_professional_provider_fk
  foreign key(organization_id,provider_id) references public.providers(organization_id,id) on delete cascade;
create unique index if not exists calendar_service_professional_user_unique
  on public.calendar_service_professionals(organization_id,event_type_id,user_id) where user_id is not null;
create unique index if not exists calendar_service_professional_provider_unique
  on public.calendar_service_professionals(organization_id,event_type_id,provider_id) where provider_id is not null;
create index if not exists calendar_service_professional_provider_idx
  on public.calendar_service_professionals(provider_id,organization_id) where provider_id is not null;

-- The allocation kind prevents same-UUID users and providers from colliding.
alter table public.calendar_service_occurrences add column if not exists allocation_kind text not null default 'user';
update public.calendar_service_occurrences set allocation_kind='collective' where booking_mode<>'individual' and allocation_kind<>'collective';
alter table public.calendar_service_occurrences drop constraint if exists calendar_service_occurrence_allocation_kind_valid;
alter table public.calendar_service_occurrences add constraint calendar_service_occurrence_allocation_kind_valid
  check ((booking_mode='individual' and allocation_kind in ('user','provider')) or (booking_mode<>'individual' and allocation_kind='collective'));
do $$ declare c record; begin
  for c in select conname from pg_constraint
    where conrelid='public.calendar_service_occurrences'::regclass and contype='u'
      and pg_get_constraintdef(oid)='UNIQUE (organization_id, event_type_id, starts_at, ends_at, allocation_key)'
  loop execute format('alter table public.calendar_service_occurrences drop constraint %I',c.conname); end loop;
end $$;
create unique index if not exists calendar_service_occurrence_allocation_key
  on public.calendar_service_occurrences(organization_id,event_type_id,starts_at,ends_at,allocation_kind,allocation_key);
create index if not exists calendar_service_appointments_provider_time
  on public.calendar_appointments(organization_id,provider_id,starts_at,ends_at)
  where provider_id is not null and status in ('pending','confirmed');

create or replace function public.fn_calendar_service_person_available(p_org uuid,p_owner uuid,p_start timestamptz,p_end timestamptz,p_ignore uuid,p_type uuid,p_provider uuid)
returns boolean language plpgsql stable security definer set search_path=public as $$
declare schedule jsonb;zone text; local_start timestamp;local_end timestamp;day_date date;start_min integer;end_min integer;windows int4multirange;
begin
  if (p_owner is null)=(p_provider is null) then return false;end if;
  if p_provider is not null then
    if not exists(select 1 from public.providers p join public.organizations o on o.id=p.organization_id
      where p.organization_id=p_org and p.id=p_provider and p.active and o.settings#>>'{scheduling,providers_enabled}'='true') then return false;end if;
    select p.schedule into schedule from public.providers p where p.organization_id=p_org and p.id=p_provider and p.active;
  else
    if not exists(select 1 from public.user_organizations where organization_id=p_org and user_id=p_owner and revoked_at is null) then return false;end if;
    select a.schedule into schedule from public.attendant_availability a where a.organization_id=p_org and a.user_id=p_owner and a.is_available;
  end if;
  if not found or jsonb_typeof(schedule->'windows')<>'array' then return false;end if;
  zone:=coalesce(nullif(schedule->>'timezone',''),'America/Sao_Paulo');
  -- Nome no formato Área/Local vai direto ao `at time zone` (inválido levanta 22023, capturado abaixo).
  -- Qualquer outra forma ainda passa pelo catálogo: `-03:00` seria lido como POSIX, com o sinal invertido.
  if zone !~ '^[A-Za-z_]+(/[A-Za-z0-9_+-]+)+$' then
    if not exists(select 1 from pg_timezone_names where name=zone) then return false;end if;
  end if;
  local_start:=p_start at time zone zone;local_end:=p_end at time zone zone;day_date:=local_start::date;
  if local_end::date<>day_date and local_end::time<>'00:00:00' then return false;end if;
  start_min:=extract(hour from local_start)::int*60+extract(minute from local_start)::int;
  end_min:=case when local_end::date<>day_date then 1440 else extract(hour from local_end)::int*60+extract(minute from local_end)::int end;
  if end_min<=start_min then return false;end if;
  select range_agg(r) into windows from (
    select int4range(split_part(w->>'start',':',1)::int*60+split_part(w->>'start',':',2)::int,
      case when w->>'end'='23:59' then 1440 else split_part(w->>'end',':',1)::int*60+split_part(w->>'end',':',2)::int end,'[)') r
      from jsonb_array_elements(schedule->'windows') w where (w->>'dow')::int=extract(dow from local_start)::int
    union all select int4range(start_minute,end_minute,'[)') from public.calendar_availability_exceptions
      where organization_id=p_org and ((p_owner is not null and user_id=p_owner) or (p_provider is not null and provider_id=p_provider)) and exception_date=day_date and not is_unavailable
  ) x;
  if not coalesce(windows @> int4range(start_min,end_min,'[)'),false) then return false;end if;
  if exists(select 1 from public.calendar_availability_exceptions where organization_id=p_org and ((p_owner is not null and user_id=p_owner) or (p_provider is not null and provider_id=p_provider)) and exception_date=day_date and is_unavailable
    and start_minute<end_min and end_minute>start_min) then return false;end if;
  if exists(select 1 from public.calendar_appointments a where a.organization_id=p_org and a.id is distinct from p_ignore
    and a.status in ('pending','confirmed') and a.starts_at<p_end and a.ends_at>p_start
    and (
      (((p_owner is not null and a.owner_user_id=p_owner) or (p_provider is not null and a.provider_id=p_provider))
        and not (p_type is not null and a.event_type_id=p_type
          and a.starts_at-make_interval(mins=>(select buffer_before_minutes from public.calendar_event_types where organization_id=p_org and id=p_type))=p_start
          and a.ends_at+make_interval(mins=>(select buffer_after_minutes from public.calendar_event_types where organization_id=p_org and id=p_type))=p_end
          and a.service_occurrence_id is not null and a.service_booking_mode in ('collective_limited','collective_unlimited')))
      or exists(select 1 from public.calendar_appointment_responsibles r
        where r.organization_id=a.organization_id and r.appointment_id=a.id and r.user_id=p_owner)
    )) then return false;end if;
  if p_owner is not null and exists(select 1 from public.calendar_service_blocks where organization_id=p_org and scope_kind='professional' and owner_user_id=p_owner and archived_at is null
    and starts_at<p_end and ends_at>p_start) then return false;end if;
  return true;
exception when invalid_text_representation or data_exception then return false;
end $$;

create or replace function public.fn_calendar_service_person_available(p_org uuid,p_owner uuid,p_start timestamptz,p_end timestamptz,p_ignore uuid default null,p_type uuid default null)
returns boolean language sql stable security definer set search_path=public as $$
  select public.fn_calendar_service_person_available(p_org,p_owner,p_start,p_end,p_ignore,p_type,null);
$$;

create or replace function public.fn_calendar_service_busy_ranges(p_org uuid,p_type uuid,p_owner uuid,p_de timestamptz,p_ate timestamptz,p_provider uuid)
returns table (fonte text,fonte_id uuid,fonte_nome text,inicia_em timestamptz,termina_em timestamptz)
language sql stable security definer set search_path=public as $$
  select case when exists(select 1 from public.calendar_service_calendar_sources s
                            where s.organization_id=p_org and s.event_type_id=p_type and s.calendar_id=k.id)
              then 'service' else 'owner' end,
    k.id,k.name,e.starts_at,e.ends_at
    from public.calendar_connection_calendars k
    join public.calendar_connections c on c.organization_id=k.organization_id and c.id=k.connection_id
    join public.calendar_external_events e on e.organization_id=p_org and e.connection_id=k.connection_id and e.external_calendar_id=k.external_calendar_id
    where k.organization_id=p_org and (
        exists(select 1 from public.calendar_service_calendar_sources s where s.organization_id=p_org and s.event_type_id=p_type and s.calendar_id=k.id)
        or (p_owner is not null and c.user_id=p_owner and k.counts_for_conflicts)
        or (p_provider is not null and k.provider_id=p_provider and k.counts_for_conflicts
          and coalesce((select o.settings#>>'{scheduling,providers_enabled}'='true' and o.settings#>>'{scheduling,providers_google_enabled}'='true'
            from public.organizations o where o.id=p_org),false)))
      and e.starts_at<p_ate and e.ends_at>p_de and e.status<>'cancelled' and e.transparency='opaque'
      and not exists(select 1 from public.calendar_appointments a where a.organization_id=p_org and a.google_connection_id=e.connection_id
        and a.google_calendar_id=e.external_calendar_id and a.google_event_id=e.external_event_id);
$$;

create or replace function public.fn_calendar_service_busy_ranges(p_org uuid,p_type uuid,p_owner uuid,p_de timestamptz,p_ate timestamptz)
returns table (fonte text,fonte_id uuid,fonte_nome text,inicia_em timestamptz,termina_em timestamptz)
language sql stable security definer set search_path=public as $$
  select * from public.fn_calendar_service_busy_ranges(p_org,p_type,p_owner,p_de,p_ate,null);
$$;

create or replace function public.fn_calendar_service_google_state(p_org uuid,p_type uuid,p_owner uuid,p_start timestamptz,p_end timestamptz,p_provider uuid)
returns jsonb language sql stable security definer set search_path=public as $$
  with sources as (
    select k.connection_id,k.external_calendar_id,k.available,k.access_role,k.sync_coverage,k.sync_error,k.last_sync_at,
      c.status connection_status,m.revoked_at,c.user_id connection_owner,m.user_id active_member,
      exists(select 1 from public.calendar_service_calendar_sources s
        where s.organization_id=p_org and s.event_type_id=p_type and s.calendar_id=k.id) as do_servico,
      ((p_owner is not null and c.user_id=p_owner and k.counts_for_conflicts) or
       (p_provider is not null and k.provider_id=p_provider and k.counts_for_conflicts
         and coalesce((select o.settings#>>'{scheduling,providers_enabled}'='true' and o.settings#>>'{scheduling,providers_google_enabled}'='true'
           from public.organizations o where o.id=p_org),false))) as do_profissional
      from public.calendar_connection_calendars k
      join public.calendar_connections c on c.organization_id=k.organization_id and c.id=k.connection_id
      left join public.user_organizations m on m.organization_id=c.organization_id and m.user_id=c.user_id
      where k.organization_id=p_org and (
        exists(select 1 from public.calendar_service_calendar_sources s where s.organization_id=p_org and s.event_type_id=p_type and s.calendar_id=k.id)
        or (p_owner is not null and c.user_id=p_owner and k.counts_for_conflicts)
         or (p_provider is not null and k.provider_id=p_provider and k.counts_for_conflicts
           and coalesce((select o.settings#>>'{scheduling,providers_enabled}'='true' and o.settings#>>'{scheduling,providers_google_enabled}'='true'
             from public.organizations o where o.id=p_org),false)))
  ), ocupados as (
    -- Uma agenda pode ser fonte do serviço E do profissional: o evento conta UMA vez (o id é do evento),
    -- com os dois escopos marcados para cada contagem olhar só o que lhe pertence.
    select e.id,greatest(e.starts_at,p_start) inicio,least(e.ends_at,p_end) fim,
      bool_or(s.do_servico) do_servico,bool_or(s.do_profissional) do_profissional
      from sources s
      join public.calendar_external_events e on e.organization_id=p_org and e.connection_id=s.connection_id and e.external_calendar_id=s.external_calendar_id
      where e.starts_at<p_end and e.ends_at>p_start and e.status<>'cancelled' and e.transparency='opaque'
        and not exists(select 1 from public.calendar_appointments a where a.organization_id=p_org and a.google_connection_id=e.connection_id
          and a.google_calendar_id=e.external_calendar_id and a.google_event_id=e.external_event_id)
      group by e.id
  ), marcas as (
    select 'tudo' escopo,inicio at,1 delta from ocupados
    union all select 'tudo',fim,-1 from ocupados
    union all select 'servico',inicio,1 from ocupados where do_servico
    union all select 'servico',fim,-1 from ocupados where do_servico
    union all select 'profissional',inicio,1 from ocupados where do_profissional
    union all select 'profissional',fim,-1 from ocupados where do_profissional
  ), totais as (
    select escopo,at,sum(delta) delta from marcas group by escopo,at
  ), acumulado as (
    select escopo,sum(delta) over(partition by escopo order by at rows unbounded preceding) n from totais
  ), picos as (
    select escopo,max(n)::integer pico from acumulado group by escopo
  ) select jsonb_build_object('coverage_verified',not exists(select 1 from sources s where s.active_member is null or s.revoked_at is not null
      or not s.available or s.connection_status<>'healthy' or s.access_role not in ('owner','writer','reader','writerWithoutPrivateAccess')
      or s.sync_coverage is null or s.sync_error is not null or s.last_sync_at is null or s.last_sync_at<now()-interval '30 minutes'
      or (s.sync_coverage->>'window_start')::timestamptz>p_start or (s.sync_coverage->>'window_end')::timestamptz<p_end),
    'busy',exists(select 1 from public.fn_calendar_service_busy_ranges(p_org,p_type,p_owner,p_start,p_end,p_provider)),
    'busy_count',coalesce((select pico from picos where escopo='tudo'),0),
    'service_busy_count',coalesce((select pico from picos where escopo='servico'),0),
    'owner_busy_count',coalesce((select pico from picos where escopo='profissional'),0),
    'source_count',(select count(*) from sources));
$$;

create or replace function public.fn_calendar_service_google_state(p_org uuid,p_type uuid,p_owner uuid,p_start timestamptz,p_end timestamptz)
returns jsonb language sql stable security definer set search_path=public as $$
  select public.fn_calendar_service_google_state(p_org,p_type,p_owner,p_start,p_end,null);
$$;

create or replace function public.fn_calendar_service_type_guard()
returns trigger language plpgsql security definer set search_path=public as $$
begin
 if tg_op='UPDATE' and (new.service_enabled or old.service_enabled) then
  if row(new.is_active,new.service_enabled,new.booking_mode,new.service_capacity,new.duration_minutes,new.buffer_before_minutes,new.buffer_after_minutes,
    new.minimum_notice_minutes,new.booking_window_days,new.slot_interval_minutes,new.service_timezone,new.requires_confirmation,new.service_publication_mode,new.destination_calendar_id)
    is distinct from row(old.is_active,old.service_enabled,old.booking_mode,old.service_capacity,old.duration_minutes,old.buffer_before_minutes,old.buffer_after_minutes,
    old.minimum_notice_minutes,old.booking_window_days,old.slot_interval_minutes,old.service_timezone,old.requires_confirmation,old.service_publication_mode,old.destination_calendar_id)
   then new.service_revision:=greatest(new.service_revision,old.service_revision+1);end if;
  if new.service_enabled and new.is_active and (not exists(select 1 from public.calendar_service_schedule where organization_id=new.organization_id and event_type_id=new.id)
    or (new.booking_mode='individual' and not exists(select 1 from public.calendar_service_professionals p where p.organization_id=new.organization_id and p.event_type_id=new.id
      and ((p.user_id is not null and exists(select 1 from public.user_organizations m where m.organization_id=p.organization_id and m.user_id=p.user_id and m.revoked_at is null))
        or (p.provider_id is not null and exists(select 1 from public.providers v where v.organization_id=p.organization_id and v.id=p.provider_id and v.active)
          and coalesce((select o.settings#>>'{scheduling,providers_enabled}'='true' from public.organizations o where o.id=new.organization_id),false))))))
    then raise exception 'service_configuration_invalid' using errcode='22023';end if;
 end if;
 if tg_op='INSERT' and auth.uid() is not null and new.service_enabled and new.is_active then
  raise exception 'service_configuration_invalid' using errcode='22023';end if;
 return new;
end $$;

create or replace function public.fn_calendar_service_read(p_org uuid,p_type uuid)
returns jsonb language plpgsql stable security definer set search_path=public as $$
declare t public.calendar_event_types; result jsonb;
begin
  if auth.uid() is not null and not public.fn_role_at_least(p_org,'viewer') then raise exception 'service_forbidden' using errcode='42501';end if;
  if auth.uid() is null and current_setting('role',true)='authenticated' then raise exception 'service_forbidden' using errcode='42501';end if;
  select * into t from public.calendar_event_types where organization_id=p_org and id=p_type;
  if not found then return null;end if;
  result:=jsonb_build_object('event_type_id',t.id,'name',t.name,'slug',t.slug,'is_active',t.is_active,
    'service_enabled',t.service_enabled,'booking_mode',t.booking_mode,'service_capacity',t.service_capacity,'teto_de_vagas_por_dia',t.teto_de_vagas_por_dia,'service_timezone',t.service_timezone,
    'duration_minutes',t.duration_minutes,'slot_interval_minutes',t.slot_interval_minutes,'minimum_notice_minutes',t.minimum_notice_minutes,
    'booking_window_days',t.booking_window_days,'buffer_before_minutes',t.buffer_before_minutes,'buffer_after_minutes',t.buffer_after_minutes,
    'requires_confirmation',t.requires_confirmation,'destination_calendar_id',t.destination_calendar_id,'service_revision',t.service_revision,'service_publication_mode',t.service_publication_mode,
    'google_event_uses_slot',t.google_event_uses_slot,
    'schedule',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'weekday',s.weekday,'on_date',s.on_date,'timing_kind',s.timing_kind,
      'start_minute',s.start_minute,'end_minute',s.end_minute,'duration_minutes',s.duration_minutes,'capacity_rule',s.capacity_rule,'capacity_limit',s.capacity_limit)
      order by s.on_date,s.weekday,s.start_minute) from public.calendar_service_schedule s where s.organization_id=p_org and s.event_type_id=p_type),'[]'::jsonb),
    'professionals',coalesce((select jsonb_agg(jsonb_build_object('kind',case when s.provider_id is null then 'user' else 'provider' end,'id',coalesce(s.user_id,s.provider_id)) order by s.position nulls last,case when s.provider_id is null then 0 else 1 end,coalesce(s.user_id,s.provider_id)) from public.calendar_service_professionals s where s.organization_id=p_org and s.event_type_id=p_type),'[]'::jsonb),
    -- O recurso vai com o tipo e a área: é o que a tela precisa para separar exigência de lugar reservável.
    'resources',coalesce((select jsonb_agg(jsonb_build_object('resource_id',s.resource_id,'units',s.units,
      'kind',r.kind,'name',r.name,'capacity',r.capacity,'sector',r.sector) order by s.resource_id)
      from public.calendar_service_resources s join public.calendar_resources r on r.organization_id=s.organization_id and r.id=s.resource_id
      where s.organization_id=p_org and s.event_type_id=p_type),'[]'::jsonb),
    'calendar_sources',coalesce((select jsonb_agg(s.calendar_id order by s.calendar_id) from public.calendar_service_calendar_sources s where s.organization_id=p_org and s.event_type_id=p_type),'[]'::jsonb));
  return result;
end $$;

create or replace function public.fn_calendar_service_configure(p_org uuid,p_actor jsonb,p_config jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare t public.calendar_event_types; item jsonb;type_id uuid:=(p_config->>'event_type_id')::uuid; cal uuid;prof_kind text;prof_id uuid;providers_enabled boolean;
begin
  perform public.fn_calendar_service_assert_actor(p_org,p_actor,'manager');
  perform public.fn_calendar_service_lock(p_org);
  select * into t from public.calendar_event_types where organization_id=p_org and id=type_id for update;
  if not found then raise exception 'service_not_found' using errcode='P0002';end if;
  if t.service_revision is distinct from (p_config->>'expected_revision')::bigint then raise exception 'service_stale' using errcode='PT409';end if;
  if not exists(select 1 from pg_timezone_names where name=p_config->>'service_timezone') then raise exception 'service_timezone_invalid' using errcode='22023';end if;
  if jsonb_array_length(p_config->'schedule')>256 or jsonb_array_length(p_config->'professionals')>100
    or jsonb_array_length(p_config->'resources')>50 or jsonb_array_length(p_config->'calendar_sources')>100 then raise exception 'service_configuration_too_large' using errcode='22023';end if;
  if p_config->>'booking_mode' not in ('individual','collective_limited','collective_unlimited')
    or (p_config->>'booking_mode'='collective_limited' and not coalesce((p_config->>'service_capacity')::integer between 1 and 100000,false))
    or (coalesce((p_config->>'service_enabled')::boolean,false) and coalesce((p_config->>'is_active')::boolean,t.is_active) and (jsonb_array_length(p_config->'schedule')=0
      or (p_config->>'booking_mode'='individual' and jsonb_array_length(p_config->'professionals')=0)))
    then raise exception 'service_configuration_invalid' using errcode='22023';end if;
  if coalesce(p_config->>'service_publication_mode','none') not in ('none','service','professional')
    or (p_config->>'service_publication_mode'='service' and p_config->>'destination_calendar_id' is null)
    or (p_config->>'service_publication_mode'='professional' and jsonb_array_length(p_config->'professionals')=0)
    then raise exception 'service_publication_invalid' using errcode='22023';end if;
  if (p_config->>'teto_de_vagas_por_dia') is not null
    and not coalesce((p_config->>'teto_de_vagas_por_dia')::integer between 1 and 100000,false)
    then raise exception 'service_teto_invalid' using errcode='22023';end if;
  select coalesce((settings#>>'{scheduling,providers_enabled}')='true',false) into providers_enabled from public.organizations where id=p_org;
  for item in select value from jsonb_array_elements(p_config->'professionals') loop
    prof_kind:=case when jsonb_typeof(item)='object' then item->>'kind' else 'user' end;
    prof_id:=coalesce(item->>'id',item#>>'{}')::uuid;
    if prof_kind='user' then
      if not exists(select 1 from public.user_organizations where organization_id=p_org and user_id=prof_id and revoked_at is null)
        then raise exception 'service_professional_unavailable' using errcode='42501';end if;
    elsif prof_kind='provider' then
      if not exists(select 1 from public.providers p where p.organization_id=p_org and p.id=prof_id and p.active
        and (providers_enabled or exists(select 1 from public.calendar_service_professionals old
          where old.organization_id=p_org and old.event_type_id=type_id and old.provider_id=prof_id)))
        then raise exception 'service_professional_unavailable' using errcode='42501';end if;
    else raise exception 'service_professional_unavailable' using errcode='22023';end if;
  end loop;
  for item in select value from jsonb_array_elements(p_config->'resources') loop
    if not exists(select 1 from public.calendar_resources where organization_id=p_org and id=(item->>'resource_id')::uuid and is_active
      and (item->>'units')::integer between 1 and capacity) then raise exception 'service_resource_unavailable' using errcode='22023';end if;
  end loop;
  for cal in select (value#>>'{}')::uuid from jsonb_array_elements(p_config->'calendar_sources')
    union select (p_config->>'destination_calendar_id')::uuid where p_config->>'destination_calendar_id' is not null loop
    if not exists(select 1 from public.calendar_connection_calendars k join public.calendar_connections c on c.organization_id=k.organization_id and c.id=k.connection_id
      join public.user_organizations m on m.organization_id=c.organization_id and m.user_id=c.user_id and m.revoked_at is null
      where k.organization_id=p_org and k.id=cal and k.available and c.status='healthy' and k.access_role in ('owner','writer','reader','writerWithoutPrivateAccess')
        and (cal is distinct from (p_config->>'destination_calendar_id')::uuid or k.access_role in ('owner','writer')))
      then raise exception 'service_calendar_unavailable' using errcode='42501';end if;
  end loop;
  delete from public.calendar_service_schedule where organization_id=p_org and event_type_id=type_id;
  delete from public.calendar_service_professionals where organization_id=p_org and event_type_id=type_id;
  delete from public.calendar_service_resources where organization_id=p_org and event_type_id=type_id;
  delete from public.calendar_service_calendar_sources where organization_id=p_org and event_type_id=type_id;
  for item in select value from jsonb_array_elements(p_config->'schedule') loop
    if p_config->>'booking_mode'='individual' and coalesce(item->>'capacity_rule','inherit')<>'inherit' then raise exception 'service_individual_capacity_invalid' using errcode='22023';end if;
    insert into public.calendar_service_schedule(organization_id,event_type_id,weekday,on_date,timing_kind,start_minute,end_minute,duration_minutes,capacity_rule,capacity_limit)
      values(p_org,type_id,(item->>'weekday')::integer,(item->>'on_date')::date,item->>'timing_kind',(item->>'start_minute')::integer,
        (item->>'end_minute')::integer,(item->>'duration_minutes')::integer,coalesce(item->>'capacity_rule','inherit'),(item->>'capacity_limit')::integer);
  end loop;
  -- A ordem do array é a preferência: a posição fica GRAVADA (0 = primeiro),
  -- para o desempate não depender da ordem física nem do UUID (#5889).
  insert into public.calendar_service_professionals(organization_id,event_type_id,user_id,provider_id,position)
    select p_org,type_id,
      case when jsonb_typeof(item.value)='object' and item.value->>'kind'='provider' then null else coalesce(item.value->>'id',item.value#>>'{}')::uuid end,
      case when jsonb_typeof(item.value)='object' and item.value->>'kind'='provider' then (item.value->>'id')::uuid end,
      (item.ordinality-1)::integer
    from jsonb_array_elements(p_config->'professionals') with ordinality as item(value,ordinality);
  if exists(select 1 from public.calendar_service_schedule a join public.calendar_service_schedule b on b.organization_id=a.organization_id and b.event_type_id=a.event_type_id and a.id<b.id
    where a.organization_id=p_org and a.event_type_id=type_id and ((a.on_date is not null and a.on_date=b.on_date) or (a.on_date is null and b.on_date is null and a.weekday=b.weekday))
      and ((a.timing_kind='fixed' and b.timing_kind='fixed' and a.start_minute=b.start_minute)
        or (a.timing_kind='window' and b.timing_kind='window' and a.start_minute<b.end_minute and b.start_minute<a.end_minute)))
    then raise exception 'schedule_ambiguous' using errcode='22023';end if;
  insert into public.calendar_service_resources select p_org,type_id,(value->>'resource_id')::uuid,(value->>'units')::integer from jsonb_array_elements(p_config->'resources');
  insert into public.calendar_service_calendar_sources select p_org,type_id,(value#>>'{}')::uuid from jsonb_array_elements(p_config->'calendar_sources');
  update public.calendar_event_types set service_enabled=(p_config->>'service_enabled')::boolean,
    is_active=case when (p_config->>'service_enabled')::boolean then coalesce((p_config->>'is_active')::boolean,is_active) else is_active end,booking_mode=p_config->>'booking_mode',
    requires_confirmation=coalesce((p_config->>'requires_confirmation')::boolean,requires_confirmation),
    service_capacity=(p_config->>'service_capacity')::integer,teto_de_vagas_por_dia=case when p_config ? 'teto_de_vagas_por_dia' then (p_config->>'teto_de_vagas_por_dia')::integer else teto_de_vagas_por_dia end,service_timezone=p_config->>'service_timezone',
    google_event_uses_slot=coalesce((p_config->>'google_event_uses_slot')::boolean,google_event_uses_slot),
    destination_calendar_id=case when p_config->>'service_publication_mode'='service' then (p_config->>'destination_calendar_id')::uuid else null end,
    service_publication_mode=coalesce(p_config->>'service_publication_mode','none'),service_revision=service_revision+1,updated_at=now()
    where organization_id=p_org and id=type_id;
  return public.fn_calendar_service_read(p_org,type_id)||jsonb_build_object('existing_reservations_preserved',true,
    'future_reservations',(select count(*) from public.calendar_appointments where organization_id=p_org and event_type_id=type_id and starts_at>now() and status in ('pending','confirmed')));
end $$;

create or replace function public.fn_calendar_service_check(p_org uuid,p_type uuid,p_start timestamptz,p_owner uuid,p_ignore uuid,p_now timestamptz,p_space uuid,p_party integer,p_provider uuid)
returns jsonb language plpgsql stable security definer set search_path=public as $$
declare t public.calendar_event_types;s public.calendar_service_schedule;local_start timestamp;minute integer;priority_date boolean;priority_fixed boolean;
  rule_count integer;duration integer;end_at timestamptz;start_inflated timestamptz;end_inflated timestamptz;limit_value integer;occupied integer;
  person record;resource record;google jsonb;google_service jsonb;selected_owner uuid;selected_provider uuid;selected boolean:=false;requested_found boolean:=false;
  collective_found boolean:=false;collective_owner uuid;collective_provider uuid;available_count integer:=0;providers_on boolean:=false;providers_google_on boolean:=false;
  own_occ uuid;held integer;consumed integer;coverage_failed boolean:=false;destination uuid;service_busy integer:=0;free_slots integer;uses_slot boolean;
  party integer;chosen_space uuid;row_space uuid;row_party integer;space_count integer;space_name text;space_sector text;space_capacity integer;space_occupied integer:=0;
  teto_gasto integer;
begin
  select * into t from public.calendar_event_types where organization_id=p_org and id=p_type;
  if not found then return jsonb_build_object('available',false,'reason','service_not_found');end if;
  if not t.is_active or not t.service_enabled then return jsonb_build_object('available',false,'reason','service_inactive');end if;
  uses_slot:=coalesce(t.google_event_uses_slot,false);
  -- Remarcação revalida a MESMA reserva: o lugar e as pessoas dela vêm da linha apagada do cálculo.
  party:=coalesce(p_party,1);chosen_space:=p_space;
  if p_ignore is not null and (p_space is null or p_party is null) then
    select a.service_space_id,a.service_party_size into row_space,row_party
      from public.calendar_appointments a where a.organization_id=p_org and a.id=p_ignore;
    -- Sem linha (ainda inserindo), mantém o que veio: SELECT INTO vazio não zera o pedido.
    if found then
      chosen_space:=coalesce(chosen_space,row_space);
      if p_party is null then party:=coalesce(row_party,1);end if;
    end if;
  end if;
  if party not between 1 and 100000 then return jsonb_build_object('available',false,'reason','party_invalid');end if;
  if t.destination_calendar_id is not null and not exists(select 1 from public.calendar_connection_calendars k
    join public.calendar_connections c on c.organization_id=k.organization_id and c.id=k.connection_id
    join public.user_organizations m on m.organization_id=c.organization_id and m.user_id=c.user_id and m.revoked_at is null
    where k.organization_id=p_org and k.id=t.destination_calendar_id and k.available and c.status='healthy' and k.access_role in ('owner','writer'))
    then return jsonb_build_object('available',false,'reason','publication_unavailable');end if;
  local_start:=p_start at time zone t.service_timezone;minute:=extract(hour from local_start)::int*60+extract(minute from local_start)::int;
  if extract(second from local_start)<>0 then return jsonb_build_object('available',false,'reason','outside_schedule');end if;
  select exists(select 1 from public.calendar_service_schedule where organization_id=p_org and event_type_id=p_type and on_date=local_start::date
    and ((timing_kind='fixed' and start_minute=minute) or (timing_kind='window' and start_minute<=minute and end_minute>minute))) into priority_date;
  select exists(select 1 from public.calendar_service_schedule where organization_id=p_org and event_type_id=p_type
    and case when priority_date then on_date=local_start::date else on_date is null and weekday=extract(dow from local_start)::int end
    and timing_kind='fixed' and start_minute=minute) into priority_fixed;
  select count(*) into rule_count from public.calendar_service_schedule where organization_id=p_org and event_type_id=p_type
    and case when priority_date then on_date=local_start::date else on_date is null and weekday=extract(dow from local_start)::int end
    and case when priority_fixed then timing_kind='fixed' and start_minute=minute else timing_kind='window' and start_minute<=minute and end_minute>minute end;
  if rule_count<>1 then return jsonb_build_object('available',false,'reason',case when rule_count=0 then 'outside_schedule' else 'schedule_ambiguous' end);end if;
  select * into s from public.calendar_service_schedule where organization_id=p_org and event_type_id=p_type
    and case when priority_date then on_date=local_start::date else on_date is null and weekday=extract(dow from local_start)::int end
    and case when priority_fixed then timing_kind='fixed' and start_minute=minute else timing_kind='window' and start_minute<=minute and end_minute>minute end;
  duration:=coalesce(s.duration_minutes,t.duration_minutes);end_at:=p_start+make_interval(mins=>duration);
  if s.timing_kind='window' and (minute+duration>s.end_minute or (minute-s.start_minute)%coalesce(t.slot_interval_minutes,duration)<>0)
    then return jsonb_build_object('available',false,'reason','outside_schedule');end if;
  if p_start<p_now+make_interval(mins=>t.minimum_notice_minutes) or p_start>p_now+make_interval(days=>t.booking_window_days)
    then return jsonb_build_object('available',false,'reason','outside_booking_window');end if;
  start_inflated:=p_start-make_interval(mins=>t.buffer_before_minutes);end_inflated:=end_at+make_interval(mins=>t.buffer_after_minutes);
  -- A ocupação externa do serviço é CONTADA (quantos eventos opacos simultâneos), não presumida: o evento
  -- de uma agenda compartilhada consome uma vaga do período, e a decisão fica onde a capacidade é comparada.
  -- Com a opção desligada, o evento opaco volta a bloquear o serviço como antes da #5263.
  google_service:=public.fn_calendar_service_google_state(p_org,p_type,null,start_inflated,end_inflated);
  if not (google_service->>'coverage_verified')::boolean then return jsonb_build_object('available',false,'reason','availability_unverified');end if;
  if (not uses_slot and (google_service->>'busy')::boolean) or exists(select 1 from public.calendar_service_blocks where organization_id=p_org and scope_kind='service'
    and event_type_id=p_type and archived_at is null and starts_at<end_inflated and ends_at>start_inflated)
    then return jsonb_build_object('available',false,'reason','blocked');end if;
  if p_owner is not null and p_provider is not null then return jsonb_build_object('available',false,'reason','professional_not_eligible');end if;
  if p_owner is not null and not exists(select 1 from public.calendar_service_professionals where organization_id=p_org and event_type_id=p_type and user_id=p_owner)
    then return jsonb_build_object('available',false,'reason','professional_not_eligible');end if;
  if p_provider is not null and not exists(select 1 from public.calendar_service_professionals where organization_id=p_org and event_type_id=p_type and provider_id=p_provider)
    then return jsonb_build_object('available',false,'reason','professional_not_eligible');end if;
  -- #5369: o teto de vagas do DIA é do serviço e do dia LOCAL dele (`service_timezone`).
  -- A conta mora aqui, e não na leitura: a prévia e a gravação (`fn_calendar_service_book`,
  -- sob `fn_calendar_service_lock`) passam as duas por esta função, então tela, agente e API
  -- leem a mesma cota e a corrida fica sob a trava da organização. `p_ignore` sai da conta:
  -- remarcar não gasta uma segunda vaga. O teto nulo é o padrão de quem não usa cota.
  if t.teto_de_vagas_por_dia is not null then
    select count(*) into teto_gasto from public.calendar_appointments a
      where a.organization_id=p_org and a.event_type_id=p_type and a.id is distinct from p_ignore
        and not a.service_block and a.status in ('pending','confirmed')
        and a.starts_at>=(local_start::date::timestamp at time zone t.service_timezone)
        and a.starts_at<((local_start::date+1)::timestamp at time zone t.service_timezone);
    if teto_gasto>=t.teto_de_vagas_por_dia then
      return jsonb_build_object('available',false,'reason','teto_de_vagas_por_dia','occupied',teto_gasto,'capacity_limit',t.teto_de_vagas_por_dia);
    end if;
  end if;
  select coalesce((settings#>>'{scheduling,providers_enabled}')='true',false),
         coalesce((settings#>>'{scheduling,providers_google_enabled}')='true',false)
    into providers_on,providers_google_on from public.organizations where id=p_org;
  if t.booking_mode<>'individual' then
    select a.owner_user_id,a.provider_id into collective_owner,collective_provider
      from public.calendar_service_occurrences o
      join public.calendar_appointments a on a.organization_id=o.organization_id and a.service_occurrence_id=o.id
      where o.organization_id=p_org and o.event_type_id=p_type and o.starts_at=p_start and o.ends_at=end_at
        and o.booking_mode=t.booking_mode and o.allocation_kind='collective'
        and o.allocation_key='00000000-0000-0000-0000-000000000000'::uuid
        and a.id is distinct from p_ignore and a.status in ('pending','confirmed')
      order by a.created_at,a.id limit 1;
    collective_found:=found;
  end if;
  -- The stored order is shared by users and providers. A collective occurrence
  -- pins every later participant to the assignment of its first active booking.
  for person in
    select sp.user_id,sp.provider_id from public.calendar_service_professionals sp
      where sp.organization_id=p_org and sp.event_type_id=p_type
        and (sp.provider_id is null or providers_on)
        and (not collective_found or (collective_owner is not null and sp.user_id=collective_owner)
          or (collective_provider is not null and sp.provider_id=collective_provider))
      order by sp.position nulls last,case when sp.provider_id is null then 0 else 1 end,coalesce(sp.user_id,sp.provider_id)
  loop
    google:=public.fn_calendar_service_google_state(p_org,p_type,person.user_id,start_inflated,end_inflated,person.provider_id);
    if not coalesce((google->>'coverage_verified')::boolean,false) then coverage_failed:=true;continue;end if;
    if (case when uses_slot then coalesce((google->>'owner_busy_count')::integer,0)=0 else not coalesce((google->>'busy')::boolean,false) end)
      and public.fn_calendar_service_person_available(p_org,person.user_id,start_inflated,end_inflated,p_ignore,
        case when t.booking_mode<>'individual' then p_type else null end,person.provider_id) then
      available_count:=available_count+1;
      if collective_found then
        selected_owner:=collective_owner;selected_provider:=collective_provider;selected:=true;
        requested_found:=((p_owner is null and p_provider is null) or (p_owner is not null and p_owner=person.user_id)
          or (p_provider is not null and p_provider=person.provider_id));
      elsif p_owner is not null and person.user_id=p_owner then
        selected_owner:=person.user_id;selected_provider:=null;selected:=true;requested_found:=true;
      elsif p_provider is not null and person.provider_id=p_provider then
        selected_owner:=null;selected_provider:=person.provider_id;selected:=true;requested_found:=true;
      elsif p_owner is null and p_provider is null and not selected then
        selected_owner:=person.user_id;selected_provider:=person.provider_id;selected:=true;
      end if;
    end if;
  end loop;
  if (t.booking_mode='individual' or exists(select 1 from public.calendar_service_professionals where organization_id=p_org and event_type_id=p_type))
    and available_count=0 and not (collective_found and collective_owner is null and collective_provider is null)
    then return jsonb_build_object('available',false,'reason',case when coverage_failed then 'availability_unverified' else 'professional_unavailable' end);end if;
  if ((p_owner is not null or p_provider is not null) and not requested_found)
    or (collective_found and (collective_owner is not null or collective_provider is not null) and not selected)
    then return jsonb_build_object('available',false,'reason',case when coverage_failed then 'availability_unverified' else 'professional_unavailable' end);end if;
  service_busy:=greatest(coalesce((google_service->>'busy_count')::integer,0),0);
  destination:=case when t.service_publication_mode='service' then t.destination_calendar_id else null end;
  if t.service_publication_mode='professional' then
    if selected_provider is not null and (not providers_on or not providers_google_on) then
      return jsonb_build_object('available',false,'reason','publication_unavailable');end if;
    if selected_provider is not null then
      select k.id into destination from public.calendar_connection_calendars k join public.calendar_connections c on c.organization_id=k.organization_id and c.id=k.connection_id
        where k.organization_id=p_org and k.provider_id=selected_provider and k.available and c.status='healthy' and k.access_role in ('owner','writer');
    else
      select k.id into destination from public.calendar_connection_calendars k join public.calendar_connections c on c.organization_id=k.organization_id and c.id=k.connection_id
        where k.organization_id=p_org and c.user_id=selected_owner and k.is_destination and k.available and c.status='healthy' and k.access_role in ('owner','writer');
    end if;
    if destination is null then return jsonb_build_object('available',false,'reason','publication_unavailable');end if;
  end if;
  -- O lugar é escolhido, não exigido: um recurso 'space' do serviço hospeda UMA reserva por período.
  select count(*) into space_count from public.calendar_service_resources sr
    join public.calendar_resources r on r.organization_id=sr.organization_id and r.id=sr.resource_id
    where sr.organization_id=p_org and sr.event_type_id=p_type and r.kind='space';
  if space_count>0 then
    if chosen_space is null then return jsonb_build_object('available',false,'reason','space_required');end if;
    select r.name,r.sector,r.capacity into space_name,space_sector,space_capacity from public.calendar_resources r
      where r.organization_id=p_org and r.id=chosen_space and r.kind='space' and r.is_active
        and exists(select 1 from public.calendar_service_resources sr where sr.organization_id=p_org and sr.event_type_id=p_type and sr.resource_id=r.id);
    if not found then return jsonb_build_object('available',false,'reason','space_not_eligible','space_id',chosen_space);end if;
    if exists(select 1 from public.calendar_service_blocks b where b.organization_id=p_org and b.scope_kind='resource' and b.resource_id=chosen_space
      and b.archived_at is null and b.starts_at<end_inflated and b.ends_at>start_inflated)
      then return jsonb_build_object('available',false,'reason','space_unavailable','space_id',chosen_space,'space_name',space_name);end if;
    if party>space_capacity then
      return jsonb_build_object('available',false,'reason','party_exceeds_space_capacity','space_id',chosen_space,'space_name',space_name,
        'capacity_limit',space_capacity,'party_size',party);
    end if;
    -- A mesa é uma só: conta reservas de qualquer serviço que ofereça o mesmo lugar, pelo MÁXIMO simultâneo
    -- (a mesma régua da capacidade do serviço, abaixo): reservas em pontas opostas do período não se somam.
    with intervals as (
      select greatest(a.starts_at,p_start) s,least(a.ends_at,end_at) e,a.service_party_size n from public.calendar_appointments a
        where a.organization_id=p_org and a.service_space_id=chosen_space and a.id is distinct from p_ignore
          and not a.service_block and a.status in ('pending','confirmed') and a.starts_at<end_at and a.ends_at>p_start
    ),changes as (select i.s at,i.n delta from intervals i union all select i.e at,-i.n delta from intervals i),totals as (select at,sum(delta) delta from changes group by at),running as (
      select sum(delta) over(order by at rows unbounded preceding) count from totals)
    select coalesce(max(count),0)::integer into space_occupied from running;
    if space_occupied+party>space_capacity then
      return jsonb_build_object('available',false,'reason','space_capacity_reached','space_id',chosen_space,'space_name',space_name,
        'occupied',space_occupied,'capacity_limit',space_capacity,'party_size',party);
    end if;
  elsif chosen_space is not null then
    return jsonb_build_object('available',false,'reason','space_not_eligible','space_id',chosen_space);
  end if;
  -- O máximo simultâneo mede toda a duração, em PESSOAS; consultas disjuntas não se somam como se fossem simultâneas.
  with intervals as (
    select greatest(starts_at,p_start) s,least(ends_at,end_at) e,coalesce(service_party_size,1) n from public.calendar_appointments
      where organization_id=p_org and event_type_id=p_type and id is distinct from p_ignore and not service_block and status in ('pending','confirmed') and starts_at<end_at and ends_at>p_start
  ),changes as (select i.s at,i.n delta from intervals i union all select i.e at,-i.n delta from intervals i),totals as (select at,sum(delta) delta from changes group by at),running as (
    select sum(delta) over(order by at rows unbounded preceding) count from totals)
  select coalesce(max(count),0)::integer into occupied from running;
  -- O evento externo soma em `occupied` como uma reserva de uma pessoa; sem teto declarado
  -- ('coletivo sem limite') não há vaga a consumir e nada bloqueia. Só vale com a opção ligada.
  occupied:=occupied+case when uses_slot then service_busy else 0 end;
  -- No modo individual a vaga é a profissional livre: cada evento externo simultâneo ocupa UMA delas.
  -- Esgotadas as vagas, o horário continua bloqueado — a agenda compartilhada nunca vale por todas.
  -- A contagem usa todos os profissionais elegíveis, também quando `p_owner` vem preenchido.
  free_slots:=available_count;
  if uses_slot and t.booking_mode='individual' then
    free_slots:=greatest(free_slots-service_busy,0);
    if available_count>0 and free_slots=0 then
      return jsonb_build_object('available',false,'reason','capacity_reached','occupied',occupied,
        'capacity_limit',(select count(*) from public.calendar_service_professionals where organization_id=p_org and event_type_id=p_type
          and (provider_id is null or providers_on)),'party_size',party);
    end if;
  end if;
  limit_value:=case when t.booking_mode='individual' then null when s.capacity_rule='unlimited' then null when s.capacity_rule='limited' then s.capacity_limit
    when t.booking_mode='collective_limited' then t.service_capacity else null end;
  if limit_value is not null and occupied+party>limit_value then return jsonb_build_object('available',false,'reason','capacity_reached','occupied',occupied,'capacity_limit',limit_value,'party_size',party);end if;
  select id into own_occ from public.calendar_service_occurrences where organization_id=p_org and event_type_id=p_type and starts_at=p_start and ends_at=end_at
    and allocation_kind=case when t.booking_mode='individual' then case when selected_provider is null then 'user' else 'provider' end else 'collective' end
    and allocation_key=case when t.booking_mode='individual' then coalesce(selected_provider,selected_owner) else '00000000-0000-0000-0000-000000000000'::uuid end;
  -- Só recurso de EXIGÊNCIA consome unidades; lugar é contado em pessoas, acima.
  for resource in select r.id,r.capacity,r.is_active,sr.units from public.calendar_service_resources sr join public.calendar_resources r on r.organization_id=sr.organization_id and r.id=sr.resource_id
    where sr.organization_id=p_org and sr.event_type_id=p_type and r.kind='resource' order by r.id loop
    if not resource.is_active or exists(select 1 from public.calendar_service_blocks where organization_id=p_org and scope_kind='resource' and resource_id=resource.id
      and archived_at is null and starts_at<end_inflated and ends_at>start_inflated) then return jsonb_build_object('available',false,'reason','resource_unavailable');end if;
    select coalesce(max(units),0) into held from public.calendar_service_occurrence_resources where organization_id=p_org and occurrence_id=own_occ and resource_id=resource.id;
    with intervals as (
      select greatest(o.starts_at,start_inflated) s,least(o.ends_at,end_inflated) e,rr.units from public.calendar_service_occurrence_resources rr
        join public.calendar_service_occurrences o on o.organization_id=rr.organization_id and o.id=rr.occurrence_id
        where rr.organization_id=p_org and rr.resource_id=resource.id and rr.occurrence_id is distinct from own_occ
          and o.starts_at<end_inflated and o.ends_at>start_inflated
          and exists(select 1 from public.calendar_appointments a where a.organization_id=p_org and a.service_occurrence_id=o.id and a.id is distinct from p_ignore and a.status in ('pending','confirmed'))
    ),changes as(select i.s at,i.units delta from intervals i union all select i.e,-i.units from intervals i),totals as(select at,sum(delta) delta from changes group by at),running as(
      select sum(delta) over(order by at rows unbounded preceding) count from totals)
    select coalesce(max(count),0)::integer into consumed from running;
    if consumed+greatest(held,resource.units)>resource.capacity then return jsonb_build_object('available',false,'reason','resource_unavailable');end if;
  end loop;
  return jsonb_build_object('available',true,'reason',null,'starts_at',p_start,'ends_at',end_at,'duration_minutes',duration,'time_zone',t.service_timezone,
    'owner_user_id',selected_owner,'provider_id',selected_provider,'available_professionals',available_count,'booking_mode',t.booking_mode,'capacity_rule',s.capacity_rule,
    'capacity_limit',limit_value,'occupied',occupied,'remaining_capacity',case when available_count>0 then
      case when limit_value is null then free_slots else least(limit_value-occupied,free_slots) end
      when limit_value is null then null else limit_value-occupied end,
    'party_size',party,'space_id',chosen_space,'space_name',space_name,'space_sector',space_sector,'space_capacity',space_capacity,
    'space_occupied',space_occupied,'space_remaining_capacity',case when chosen_space is null then null else space_capacity-space_occupied end,
    'service_revision',t.service_revision,'coverage_verified',true,'destination_calendar_id',destination,'service_publication_mode',t.service_publication_mode,'requires_confirmation',t.requires_confirmation);
end $$;

create or replace function public.fn_calendar_service_check(p_org uuid,p_type uuid,p_start timestamptz,p_owner uuid default null,p_ignore uuid default null,p_now timestamptz default now(),p_space uuid default null,p_party integer default null)
returns jsonb language sql stable security definer set search_path=public as $$
  select public.fn_calendar_service_check(p_org,p_type,p_start,p_owner,p_ignore,p_now,p_space,p_party,null);
$$;

create or replace function public.fn_calendar_service_preview(p_org uuid,p_type uuid,p_starts jsonb,p_owner uuid,p_now timestamptz,p_space uuid,p_party integer,p_provider uuid)
returns jsonb language plpgsql stable security definer set search_path=public as $$
declare item jsonb;result jsonb:='[]';
begin
  if auth.uid() is not null and not public.fn_role_at_least(p_org,'viewer') then raise exception 'service_forbidden' using errcode='42501';end if;
  if auth.uid() is null and current_setting('role',true)='authenticated' then raise exception 'service_forbidden' using errcode='42501';end if;
  if jsonb_typeof(p_starts)<>'array' or jsonb_array_length(p_starts)>500 then raise exception 'service_preview_invalid' using errcode='22023';end if;
  for item in select value from jsonb_array_elements(p_starts) loop
    result:=result||jsonb_build_array(public.fn_calendar_service_check(p_org,p_type,(item#>>'{}')::timestamptz,p_owner,null,p_now,p_space,p_party,p_provider)||jsonb_build_object('starts_at',item#>>'{}'));
  end loop;
  return result;
end $$;

create or replace function public.fn_calendar_service_preview(p_org uuid,p_type uuid,p_starts jsonb,p_owner uuid default null,p_now timestamptz default now(),p_space uuid default null,p_party integer default null)
returns jsonb language plpgsql stable security definer set search_path=public as $$
begin
  return public.fn_calendar_service_preview(p_org,p_type,p_starts,p_owner,p_now,p_space,p_party,null);
end $$;

create or replace function public.fn_calendar_service_occurrence(p_org uuid,p_type uuid,p_check jsonb)
returns uuid language plpgsql security definer set search_path=public as $$
declare result uuid;assignment uuid;assignment_kind text;item record;
begin
  assignment_kind:=case when p_check->>'booking_mode'='individual' then case when p_check->>'provider_id' is null then 'user' else 'provider' end else 'collective' end;
  assignment:=case when p_check->>'booking_mode'='individual' then coalesce((p_check->>'provider_id')::uuid,(p_check->>'owner_user_id')::uuid) else '00000000-0000-0000-0000-000000000000'::uuid end;
  insert into public.calendar_service_occurrences(organization_id,event_type_id,starts_at,ends_at,booking_mode,allocation_kind,allocation_key)
    values(p_org,p_type,(p_check->>'starts_at')::timestamptz,(p_check->>'ends_at')::timestamptz,p_check->>'booking_mode',assignment_kind,assignment)
    on conflict(organization_id,event_type_id,starts_at,ends_at,allocation_kind,allocation_key) do update set allocation_key=excluded.allocation_key returning id into result;
  -- Lugar não entra em ocorrência: a ocupação dele é por reserva (pessoas), não por unidades da turma.
  for item in select sr.resource_id,sr.units from public.calendar_service_resources sr
    join public.calendar_resources r on r.organization_id=sr.organization_id and r.id=sr.resource_id
    where sr.organization_id=p_org and sr.event_type_id=p_type and r.kind='resource' order by sr.resource_id loop
    insert into public.calendar_service_occurrence_resources(organization_id,occurrence_id,resource_id,units) values(p_org,result,item.resource_id,item.units)
      on conflict(organization_id,occurrence_id,resource_id) do update set units=greatest(calendar_service_occurrence_resources.units,excluded.units);
  end loop;
  return result;
end $$;

create or replace function public.fn_calendar_service_sources_to_refresh(p_org uuid,p_type uuid,p_owner uuid,p_provider uuid)
returns jsonb language sql stable security definer set search_path=public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id',id) order by id),'[]'::jsonb) from (
    select distinct k.id from public.calendar_connection_calendars k
      join public.calendar_connections c on c.organization_id=k.organization_id and c.id=k.connection_id
      join public.user_organizations m on m.organization_id=c.organization_id and m.user_id=c.user_id and m.revoked_at is null
      join public.calendar_event_types t on t.organization_id=k.organization_id and t.id=p_type
      where k.organization_id=p_org and c.provider='google_calendar' and (
        k.id=t.destination_calendar_id or
        exists(select 1 from public.calendar_service_calendar_sources s where s.organization_id=p_org and s.event_type_id=p_type and s.calendar_id=k.id) or
        (p_provider is null and k.counts_for_conflicts and exists(select 1 from public.calendar_service_professionals s where s.organization_id=p_org and s.event_type_id=p_type
          and s.user_id=c.user_id and (p_owner is null or s.user_id=p_owner))) or
        (k.counts_for_conflicts and k.provider_id is not null and (p_provider is null or k.provider_id=p_provider) and p_owner is null
          and coalesce((select o.settings#>>'{scheduling,providers_enabled}'='true' and o.settings#>>'{scheduling,providers_google_enabled}'='true' from public.organizations o where o.id=p_org),false)
          and exists(select 1 from public.calendar_service_professionals s where s.organization_id=p_org and s.event_type_id=p_type and s.provider_id=k.provider_id)))
  ) x;
$$;

create or replace function public.fn_calendar_service_sources_to_refresh(p_org uuid,p_type uuid,p_owner uuid default null)
returns jsonb language sql stable security definer set search_path=public as $$
  select public.fn_calendar_service_sources_to_refresh(p_org,p_type,p_owner,null);
$$;

create or replace function public.fn_calendar_service_book(p_org uuid,p_actor jsonb,p_input jsonb,p_execution jsonb default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare t public.calendar_event_types;a public.calendar_appointments;fact jsonb;occurrence uuid;contact uuid:=(p_input->>'contact_id')::uuid;
  type_id uuid:=(p_input->>'event_type_id')::uuid;start_at timestamptz:=(p_input->>'starts_at')::timestamptz;provider_id uuid:=(p_input->>'provider_id')::uuid;
  participant text;participant_name text:=nullif(trim(p_input->>'participant_name'),'');command_key text:=p_input->>'operation_key';
  req uuid[];team uuid[]:='{}';occ_team uuid[];open_row uuid;resp uuid;infl_start timestamptz;infl_end timestamptz;
begin
  perform public.fn_calendar_service_assert_actor(p_org,p_actor,'agent');
  if p_input->>'owner_user_id' is not null and provider_id is not null then raise exception 'service_professional_invalid' using errcode='22023';end if;
  -- RESPONSÁVEIS ADICIONAIS: forma e teto. Membro, principal e disponibilidade vêm mais abaixo, depois da ocupação.
  if p_input?'responsible_user_ids' and jsonb_typeof(p_input->'responsible_user_ids')<>'null' then
    if jsonb_typeof(p_input->'responsible_user_ids')<>'array' then raise exception 'appointment_responsibles_invalid' using errcode='22023';end if;
    if jsonb_array_length(p_input->'responsible_user_ids')>9 then raise exception 'appointment_responsibles_limit' using errcode='22023';end if;
    req:=(select coalesce(array_agg(distinct u.v::uuid order by u.v::uuid),'{}'::uuid[]) from jsonb_array_elements_text(p_input->'responsible_user_ids') u(v));
    if cardinality(req)<>jsonb_array_length(p_input->'responsible_user_ids') then raise exception 'appointment_responsibles_invalid' using errcode='22023';end if;
  end if;
  if contact is null or command_key is null or length(command_key)>500 or not exists(select 1 from public.contacts where organization_id=p_org and id=contact and not is_anonymized)
    then raise exception 'service_contact_not_found' using errcode='P0002';end if;
  perform public.fn_service_lock(p_org,contact);
  perform public.fn_calendar_service_lock(p_org);
  -- Anonimização pode ter aguardado a mesma trava enquanto o pedido esperava.
  if not exists(select 1 from public.contacts where organization_id=p_org and id=contact and not is_anonymized)
    then raise exception 'service_contact_not_found' using errcode='P0002';end if;
  if p_input->>'conversation_id' is not null and not exists(select 1 from public.conversations where organization_id=p_org
    and id=(p_input->>'conversation_id')::uuid and contact_id=contact and not is_group)
    then raise exception 'service_conversation_not_found' using errcode='P0002';end if;
  if p_actor->>'type'='ai_agent' and (p_actor->>'api_token_id' is null or p_actor->>'native_job' is not null or p_execution is not null)
    and (not public.fn_calendar_service_execution_current(p_org,contact,p_execution)
      or (p_actor->>'native_job' is not null and p_execution->'job'->>'id' is distinct from p_actor->>'native_job'))
    then raise exception 'service_execution_stale' using errcode='42501';end if;
  participant:=contact::text||':'||coalesce(lower(regexp_replace(participant_name,'\s+',' ','g')),'primary');
  -- Retry de comando também confere o conteúdo; não devolve uma operação alheia.
  select * into a from public.calendar_appointments where organization_id=p_org and service_operation_key=command_key;
  if found then
    if a.service_operation_request is distinct from jsonb_build_object('event_type_id',type_id,'contact_id',contact,'starts_at',start_at,'participant_key',participant)
      ||jsonb_strip_nulls(jsonb_build_object('provider_id',provider_id,'space_id',(p_input->>'space_id')::uuid,'party_size',nullif(coalesce((p_input->>'party_size')::integer,1),1)))
      then raise exception 'service_idempotency_conflict' using errcode='PT409';end if;
    if req is not null and req<>public.fn_appointment_responsible_ids(p_org,a.id)
      then raise exception 'service_idempotency_conflict' using errcode='PT409';end if;
    return to_jsonb(a)||jsonb_build_object('deduplicated',true,'responsible_user_ids',to_jsonb(public.fn_appointment_responsible_ids(p_org,a.id)));
  end if;
  select * into t from public.calendar_event_types where organization_id=p_org and id=type_id;
  if not found then raise exception 'service_not_found' using errcode='P0002';end if;
  -- A pessoa já reservada é encontrada antes de consumir vaga ou exigir outro profissional.
  select * into a from public.calendar_appointments where organization_id=p_org and event_type_id=type_id and starts_at=start_at
    and participant_key=participant and status in ('pending','confirmed');
  if found then
    if provider_id is not null and a.provider_id is distinct from provider_id then raise exception 'service_idempotency_conflict' using errcode='PT409';end if;
    return to_jsonb(a)||jsonb_build_object('deduplicated',true,'responsible_user_ids',to_jsonb(public.fn_appointment_responsible_ids(p_org,a.id)));end if;
  if p_input?'expected_revision' and t.service_revision is distinct from (p_input->>'expected_revision')::bigint then raise exception 'service_stale' using errcode='PT409';end if;
  fact:=public.fn_calendar_service_check(p_org,type_id,start_at,(p_input->>'owner_user_id')::uuid,null,now(),
    (p_input->>'space_id')::uuid,(p_input->>'party_size')::integer,provider_id);
  if not coalesce((fact->>'available')::boolean,false) then raise exception '%',fact->>'reason' using errcode='PT409';end if;
  if p_actor->>'type'='user' and fact->>'owner_user_id' is not null and fact->>'owner_user_id' is distinct from p_actor->>'id'
    and not exists(select 1 from public.user_organizations where organization_id=p_org and user_id=(p_actor->>'id')::uuid
      and revoked_at is null and role in ('manager','admin')) and not public.fn_colegas_podem_mexer_na_agenda(p_org)
    then raise exception 'appointment_do_colega' using errcode='42501';end if;
  occurrence:=public.fn_calendar_service_occurrence(p_org,type_id,fact);
  -- EQUIPE DA SESSÃO: quem abre a ocorrência define a equipe; quem entra depois herda e não pode trazer outra.
  infl_start:=start_at-make_interval(mins=>t.buffer_before_minutes);
  infl_end:=(fact->>'ends_at')::timestamptz+make_interval(mins=>t.buffer_after_minutes);
  select a2.id into open_row from public.calendar_appointments a2 where a2.organization_id=p_org and a2.service_occurrence_id=occurrence
    and a2.status in ('pending','confirmed') order by a2.created_at limit 1;
  if found then
    occ_team:=public.fn_appointment_responsible_ids(p_org,open_row);
    if req is not null and req<>occ_team then raise exception 'service_team_conflict' using errcode='PT409';end if;
    team:=occ_team;   -- herança: nenhuma checagem de disponibilidade, a equipe já está ocupando este horário
  else
    team:=coalesce(req,'{}'::uuid[]);
    -- Os adicionais seguem a mesma chave do principal, com a mesma régua de papel do ator.
    if p_actor->>'type'='user' and exists(select 1 from unnest(team) u where u is distinct from (p_actor->>'id')::uuid)
      and not exists(select 1 from public.user_organizations where organization_id=p_org and user_id=(p_actor->>'id')::uuid
        and revoked_at is null and role in ('manager','admin')) and not public.fn_colegas_podem_mexer_na_agenda(p_org)
      then raise exception 'appointment_do_colega' using errcode='42501';end if;
    foreach resp in array team loop
      if resp=(fact->>'owner_user_id')::uuid then raise exception 'appointment_responsibles_invalid' using errcode='22023';end if;
      if not exists(select 1 from public.user_organizations m where m.organization_id=p_org and m.user_id=resp and m.revoked_at is null)
        then raise exception 'appointment_responsibles_invalid' using errcode='22023';end if;
      if not public.fn_calendar_service_person_available(p_org,resp,infl_start,infl_end,null,type_id)
        then raise exception 'responsible_unavailable' using errcode='PT409',detail=resp::text;end if;
    end loop;
  end if;
  insert into public.calendar_appointments(organization_id,event_type_id,title,starts_at,ends_at,time_zone,status,owner_user_id,provider_id,contact_id,conversation_id,
    description,notes,location_kind,location_details,guest_email,meeting_delivery,created_by_kind,created_by_user_id,source,service_occurrence_id,participant_key,participant_name,
    service_booking_mode,service_capacity_rule,service_capacity_limit,service_rule_revision,service_destination_calendar_id,service_publication_mode,service_requires_confirmation,service_operation_key,service_operation_request,
    service_space_id,service_party_size)
    values(p_org,type_id,coalesce(nullif(p_input->>'title',''),t.name||case when participant_name is null then '' else ' · '||participant_name end),start_at,(fact->>'ends_at')::timestamptz,t.service_timezone,
      case when t.requires_confirmation or (auth.uid() is null and p_input->>'segurar_pendente'='true') then 'pending' else 'confirmed' end,(fact->>'owner_user_id')::uuid,(fact->>'provider_id')::uuid,contact,(p_input->>'conversation_id')::uuid,
      nullif(trim(p_input->>'description'),''),nullif(p_input->>'notes',''),t.location_kind,
      case when p_input?'location_details' then nullif(trim(p_input->>'location_details'),'') else t.location_details end,
      nullif(trim(p_input->>'guest_email'),''),coalesce(p_input->'meeting_delivery',jsonb_build_object('state','none')),
      case when p_actor->>'type'='user' then 'user' when p_actor->>'type'='ai_agent' then 'ai' else 'system' end,
      case when p_actor->>'type'='user' then (p_actor->>'id')::uuid else null end,
      case when p_actor->>'type'='user' then 'ui' else 'mcp' end,occurrence,participant,participant_name,
      t.booking_mode,fact->>'capacity_rule',(fact->>'capacity_limit')::integer,t.service_revision,(fact->>'destination_calendar_id')::uuid,t.service_publication_mode,t.requires_confirmation,command_key,
      jsonb_build_object('event_type_id',type_id,'contact_id',contact,'starts_at',start_at,'participant_key',participant)
      ||jsonb_strip_nulls(jsonb_build_object('provider_id',provider_id,'space_id',(p_input->>'space_id')::uuid,'party_size',nullif(coalesce((p_input->>'party_size')::integer,1),1))),
      (fact->>'space_id')::uuid,coalesce((fact->>'party_size')::integer,1))
    returning * into a;
  foreach resp in array team loop
    insert into public.calendar_appointment_responsibles(organization_id,appointment_id,user_id) values(p_org,a.id,resp);
  end loop;
  return to_jsonb(a)||jsonb_build_object('deduplicated',false,'service_facts',fact,'responsible_user_ids',to_jsonb(team));
end $$;

create or replace function public.fn_calendar_service_appointment_guard()
returns trigger language plpgsql security definer set search_path=public as $$
declare fact jsonb;checked boolean;type_row public.calendar_event_types;
begin
  if tg_op='DELETE' then return old;end if;
  if tg_op='INSERT' and new.service_occurrence_id is null and not new.service_block
    and exists(select 1 from public.calendar_event_types where organization_id=new.organization_id and id=new.event_type_id and service_enabled)
    then raise exception 'service_writer_required' using errcode='42501';end if;
  if tg_op='INSERT' and auth.uid() is not null and (new.service_block or (new.service_occurrence_id is null and (new.service_destination_calendar_id is not null or new.service_publication_mode is not null)))
    then raise exception 'service_writer_required' using errcode='42501';end if;
  if tg_op='UPDATE' and auth.uid() is not null and row(new.participant_key,new.participant_name,new.service_destination_calendar_id,new.service_publication_mode,new.service_requires_confirmation,new.service_operation_key,new.service_operation_request,new.service_block,new.service_space_id,new.service_party_size)
    is distinct from row(old.participant_key,old.participant_name,old.service_destination_calendar_id,old.service_publication_mode,old.service_requires_confirmation,old.service_operation_key,old.service_operation_request,old.service_block,old.service_space_id,old.service_party_size)
    then raise exception 'service_writer_required' using errcode='42501';end if;
  if tg_op='UPDATE' and auth.uid() is not null and ((old.service_occurrence_id is null and new.service_occurrence_id is not null)
    or (old.service_occurrence_id is not null and row(new.contact_id,new.event_type_id) is distinct from row(old.contact_id,old.event_type_id))
    or (row(new.starts_at,new.ends_at,new.owner_user_id,new.provider_id,new.service_occurrence_id) is not distinct from row(old.starts_at,old.ends_at,old.owner_user_id,old.provider_id,old.service_occurrence_id)
      and row(new.service_booking_mode,new.service_capacity_rule,new.service_capacity_limit,new.service_rule_revision) is distinct from row(old.service_booking_mode,old.service_capacity_rule,old.service_capacity_limit,old.service_rule_revision)))
    then raise exception 'service_writer_required' using errcode='42501';end if;
  if tg_op='UPDATE' and row(new.starts_at,new.ends_at,new.owner_user_id,new.provider_id,new.status,new.service_occurrence_id,new.contact_id,new.event_type_id,new.service_destination_calendar_id,new.service_space_id,new.service_party_size)
    is not distinct from row(old.starts_at,old.ends_at,old.owner_user_id,old.provider_id,old.status,old.service_occurrence_id,old.contact_id,old.event_type_id,old.service_destination_calendar_id,old.service_space_id,old.service_party_size) then return new;end if;
  if tg_op='INSERT' and new.service_occurrence_id is not null and new.contact_id is not null then perform public.fn_service_lock(new.organization_id,new.contact_id);end if;
  perform public.fn_calendar_service_lock(new.organization_id);
  if tg_op='INSERT' and new.service_occurrence_id is not null then
    if new.contact_id is null or new.service_operation_key is null or not exists(select 1 from public.contacts where organization_id=new.organization_id and id=new.contact_id and not is_anonymized)
      or new.status not in ('pending','confirmed') then raise exception 'service_creation_invalid' using errcode='22023';end if;
    if auth.uid() is not null then
      perform public.fn_calendar_service_assert_actor(new.organization_id,jsonb_build_object('type','user','id',auth.uid()),'agent');
      new.created_by_kind:='user';new.created_by_user_id:=auth.uid();new.source:='ui';
      new.meeting_delivery:=jsonb_build_object('state','none');
    end if;
    if new.conversation_id is not null and not exists(select 1 from public.conversations where organization_id=new.organization_id and id=new.conversation_id and contact_id=new.contact_id and not is_group)
      then raise exception 'service_conversation_not_found' using errcode='P0002';end if;
    new.participant_key:=new.contact_id::text||':'||coalesce(lower(regexp_replace(nullif(trim(new.participant_name),''),'\s+',' ','g')),'primary');
    -- O lugar e as pessoas entram no pedido: a mesma chave com outra mesa é conflito, não a reserva antiga devolvida.
    new.service_operation_request:=jsonb_build_object('event_type_id',new.event_type_id,'contact_id',new.contact_id,'starts_at',new.starts_at,'participant_key',new.participant_key)
       ||jsonb_strip_nulls(jsonb_build_object('provider_id',(new.service_operation_request->>'provider_id')::uuid,'space_id',new.service_space_id,'party_size',nullif(new.service_party_size,1)));
  end if;
  if new.status not in ('pending','confirmed') or new.service_block then return new;end if;
  checked:=new.service_occurrence_id is not null;
  if checked then
    if not exists(select 1 from public.calendar_service_occurrences o where o.organization_id=new.organization_id and o.id=new.service_occurrence_id
      and o.event_type_id=new.event_type_id and o.starts_at=new.starts_at and o.ends_at=new.ends_at)
      then raise exception 'service_occurrence_mismatch' using errcode='23503';end if;
    -- Confirmação não reabre uma reserva já ocupante; mudança de horário, de lugar, de pessoas ou reativação revalida.
    if tg_op='INSERT' or row(new.starts_at,new.ends_at,new.owner_user_id,new.provider_id,new.service_occurrence_id) is distinct from row(old.starts_at,old.ends_at,old.owner_user_id,old.provider_id,old.service_occurrence_id)
      or row(new.service_space_id,new.service_party_size) is distinct from row(old.service_space_id,old.service_party_size)
      or old.status not in ('pending','confirmed') then
      fact:=public.fn_calendar_service_check(new.organization_id,new.event_type_id,new.starts_at,new.owner_user_id,new.id,now(),new.service_space_id,new.service_party_size,new.provider_id);
      if not coalesce((fact->>'available')::boolean,false) then raise exception '%',fact->>'reason' using errcode='PT409';end if;
      if (fact->>'ends_at')::timestamptz is distinct from new.ends_at then raise exception 'service_duration_mismatch' using errcode='PT409';end if;
      new.service_booking_mode:=fact->>'booking_mode';new.service_capacity_rule:=fact->>'capacity_rule';
      new.service_capacity_limit:=(fact->>'capacity_limit')::integer;new.service_rule_revision:=(fact->>'service_revision')::bigint;
      new.service_space_id:=(fact->>'space_id')::uuid;new.service_party_size:=coalesce((fact->>'party_size')::integer,1);
       new.owner_user_id:=(fact->>'owner_user_id')::uuid;new.provider_id:=(fact->>'provider_id')::uuid;
       new.service_occurrence_id:=public.fn_calendar_service_occurrence(new.organization_id,new.event_type_id,fact);
      if tg_op='INSERT' then
        select * into type_row from public.calendar_event_types where organization_id=new.organization_id and id=new.event_type_id;
        new.service_destination_calendar_id:=(fact->>'destination_calendar_id')::uuid;
        new.service_publication_mode:=type_row.service_publication_mode;new.service_requires_confirmation:=type_row.requires_confirmation;
        new.status:=case when type_row.requires_confirmation or (auth.uid() is null and new.status='pending') then 'pending' else 'confirmed' end;
      end if;
    end if;
  end if;
  if (new.owner_user_id is not null or new.provider_id is not null) and exists(select 1 from public.calendar_appointments a where a.organization_id=new.organization_id and a.id<>new.id
    and ((new.owner_user_id is not null and a.owner_user_id=new.owner_user_id) or (new.provider_id is not null and a.provider_id=new.provider_id))
    and a.status in ('pending','confirmed') and a.starts_at<new.ends_at and a.ends_at>new.starts_at
    and not (new.service_occurrence_id is not null and a.service_occurrence_id=new.service_occurrence_id
      and new.service_booking_mode in ('collective_limited','collective_unlimited'))
    and (checked or a.service_occurrence_id is not null)) then raise exception 'professional_unavailable' using errcode='PT409';end if;
  return new;
end $$;

create or replace function public.fn_appointment_change_core(p_org uuid,p_id uuid,p_revision bigint,p_patch jsonb,p_remote boolean,p_base jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare a public.calendar_appointments; contact uuid; origin jsonb; event_id uuid; service_fact jsonb; service_occurrence uuid; service_owner uuid;service_provider uuid;
 service_confirmation_required boolean;service_next_status text;resp record;
begin
 if p_remote and (auth.uid() is not null or (p_patch-'starts_at'-'ends_at'-'time_zone'-'status'-'cancellation_reason')<>'{}'::jsonb or coalesce(p_patch->>'status','cancelled')<>'cancelled') then raise exception 'google_patch_forbidden' using errcode='42501';end if;
 if auth.uid() is not null and (not public.fn_role_at_least(p_org,'agent') or not public.fn_support_write_allowed(p_org)) then raise exception 'appointment_forbidden' using errcode='42501'; end if;
 if auth.uid() is not null and not public.fn_session_mfa_proven() then raise exception 'appointment_mfa_required' using errcode='42501';end if;
 -- O TÍTULO VAZIO É RECUSA, e não no-op silencioso (#3776). `title` é `not null`
 -- no banco, e quem manda "  " está pedindo para limpar o campo — limpar não tem
 -- destino nesta régua (o nome do tipo pode ter mudado desde a marcação). A
 -- recusa vem NOMEADA, antes de qualquer trava, para o chamador receber um erro
 -- que aponta o campo em vez de uma violação de constraint em inglês.
 if p_patch?'title' and btrim(coalesce(p_patch->>'title',''))='' then raise exception 'appointment_title_empty' using errcode='22023'; end if;
 -- A LISTA DA EQUIPE TEM A MESMA RÉGUA DA ROTA: teto de 20 e só membro ativo da
 -- organização (array não aceita FK; o nulo cai no `not exists`). Recusa nomeada,
 -- antes de qualquer trava, como o título.
 if p_patch?'team_guest_user_ids' then
  if jsonb_typeof(p_patch->'team_guest_user_ids')<>'array' then raise exception 'appointment_team_guests_invalid' using errcode='22023'; end if;
  if jsonb_array_length(p_patch->'team_guest_user_ids')>20 or exists(
    select 1 from jsonb_array_elements_text(p_patch->'team_guest_user_ids') g
    where not exists(select 1 from public.user_organizations m where m.organization_id=p_org and m.user_id::text=lower(g) and m.revoked_at is null))
  then raise exception 'appointment_team_guests_invalid' using errcode='22023'; end if;
 end if;
 -- RESPONSÁVEIS ADICIONAIS (F2 #3067): forma, teto e membro ativo. Recusa nomeada antes de qualquer trava.
 if p_patch?'responsible_user_ids' then
  if jsonb_typeof(p_patch->'responsible_user_ids')<>'array' then raise exception 'appointment_responsibles_invalid' using errcode='22023'; end if;
  if jsonb_array_length(p_patch->'responsible_user_ids')>9 then raise exception 'appointment_responsibles_limit' using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements_text(p_patch->'responsible_user_ids') g
       where g !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
     or (select count(distinct lower(g)) from jsonb_array_elements_text(p_patch->'responsible_user_ids') g)<>jsonb_array_length(p_patch->'responsible_user_ids')
     or exists(select 1 from jsonb_array_elements_text(p_patch->'responsible_user_ids') g
       where not exists(select 1 from public.user_organizations m where m.organization_id=p_org and m.user_id::text=lower(g) and m.revoked_at is null))
  then raise exception 'appointment_responsibles_invalid' using errcode='22023'; end if;
 end if;
 perform public.fn_calendar_service_lock(p_org);
 select contact_id into contact from public.calendar_appointments where organization_id=p_org and id=p_id;
 if not found then raise exception 'appointment_not_found' using errcode='P0002'; end if;
 if contact is not null then perform public.fn_service_lock(p_org,contact); end if;
 select * into a from public.calendar_appointments where organization_id=p_org and id=p_id for update;
 if a.contact_id is distinct from contact or a.revision is distinct from p_revision then raise exception 'appointment_stale' using errcode='PT409'; end if;
 -- A AGENDA DO COLEGA É UMA OPÇÃO DA ORGANIZAÇÃO (migration 0343, issue #978).
 if auth.uid() is not null and not public.fn_role_at_least(p_org,'manager')
    and not public.fn_colegas_podem_mexer_na_agenda(p_org)
    and a.owner_user_id is distinct from auth.uid()
    and not (a.service_occurrence_id is not null and a.owner_user_id is null and a.provider_id is null) then
  raise exception 'appointment_do_colega' using errcode='42501';
 end if;
 -- OS ADICIONAIS SEGUEM A MESMA CHAVE DO PRINCIPAL: cada adicional que não é quem pede ocupa a agenda
 -- de um colega. A lista enviada conta INTEIRA (não só os novos), como o principal de colega, que
 -- também não se mantém numa edição sem a chave. Sem sessão (agente, servidor) segue como está.
 if auth.uid() is not null and p_patch?'responsible_user_ids' and not public.fn_role_at_least(p_org,'manager')
    and not public.fn_colegas_podem_mexer_na_agenda(p_org)
    and exists(select 1 from jsonb_array_elements_text(p_patch->'responsible_user_ids') g where lower(g)<>auth.uid()::text) then
  raise exception 'appointment_do_colega' using errcode='42501';
 end if;
 if p_remote and a.status not in ('pending','confirmed') then raise exception 'google_outcome_protected' using errcode='PT409';end if;
 if a.status='cancelled' then raise exception 'appointment_cancelled' using errcode='22023'; end if;
 if contact is not null then origin:=jsonb_build_object('kind','command','observed',public.fn_service_observe_command(p_org,contact)); end if;
 -- A reserva de serviço usa a mesma transição nativa, com destino revalidado antes de soltar a origem.
 if a.service_occurrence_id is not null then
  perform public.fn_calendar_service_lock(p_org);
  if auth.uid() is null and p_patch?'_service_execution' and not p_remote
    and not public.fn_calendar_service_execution_current(p_org,contact,p_patch->'_service_execution')
    then raise exception 'service_execution_stale' using errcode='42501';end if;
  if p_patch?'starts_at' or p_patch?'owner_user_id' or p_patch?'provider_id' then
   service_owner:=case when p_patch?'owner_user_id' then (p_patch->>'owner_user_id')::uuid else a.owner_user_id end;
   service_provider:=case when p_patch?'provider_id' then (p_patch->>'provider_id')::uuid else a.provider_id end;
   service_fact:=public.fn_calendar_service_check(p_org,a.event_type_id,coalesce((p_patch->>'starts_at')::timestamptz,a.starts_at),service_owner,a.id,now(),a.service_space_id,a.service_party_size,service_provider);
   if not coalesce((service_fact->>'available')::boolean,false) then raise exception '%',service_fact->>'reason' using errcode='PT409';end if;
   -- O Google não pode trocar a duração da programação e receber um ACK
   -- para uma linha que o CRM normalizou silenciosamente para outra duração.
   if p_remote and p_patch?'ends_at' and (p_patch->>'ends_at')::timestamptz is distinct from (service_fact->>'ends_at')::timestamptz then
    raise exception 'service_remote_duration_conflict' using errcode='PT409';end if;
   service_occurrence:=public.fn_calendar_service_occurrence(p_org,a.event_type_id,service_fact);
  end if;
  service_confirmation_required:=coalesce((service_fact->>'requires_confirmation')::boolean,a.service_requires_confirmation,false);
  service_next_status:=coalesce(p_patch->>'status',a.status);
  if service_confirmation_required and a.status='pending' and p_patch->>'status'='confirmed' and auth.uid() is null then
   raise exception 'service_human_confirmation_required' using errcode='42501';end if;
  -- A aprovação da equipe vale para o horário aprovado. Outra data pela IA
  -- volta a pending; remarcação autenticada da equipe pode renovar a aprovação.
  if service_confirmation_required and service_occurrence is not null and service_next_status='confirmed' and auth.uid() is null then
   service_next_status:='pending';end if;
 end if;
 update public.calendar_appointments set
  google_base_projection=case when p_remote then p_base else google_base_projection end,
  starts_at=case when p_patch?'starts_at' then (p_patch->>'starts_at')::timestamptz else starts_at end,
  ends_at=case when service_occurrence is not null then (service_fact->>'ends_at')::timestamptz when p_patch?'ends_at' then (p_patch->>'ends_at')::timestamptz else ends_at end,
  time_zone=case when service_occurrence is not null then service_fact->>'time_zone' else coalesce(p_patch->>'time_zone',time_zone) end,
   owner_user_id=case when service_occurrence is not null then (service_fact->>'owner_user_id')::uuid when p_patch?'owner_user_id' then (p_patch->>'owner_user_id')::uuid else owner_user_id end,
   provider_id=case when service_occurrence is not null then (service_fact->>'provider_id')::uuid when p_patch?'provider_id' then (p_patch->>'provider_id')::uuid else provider_id end,
   service_occurrence_id=coalesce(service_occurrence,service_occurrence_id),
  service_capacity_rule=case when service_occurrence is not null then service_fact->>'capacity_rule' else service_capacity_rule end,
  service_capacity_limit=case when service_occurrence is not null then (service_fact->>'capacity_limit')::integer else service_capacity_limit end,
  service_rule_revision=case when service_occurrence is not null then (service_fact->>'service_revision')::bigint else service_rule_revision end,
  service_requires_confirmation=case when service_occurrence is not null then service_confirmation_required else service_requires_confirmation end,
  service_confirmed_by_user_id=case
   when service_confirmation_required and service_next_status='confirmed' and auth.uid() is not null and (p_patch?'status' or service_occurrence is not null) then auth.uid()
   when service_occurrence is not null then null else service_confirmed_by_user_id end,
  service_confirmed_at=case
   when service_confirmation_required and service_next_status='confirmed' and auth.uid() is not null and (p_patch?'status' or service_occurrence is not null) then clock_timestamp()
   when service_occurrence is not null then null else service_confirmed_at end,
  status=coalesce(service_next_status,p_patch->>'status',status),
  cancelled_at=case when p_patch->>'status'='cancelled' then now() else cancelled_at end,
  cancellation_reason=case when p_patch?'cancellation_reason' then p_patch->>'cancellation_reason' else cancellation_reason end,
  -- `btrim` porque o texto vem de fora e a coluna é `not null`: um título com
  -- espaços nas pontas é o mesmo título, e a grade o desenharia torto.
  title=case when p_patch?'title' then btrim(p_patch->>'title') else title end,
  notes=case when p_patch?'notes' then p_patch->>'notes' else notes end,
  guest_email=case when p_patch?'guest_email' then p_patch->>'guest_email' else guest_email end,
  team_guest_user_ids=case when p_patch?'team_guest_user_ids' then array(select jsonb_array_elements_text(p_patch->'team_guest_user_ids'))::uuid[] else team_guest_user_ids end,
  outcome_message_id=case when p_patch?'outcome_message_id' then (p_patch->>'outcome_message_id')::uuid else null end,
  confirmation_next_at=case when p_patch?'confirmation_next_at' then (p_patch->>'confirmation_next_at')::timestamptz else confirmation_next_at end
 where organization_id=p_org and id=p_id returning * into a;
 -- RESPONSÁVEIS: grava a lista nova (se veio) e revalida TODOS, no horário que a consulta tem agora.
 if p_patch?'responsible_user_ids' then
  delete from public.calendar_appointment_responsibles where organization_id=p_org and appointment_id=p_id;
  insert into public.calendar_appointment_responsibles(organization_id,appointment_id,user_id)
   select p_org,p_id,u.v::uuid from jsonb_array_elements_text(p_patch->'responsible_user_ids') u(v);
 end if;
 if exists(select 1 from public.calendar_appointment_responsibles r where r.organization_id=p_org and r.appointment_id=p_id and r.user_id=a.owner_user_id)
  then raise exception 'appointment_responsibles_invalid' using errcode='22023'; end if;
 if p_patch?'responsible_user_ids' or p_patch?'starts_at' or p_patch?'ends_at' then
  for resp in select r.user_id from public.calendar_appointment_responsibles r where r.organization_id=p_org and r.appointment_id=p_id loop
   if not public.fn_calendar_service_person_available(p_org,resp.user_id,a.starts_at,a.ends_at,a.id,a.event_type_id)
    then raise exception 'responsible_unavailable' using errcode='PT409',detail=resp.user_id::text; end if;
  end loop;
 end if;
 if p_patch?'confirmation_next_at' and (a.confirmation_next_at<=now() or a.confirmation_next_at>now()+interval '24 hours') then raise exception 'appointment_invalid_snooze' using errcode='22023'; end if;
 update public.followup_enrollments set status='cancelled',cancel_reason='O compromisso mudou. Revise o próximo passo.',completed_at=now(),next_eval_at=null,claimed_until=null
  where organization_id=p_org and appointment_id=p_id and appointment_revision<>a.revision and status in ('active','waiting_reply','paused_handoff','paused_manual');
 update public.agent_inbox_items set status='resolved',resolved_at=now()
  where organization_id=p_org and ref_kind='appointment' and ref_id=p_id and status='open'
   and (appointment_revision<>a.revision or a.status in ('completed','no_show','cancelled') or p_patch?'confirmation_next_at');
 if contact is not null and a.status='no_show' and a.outcome_recorded_at is not null and a.revision<>p_revision then
  insert into public.event_log(organization_id,event_type,entity_kind,entity_id,payload)
   values(p_org,'appointment.outcome_confirmed','appointment',p_id,
    jsonb_build_object('appointment_revision',a.revision,'service_origin',origin)) returning id into event_id;
 end if;
 return to_jsonb(a);
end; $$;

revoke all on function public.fn_calendar_service_person_available(uuid,uuid,timestamptz,timestamptz,uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_person_available(uuid,uuid,timestamptz,timestamptz,uuid,uuid,uuid) to service_role;
revoke all on function public.fn_calendar_service_busy_ranges(uuid,uuid,uuid,timestamptz,timestamptz,uuid) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_busy_ranges(uuid,uuid,uuid,timestamptz,timestamptz,uuid) to service_role;
revoke all on function public.fn_calendar_service_google_state(uuid,uuid,uuid,timestamptz,timestamptz,uuid) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_google_state(uuid,uuid,uuid,timestamptz,timestamptz,uuid) to service_role;
revoke all on function public.fn_calendar_service_check(uuid,uuid,timestamptz,uuid,uuid,timestamptz,uuid,integer,uuid) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_check(uuid,uuid,timestamptz,uuid,uuid,timestamptz,uuid,integer,uuid) to service_role;
revoke all on function public.fn_calendar_service_preview(uuid,uuid,jsonb,uuid,timestamptz,uuid,integer,uuid) from public,anon;
grant execute on function public.fn_calendar_service_preview(uuid,uuid,jsonb,uuid,timestamptz,uuid,integer,uuid) to authenticated,service_role;
revoke all on function public.fn_calendar_service_sources_to_refresh(uuid,uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_sources_to_refresh(uuid,uuid,uuid,uuid) to service_role;
revoke all on function public.fn_calendar_service_occurrence(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_occurrence(uuid,uuid,jsonb) to service_role;
revoke all on function public.fn_calendar_service_read(uuid,uuid) from public,anon;
grant execute on function public.fn_calendar_service_read(uuid,uuid) to authenticated,service_role;
revoke all on function public.fn_calendar_service_configure(uuid,jsonb,jsonb) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_configure(uuid,jsonb,jsonb) to service_role;
revoke all on function public.fn_calendar_service_book(uuid,jsonb,jsonb,jsonb) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_book(uuid,jsonb,jsonb,jsonb) to service_role;
notify pgrst,'reload schema';


-- A fila geral do Google também precisa enxergar reservas de providers.
drop index if exists public.calendar_appointments_pendente_no_google_idx;
create index if not exists calendar_appointments_pendente_no_google_idx
 on public.calendar_appointments(google_next_attempt_at)
 where needs_google_push and (owner_user_id is not null or provider_id is not null);

-- Uma ocorrência coletiva escolhe o profissional na primeira reserva; cada participante
-- posterior consulta a mesma ocorrência e herda essa atribuição.
create or replace function public.fn_calendar_service_book_group(p_org uuid,p_actor jsonb,p_input jsonb,p_execution jsonb default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare item jsonb;result jsonb:='[]';names text[]:='{}';canonical text;one jsonb;
begin
  if jsonb_typeof(p_input->'participants')<>'array' or jsonb_array_length(p_input->'participants') not between 1 and 20
    then raise exception 'service_participants_invalid' using errcode='22023';end if;
  for item in select value from jsonb_array_elements(p_input->'participants') loop
    canonical:=lower(regexp_replace(trim(item#>>'{}'),'\s+',' ','g'));
    if coalesce(length(canonical),0) not between 1 and 120 or canonical=any(names) then raise exception 'service_participants_invalid' using errcode='22023';end if;
    names:=array_append(names,canonical);
    -- Cada participante é UMA pessoa no lugar; o tamanho do grupo é a contagem deles.
    one:=public.fn_calendar_service_book(p_org,p_actor,(p_input-'participants'-'party_size')||jsonb_build_object('participant_name',item#>>'{}',
      'operation_key',(p_input->>'operation_key')||':'||md5(canonical)),p_execution);
    result:=result||jsonb_build_array(one);
  end loop;
  return result;
end $$;
revoke all on function public.fn_calendar_service_book_group(uuid,jsonb,jsonb,jsonb) from public,anon,authenticated;
grant execute on function public.fn_calendar_service_book_group(uuid,jsonb,jsonb,jsonb) to service_role;

-- ── Google e serviços: identidade de provider sem perder as guardas atuais ──
create or replace function public.fn_calendar_service_can_resolve(p_org uuid,p_id uuid)
returns boolean language sql stable security definer set search_path=public as $$
 select auth.uid() is not null and public.fn_role_at_least(p_org,'agent') and public.fn_support_write_allowed(p_org)
  and public.fn_session_mfa_proven() and exists(
   select 1 from public.calendar_appointments a
   left join public.calendar_connections link on link.organization_id=a.organization_id and link.id=a.google_connection_id
   left join public.calendar_connection_calendars k on k.organization_id=a.organization_id and k.id=a.service_destination_calendar_id
   left join public.calendar_connections dest on dest.organization_id=k.organization_id and dest.id=k.connection_id
   where a.organization_id=p_org and a.id=p_id and case
    when a.provider_id is not null then
     public.fn_role_at_least(p_org,'manager')
     and coalesce((select o.settings#>>'{scheduling,providers_enabled}'='true'
       and o.settings#>>'{scheduling,providers_google_enabled}'='true' from public.organizations o where o.id=p_org),false)
     and exists(select 1 from public.providers p where p.organization_id=p_org and p.id=a.provider_id and p.active)
    when a.service_occurrence_id is null and not a.service_block then a.owner_user_id=auth.uid()
    else a.service_publication_mode<>'none'
     and exists(select 1 from public.user_organizations m where m.organization_id=p_org and m.user_id=coalesce(link.user_id,dest.user_id) and m.revoked_at is null)
     and (public.fn_role_at_least(p_org,'manager') or auth.uid()=coalesce(link.user_id,dest.user_id)) end);
$$;
revoke all on function public.fn_calendar_service_can_resolve(uuid,uuid) from public,anon;
grant execute on function public.fn_calendar_service_can_resolve(uuid,uuid) to authenticated,service_role;

create or replace function public.fn_google_resolve(p_org uuid,p_id uuid,p_revision text,p_local_revision text,p_etag text,p_choice text)
returns void language plpgsql security definer set search_path=public as $$
declare a public.calendar_appointments; contact uuid;
begin
 if auth.uid() is null or not public.fn_role_at_least(p_org,'agent') or not public.fn_support_write_allowed(p_org) then raise exception 'google_resolution_forbidden' using errcode='42501';end if;
 if not public.fn_session_mfa_proven() then raise exception 'google_mfa_required' using errcode='42501';end if;
 perform public.fn_calendar_service_lock(p_org);
 select contact_id into contact from public.calendar_appointments where organization_id=p_org and id=p_id;
 if contact is not null then perform public.fn_service_lock(p_org,contact);end if;
 select * into a from public.calendar_appointments where organization_id=p_org and id=p_id for update;
 if not found or not public.fn_calendar_service_can_resolve(p_org,p_id) then raise exception 'google_resolution_forbidden' using errcode='42501';end if;
 if a.revision::text is distinct from p_revision or a.google_local_revision::text is distinct from p_local_revision
  or a.google_etag is distinct from p_etag then raise exception 'google_stale' using errcode='PT409';end if;
 if p_choice='retry' then
  if a.google_conflict is not null then raise exception 'google_conflict_requires_choice' using errcode='PT409';end if;
  update public.calendar_appointments set google_next_attempt_at=now() where organization_id=p_org and id=p_id;
 else
  if p_choice not in ('google','local','preserve_remote') or a.google_conflict is null then raise exception 'google_choice_invalid' using errcode='22023';end if;
  -- O trigger reconhece somente esta forma autenticada: o corpo da comparação
  -- e as revisões não mudam, actor_id é auth.uid(), não input do browser.
  update public.calendar_appointments set google_conflict=google_conflict||jsonb_build_object('resolution',jsonb_build_object('choice',p_choice,'actor_id',auth.uid())),google_next_attempt_at=now()
   where organization_id=p_org and id=p_id;
 end if;
end;$$;
revoke all on function public.fn_google_resolve(uuid,uuid,text,text,text,text) from public,anon;
grant execute on function public.fn_google_resolve(uuid,uuid,text,text,text,text) to authenticated;

create or replace function public.fn_google_projection_stamp()
returns trigger language plpgsql security definer set search_path=public as $$
declare changed boolean; inbound boolean; decision boolean; redacted boolean;
begin
 redacted:=new.contact_id is not null and exists(select 1 from public.contacts where organization_id=new.organization_id and id=new.contact_id and is_anonymized);
 if redacted then
  new.google_base_projection:=null;new.google_conflict:=null;new.google_pending_write:=null;new.google_claim_token:=null;new.google_claim_until:=null;new.google_etag:=null;new.guest_email:=null;
  if tg_op='UPDATE' then new.google_claim_epoch:=old.google_claim_epoch+1;new.google_local_revision:=old.google_local_revision;new.google_synced_local_revision:=old.google_local_revision;end if;
  return new;
 end if;
 if tg_op='INSERT' then
  new.google_local_revision:=1;new.google_synced_local_revision:=0;
  if auth.uid() is not null then
   new.google_base_projection:=null;new.google_etag:=null;new.google_pending_write:=null;new.google_conflict:=null;
   new.google_claim_token:=null;new.google_claim_epoch:=0;new.google_claim_until:=null;
   new.google_connection_id:=null;new.google_calendar_id:=null;new.google_event_id:=null;
  end if;
  return new;
 end if;
 decision:=public.fn_calendar_service_can_resolve(old.organization_id,old.id) and public.fn_role_at_least(new.organization_id,'agent') and public.fn_support_write_allowed(new.organization_id)
  and old.google_conflict is not null and new.google_conflict-'resolution'=old.google_conflict-'resolution'
  and new.google_conflict->'resolution'->>'actor_id'=auth.uid()::text
  and new.google_conflict->'resolution'->>'choice' in ('google','local','preserve_remote')
  and old.google_conflict->>'revision'=old.revision::text and old.google_conflict->>'local_revision'=old.google_local_revision::text
  and old.google_conflict->>'etag' is not distinct from old.google_etag;
 if auth.uid() is not null and (row(new.google_synced_at,new.google_sync_error) is distinct from row(old.google_synced_at,old.google_sync_error)
  or (new.google_next_attempt_at is distinct from old.google_next_attempt_at and not coalesce(public.fn_calendar_service_can_resolve(old.organization_id,old.id) and public.fn_role_at_least(new.organization_id,'agent') and public.fn_support_write_allowed(new.organization_id)
    and new.google_next_attempt_at<=clock_timestamp() and (old.google_conflict is null or decision),false))) then
  raise exception 'google_metadata_private' using errcode='42501';end if;
 if auth.uid() is not null and ((new.google_conflict is distinct from old.google_conflict and not coalesce(decision,false)) or row(new.google_base_projection,new.google_pending_write,new.google_claim_token,new.google_claim_epoch,new.google_claim_until,new.google_synced_local_revision,new.google_etag,new.google_connection_id,new.google_calendar_id,new.google_event_id)
  is distinct from row(old.google_base_projection,old.google_pending_write,old.google_claim_token,old.google_claim_epoch,old.google_claim_until,old.google_synced_local_revision,old.google_etag,old.google_connection_id,old.google_calendar_id,old.google_event_id)) then
  raise exception 'google_metadata_private' using errcode='42501';
 end if;
 -- O contato não é parte do payload; ainda assim, sua troca precisa disparar o reconcile do convidado.
 changed:=row(new.starts_at,new.ends_at,new.time_zone,new.status='cancelled',new.title,new.description,new.location_kind,new.location_details,new.guest_email,new.contact_id,new.team_guest_user_ids)
  is distinct from row(old.starts_at,old.ends_at,old.time_zone,old.status='cancelled',old.title,old.description,old.location_kind,old.location_details,old.guest_email,old.contact_id,old.team_guest_user_ids);
 -- Única entrada que modifica base e domínio juntos é o núcleo service-only.
 -- Não há GUC ou flag no body público que suprima revisão.
 inbound:=row(new.title,new.description,new.location_kind,new.location_details,new.guest_email,new.team_guest_user_ids) is not distinct from row(old.title,old.description,old.location_kind,old.location_details,old.guest_email,old.team_guest_user_ids) and auth.uid() is null and new.google_base_projection is distinct from old.google_base_projection
  and (new.google_base_projection->'shared'->>'starts_at')::timestamptz=new.starts_at
  and (new.google_base_projection->'shared'->>'ends_at')::timestamptz=new.ends_at
  and new.google_base_projection->'shared'->>'time_zone'=new.time_zone
  and (new.google_base_projection->'shared'->>'cancelled')::boolean=(new.status='cancelled');
 new.google_local_revision:=old.google_local_revision+case when changed and not coalesce(inbound,false) then 1 else 0 end;
 if changed then new.google_next_attempt_at:=now(); end if;
 return new;
end;$$;
revoke all on function public.fn_google_projection_stamp() from public,anon,authenticated;

create or replace function public.fn_google_appointment(p_org uuid,p_id uuid,p_action text,p_args jsonb default '{}')
returns jsonb language plpgsql security definer set search_path=public as $$
declare a public.calendar_appointments; c public.calendar_connection_calendars; conn public.calendar_connections;
 contact uuid; publication_owner uuid; publication_provider uuid; claim jsonb:=p_args->'claim'; result jsonb; b jsonb; changed boolean; remote jsonb;
begin
 perform public.fn_calendar_service_lock(p_org);
 select contact_id into contact from public.calendar_appointments where organization_id=p_org and id=p_id;
 if not found then raise exception 'appointment_not_found' using errcode='P0002';end if;
 if contact is not null then perform public.fn_service_lock(p_org,contact);end if;
 -- Seleção/reserva compartilham membership antes dos locks de calendário/appointment.
 select case when x.service_occurrence_id is null and not x.service_block then x.owner_user_id else coalesce(link.user_id,dest.user_id) end, x.provider_id into publication_owner,publication_provider
  from public.calendar_appointments x
  left join public.calendar_connections link on link.organization_id=x.organization_id and link.id=x.google_connection_id
  left join public.calendar_connection_calendars k on k.organization_id=x.organization_id and k.id=x.service_destination_calendar_id
  left join public.calendar_connections dest on dest.organization_id=k.organization_id and dest.id=k.connection_id
  where x.organization_id=p_org and x.id=p_id;
 if publication_owner is not null then
  perform 1 from public.user_organizations m where m.organization_id=p_org and m.user_id=publication_owner for update of m;
 end if;
 if publication_provider is not null then
  perform 1 from public.providers p where p.organization_id=p_org and p.id=publication_provider for update of p;
 end if;
 if p_args?'calendar_fence' then
  perform public.fn_google_calendar_fence(p_org,(p_args->'calendar_fence'->>'id')::uuid,p_args->'calendar_fence'->'claim',p_args->'calendar_fence'->'cursor');
 end if;
 select * into a from public.calendar_appointments where organization_id=p_org and id=p_id for update;
 if a.contact_id is distinct from contact then raise exception 'appointment_stale' using errcode='PT409';end if;
 if contact is not null and exists(select 1 from public.contacts where organization_id=p_org and id=contact and is_anonymized) then
  if p_action='claim' then return jsonb_build_object('terminal','redacted');end if;
  raise exception 'google_contact_redacted' using errcode='42501';end if;
 if (a.service_occurrence_id is not null or a.service_block) and a.service_publication_mode='none' and p_action='claim' then return jsonb_build_object('terminal','not_configured');end if;
 if publication_provider is null then
  if not exists(select 1 from public.user_organizations where organization_id=p_org and user_id=publication_owner and revoked_at is null) then
   raise exception 'google_owner_unavailable' using errcode='42501';end if;
 elsif not exists(select 1 from public.providers p join public.organizations o on o.id=p.organization_id
   where p.organization_id=p_org and p.id=publication_provider and p.active
    and o.settings#>>'{scheduling,providers_enabled}'='true'
    and o.settings#>>'{scheduling,providers_google_enabled}'='true') then
  raise exception 'google_owner_unavailable' using errcode='42501';
 end if;
 if p_action='claim' then
  if a.google_claim_until>clock_timestamp() then return null;end if;
  if a.google_event_id is not null then
   -- ESTADO TERMINAL (#4448): compromisso já publicado cuja agenda de destino o
   -- CRM marcou `available=false` não é reivindicado — nem para LER. Antes, o
   -- claim aceitava, o executor lia o Google, o `idle`/`commit` batia na guarda
   -- `not c.available` e o ciclo voltava a cada 15 min com a frase errada.
   -- `infinity` é o terminal: a fila (`google_next_attempt_at<=now()`) nunca
   -- reivindica de novo ENQUANTO a agenda estiver assim, e o gatilho
   -- `trg_google_agenda_disponivel_de_novo` devolve o compromisso à fila no
   -- instante em que a agenda volta. O erro gravado é o MOTIVO, não a frase de
   -- "o compromisso mudou" que o executor mascarava.
   --
   -- UMA ressalva, medida: compromisso com Meet PENDENTE volta no compasso do
   -- Meet — `fn_meet_stamp` (baseline:21928) reancora a tentativa com
   -- `least(google_next_attempt_at, meeting_next_attempt_at)`, e `least` não
   -- preserva `infinity`. Para ele o claim é recusado de novo a cada compasso do
   -- Meet, mas SEM leitura no Google e SEM escrever `error`: o estado terminal
   -- vale, o silêncio da fila é que não. O relato (#4448) é de compromissos
   -- encerrados, que não têm Meet pendente.
   select * into c from public.calendar_connection_calendars where organization_id=p_org and connection_id=a.google_connection_id and external_calendar_id=a.google_calendar_id;
   if c.id is not null and not c.available then
    update public.calendar_appointments set google_sync_error='A agenda de destino não aparece mais na conta Google. A sincronização volta sozinha se ela reaparecer; para adiantar, use "Atualizar lista e sincronização" nas configurações da agenda.',google_next_attempt_at='infinity'::timestamptz where organization_id=p_org and id=p_id;
    return jsonb_build_object('terminal','calendar_unavailable');end if;
  end if;
  if a.google_event_id is null and a.status<>'cancelled' then
   select k.* into c from public.calendar_connection_calendars k join public.calendar_connections x on x.id=k.connection_id and x.organization_id=k.organization_id
    where k.organization_id=p_org and case when publication_provider is not null then
      k.provider_id=publication_provider and (not (a.service_occurrence_id is not null or a.service_block) or k.id=a.service_destination_calendar_id)
     else x.user_id=publication_owner and case when (a.service_occurrence_id is not null or a.service_block) then k.id=a.service_destination_calendar_id else k.is_destination end end;
    if not found or (select count(*) from public.calendar_connection_calendars k join public.calendar_connections x on x.id=k.connection_id and x.organization_id=k.organization_id where k.organization_id=p_org and case when publication_provider is not null then
       k.provider_id=publication_provider and (not (a.service_occurrence_id is not null or a.service_block) or k.id=a.service_destination_calendar_id)
      else x.user_id=publication_owner and case when (a.service_occurrence_id is not null or a.service_block) then k.id=a.service_destination_calendar_id else k.is_destination end end)<>1 then
     update public.calendar_appointments
        set google_sync_error=case when publication_provider is not null
          then 'Ligue este profissional a uma agenda do Google nas configurações.'
          else 'Escolha uma agenda de destino nas configurações.' end,
            google_next_attempt_at=now()+interval '15 minutes'
      where organization_id=p_org and id=p_id;
     return null;
    end if;
   if not c.available or c.access_role not in ('owner','writer') then
    update public.calendar_appointments set google_sync_error='A agenda de destino não permite publicação. Confira o acesso nas configurações.',google_next_attempt_at=now()+interval '15 minutes' where organization_id=p_org and id=p_id;return null;end if;
   update public.calendar_appointments set google_connection_id=c.connection_id,google_calendar_id=c.external_calendar_id,
    google_event_id='deskcommapp'||replace(id::text,'-',''),google_pending_write='{"reservation":true}'::jsonb where organization_id=p_org and id=p_id returning * into a;
  end if;
  update public.calendar_appointments set google_claim_token=gen_random_uuid(),google_claim_epoch=google_claim_epoch+1,
   google_claim_until=clock_timestamp()+interval '90 seconds' where organization_id=p_org and id=p_id returning * into a;
 else
  if a.google_claim_token is distinct from (claim->>'token')::uuid or a.google_claim_epoch::text is distinct from claim->>'epoch'
   or a.google_claim_until is null or a.google_claim_until<=clock_timestamp() then raise exception 'google_stale' using errcode='PT409';end if;
  if p_action='renew' then
   if a.revision::text is distinct from p_args->>'revision' or a.google_local_revision::text is distinct from p_args->>'local_revision' then raise exception 'google_stale' using errcode='PT409';end if;
   if not exists(select 1 from public.calendar_connections x join public.calendar_connection_calendars k on k.organization_id=x.organization_id and k.connection_id=x.id
    where x.organization_id=p_org and x.id=a.google_connection_id
    and ((publication_provider is null and x.user_id=publication_owner) or (publication_provider is not null and k.provider_id=publication_provider))
    and x.status='healthy' and k.external_calendar_id=a.google_calendar_id and k.available and k.access_role in ('writer','owner')) then raise exception 'google_connection_unavailable' using errcode='42501';end if;
   update public.calendar_appointments set google_claim_until=clock_timestamp()+interval '90 seconds' where organization_id=p_org and id=p_id returning * into a;
  elsif p_action='release' then
   update public.calendar_appointments set google_claim_token=null,google_claim_until=null where organization_id=p_org and id=p_id;return 'true';
  else
   if a.revision::text is distinct from p_args->>'revision' or a.google_local_revision::text is distinct from p_args->>'local_revision'
    or a.google_event_id is distinct from p_args->>'event_id' or a.google_connection_id::text is distinct from p_args->>'connection_id'
    or a.google_calendar_id is distinct from p_args->>'calendar_id' then raise exception 'google_stale' using errcode='PT409';end if;
   if p_action='error' then
    update public.calendar_appointments set google_sync_error=left(p_args->>'message',200),google_next_attempt_at=now()+interval '15 minutes',
     meeting_state=case when meeting_state='pending' and meeting_attempts>=19 then 'failed' else meeting_state end,
     meeting_last_error=case when meeting_state='pending' then 'unknown' else meeting_last_error end,
     meeting_attempts=meeting_attempts+case when meeting_state='pending' then 1 else 0 end,
     meeting_next_attempt_at=case when meeting_state='pending' then now()+make_interval(secs=>least(900,15*power(2,least(meeting_attempts,6)))::double precision+floor(random()*5)) else meeting_next_attempt_at end
     where organization_id=p_org and id=p_id;return 'true';end if;
   if a.google_event_id is not null then
    select * into conn from public.calendar_connections x where x.organization_id=p_org and x.id=a.google_connection_id
     and (publication_provider is not null or x.user_id=publication_owner);
    select * into c from public.calendar_connection_calendars where organization_id=p_org and connection_id=a.google_connection_id and external_calendar_id=a.google_calendar_id;
    if conn.id is null or conn.status<>'healthy' or c.id is null or not c.available
      or (publication_provider is not null and c.provider_id is distinct from publication_provider) then raise exception 'google_connection_unavailable' using errcode='42501';end if;
   end if;
   if p_action='meet' then
    perform public.fn_meet_observe(p_org,p_id,p_args);
    select * into a from public.calendar_appointments where organization_id=p_org and id=p_id;
   elsif p_action='prepare' then
    if c.access_role not in ('owner','writer') or (a.google_pending_write is not null and a.google_pending_write<>'{"reservation":true}'::jsonb) or a.google_conflict is not null then raise exception 'google_write_unavailable' using errcode='PT409';end if;
    if p_args->'operation'?'conference_request_id' and (a.meeting_request_id is distinct from (p_args->'operation'->>'conference_request_id')::uuid or a.meeting_state<>'pending' or a.meeting_received_at is not null or a.status='cancelled') then raise exception 'meet_stale' using errcode='PT409';end if;
    update public.calendar_appointments set meeting_requested_at=case when p_args->'operation'?'conference_request_id' then coalesce(meeting_requested_at,now()) else meeting_requested_at end,google_pending_write=p_args->'operation' where organization_id=p_org and id=p_id;return 'true';
   elsif p_action='idle' then
   -- idle = convergente sem nada a fazer e sem falha nesta rodada: erro
   -- guardado aqui e de rodada passada e nao pode sobreviver (#2467).
    update public.calendar_appointments set google_sync_error=null,google_next_attempt_at=now()+interval '15 minutes' where organization_id=p_org and id=p_id;return 'true';
   elsif p_action='commit' then
    result:=p_args->'result'; b:=result->'base';remote:=result->'remote';
    if result?'operation_id' and a.google_pending_write->>'operation_id' is distinct from result->>'operation_id' then raise exception 'google_stale' using errcode='PT409';end if;
    if result?'apply_remote' then
     if a.status not in ('pending','confirmed') then raise exception 'google_outcome_protected' using errcode='PT409';end if;
     if a.service_occurrence_id is null and not a.service_block and not coalesce((remote->>'cancelled')::boolean,false) and exists(select 1 from public.calendar_appointments other
      where other.organization_id=p_org and ((a.provider_id is null and other.owner_user_id=a.owner_user_id) or (a.provider_id is not null and other.provider_id=a.provider_id))
      and other.id<>a.id and other.status in ('pending','confirmed')
      and other.starts_at<(remote->>'ends_at')::timestamptz and other.ends_at>(remote->>'starts_at')::timestamptz) then
      return jsonb_build_object('overlap',true);end if;
     changed:=row(a.starts_at,a.ends_at,a.time_zone,a.status='cancelled') is distinct from row((remote->>'starts_at')::timestamptz,(remote->>'ends_at')::timestamptz,remote->>'time_zone',(remote->>'cancelled')::boolean);
     -- Um evento de bloqueio é projeção do bloqueio local: uma edição remota
     -- não o retira nem muda seu alcance sem a ação explícita do operador.
     if a.service_block and changed then return jsonb_build_object('overlap',true);end if;
     begin
      perform public.fn_appointment_change_core(p_org,p_id,a.revision,
       case when (remote->>'cancelled')::boolean then '{"status":"cancelled","cancellation_reason":"Cancelado no Google"}'::jsonb
       else jsonb_build_object('starts_at',remote->>'starts_at','ends_at',remote->>'ends_at','time_zone',remote->>'time_zone') end,true,b);
     exception when sqlstate 'PT409' then
      -- A subtransação desfaz atribuições novas. A reserva original continua
      -- íntegra e o executor persiste o conflito; autoridade/lease não são ocultados.
      return jsonb_build_object('overlap',true);
     end;
     if changed then
      insert into public.crm_lead_activities(organization_id,lead_id,contact_id,type,source_module,source_id,actor_kind,reason,payload)
       select p_org,l.lead_id,a.contact_id,case when (remote->>'cancelled')::boolean then 'appointment_cancelled' else 'appointment_rescheduled' end,
        'agenda',p_id,'system',case when (remote->>'cancelled')::boolean then 'Cancelado no Google' else 'Remarcado no Google' end,jsonb_build_object('origin','google','appointment_id',p_id,'resolution_actor_id',a.google_conflict->'resolution'->>'actor_id')
       from public.crm_lead_links l where l.organization_id=p_org and l.target_id=p_id and l.target_kind='appointment' group by l.lead_id;
     end if;
    end if;
    update public.calendar_appointments set
     google_base_projection=case when result?'base' then b else google_base_projection end,
     google_etag=case when result?'etag' then result->>'etag' else google_etag end,
     google_conflict=case when result?'conflict' then nullif(result->'conflict','null'::jsonb) else google_conflict end,
     google_pending_write=case when coalesce((result->>'retry_creation')::boolean,false) and a.google_base_projection is null and a.google_pending_write->>'method'='POST'
      then '{"reservation":true}'::jsonb when coalesce((result->>'clear_pending')::boolean,false) then null else google_pending_write end,
     google_synced_local_revision=case when coalesce((result->>'ack')::boolean,false) then a.google_local_revision else google_synced_local_revision end,
     google_synced_at=case when coalesce((result->>'ack')::boolean,false) then now() else google_synced_at end,
     google_sync_error=null,google_next_attempt_at=now()+interval '5 minutes'
     where organization_id=p_org and id=p_id returning * into a;
   else raise exception 'google_action_invalid' using errcode='22023';end if;
  end if;
 end if;
 return to_jsonb(a)||jsonb_build_object('revision',a.revision::text,'google_local_revision',a.google_local_revision::text,
  'google_synced_local_revision',a.google_synced_local_revision::text,'meeting_allowed_types',(select allowed_conference_types from public.calendar_connection_calendars where organization_id=p_org and connection_id=a.google_connection_id and external_calendar_id=a.google_calendar_id),'claim',jsonb_build_object('token',a.google_claim_token,'epoch',a.google_claim_epoch::text,'lease_until',a.google_claim_until));
end;$$;
revoke all on function public.fn_google_appointment(uuid,uuid,text,jsonb) from public,anon,authenticated;
grant execute on function public.fn_google_appointment(uuid,uuid,text,jsonb) to service_role;

create or replace view public.calendar_service_google_push_queue with (security_invoker=true) as
 select a.id,a.organization_id,
  case when a.service_occurrence_id is null and not a.service_block then a.owner_user_id else coalesce(link.user_id,dest.user_id) end owner_user_id,
  a.needs_google_push,a.google_event_id,a.google_conflict,a.google_next_attempt_at,
  a.status,a.ends_at,a.provider_id
 from public.calendar_appointments a
 left join public.calendar_connections link on link.organization_id=a.organization_id and link.id=a.google_connection_id
 left join public.calendar_connection_calendars k on k.organization_id=a.organization_id and k.id=a.service_destination_calendar_id
 left join public.calendar_connections dest on dest.organization_id=k.organization_id and dest.id=k.connection_id
 where ((a.service_occurrence_id is null and not a.service_block) or a.service_publication_mode<>'none')
  and not exists(select 1 from public.contacts c where c.organization_id=a.organization_id and c.id=a.contact_id and c.is_anonymized)
  and a.status in ('pending','confirmed','cancelled')
  and a.ends_at>now()-interval '1 day'
  and a.authority='local'
  and (a.provider_id is null or coalesce((select o.settings#>>'{scheduling,providers_enabled}'='true'
    and o.settings#>>'{scheduling,providers_google_enabled}'='true' from public.organizations o where o.id=a.organization_id),false));
revoke all on public.calendar_service_google_push_queue from public,anon,authenticated;
grant select on public.calendar_service_google_push_queue to service_role;
notify pgrst,'reload schema';
