-- Approved changes take effect at the next Sao Paulo calendar month.
create table private.receipt_plan_periods (
 venue_id uuid not null references public.venues,
 effective_on date not null check(extract(day from effective_on)=1),
 enabled boolean not null,
 primary key(venue_id,effective_on)
);
alter table private.receipt_plan_periods enable row level security;
revoke all on private.receipt_plan_periods from public,anon,authenticated;
insert into private.receipt_plan_periods
select venue_id,date_trunc('month',now() at time zone 'America/Sao_Paulo')::date,true
from private.establishment_receipts where state='on';

create function private.receipts_enabled_on(p_venue uuid,p_day date) returns boolean
language sql stable set search_path='' as $$
 select coalesce((select enabled from private.receipt_plan_periods where venue_id=p_venue
 and effective_on<=p_day order by effective_on desc limit 1),false)
$$;
create function private.receipt_plan_price(p_venue uuid,p_day date) returns numeric
language sql stable set search_path='' as $$
 select case when private.receipts_enabled_on(p_venue,p_day) then 299.90 else 219.90 end
$$;
create function private.schedule_receipt_period() returns trigger language plpgsql set search_path='' as $$
declare effective date:=(date_trunc('month',now() at time zone 'America/Sao_Paulo')+interval '1 month')::date;
begin
 if new.state in ('off','on') and new.state<>old.state then
  insert into private.receipt_plan_periods values(new.venue_id,effective,new.state='on')
  on conflict(venue_id,effective_on) do update set enabled=excluded.enabled;
  update private.establishment_invoices set amount=private.receipt_plan_price(new.venue_id,competence)
  where venue_id=new.venue_id and competence>=effective and status='planned' and attempted_at is null and provider_id is null;
 end if;
 return new;
end;$$;
create trigger schedule_receipt_period after update of state on private.establishment_receipts
for each row execute function private.schedule_receipt_period();

create function private.price_establishment_invoice() returns trigger language plpgsql set search_path='' as $$
begin
 new.amount:=private.receipt_plan_price(new.venue_id,new.competence);
 return new;
end;$$;
create trigger price_establishment_invoice before insert on private.establishment_invoices
for each row execute function private.price_establishment_invoice();

update private.establishment_invoices set amount=private.receipt_plan_price(venue_id,competence)
where competence>=(date_trunc('month',now() at time zone 'America/Sao_Paulo')+interval '1 month')::date
and status='planned' and attempted_at is null and provider_id is null;
create or replace function public.establishment_receipt_change(p_venue_id uuid,p_action text,p_terms text default null,
 p_company_type text default null,p_income numeric default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare partner uuid; r private.establishment_receipts; new_state text; is_admin boolean;
begin
 if auth.uid() is null or private.partner_readonly_active() then raise exception 'PLAN_READ_ONLY'; end if;
 select partner_id into strict partner from public.venues where id=p_venue_id;
 -- Reuse the finance permission, active identity and preview restrictions.
 perform public.establishment_plans_read(partner);
 is_admin:=exists(select from public.platform_admins where profile_id=auth.uid());
 if p_action='approve' then perform private.plan_assert_admin();
 elsif p_action='request' and is_admin then raise exception 'PLAN_PARTNER_CONFIRMATION_REQUIRED';
 elsif p_action is null or p_action not in ('request','off') then raise exception 'RECEIPT_INVALID_ACTION'; end if;
 perform 1 from private.establishment_plans where venue_id=p_venue_id and state='ready' for update;
 if not found then raise exception 'RECEIPT_PLAN_REQUIRED'; end if;
 insert into private.establishment_receipts(venue_id) values(p_venue_id) on conflict do nothing;
 select * into strict r from private.establishment_receipts where venue_id=p_venue_id for update;
 if p_action in ('request','off') and p_terms is distinct from 'receipt-plans-v2' then raise exception 'RECEIPT_TERMS_REQUIRED'; end if;
 if p_action='request' then
   if p_terms is distinct from 'receipt-plans-v2' or p_income is null or p_income<=0 or p_income>999999999999
    or p_company_type is null or p_company_type not in ('MEI','LIMITED','INDIVIDUAL','ASSOCIATION') then raise exception 'RECEIPT_TERMS_REQUIRED';end if;
   if r.state='off' then
    update private.establishment_receipts set state='requested',terms=p_terms,requested_by=auth.uid(),requested_at=now(),
      company_type=p_company_type,income=p_income,approved_by=null,operation_id=gen_random_uuid(),checked_at=null where venue_id=p_venue_id;
   end if;
 elsif p_action='approve' then
   if r.state not in ('requested','activating') then raise exception 'RECEIPT_REQUEST_REQUIRED';end if;
   update private.establishment_receipts set state='activating',approved_by=auth.uid() where venue_id=p_venue_id;
 else
   update private.establishment_receipts set state='off',operation_id=gen_random_uuid() where venue_id=p_venue_id;
 end if;
 select state into new_state from private.establishment_receipts where venue_id=p_venue_id;
 if new_state<>r.state then insert into private.establishment_plan_audit(venue_id,actor_id,action,detail)
 values(p_venue_id,auth.uid(),'receipt_'||new_state,jsonb_build_object('previous',r.state,'terms',p_terms));end if;
 return jsonb_build_object('state',new_state);
end;$$;
CREATE OR REPLACE FUNCTION private.capture_establishment_rate()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v private.establishment_plans; actual_venue uuid; actual_partner uuid; today date:=(now() at time zone 'America/Sao_Paulo')::date;
begin
 if tg_op='UPDATE' then
  if new.receipt_mode is distinct from old.receipt_mode then raise exception 'PLAN_RESERVATION_CONTRACT_IMMUTABLE';end if;
  if old.commercial_plan_venue_id is not null and (new.finance_commission_rate is distinct from old.finance_commission_rate
   or new.group_id is distinct from old.group_id or new.venue_id is distinct from old.venue_id or new.partner_id is distinct from old.partner_id
   or new.commercial_basis is distinct from old.commercial_basis or new.commercial_plan_venue_id is distinct from old.commercial_plan_venue_id) then
   raise exception 'PLAN_RESERVATION_CONTRACT_IMMUTABLE';end if;
  if old.commercial_plan_venue_id is not null and not exists(select 1 from public.venue_spaces s where s.id=new.venue_space_id and s.venue_id=old.commercial_plan_venue_id) then raise exception 'PLAN_VENUE_MISMATCH';end if;
  return new;
 end if;
 new.receipt_mode:=null;
 select s.venue_id,vv.partner_id into actual_venue,actual_partner from public.venue_spaces s join public.venues vv on vv.id=s.venue_id where s.id=new.venue_space_id;
 select * into v from private.establishment_plans where venue_id=coalesce(actual_venue,new.venue_id) for share;
 if not found then
  if exists(select 1 from public.marketplace_settings where real_money_enabled) then raise exception 'PLAN_REQUIRED';end if;
  return new;
 end if;
 if new.venue_id is distinct from actual_venue or new.partner_id is distinct from actual_partner then raise exception 'PLAN_VENUE_MISMATCH';end if;
 if v.state<>'ready' then
  if exists(select 1 from public.marketplace_settings where real_money_enabled) then raise exception 'PLAN_REVIEW_REQUIRED';end if;
  return new;
 end if;
 if today<v.starts_on then raise exception 'PLAN_NOT_STARTED';end if;
 if not exists(select 1 from private.establishment_invoices where venue_id=v.venue_id and competence=v.starts_on and status='paid'
 and (case when exists(select 1 from public.marketplace_settings where real_money_enabled)
 then environment='production' and not simulated else environment='sandbox' end)) then raise exception 'PLAN_FIRST_PAYMENT_REQUIRED';end if;
 new.commercial_plan_venue_id:=v.venue_id;
 if exists(select from public.marketplace_settings where real_money_enabled) and private.receipts_enabled_on(v.venue_id,today) then
  raise exception 'RECEIPT_PROVIDER_ENVIRONMENT_MISMATCH';
 end if;
 new.commercial_basis:='fixed_establishment';
 new.finance_commission_rate:=0;
 new.receipt_mode:=case when private.receipts_enabled_on(v.venue_id,today) then 'asaas' else 'external' end;
 return new;
end;$function$;

create or replace function public.reservation_receipt_mode(p_venue_id uuid) returns text language sql stable security definer set search_path='' as $$
 select case when p.state is distinct from 'ready' then 'legacy' when private.receipts_enabled_on(v.id,(now() at time zone 'America/Sao_Paulo')::date) then 'asaas' else 'external' end
 from public.venues v left join private.establishment_plans p on p.venue_id=v.id
  where v.id=p_venue_id and v.published and auth.uid() is not null
$$;
create or replace function public.establishment_plans_read(p_partner_id uuid default null) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare is_admin boolean; preview uuid; allowed uuid[]; result jsonb;
begin
 if auth.uid() is null or not exists(select 1 from public.profiles p join auth.users u on u.id=p.id where p.id=auth.uid() and p.status::text='active') then raise sqlstate '42501' using message='PLAN_ACCESS_DENIED';end if;
 is_admin:=exists(select 1 from public.platform_admins where profile_id=auth.uid());
 if private.partner_readonly_active() then
  if not private.can_preview_partner() then raise sqlstate '42501' using message='PLAN_ACCESS_DENIED';end if;
  select partner_id into preview from private.partner_readonly_context where profile_id=auth.uid() and session_id=auth.jwt()->>'session_id';
  if preview is null or(p_partner_id is not null and p_partner_id<>preview) then raise sqlstate '42501' using message='PLAN_ACCESS_DENIED';end if;
  p_partner_id:=preview;is_admin:=false;
 end if;
 if not is_admin and (p_partner_id is null or not private.has_partner_permission(p_partner_id,'manage_finance')) then raise sqlstate '42501' using message='PLAN_ACCESS_DENIED';end if;
 select array_agg(id) into allowed from public.partners where (p_partner_id is null or id=p_partner_id) and(is_admin or id=p_partner_id);
 select jsonb_build_object('admin',is_admin,'today',(now() at time zone 'America/Sao_Paulo')::date,
 'test_mode',not coalesce((select real_money_enabled from public.marketplace_settings limit 1),false),
 'venues',coalesce((select jsonb_agg(jsonb_build_object('id',v.id,'name',v.name,'partner_id',v.partner_id,'partner',p.trade_name,
 'address',concat_ws(', ',v.street,v.street_number,v.city,v.state),'spaces',(select count(*) from public.venue_spaces s where s.venue_id=v.id),
 'plan',case when c.venue_id is not null then to_jsonb(c)||jsonb_build_object('monthly_value',private.receipt_plan_price(v.id,(now() at time zone 'America/Sao_Paulo')::date)) end,'groups',coalesce((select jsonb_agg(jsonb_build_object('id',g.id,'name',g.name)) from private.establishment_initial_groups ig join public.marketplace_groups g on g.id=ig.group_id where ig.venue_id=v.id),'[]'),
 'initial_imports',case when c.state='ready' then coalesce((select jsonb_agg(jsonb_build_object(
 'id',s.entry_id,'label',s.label,'weekday',s.weekday,'start_time',s.start_time,'end_time',s.end_time,
 'state',case when s.released_at is not null then 'released' when s.bound_group_id is not null then 'linked' else coalesce(e.state,'protected') end,
 'group_id',s.bound_group_id,'captured_at',s.captured_at) order by s.label,s.entry_id)
 from private.establishment_initial_imports s left join private.agenda_initial_entries e on e.id=s.entry_id where s.venue_id=v.id),'[]')
 else coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'label',e.label,'weekday',e.weekday,'start_time',e.start_time,'end_time',e.end_time,
 'state',e.state,'group_id',case when e.state='linked' then e.approved_group_id end,'captured_at',null) order by e.label,e.id)
 from private.agenda_initial_entries e where e.venue_id=v.id and e.state in('protected','approved','linked')),'[]') end,
 'invoices',coalesce((select jsonb_agg(jsonb_build_object('id',i.id,'competence',i.competence,'due_on',i.due_on,'amount',i.amount,'status',i.status,'invoice_url',i.invoice_url,'simulated',i.simulated,'environment',i.environment) order by i.competence desc) from private.establishment_invoices i where i.venue_id=v.id),'[]'),
 'forecast',coalesce((select jsonb_agg(jsonb_build_object('month',m::date,'due_on',private.plan_due_date(c.starts_on,m::date,c.holidays),'amount',coalesce((select i.amount from private.establishment_invoices i where i.venue_id=v.id and i.competence=m::date order by i.created_at desc limit 1),private.receipt_plan_price(v.id,m::date)),'calendar_reviewed',extract(year from m)::integer=any(c.calendar_years))) from generate_series(c.starts_on::timestamp,c.starts_on::timestamp+interval '11 months',interval '1 month') m),'[]'),
 'suggested_groups',case when is_admin then coalesce((select jsonb_agg(distinct l.group_id) from public.monthly_customer_links l where l.venue_id=v.id and l.group_id is not null and l.status not in('cancelled','ended')),'[]') else '[]'::jsonb end
 ) order by p.trade_name,v.name) from public.venues v join public.partners p on p.id=v.partner_id left join private.establishment_plans c on c.venue_id=v.id where v.partner_id=any(allowed)),'[]'),
 'group_options',case when is_admin then coalesce((select jsonb_agg(jsonb_build_object('id',g.id,'name',g.name) order by g.name) from public.marketplace_groups g where g.active),'[]') else '[]'::jsonb end) into result;
 return result;
end;$$;
CREATE OR REPLACE FUNCTION public.establishment_finance_read(p_partner_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare base jsonb; result jsonb;
begin
 -- Reuse the audited admin/partner/preview scope, without expanding it.
 base:=public.establishment_plans_read(p_partner_id);
 select jsonb_build_object('admin',base->'admin','today',base->'today','test_mode',base->'test_mode',
 'readonly',private.partner_readonly_active(),'venues',coalesce((select jsonb_agg(jsonb_build_object('id',v->>'id','name',v->>'name','partner',v->>'partner','partner_id',v->>'partner_id','has_plan',v->'plan'<>'null'::jsonb,'receipts',case when v->'plan'->>'state'='ready' then coalesce(
 (select state from private.establishment_receipts where venue_id=(v->>'id')::uuid),'off') end,
 'receiving',private.receipts_enabled_on((v->>'id')::uuid,(now() at time zone 'America/Sao_Paulo')::date),
 'next_month',(date_trunc('month',(now() at time zone 'America/Sao_Paulo')::date)+interval '1 month')::date,
 'fee_status',(select fee_status from private.receipt_accounts where fee_venue_id=(v->>'id')::uuid),
 'fee_url',(select fee_url from private.receipt_accounts where fee_venue_id=(v->>'id')::uuid),
 'opening_fee',(select opening_fee from private.receipt_accounts where fee_venue_id=(v->>'id')::uuid))) from jsonb_array_elements(base->'venues') v),'[]'),
 'invoices',coalesce((select jsonb_agg(jsonb_build_object('id',i.id,'venue_id',i.venue_id,'venue',v->>'name','partner',v->>'partner',
 'competence',i.competence,'due_on',i.due_on,'amount',i.amount,'status',i.status,'paid_at',i.paid_at,
 'environment',i.environment,'simulated',i.simulated,'provider_issued',i.provider_id is not null,
 'payment_method',coalesce(i.payment_method,case when i.provider_id is not null and i.status='paid' then 'pix' end),
 'attempt_state',a.state) order by i.competence desc,v->>'partner',v->>'name')
 from jsonb_array_elements(base->'venues') v join private.establishment_invoices i on i.venue_id=(v->>'id')::uuid
 left join private.establishment_payment_attempts a on a.invoice_id=i.id),'[]')) into result;
 return result;
end;$function$;


revoke all on function private.receipts_enabled_on(uuid,date), private.receipt_plan_price(uuid,date),
 private.schedule_receipt_period(), private.price_establishment_invoice() from public,anon,authenticated;
