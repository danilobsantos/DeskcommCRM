-- manifest: **A recusa permanente da agenda e do Google vira PT409 sobre a troca de profissional.** A 0654 do upstream trocou `40001` por `PT409` em `fn_appointment_change_core`, `fn_google_resolve` e `fn_google_appointment` — mas reescreveu as três a partir dos corpos do upstream, que não têm os ramos de `provider` das 9014/9018/9019 (mesma classe da 0578, consertada na 9019). A união aqui é o corpo do fork na íntegra com a ÚNICA mudança real da 0654 (os errcodes). Sem ela, a cadeia perde a troca de profissional e o push do externo em silêncio; o baseline não, porque o apêndice fica por último. Aditiva e idempotente (`create or replace` + `revoke`/`grant` como as fontes); apêndice no `baseline.sql`. Gates: `tests/unit/apendice-do-baseline-nao-diverge-da-cadeia.test.ts`, `tests/unit/recusa-permanente-nao-pede-repeticao.test.ts` e `pnpm test:db`.

-- 9849: repõe a troca de profissional e o push do externo sobre a recusa PT409 da 0654.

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
   description=case when p_patch?'description' then p_patch->>'description' else description end,
   contact_id=case when p_patch?'contact_id' then (p_patch->>'contact_id')::uuid else contact_id end,
   event_type_id=case when p_patch?'event_type_id' then (p_patch->>'event_type_id')::uuid else event_type_id end,
   conversation_id=case when p_patch?'conversation_id' then (p_patch->>'conversation_id')::uuid else conversation_id end,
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

revoke all on function public.fn_appointment_change_core(uuid,uuid,bigint,jsonb,boolean,jsonb) from public,anon,authenticated;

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
