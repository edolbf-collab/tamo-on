-- Run against a disposable database after applying the attendance migration.
-- The test runner must set the authenticated player and supply a future match.
begin;
do $$
declare
  match_id uuid := current_setting('test.match_id')::uuid;
  answer text;
  response jsonb;
  event_ids uuid[] := '{}';
  notification_id uuid;
begin
  foreach answer in array array['confirmed','out','out','confirmed','confirmed','out'] loop
    response := public.set_my_match_game_response(match_id, answer);
    notification_id := (response->>'notification_event_id')::uuid;
    if current_setting('test.previous_answer', true) is not distinct from answer then
      if notification_id is not null then raise exception 'Repeated answer generated an event'; end if;
    else
      if notification_id is null or notification_id = any(event_ids) then
        raise exception 'Missing or reused transition ID for %', answer;
      end if;
      if response->>'notification_action' is distinct from
          (case answer when 'out' then 'attendance-declined' else 'attendance-confirmed' end) then
        raise exception 'Wrong notification type for %', answer;
      end if;
      event_ids := array_append(event_ids, notification_id);
    end if;
    perform set_config('test.previous_answer', answer, true);
  end loop;
  if cardinality(event_ids) <> 4 then raise exception 'Expected four distinct transitions'; end if;
end $$;
rollback;
