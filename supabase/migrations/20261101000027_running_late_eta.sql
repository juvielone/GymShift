-- Running late, with a time (Phase 2b, built 13 Dec 2026). A "Running late" note now offers 15 min · 30 min · 1 hour
-- or a time the person picks. That time is when Carly expects them, so:
-- 1. "Far from start" is measured from the time they gave, not the rostered start, when they gave one before
--    clocking in and it is later than the start (private.expected_arrival()). Someone who said "about 10:30 pm"
--    and came at 10:35 pm isn't flagged; one who came at 1 am still is. The flag reads both times.
-- 2. add_note() refuses an arrival time past the shift's slot (start plus shift_link_window_min): a clock-in that
--    late wouldn't belong to the shift anyway.
-- The no-show time already waits for the note (private.no_show_due() in 26). Pay is unchanged: time starts at clock-in.
-- Replaces add_note() (07), link_clock_in() and clock_in() (26); only the parts above change.
-- expectedArrival() / startGapDetail() in src/lib/rules.ts mirror this; keep them in step.

-- ---- When they're expected: the start, or a later time from their own "running late" note ----

-- Only notes written by the person on the shift no later than p_before (the clock-in), newest first.
create function private.expected_arrival(sh public.shifts, p_before timestamptz) returns timestamptz
language sql stable security definer set search_path = '' as $$
  select greatest(private.shift_start_at(sh, s.timezone), coalesce(late.arrive_by, '-infinity'))
  from public.site_settings s
  left join lateral (
    select n.arrive_by from public.notes n
    where n.shift_id = sh.id and n.user_id = sh.assigned_user_id and n.tag = 'running_late' and n.created_at <= p_before
    order by n.created_at desc limit 1
  ) late on true
$$;

-- "Clock-in 2h after the 9:00 pm start", or "Clock-in 2h after the 10:30 pm they gave (start 9:00 pm)".
create function private.start_gap_detail(p_at timestamptz, sh public.shifts, p_ref timestamptz) returns text
language sql stable security definer set search_path = '' as $$
  select format('Clock-in %s %s the %s',
    private.fmt_min(abs(round(extract(epoch from p_at - p_ref) / 60)::integer)),
    case when p_at < p_ref then 'before' else 'after' end,
    case when p_ref = private.shift_start_at(sh, s.timezone)
      then private.fmt_local_time(p_ref, s.timezone) || ' start'
      else private.fmt_local_time(p_ref, s.timezone) || ' they gave (start ' || private.fmt_local_time(private.shift_start_at(sh, s.timezone), s.timezone) || ')'
    end)
  from public.site_settings s
$$;

-- ---- Notes: an arrival time must fall in the shift's slot ----

create or replace function public.add_note(
  p_shift_id uuid,
  p_body text,
  p_tag public.note_tag default null,
  p_arrive_by timestamptz default null
) returns public.notes
language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  s public.site_settings;
  sh public.shifts;
  saved public.notes;
begin
  if not private.is_staff() then
    raise exception 'Sign in first' using errcode = '42501';
  end if;
  select * into s from public.site_settings;
  select * into sh from public.shifts x where x.id = p_shift_id;
  if not found then
    raise exception 'That shift is no longer on the roster';
  end if;
  if sh.assigned_user_id <> me and (select r.view_records_scope from private.my_role() r) <> 'all' then
    raise exception 'Notes can only be added to your own shift' using errcode = '42501';
  end if;
  if p_body is null or btrim(p_body) = '' then
    raise exception 'A note needs some text';
  end if;
  if p_tag = 'running_late' and p_arrive_by is null then
    raise exception 'Say about when you will arrive';
  end if;
  if p_tag = 'running_late' and p_arrive_by > private.shift_start_at(sh, s.timezone) + make_interval(mins => s.shift_link_window_min) then
    raise exception 'That''s too late for this shift. Tell your manager instead.';
  end if;

  insert into public.notes (shift_id, user_id, body, tag, arrive_by)
  values (p_shift_id, me, btrim(p_body), p_tag, case when p_tag = 'running_late' then p_arrive_by end)
  returning * into saved;
  return saved;
end $$;

-- ---- Linking a clock-in: far from the time they gave ----

create or replace function private.link_clock_in(p_in_id uuid, p_shift_id uuid, p_by uuid, p_reason text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  s public.site_settings;
  ev public.clock_events;
  sh public.shifts;
  out_id uuid;
  at timestamptz;
  ref timestamptz;
  worked integer;
  approved integer;
begin
  select * into s from public.site_settings;
  select * into ev from public.clock_events e where e.id = p_in_id;
  select * into sh from public.shifts x where x.id = p_shift_id;
  if ev.id is null or ev.kind <> 'in' or ev.shift_id is not null or sh.id is null or sh.assigned_user_id <> ev.user_id then
    raise exception 'That clock-in can''t be linked to this shift';
  end if;

  out_id := private.paired_out(ev.id);
  insert into public.clock_links (clock_event_id, shift_id, linked_by, reason) values (ev.id, sh.id, p_by, p_reason);
  update public.clock_events e set shift_id = sh.id where e.id = ev.id;
  if out_id is not null and (select e.shift_id from public.clock_events e where e.id = out_id) is null then
    insert into public.clock_links (clock_event_id, shift_id, linked_by, reason) values (out_id, sh.id, p_by, p_reason);
    update public.clock_events e set shift_id = sh.id where e.id = out_id;
  end if;

  if p_by is not null then
    update public.flags f set resolved_at = now(), resolved_by = p_by, resolved_note = 'Linked to the rostered shift'
    where f.clock_event_id = ev.id and f.kind = 'unscheduled' and f.resolved_at is null;
    update public.flags f set resolved_at = now(), resolved_by = p_by, resolved_note = 'Clocked in'
    where f.shift_id = sh.id and f.kind = 'no_show' and f.user_id = ev.user_id and f.resolved_at is null;
  end if;

  -- Far from the expected start (the rostered one, or the time they gave): only if the start was on the roster
  -- when they clocked in, and never for a cover (they came for someone else's shift, at whatever time they agreed).
  at := private.effective_time(ev.id);
  ref := private.expected_arrival(sh, ev.server_time);
  if abs(round(extract(epoch from at - ref) / 60)) > s.start_mismatch_min and greatest(sh.published_at, private.shift_moved_at(sh.id)) <= at
     and private.cover_clock_in() is distinct from ev.id then
    perform private.raise_flag('off_start', ev.user_id, sh.id, ev.id, private.start_gap_detail(at, sh, ref));
  end if;

  -- Over the approved length: off the roster this was never checked. Flag only; every minute is paid.
  if out_id is not null and not exists (select 1 from public.flags f where f.clock_event_id = out_id and f.kind = 'over_without_extension') then
    worked := private.session_min(ev.id, out_id);
    approved := private.approved_shift_min(sh.id);
    if private.is_over_length(worked, approved) then
      perform private.raise_flag('over_without_extension', ev.user_id, sh.id, out_id, format('Recorded %s; approved %s', private.fmt_min(worked), private.fmt_min(approved)));
    end if;
  end if;
end $$;

-- ---- Clock in: far from the time they gave ----

create or replace function public.clock_in(
  p_location_status public.location_status,
  p_lat double precision default null,
  p_lng double precision default null,
  p_accuracy_m double precision default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  me uuid := private.require_staff();
  s public.site_settings;
  open_in public.clock_events := private.open_clock_in(me);
  linked public.shifts;
  ev public.clock_events;
  ref timestamptz;
  no_shows integer := 0;
begin
  select * into s from public.site_settings;
  if open_in.id is not null then
    -- The phone shows "You're already clocked in since …" with Clock out / Cancel; detail carries the time.
    raise exception 'You''re already clocked in since %', private.fmt_local_time(private.effective_time(open_in.id), s.timezone)
      using errcode = 'GS409', detail = to_char(private.effective_time(open_in.id) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"');
  end if;

  linked := private.slot_shift_for(me, now());

  ev := private.append_clock_event(me, linked.id, 'in', p_location_status, p_lat, p_lng, p_accuracy_m);
  if linked.id is null then
    if (private.cover_shift_for(me, now())).id is null then
      perform private.raise_flag('unscheduled', me, null, ev.id, 'Clock-in with no rostered shift');
    else
      -- A possible cover: covered now if the shift's no-show time has passed, else it waits for the job.
      perform private.settle_covers(now() - interval '1 second');
      select * into ev from public.clock_events e where e.id = ev.id;
    end if;
  else
    -- Their own no-show becomes their late start: resolved by them arriving, and the start flagged instead.
    update public.flags f set resolved_at = now(), resolved_by = me, resolved_note = 'Clocked in'
    where f.shift_id = linked.id and f.kind = 'no_show' and f.user_id = me and f.resolved_at is null;
    get diagnostics no_shows = row_count;
    -- Far from the expected start, early or late (isOffStart(), expectedArrival() in src/lib/rules.ts). Flag only.
    ref := private.expected_arrival(linked, ev.server_time);
    if no_shows > 0 or abs(round(extract(epoch from ev.server_time - ref) / 60)) > s.start_mismatch_min then
      perform private.raise_flag('off_start', me, linked.id, ev.id, private.start_gap_detail(ev.server_time, linked, ref));
    end if;
  end if;
  return private.clock_result(ev);
end $$;

-- ---- Privileges ----

revoke all on function private.expected_arrival(public.shifts, timestamptz) from public, anon, authenticated;
revoke all on function private.start_gap_detail(timestamptz, public.shifts, timestamptz) from public, anon, authenticated;
