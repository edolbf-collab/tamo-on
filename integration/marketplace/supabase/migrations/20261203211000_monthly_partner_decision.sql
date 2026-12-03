-- Accepted cycles keep their contracted terms. New and unaccepted cycles use one due date.
alter table public.monthly_cycles add column partner_managed_due boolean not null default false;
alter table public.monthly_cycles alter column partner_managed_due set default true;
create table private.monthly_overdue_decisions(
 cycle_id uuid primary key references public.monthly_cycles(id),
 notified_at timestamptz not null default now(), decision text check(decision in ('keep','release')),
 decided_at timestamptz, decided_by uuid references public.profiles(id)
);
revoke all on private.monthly_overdue_decisions from public,anon,authenticated;


CREATE OR REPLACE FUNCTION private.normalize_monthly_single_collection_guarantee()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_percent numeric(5,2):=30;
begin
  if new.partner_managed_due then
    new.initial_required:=0;
    new.initial_due_at:=null;
    new.balance_required:=new.monthly_total;
    new.guarantee_required:=0;
    new.guarantee_paid:=0;
    new.balance_due_at:=private.marketplace_monthly_balance_deadline(new.service_month,
      (select timezone from public.monthly_customer_links where id=new.monthly_link_id),null);
    if new.status='awaiting_initial' then new.status:='awaiting_full'; end if;
    return new;
  end if;
  if new.collection_mode='single_monthly_pool' then
    select initial_guarantee_percent into v_percent
    from public.monthly_customer_links where id=new.monthly_link_id;
    new.guarantee_required:=least(
      new.monthly_total,
      greatest(
        new.initial_required,
        round(new.monthly_total*coalesce(v_percent,30)/100.0,2)
      )
    );
    new.total_paid:=least(new.monthly_total,greatest(coalesce(new.total_paid,0),0));
    new.guarantee_paid:=least(new.guarantee_required,new.total_paid);
  else
    new.guarantee_required:=new.initial_required;
    new.total_paid:=least(new.monthly_total,greatest(coalesce(new.initial_paid,0)+coalesce(new.balance_paid,0),0));
    new.guarantee_paid:=least(new.guarantee_required,new.total_paid);
  end if;
  return new;
end;
$function$;

update public.monthly_cycles set partner_managed_due=true,initial_required=0
where reservation_id is null and status in ('pre_reserved','pending_acceptance');

CREATE OR REPLACE FUNCTION private.recognize_guaranteed_monthly_reservation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_res public.reservations%rowtype;
begin
  if (new.partner_managed_due and new.status<>'fully_paid') or new.collection_mode<>'single_monthly_pool'
     or new.guarantee_reached_at is null
     or new.reservation_id is null then
    return new;
  end if;

  select * into v_res
  from public.reservations
  where id=new.reservation_id;

  if found and v_res.net_value>0 and not exists(
    select 1
    from public.accounting_ledger al
    where al.reservation_id=v_res.id
      and al.entry_type='service_payment'
  ) then
    insert into public.accounting_ledger(
      reservation_id,partner_id,entry_type,amount,fiscal_amount,
      accounting_month,description,metadata
    ) values (
      v_res.id,v_res.partner_id,'service_payment',v_res.net_value,v_res.net_value,
      to_char(now(),'MM/YYYY'),'Reserva mensalista garantida',
      jsonb_build_object(
        'recognition_reason','monthly_guarantee_reached',
        'monthly_cycle_id',new.id,
        'gross_value',v_res.gross_value,
        'voucher_discount',v_res.voucher_discount,
        'commission_base',v_res.net_value
      )
    );
  end if;

  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.refresh_monthly_customer_cycles(p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_stage record;
  v_cycle public.monthly_cycles%rowtype;
  v_link public.monthly_customer_links%rowtype;
  v_reminder text;
  v_reminders integer:=0;
  v_suspended integer:=0;
  v_recipient record;
begin
  update public.monthly_payment_stages set status='available'
  where status='scheduled' and available_from<=p_at;

  for v_stage in
    select mps.*,mc.monthly_link_id,mc.collection_mode,mc.guarantee_required,mc.total_paid,mc.monthly_total,
      case when mc.collection_mode='single_monthly_pool' and mc.total_paid+0.009<mc.guarantee_required
        then coalesce(mc.initial_due_at,mc.balance_due_at) else mps.due_at end effective_due_at,
      case when mc.collection_mode='single_monthly_pool' and mc.total_paid+0.009<mc.guarantee_required
        then mc.guarantee_required else mps.amount_required end effective_required,
      case when mc.collection_mode='single_monthly_pool' then mc.total_paid else mps.amount_paid end effective_paid,
      case when mc.collection_mode='single_monthly_pool' and mc.total_paid+0.009<mc.guarantee_required
        then 'guarantee' else case mps.stage when 'initial' then 'guarantee' when 'balance' then 'balance' else 'full' end end collection_phase,
      r.public_code
    from public.monthly_payment_stages mps
    join public.monthly_cycles mc on mc.id=mps.monthly_cycle_id
    join public.reservations r on r.id=mps.reservation_id
    where mps.status in ('scheduled','available','pending')
      and p_at>=mps.available_from
      and (case when mc.collection_mode='single_monthly_pool' then mc.total_paid else mps.amount_paid end)+0.009
        <(case when mc.collection_mode='single_monthly_pool' and mc.total_paid+0.009<mc.guarantee_required
          then mc.guarantee_required else mps.amount_required end)
  loop
    for v_reminder in
      select reminder from (values
        ('7_days',v_stage.effective_due_at-p_at<=interval '7 days' and v_stage.effective_due_at-p_at>interval '3 days'),
        ('3_days',v_stage.effective_due_at-p_at<=interval '3 days' and v_stage.effective_due_at-p_at>interval '24 hours'),
        ('first_day',p_at>=v_stage.available_from and p_at<v_stage.available_from+interval '24 hours'),
        ('24_hours',v_stage.effective_due_at-p_at<=interval '24 hours' and v_stage.effective_due_at-p_at>interval '2 hours'),
        ('2_hours',v_stage.effective_due_at-p_at<=interval '2 hours' and v_stage.effective_due_at-p_at>interval '30 minutes'),
        ('30_minutes',v_stage.effective_due_at-p_at<=interval '30 minutes' and v_stage.effective_due_at>p_at)
      ) as reminder_windows(reminder,enabled) where enabled
    loop
      for v_recipient in
        select distinct rp.profile_id from public.reservation_participants rp
        where rp.monthly_payment_stage_id=v_stage.id and rp.status<>'paid'
      loop
        if not exists(
          select 1 from public.notifications n where n.profile_id=v_recipient.profile_id
            and n.type='monthly_payment_reminder' and n.entity_id=v_stage.reservation_id
            and n.data->>'monthly_payment_stage_id'=v_stage.id::text
            and n.data->>'reminder'=v_reminder and n.data->>'collection_phase'=v_stage.collection_phase
        ) then
          insert into public.notifications(profile_id,type,title,body,entity_type,entity_id,data)
          values (v_recipient.profile_id,'monthly_payment_reminder','Lembrete de pagamento mensalista',
            case when v_stage.collection_mode='single_monthly_pool'
              then case when v_stage.collection_phase='guarantee'
                then 'Sua única cota mensal continua pendente. O grupo ainda precisa atingir o valor mínimo de garantia.'
                else 'Sua única cota mensal continua pendente e o saldo vence no quinto dia útil.' end
              else 'A etapa mensalista pendente vence em '||to_char(v_stage.effective_due_at at time zone 'America/Sao_Paulo','DD/MM/YYYY HH24:MI')||'.' end,
            'reservation',v_stage.reservation_id,
            jsonb_build_object('monthly_cycle_id',v_stage.monthly_cycle_id,'monthly_payment_stage_id',v_stage.id,
              'monthly_stage',v_stage.stage,'collection_mode',v_stage.collection_mode,'collection_phase',v_stage.collection_phase,
              'reminder',v_reminder,'amount',v_stage.effective_required,'amount_paid',v_stage.effective_paid,
              'due_at',v_stage.effective_due_at,'contract','marketplace.community.notification.v1','contract_version',1,
              'kind','monthly_payment_reminder','source','marketplace','delivery','realtime','target_surface','community',
              'target_area','group_notifications','action','open_marketplace_pix_share'));
          v_reminders:=v_reminders+1;
        end if;
      end loop;
    end loop;
  end loop;

  for v_stage in
    select mps.* from public.monthly_payment_stages mps
    join public.monthly_cycles mc on mc.id=mps.monthly_cycle_id
    where not mc.partner_managed_due and mc.collection_mode='legacy_staged' and mps.status in ('scheduled','available','pending')
      and mps.amount_paid+0.009<mps.amount_required and p_at>=mps.available_from and mps.due_at<p_at
    order by mps.due_at for update of mps
  loop
    select * into v_cycle from public.monthly_cycles where id=v_stage.monthly_cycle_id for update;
    select * into v_link from public.monthly_customer_links where id=v_cycle.monthly_link_id for update;
    update public.monthly_payment_stages set status='expired' where id=v_stage.id;
    update public.payment_intents set status='expired' where monthly_payment_stage_id=v_stage.id and status in ('created','pending');
    update public.pix_installments set status='expired' where monthly_payment_stage_id=v_stage.id and status<>'paid';
    update public.monthly_cycles set status='suspended',suspended_at=p_at,
      suspension_reason=case when v_stage.stage='initial' then 'Garantia inicial não paga até 15 minutos antes do primeiro jogo'
        when v_stage.stage='full' and initial_required>0 then 'Quitação integral escolhida não paga até o prazo da garantia'
        else 'Saldo mensal não pago até o fim do quinto dia útil' end where id=v_cycle.id;
    update public.monthly_customer_links set status='suspended',suspended_at=p_at,
      suspension_reason=case when v_stage.stage in ('initial','full') and v_cycle.initial_required>0 then 'Inadimplência da garantia inicial'
        else 'Inadimplência do saldo mensal' end where id=v_link.id;
    if v_stage.stage='initial' or (v_stage.stage='full' and v_cycle.initial_required>0) then
      update public.reservation_occurrences set status='cancelled' where reservation_id=v_stage.reservation_id and status='active';
      update public.marketplace_events set status='cancelled' where source_reservation_id=v_stage.reservation_id and status<>'cancelled';
      update public.monthly_cycle_events set financial_status='cancelled' where monthly_cycle_id=v_cycle.id;
      update public.monthly_pre_reservation_slots set status='released',released_at=p_at,
        release_reason='Garantia inicial vencida' where monthly_cycle_id=v_cycle.id and status in ('pre_reserved','claimed');
    else
      update public.reservation_occurrences set status=case when starts_at<=p_at then 'completed'::public.reservation_occurrence_status else 'cancelled'::public.reservation_occurrence_status end
        where reservation_id=v_stage.reservation_id and status='active';
      update public.marketplace_events set status=case when starts_at<=p_at then 'completed'::public.event_status else 'cancelled'::public.event_status end
        where source_reservation_id=v_stage.reservation_id and status<>'cancelled';
      update public.monthly_cycle_events mce set financial_status=case when ro.starts_at<=p_at then mce.financial_status else 'cancelled' end
        from public.reservation_occurrences ro where ro.id=mce.reservation_occurrence_id and mce.monthly_cycle_id=v_cycle.id;
      update public.monthly_pre_reservation_slots mprs set status=case when ss.starts_at<=p_at then 'completed' else 'released' end,
        released_at=case when ss.starts_at>p_at then p_at else mprs.released_at end,
        release_reason=case when ss.starts_at>p_at then 'Saldo mensal vencido' else mprs.release_reason end
        from public.schedule_slots ss where ss.id=mprs.schedule_slot_id and mprs.monthly_cycle_id=v_cycle.id;
    end if;
    update public.reservations set status='expired',payment_expires_at=p_at where id=v_stage.reservation_id and status='pending_payment';
    update public.reservation_chats set status='read_only',read_only_at=least(coalesce(read_only_at,p_at),p_at) where reservation_id=v_stage.reservation_id;
    for v_recipient in
      select gm.profile_id from public.marketplace_group_members gm where gm.group_id=v_link.group_id and gm.active
      union select v_link.customer_profile_id where v_link.customer_profile_id is not null
      union select pm.profile_id from public.partner_members pm where pm.partner_id=v_link.partner_id and pm.active
      union select pa.profile_id from public.platform_admins pa
    loop
      insert into public.notifications(profile_id,type,title,body,entity_type,entity_id,data)
      values (v_recipient.profile_id,'monthly_link_suspended','Vínculo mensalista suspenso',
        case when v_stage.stage='initial' or (v_stage.stage='full' and v_cycle.initial_required>0)
          then 'A garantia inicial não foi paga no prazo; eventos e horários futuros foram liberados.'
          else 'O saldo mensal não foi pago até o quinto dia útil; ocorrências já realizadas foram preservadas e horários futuros liberados.' end,
        'reservation',v_stage.reservation_id,jsonb_build_object('monthly_cycle_id',v_cycle.id,'monthly_link_id',v_link.id,
          'monthly_stage',v_stage.stage,'reason',case when v_stage.stage='initial' or (v_stage.stage='full' and v_cycle.initial_required>0)
            then 'initial_overdue' else 'balance_overdue' end));
    end loop;
    v_suspended:=v_suspended+1;
  end loop;

  for v_stage in
    select mps.*,mc.guarantee_required,mc.total_paid,mc.monthly_total,mc.initial_due_at,mc.balance_due_at
    from public.monthly_payment_stages mps join public.monthly_cycles mc on mc.id=mps.monthly_cycle_id
    where not mc.partner_managed_due and mc.collection_mode='single_monthly_pool' and mps.stage='full'
      and mps.status in ('scheduled','available','pending') and p_at>=mps.available_from
      and (
        (mc.total_paid+0.009<mc.guarantee_required and coalesce(mc.initial_due_at,mc.balance_due_at)<p_at)
        or (mc.total_paid+0.009>=mc.guarantee_required and mc.total_paid+0.009<mc.monthly_total and mc.balance_due_at<p_at)
      )
    order by coalesce(mc.initial_due_at,mc.balance_due_at) for update of mps
  loop
    perform private.suspend_monthly_single_collection(
      v_stage.monthly_cycle_id,v_stage.id,p_at,
      case when v_stage.total_paid+0.009<v_stage.guarantee_required then 'guarantee_overdue' else 'balance_overdue' end
    );
    v_suspended:=v_suspended+1;
  end loop;

  -- O processamento tambem reconhece o primeiro evento ao terminar, mesmo
  -- quando nenhuma nova cota ou nenhum vencimento ocorreu neste disparo.
  for v_cycle in select * from public.monthly_cycles where reservation_id is not null loop
    perform private.refresh_reservation_finance(v_cycle.reservation_id,p_at);
  end loop;
  return jsonb_build_object('processed_at',p_at,'reminders_created',v_reminders,'cycles_suspended',v_suspended);
end;
$function$;

CREATE OR REPLACE FUNCTION private.assert_financial_payment_window(p_reservation_id uuid, p_stage_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare r public.reservations%rowtype; c public.monthly_cycles%rowtype; v_due timestamptz;
begin
  select * into r from public.reservations where id=p_reservation_id;
  if r.booking_mode='single' then v_due:=r.payment_expires_at;
  elsif p_stage_id is not null then
    select * into c from public.monthly_cycles where id=r.monthly_cycle_id;
    if c.partner_managed_due then
      if r.financial_closed_at is not null or c.status in ('cancelled','suspended') then raise exception 'Cobrança mensal encerrada'; end if;
      if r.status='pending_payment' and exists(select from public.monthly_payment_stages
        where id=p_stage_id and reservation_id=r.id and status in ('scheduled','available','pending')) then return; end if;
    end if;
    if c.collection_mode='single_monthly_pool' then
      v_due:=case when c.guarantee_reached_at is null then c.initial_due_at else c.balance_due_at end;
    else select due_at into v_due from public.monthly_payment_stages where id=p_stage_id; end if;
  end if;
  if v_due is not null and now()>v_due then
    raise exception 'Prazo de pagamento encerrado; pagamento exige conciliacao administrativa';
  end if;
end; $function$;

CREATE OR REPLACE FUNCTION private.inline_pix_deadline(p_reservation_id uuid, p_stage_id uuid)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select case
 when r.booking_mode='single' and r.monthly_cycle_id is null and p_stage_id is null then r.payment_expires_at
 when r.booking_mode='monthly' and c.collection_mode='single_monthly_pool'
  and c.status in ('awaiting_initial','awaiting_full') and s.reservation_id=r.id
  and s.monthly_cycle_id=c.id and s.stage='full' and s.status in ('scheduled','available','pending')
 then case when c.partner_managed_due then greatest(c.balance_due_at,now()+interval '30 minutes')
 else least(r.payment_expires_at,s.due_at,c.balance_due_at,
  case when c.guarantee_reached_at is not null or c.guarantee_required<=0 then c.balance_due_at else c.initial_due_at end) end
 end
 from public.reservations r left join public.monthly_cycles c on c.id=r.monthly_cycle_id
 left join public.monthly_payment_stages s on s.id=p_stage_id
 where r.id=p_reservation_id and r.status='pending_payment' and r.financial_closed_at is null
 and r.payment_method='pix_direct_partner' and r.payment_configured_at is not null;
$function$;

CREATE OR REPLACE FUNCTION private.claim_inline_pix_base(p_reservation_id uuid, p_profile_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare r public.reservations%rowtype; pi public.payment_intents%rowtype; px public.pix_installments%rowtype;
  st public.monthly_payment_stages%rowtype; mc public.monthly_cycles%rowtype;
  cs private.asaas_checkout_sessions%rowtype; v_key text; v_due timestamptz; v_amount numeric; v_type text; v_new boolean:=false;
begin
  select * into r from public.reservations where id=p_reservation_id for update;
  if not found or r.status<>'pending_payment' or r.payment_configured_at is null then raise exception 'Reserva sem cobranca pendente'; end if;
  if r.payment_method<>'pix_direct_partner' then raise exception 'NOT_PIX_DIRECT'; end if;

  if r.financial_closed_at is not null then raise exception 'Cobranca encerrada'; end if;
  if p_profile_id is null then raise exception 'Titular obrigatorio'; end if;
  if r.payment_provider<>'asaas' then raise exception 'Cobranca historica externa; nao pode ser reclassificada como Asaas'; end if;
  select * into pi from public.payment_intents where reservation_id=r.id and status in ('created','pending') order by created_at limit 1 for update;
  if pi.id is null then raise exception 'Cobranca pendente nao encontrada'; end if;
  if r.booking_mode='monthly' then
    select * into mc from public.monthly_cycles where id=r.monthly_cycle_id;
    select * into st from public.monthly_payment_stages where id=pi.monthly_payment_stage_id;
    if mc.collection_mode is distinct from 'single_monthly_pool' or st.stage is distinct from 'full'
      or st.monthly_cycle_id is distinct from mc.id or st.reservation_id is distinct from r.id then
      raise exception 'ASAAS_MONTHLY_PIX_SCOPE';end if;
  elsif r.monthly_cycle_id is not null or pi.monthly_payment_stage_id is not null then raise exception 'ASAAS_CHECKOUT_SCOPE';end if;
  v_due:=private.inline_pix_deadline(r.id,pi.monthly_payment_stage_id);
  if v_due is null or v_due<=clock_timestamp() then raise exception 'PAYMENT_WINDOW_EXPIRED';end if;
  if pi.method='pix_direct_partner' then
    select * into px from public.pix_installments x where x.reservation_id=r.id
      and x.monthly_payment_stage_id is not distinct from pi.monthly_payment_stage_id
      and x.status in ('pending','generated') and (
        (x.participant_id is null and coalesce(r.payment_responsible_id,r.user_id)=p_profile_id)
        or exists(select 1 from public.reservation_participants rp where rp.id=x.participant_id and rp.reservation_id=r.id and rp.profile_id=p_profile_id and rp.payment_role='pix_share' and rp.status<>'paid'))
      order by x.created_at limit 1 for update;
    if px.id is null then raise exception 'Somente o titular pode pagar sua cota pendente'; end if;
    if px.provider<>'asaas' then raise exception 'Provedor da cota nao e Asaas'; end if;
    v_key:='PIX:'||px.id; v_amount:=px.amount_due; v_type:='PIX';
  else
    if pi.method<>'credit_card_asaas' or coalesce(r.payment_responsible_id,r.user_id)<>p_profile_id then
      raise exception 'Somente o responsavel pode pagar no cartao';
    end if;
    v_key:='CARD:'||pi.id; v_amount:=pi.amount; v_type:='CREDIT_CARD';
  end if;
  perform private.assert_payment_capacity(r.id,v_amount,pi.monthly_payment_stage_id);
  perform private.assert_collection_capacity(r.id);
  -- A new checkout cannot outlive the existing reservation deadline.
  -- Existing ready sessions remain reusable close to the deadline.
  if not exists(select 1 from private.asaas_checkout_sessions where session_key=v_key)
    and (v_due is null or v_due < clock_timestamp() + interval '30 seconds') then
    raise exception 'PIX_PAYMENT_WINDOW_TOO_SHORT';
  end if;
  insert into private.asaas_checkout_sessions(session_key,reservation_id,intent_id,installment_id,owner_id,amount,billing_type,external_reference,status)
  values(v_key,r.id,pi.id,px.id,p_profile_id,v_amount,v_type,'TAMOON:'||v_key,'creating') on conflict do nothing;
  v_new:=found;
  select * into cs from private.asaas_checkout_sessions where session_key=v_key for update;
  if cs.owner_id is distinct from p_profile_id or cs.reservation_id is distinct from r.id
    or cs.intent_id is distinct from pi.id or cs.installment_id is distinct from px.id
    or cs.billing_type is distinct from v_type or cs.amount is distinct from v_amount then
    raise exception 'CHECKOUT_BINDING_MISMATCH';
  end if;
  return to_jsonb(cs)||jsonb_build_object('claimed',v_new,'due_at',v_due,'reservation_code',r.public_code,
    'participant_id',px.participant_id,'split_pix',r.split_pix,
    'provider_due_at',case when mc.partner_managed_due then v_due when r.booking_mode='monthly' then least(r.payment_expires_at,st.due_at,mc.balance_due_at) else v_due end);
end; $function$;

create view private.monthly_outstanding as
select c.id cycle_id,r.id reservation_id,r.partner_id,r.venue_id,r.public_code,
 coalesce(g.name,u.display_name) customer,c.monthly_total total,c.total_paid paid,c.balance_due_at,
 coalesce(d.decision,'pending') decision, ml.timezone,r.receipt_mode
from public.monthly_cycles c join public.reservations r on r.id=c.reservation_id
join public.monthly_customer_links ml on ml.id=c.monthly_link_id join public.profiles u on u.id=r.user_id
left join public.marketplace_groups g on g.id=r.group_id
left join private.monthly_overdue_decisions d on d.cycle_id=c.id
where c.partner_managed_due and c.balance_due_at<now() and c.total_paid<c.monthly_total
and c.status in ('awaiting_full','awaiting_initial','external') and r.status in ('confirmed','pending_payment')
and r.financial_closed_at is null and r.external_received_at is null;

create function private.monthly_overdue_notices() returns void language sql security definer set search_path='' as $$
 with due as (
 insert into private.monthly_overdue_decisions(cycle_id)
 select cycle_id from private.monthly_outstanding on conflict do nothing returning cycle_id)
 insert into public.notifications(profile_id,type,title,body,entity_type,entity_id,data)
 select pm.profile_id,'monthly_partner_decision','Mensalidade em aberto',
 v.customer||' · '||v.public_code||' · Faltam R$ '||replace((v.total-v.paid)::text,'.',',')||'. Escolha manter ou liberar os próximos horários.',
 'reservation',v.reservation_id,jsonb_build_object('cycle_id',v.cycle_id,'venue_id',v.venue_id)
 from due join private.monthly_outstanding v using(cycle_id)
 join public.partner_members pm on pm.partner_id=v.partner_id and pm.active
 and (pm.role='owner' or coalesce((pm.permissions->>'manage_schedule')::boolean,false));
$$;
select cron.schedule('monthly-partner-overdue','*/5 * * * *','select private.monthly_overdue_notices()');

create view private.monthly_release_terms as
select v.*, f.future_dates, least(v.total,f.kept_value) kept_value,
 greatest(coalesce((fin.snapshot->>'received_net')::numeric,0)-coalesce((fin.snapshot->>'refund_pending')::numeric,0)
 -coalesce((fin.snapshot->>'blocked_resolution')::numeric,0)-least(v.total,f.kept_value),0) review_amount
from private.monthly_outstanding v
cross join lateral (
 select coalesce(jsonb_agg(o.starts_at order by o.starts_at) filter(where o.status='active' and o.starts_at>now()),'[]') future_dates,
 coalesce(sum(o.allocated_value) filter(where o.status in ('active','completed') and o.starts_at<=now()),0) kept_value
 from public.reservation_occurrences o where o.reservation_id=v.reservation_id
) f
cross join lateral(select private.reservation_financial_snapshot(v.reservation_id) snapshot) fin;
revoke all on private.monthly_release_terms from public,anon,authenticated;
create function public.monthly_overdue_directory(p_venue uuid) returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(v) order by v.balance_due_at,v.public_code),'[]') from private.monthly_release_terms v
 where v.venue_id=p_venue and private.has_partner_permission(v.partner_id,'manage_schedule');
$$;
revoke all on private.monthly_outstanding from public,anon,authenticated;
revoke all on function private.monthly_overdue_notices(),public.monthly_overdue_directory(uuid) from public,anon,authenticated;
grant execute on function public.monthly_overdue_directory(uuid) to authenticated;

create function public.monthly_overdue_decide(p_cycle uuid,p_decision text,p_review jsonb default null)
returns void language plpgsql security definer set search_path='' as $$
declare r public.reservations; v private.monthly_release_terms; previous text;
begin
 perform public.assert_marketplace_writable();
 select * into strict r from public.reservations where monthly_cycle_id=p_cycle for update;
 if auth.uid() is null or private.partner_readonly_active() or not private.has_partner_permission(r.partner_id,'manage_schedule') then
   raise exception 'Sem permissão para gerenciar a agenda'; end if;
 perform 1 from public.monthly_cycles where id=p_cycle for update;
 perform 1 from public.reservation_occurrences where reservation_id=r.id order by id for update;
 select decision into previous from private.monthly_overdue_decisions where cycle_id=p_cycle;
 if previous=p_decision then return; end if;
 select * into v from private.monthly_release_terms where cycle_id=p_cycle;
 if not found then raise exception 'A situação da mensalidade mudou. Atualize a lista.'; end if;
 if p_decision is null or p_decision not in ('keep','release') then raise exception 'Decisão inválida'; end if;
 if p_decision='release' then
   if p_review is distinct from jsonb_build_object('paid',v.paid,'kept_value',v.kept_value,'review_amount',v.review_amount,'future_dates',v.future_dates) then
     raise exception 'Datas ou valores mudaram. Confira novamente antes de liberar.'; end if;
   if jsonb_array_length(v.future_dates)=0 then raise exception 'Não há horários futuros neste mês'; end if;
   if v.review_amount>0 then
     insert into public.accounting_ledger(reservation_id,partner_id,entry_type,amount,fiscal_amount,accounting_month,description,metadata)
     values(r.id,r.partner_id,'refund_required',v.review_amount,0,to_char(now() at time zone v.timezone,'MM/YYYY'),
       'Excedente do mensalista para revisão financeira',jsonb_build_object('reason','monthly_partner_release','cycle_id',p_cycle));
   end if;
   update public.monthly_cycle_events e set financial_status='cancelled'
     from public.reservation_occurrences o where o.id=e.reservation_occurrence_id and e.monthly_cycle_id=p_cycle
     and o.status='active' and o.starts_at>now();
   update public.marketplace_events e set status='cancelled' from public.monthly_cycle_events ce
     where ce.monthly_cycle_id=p_cycle and ce.marketplace_event_id=e.id and ce.financial_status='cancelled';
   update public.monthly_pre_reservation_slots m set status='released',released_at=now(),release_reason='Decisão do parceiro após vencimento'
     from public.schedule_slots s where s.id=m.schedule_slot_id and m.monthly_cycle_id=p_cycle and s.starts_at>now() and m.status in ('claimed','pre_reserved');
   update public.reservation_occurrences set status='cancelled' where reservation_id=r.id and status='active' and starts_at>now();
   update public.monthly_payment_stages set status='expired' where monthly_cycle_id=p_cycle and status in ('scheduled','available','pending');
   update public.payment_intents set status='expired' where reservation_id=r.id and status in ('created','pending');
   update public.pix_installments set status='expired' where reservation_id=r.id and status in ('pending','generated');
   update public.reservation_participants set status='expired' where reservation_id=r.id and status in ('pending','generated');
   update public.reservations set financial_closed_at=now(),final_due_value=v.kept_value where id=r.id;
   update public.monthly_cycles set status='suspended',suspended_at=now(),suspension_reason='Datas futuras liberadas pelo parceiro neste mês' where id=p_cycle;
   perform private.refresh_reservation_finance(r.id);
   insert into public.notifications(profile_id,type,title,body,entity_type,entity_id,data)
     values(r.user_id,'monthly_dates_released','Horários do mês liberados',
       'O estabelecimento liberou as datas futuras deste mês após o vencimento. Consulte o histórico da reserva.',
       'reservation',r.id,jsonb_build_object('cycle_id',p_cycle,'released_dates',v.future_dates));
 end if;
 insert into private.monthly_overdue_decisions(cycle_id,decision,decided_at,decided_by) values(p_cycle,p_decision,now(),auth.uid())
 on conflict(cycle_id) do update set decision=excluded.decision,decided_at=excluded.decided_at,decided_by=excluded.decided_by;
end;$$;
revoke all on function public.monthly_overdue_decide(uuid,text,jsonb) from public,anon;
grant execute on function public.monthly_overdue_decide(uuid,text,jsonb) to authenticated;

CREATE OR REPLACE FUNCTION public.configure_monthly_single_collection(p_reservation_id uuid, p_payment_method payment_method, p_split jsonb DEFAULT '[]'::jsonb, p_card_payer_id uuid DEFAULT NULL::uuid, p_policy_version text DEFAULT 'marketplace-0.2.0-part-22r'::text, p_policy_accepted boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
declare
  v_res public.reservations%rowtype;
  v_cycle public.monthly_cycles%rowtype;
  v_link public.monthly_customer_links%rowtype;
  v_provider public.payment_provider;
  v_split jsonb:=coalesce(p_split,'[]'::jsonb);
  v_split_count integer;
  v_distinct_count integer;
  v_item record;
  v_sum numeric(12,2):=0;
  v_payer uuid;
  v_mode text;
  v_stage_id uuid;
begin
  if auth.uid() is null then raise exception 'Autenticação obrigatória'; end if;
  if not coalesce(p_policy_accepted,false) then raise exception 'Aceite das regras financeiras é obrigatório'; end if;
  if nullif(trim(coalesce(p_policy_version,'')),'') is null then raise exception 'Versão da política é obrigatória'; end if;
  if p_payment_method not in ('pix_direct_partner','credit_card_asaas') then raise exception 'Forma de pagamento inválida'; end if;
  if jsonb_typeof(v_split)<>'array' then raise exception 'Configuração de rateio inválida'; end if;

  select * into v_res from public.reservations where id=p_reservation_id for update;
  if not found then raise exception 'Reserva não encontrada'; end if;
  if v_res.booking_mode<>'monthly' or v_res.monthly_cycle_id is null then raise exception 'Reserva não pertence a ciclo mensalista'; end if;
  if v_res.user_id<>auth.uid() and not private.can_manage_group_events(v_res.group_id) then
    raise exception 'Sem permissão para definir o pagamento';
  end if;
  if v_res.financial_closed_at is not null or v_res.status<>'pending_payment' then raise exception 'Reserva não permite alterar o pagamento'; end if;
  if exists(select 1 from public.payments where reservation_id=v_res.id and status='confirmed')
    or exists(select 1 from public.reservation_participants where reservation_id=v_res.id and status='paid') then
    raise exception 'Pagamento já iniciado; configuração financeira bloqueada';
  end if;

  update public.monthly_cycles set collection_mode='single_monthly_pool',updated_at=now()
  where id=v_res.monthly_cycle_id;
  perform private.recalculate_monthly_cycle(v_res.monthly_cycle_id);
  select * into v_cycle from public.monthly_cycles where id=v_res.monthly_cycle_id for update;
  select * into v_link from public.monthly_customer_links where id=v_cycle.monthly_link_id;

  if p_payment_method='credit_card_asaas' then
    if jsonb_array_length(v_split)>0 then raise exception 'Cartão online não permite rateio'; end if;
    v_payer:=coalesce(p_card_payer_id,auth.uid());
    if not private.reservation_payer_allowed(v_link.group_id,v_res.user_id,v_payer) then raise exception 'Responsável pelo cartão não pertence ao grupo'; end if;
    v_provider:='asaas';
    v_mode:=case when v_payer=v_res.user_id then 'creator' else 'single_member' end;
  else
    if p_card_payer_id is not null then raise exception 'Pix não utiliza responsável único de cartão'; end if;
    v_provider:='asaas'; -- Pix online intermediado pelo Asaas
    if jsonb_array_length(v_split)=0 then
      v_split:=jsonb_build_array(jsonb_build_object('profile_id',v_res.user_id,'amount',v_cycle.monthly_total));
    end if;
    v_split_count:=jsonb_array_length(v_split);
    select count(distinct (value->>'profile_id'))::integer into v_distinct_count
    from jsonb_array_elements(v_split);
    if v_distinct_count<>v_split_count then raise exception 'Cada participante pode possuir somente uma cota mensal'; end if;
    for v_item in select value from jsonb_array_elements(v_split) loop
      if nullif(v_item.value->>'profile_id','') is null then raise exception 'Participante do rateio inválido'; end if;
      if not private.reservation_payer_allowed(v_link.group_id,v_res.user_id,(v_item.value->>'profile_id')::uuid) then raise exception 'Participante do rateio não pertence ao grupo'; end if;
      if round(coalesce((v_item.value->>'amount')::numeric,0),2)<=0 then raise exception 'Todas as cotas devem ser positivas'; end if;
      v_sum:=v_sum+round((v_item.value->>'amount')::numeric,2);
    end loop;
    if abs(v_sum-v_cycle.monthly_total)>0.009 then raise exception 'Soma das cotas deve corresponder ao valor mensal'; end if;
    v_payer:=case when v_split_count=1 then (v_split->0->>'profile_id')::uuid else null end;
    v_mode:=case when v_split_count=1 and v_payer=v_res.user_id then 'creator' else 'group_split' end;
  end if;

  update public.payment_intents set
    status='cancelled',monthly_payment_stage_id=null,
    metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object('cancel_reason','replaced_by_single_monthly_collection')
  where reservation_id=v_res.id and status in ('created','pending','failed');
  delete from public.notifications
  where entity_type='reservation' and entity_id=v_res.id
    and type in ('monthly_pix_share_pending','monthly_card_payment_assigned','monthly_payment_reminder');
  delete from public.pix_installments where reservation_id=v_res.id and status<>'paid';
  delete from public.reservation_participants where reservation_id=v_res.id and status<>'paid';
  delete from public.monthly_payment_stages where monthly_cycle_id=v_cycle.id;

  update public.reservations set
    payment_method=p_payment_method,payment_provider=v_provider,
    split_pix=(p_payment_method='pix_direct_partner'),
    payment_responsible_id=v_payer,payment_responsibility_mode=v_mode,
    payment_configured_at=now(),payment_configured_by=auth.uid(),
    payment_expires_at=v_cycle.balance_due_at,
    cancellation_policy_version=p_policy_version,cancellation_policy_accepted_at=now(),updated_at=now()
  where id=v_res.id;

  update public.monthly_cycles set
    payment_plan=jsonb_build_object(
      'configured',true,'method',p_payment_method,'split',v_split,'card_payer_id',p_card_payer_id,
      'collection_mode','single_monthly_pool','prepayment_mode','single_collection',
      'one_charge_per_payer',true,'early_payment_allowed',true
    ),
    status='awaiting_initial',initial_paid=0,balance_paid=0,total_paid=0,guarantee_paid=0,
    guarantee_reached_at=null,updated_at=now()
  where id=v_cycle.id;

  insert into public.monthly_payment_stages(
    monthly_cycle_id,reservation_id,stage,status,amount_required,available_from,due_at
  ) values (
    v_cycle.id,v_res.id,'full','scheduled',v_cycle.monthly_total,v_cycle.payment_available_at,v_cycle.balance_due_at
  ) returning id into v_stage_id;

  perform private.create_monthly_stage_charges(v_stage_id);
  return jsonb_build_object(
    'reservation_id',v_res.id,'monthly_cycle_id',v_cycle.id,'payment_configured',true,
    'payment_method',p_payment_method,'payment_responsibility_mode',v_mode,
    'collection_mode','single_monthly_pool','one_charge_per_payer',true,
    'active_stage_id',v_stage_id,'monthly_total',v_cycle.monthly_total,
    'guarantee_required',v_cycle.guarantee_required,'guarantee_due_at',coalesce(v_cycle.initial_due_at,v_cycle.balance_due_at),
    'balance_due_at',v_cycle.balance_due_at,'split_count',case when p_payment_method='pix_direct_partner' then jsonb_array_length(v_split) else 0 end
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.reservation_record_external(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.reservations;
begin
 select * into strict r from public.reservations where id=p_id and receipt_mode='external' for update;
 if auth.uid() is null or private.partner_readonly_active() or not private.has_partner_permission(r.partner_id,'manage_finance')
 or not exists(select from public.profiles where id=auth.uid() and status='active') then raise exception 'PLAN_ACCESS_DENIED';end if;
 if (r.financial_closed_at is not null and exists(select from private.monthly_overdue_decisions where cycle_id=r.monthly_cycle_id and decision='release')) or r.status not in ('confirmed','completed') then raise exception 'RECEIPT_STATE_CHANGED';end if;
 if r.external_received_at is null then
  update public.reservations set external_received_at=now() where id=p_id;
  insert into private.establishment_plan_audit(venue_id,actor_id,action,detail) values(r.venue_id,auth.uid(),'received_externally',jsonb_build_object('reservation',r.id));
 end if;
end;$function$;
