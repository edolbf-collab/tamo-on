create table public.attendance_notification_events (
  id uuid primary key default gen_random_uuid(),
  sequence_number bigint generated always as identity,
  match_id uuid not null references public.matches(id) on delete cascade,
  player_id uuid not null references public.players(id) on delete cascade,
  action text not null check (action in ('attendance-confirmed', 'attendance-declined'))
);
create index attendance_notification_events_latest
  on public.attendance_notification_events (match_id, player_id, sequence_number desc);
alter table public.attendance_notification_events enable row level security;
revoke all on public.attendance_notification_events from public, anon, authenticated;
grant select on public.attendance_notification_events to service_role;

-- NULL leaves historical notifications and unrelated notification types independent.
alter table public.user_notifications add column attendance_event_id uuid;
alter table public.user_notifications add constraint attendance_notification_once
  unique (attendance_event_id, user_id);

CREATE OR REPLACE FUNCTION public.set_my_match_game_response(p_match_id uuid, p_status text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_group_id uuid;
  v_starts_at timestamptz;
  v_max_players integer;
  v_draw_id uuid;
  v_player_id uuid;
  v_old_status text;
  v_old_position integer;
  v_old_reason text;
  v_effective_status text := lower(trim(coalesce(p_status, '')));
  v_waitlist_position integer;
  v_waitlist_reason text;
  v_confirmed integer;
  v_promoted uuid;
  v_notification_id uuid;
  v_notification_action text;
begin
  perform tamoon_legal.require_access();
  if auth.uid() is null then raise exception 'Usuário não autenticado'; end if;
  if v_effective_status not in ('confirmed','out') then raise exception 'Resposta de presença inválida'; end if;

  select m.group_id, m.starts_at, m.max_players, m.waitlist_draw_id
  into v_group_id, v_starts_at, v_max_players, v_draw_id
  from public.matches m
  where m.id = p_match_id
  for update;

  if v_group_id is null then raise exception 'Pelada não encontrada'; end if;
  if v_starts_at <= now() then raise exception 'A confirmação está encerrada para esta pelada'; end if;
  if not public.is_group_member(v_group_id) then raise exception 'Usuário não pertence ao grupo'; end if;

  select p.id into v_player_id
  from public.players p
  where p.group_id = v_group_id
    and p.user_id = auth.uid()
    and p.active is true
  limit 1;

  if v_player_id is null then raise exception 'Perfil de jogador não encontrado'; end if;

  select a.status, a.waitlist_position, a.waitlist_reason
  into v_old_status, v_old_position, v_old_reason
  from public.match_attendance a
  where a.match_id = p_match_id and a.player_id = v_player_id;

  if v_effective_status = 'confirmed' then
    select count(*)::integer
    into v_confirmed
    from public.match_attendance a
    join public.players p on p.id = a.player_id and p.active is true
    where a.match_id = p_match_id
      and a.status = 'confirmed'
      and a.player_id <> v_player_id;

    if v_draw_id is not null and v_confirmed >= v_max_players and v_old_status is distinct from 'confirmed' then
      v_effective_status := 'waitlist';
      v_waitlist_position := case
        when v_old_status = 'waitlist' then v_old_position
        else (select coalesce(max(a.waitlist_position), 0) + 1 from public.match_attendance a where a.match_id = p_match_id and a.status = 'waitlist')
      end;
      v_waitlist_reason := coalesce(v_old_reason, 'late_confirmation');
    end if;
  end if;

  insert into public.match_attendance(
    group_id, match_id, player_id, status, responded_at,
    waitlist_position, waitlist_reason, waitlist_draw_id,
    status_changed_by, status_changed_at, status_change_source
  ) values (
    v_group_id, p_match_id, v_player_id, v_effective_status, now(),
    v_waitlist_position, v_waitlist_reason,
    case when v_effective_status = 'waitlist' then v_draw_id else null end,
    auth.uid(), now(), 'self'
  )
  on conflict (match_id, player_id) do update set
    status = excluded.status,
    responded_at = excluded.responded_at,
    waitlist_position = excluded.waitlist_position,
    waitlist_reason = excluded.waitlist_reason,
    waitlist_draw_id = excluded.waitlist_draw_id,
    status_changed_by = excluded.status_changed_by,
    status_changed_at = excluded.status_changed_at,
    status_change_source = excluded.status_change_source;

  if coalesce(v_old_status, '') <> v_effective_status then
    delete from public.team_assignments where match_id = p_match_id;
  end if;

  if v_old_status = 'confirmed' and v_effective_status <> 'confirmed' then
    v_promoted := public.promote_match_waitlist(p_match_id);
  elsif v_old_status = 'waitlist' and v_effective_status <> 'waitlist' then
    perform public.renumber_match_waitlist(p_match_id);
  end if;

  -- The match row stays locked until commit, including this transition record.
  if v_effective_status = 'confirmed' and coalesce(v_old_status, '') not in ('confirmed', 'waitlist') then
    v_notification_action := 'attendance-confirmed';
  elsif v_effective_status = 'out' and v_old_status = 'confirmed' then
    v_notification_action := 'attendance-declined';
  end if;

  if v_notification_action is not null then
    insert into public.attendance_notification_events (match_id, player_id, action)
    values (p_match_id, v_player_id, v_notification_action)
    returning id into v_notification_id;
  end if;

  insert into public.app_logs(user_id, group_id, event_type, severity, metadata)
  values (
    auth.uid(), v_group_id, 'attendance_self_updated', 'info',
    jsonb_build_object(
      'match_id', p_match_id,
      'player_id', v_player_id,
      'response_type', 'game',
      'requested_status', lower(trim(p_status)),
      'effective_status', v_effective_status
    )
  );

  return jsonb_build_object(
    'status', v_effective_status,
    'waitlist_position', v_waitlist_position,
    'notification_event_id', v_notification_id,
    'notification_action', v_notification_action,
    'player_id', v_player_id,
    'group_id', v_group_id,
    'promoted_player_id', v_promoted
  );
end;
$function$;
