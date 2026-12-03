-- A series owns a weekly window; decisions apply to one occurrence only.
create table private.weekly_preferences (
 id uuid primary key default gen_random_uuid(),
 source_id uuid not null references public.reservations(id),
 group_id uuid references public.marketplace_groups(id),
 responsible_id uuid not null references public.profiles(id),
 space_id uuid not null references public.venue_spaces(id),
 weekday integer not null check (weekday between 0 and 6),
 local_start time not null, local_end time not null, timezone text not null,
 first_after timestamptz not null, ended_at timestamptz
);
create unique index weekly_active_window on private.weekly_preferences(space_id,weekday,local_start,local_end) where ended_at is null;
create table private.weekly_decisions (
 preference_id uuid references private.weekly_preferences(id),
 slot_id uuid references public.schedule_slots(id) on delete cascade,
 answered text check (answered in ('confirm','release')), reminder_sent boolean not null default false,
 reservation_id uuid references public.reservations(id),
 primary key(preference_id,slot_id)
);
revoke all on private.weekly_preferences,private.weekly_decisions from public,anon,authenticated;

create view private.weekly_openings as
select p.id preference_id,p.group_id,p.responsible_id,s.id slot_id,s.starts_at,s.ends_at,
 vs.venue_id, v.name venue_name,vs.name space_name,s.price,p.timezone
from private.weekly_preferences p
join public.schedule_slots s on s.venue_space_id=p.space_id and s.starts_at>p.first_after
 and extract(dow from s.starts_at at time zone p.timezone)=p.weekday
 and (s.starts_at at time zone p.timezone)::time=p.local_start
 and (s.ends_at at time zone p.timezone)::time=p.local_end
join public.venue_spaces vs on vs.id=p.space_id and vs.active
join public.venues v on v.id=vs.venue_id and v.published
where p.ended_at is null and s.status='available' and s.starts_at>now()+interval '24 hours'
 and not exists(select from private.weekly_decisions d where d.preference_id=p.id and d.slot_id=s.id and d.answered is not null)
 and not exists(select from public.reservation_occurrences o where o.schedule_slot_id=s.id and o.status='active')
 and not exists(select from public.monthly_pre_reservation_slots m where m.schedule_slot_id=s.id and m.status in ('pre_reserved','claimed'));
revoke all on private.weekly_openings from public,anon,authenticated;

create function public.weekly_preference_start(p_reservation uuid) returns uuid
language plpgsql security definer set search_path='' as $$
declare r public.reservations; o public.reservation_occurrences; z text; pref uuid;
begin
 perform public.assert_marketplace_writable();
 select * into strict r from public.reservations where id=p_reservation and booking_mode='single' and status in ('confirmed','completed');
 if not private.has_partner_permission(r.partner_id,'manage_schedule') or private.partner_readonly_active() then raise exception 'Sem permissão'; end if;
 select * into strict o from public.reservation_occurrences where reservation_id=r.id and status<>'cancelled';
 select timezone into strict z from public.venues where id=r.venue_id;
 insert into private.weekly_preferences(source_id,group_id,responsible_id,space_id,weekday,local_start,local_end,timezone,first_after)
 values(r.id,r.group_id,r.user_id,r.venue_space_id,extract(dow from o.starts_at at time zone z),
 (o.starts_at at time zone z)::time,(o.ends_at at time zone z)::time,z,o.starts_at)
 on conflict(space_id,weekday,local_start,local_end) where ended_at is null do nothing returning id into pref;
 if pref is null then
 select id into pref from private.weekly_preferences where source_id=r.id and ended_at is null;
 if pref is null then raise exception 'Já existe uma preferência semanal neste horário'; end if;
 end if;
 return pref;
end;$$;

create function public.weekly_preference_stop(p_id uuid) returns void language plpgsql security definer set search_path='' as $$
begin
 perform public.assert_marketplace_writable();
 update private.weekly_preferences set ended_at=now() where id=p_id and ended_at is null and
 private.has_partner_permission(private.partner_id_for_space(space_id),'manage_schedule') and not private.partner_readonly_active();
 if not found then raise exception 'Preferência não disponível'; end if;
end;$$;

create function public.weekly_preference_directory(p_venue uuid default null) returns jsonb language sql stable security definer set search_path='' as $$
 select case when p_venue is null then coalesce((select jsonb_agg(to_jsonb(a) order by a.starts_at) from (
 select w.preference_id,w.slot_id,w.starts_at,w.venue_name,w.space_name,w.price,w.timezone,
 public.reservation_receipt_mode(w.venue_id) receipt_mode
 from private.weekly_openings w where (w.group_id is null and w.responsible_id=auth.uid()) or private.can_book_for_group(w.group_id)
 ) a),'[]') else coalesce((select jsonb_agg(to_jsonb(b)) from (
 select p.id,p.weekday,p.local_start,s.name space_name,coalesce(g.name,u.display_name) customer
 from private.weekly_preferences p join public.venue_spaces s on s.id=p.space_id
 join public.profiles u on u.id=p.responsible_id left join public.marketplace_groups g on g.id=p.group_id
 where p.ended_at is null and s.venue_id=p_venue and private.has_partner_permission(private.partner_id_for_space(s.id),'manage_schedule')
 ) b),'[]') end;
$$;

create function public.weekly_preference_answer(p_id uuid,p_slot uuid,p_answer text,p_expected text,p_policy text,p_price numeric default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare p private.weekly_preferences; d private.weekly_decisions; result jsonb;
begin
 perform public.assert_marketplace_writable();
 select * into strict p from private.weekly_preferences where id=p_id for update;
 if auth.uid() is null or not ((p.group_id is null and p.responsible_id=auth.uid()) or coalesce(private.can_book_for_group(p.group_id),false)) then raise exception 'Sem permissão'; end if;
 perform 1 from public.schedule_slots where id=p_slot for update;
 select * into d from private.weekly_decisions where slot_id=p_slot and preference_id=p_id;
 if d.answered=p_answer then return jsonb_build_object('reservation_id',d.reservation_id); end if;
 if p_answer is null or p_answer not in ('confirm','release') or not exists(select from private.weekly_openings where preference_id=p_id and slot_id=p_slot and starts_at>clock_timestamp()+interval '24 hours') then raise exception 'Preferência indisponível ou prazo encerrado'; end if;
 insert into private.weekly_decisions(preference_id,slot_id,answered) values(p_id,p_slot,p_answer)
 on conflict(preference_id,slot_id) do update set answered=excluded.answered;
 if p_answer='confirm' then
 if (select price from public.schedule_slots where id=p_slot) is distinct from p_price then raise exception 'O preço mudou. Confira o novo valor antes de confirmar.'; end if;
 result:=public.book_with_receipt_mode(p_slot,p.group_id,null,false,false,p_policy,true,p_expected);
 update private.weekly_decisions set reservation_id=(result->>'reservation_id')::uuid where preference_id=p_id and slot_id=p_slot;
 end if;
 return coalesce(result,'{}'::jsonb);
end;$$;

-- Check every booking path, including older clients and direct RPC calls.
create function private.guard_weekly_booking() returns trigger language plpgsql security definer set search_path='' as $$
begin
 perform 1 from public.schedule_slots where id=new.schedule_slot_id for update;
 if exists(select from private.weekly_openings where slot_id=new.schedule_slot_id) then raise exception 'Horário com preferência semanal'; end if;
 return new;
end;$$;
create trigger weekly_guard before insert or update of schedule_slot_id,status on public.reservation_occurrences for each row when (new.status='active') execute function private.guard_weekly_booking();
create trigger weekly_guard before insert or update of schedule_slot_id,status on public.monthly_pre_reservation_slots for each row when (new.status='pre_reserved') execute function private.guard_weekly_booking();

create function private.weekly_reminders() returns void language sql security definer set search_path='' as $$
 with due as (
 insert into private.weekly_decisions(preference_id,slot_id,reminder_sent)
 select preference_id,slot_id,true from private.weekly_openings where starts_at<=now()+interval '30 hours'
 on conflict(preference_id,slot_id) do update set reminder_sent=true
 where not weekly_decisions.reminder_sent and weekly_decisions.answered is null returning preference_id,slot_id)
 insert into public.notifications(profile_id,type,title,body,entity_type,entity_id,data)
 select recipient.profile_id,'weekly_preference_reminder','Confirme seu horário avulso',
 'Confirme ou libere o horário até '||to_char((s.starts_at-interval '24 hours') at time zone p.timezone,'DD/MM HH24:MI')||' em Minhas reservas.',
 'reservation',p.source_id,jsonb_build_object('slot_id',s.id,'preference_id',p.id)
 from due join private.weekly_preferences p on p.id=due.preference_id join public.schedule_slots s on s.id=due.slot_id
 cross join lateral (
 select p.responsible_id profile_id where p.group_id is null
 union select gm.profile_id from public.marketplace_group_members gm join public.profiles u on u.id=gm.profile_id
 where gm.group_id=p.group_id and gm.active and u.status='active' and (gm.role in ('admin','organizer') or gm.can_create_events)
 ) recipient;
$$;
revoke all on function private.weekly_reminders(), private.guard_weekly_booking() from public,anon,authenticated;
select cron.schedule('weekly-preference-reminders','* * * * *','select private.weekly_reminders()');
revoke all on function public.weekly_preference_start(uuid),public.weekly_preference_stop(uuid),public.weekly_preference_directory(uuid),public.weekly_preference_answer(uuid,uuid,text,text,text,numeric) from public,anon;
grant execute on function public.weekly_preference_start(uuid),public.weekly_preference_stop(uuid),public.weekly_preference_directory(uuid),public.weekly_preference_answer(uuid,uuid,text,text,text,numeric) to authenticated;

CREATE OR REPLACE FUNCTION private.schedule_slot_is_reserved(p_schedule_slot_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$
  select case when exists(select from private.weekly_openings where slot_id=p_schedule_slot_id) or exists (
        select 1 from public.reservation_occurrences ro
        join public.reservations r on r.id=ro.reservation_id
        where ro.schedule_slot_id=p_schedule_slot_id and ro.status='active'
          and r.status in ('pending_payment','confirmed')
      ) then exists (
    select 1 from public.schedule_slots ss
    join public.venue_spaces s on s.id=ss.venue_space_id
    join public.venues v on v.id=s.venue_id
    join public.partners p on p.id=v.partner_id
    where ss.id=p_schedule_slot_id
      and exists(select 1 from public.profiles where id=auth.uid() and status='active')
      and (private.is_admin() or private.is_partner_member(v.partner_id)
        or (ss.starts_at::date>=current_date and s.active and v.published and p.status='approved'))
  ) else false end;
$function$;
