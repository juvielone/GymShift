-- Covers: whoever clocks in decides who worked the shift (decided 9 Dec 2026, after Gladys covered a night informally).
-- Cleaners often cover for each other by a message between themselves. Before this, one cover showed as two
-- problems: the rostered person "Didn't clock in" and the one who came "Not rostered".
--
-- 1. A possible cover. Someone clocks in with no shift of their own in the slot, while exactly one other person's
--    published shift in that slot has nobody clocked in (private.cover_shift_for()). The clock-in saves with no
--    shift and no "not rostered" flag yet: the rostered person may still come.
-- 2. The cover. Once that shift's no-show time has passed (start plus no_show_after_min, or later after a
--    "running late" note) and its person still hasn't clocked in, the shift moves to whoever came: right away
--    when they clock in after that time, else by the scheduled job. It's logged like any change (old person, new
--    person), by the person who covered, with their clock-in in shift_changes.cover_clock_event_id. Their
--    clock-in is linked (fill once, clock_links). No no-show is raised; one already open is resolved
--    ("Covered by …"). No approval: the clock-in is the record. No "far from start" flag: they came to cover.
-- 3. Not a cover. If the rostered person clocks in after all, or two shifts in the slot could be the one, the
--    clock-in gets its "not rostered" flag from the job, as before (one cleaner per shift; anything else is a
--    message to Carly).
-- Names: everyone involved sees who covered (the rostered person, Carly, the team lead). Cleaners still never see
-- other people's shifts or hours. The rostered person may read the change log rows that gave their shift away.
-- Replaces shift_change() (12), reset_no_show_on_move() (23), link_clock_in(), link_on_roster() and clock_in() (25),
-- and raise_due_flags() (23); only the parts above change. coverShiftFor() / settleCovers() in src/data/clockLinks.ts
-- mirror it.

-- ---- The change log knows a cover ----

alter table shift_changes
  -- Set when the change is a cover: the clock-in of the person who worked the shift.
  add column cover_clock_event_id uuid references clock_events (id);

-- The person whose shift was given away can see that change (and so who took it).
create policy shift_changes_read_given_away on shift_changes for select to authenticated
  using (field = 'assigned_user_id' and old_value = auth.uid()::text);

-- During a cover (set transaction-locally by private.cover_shift()): who covered, and their clock-in.
create function private.cover_clock_in() returns uuid
language sql stable set search_path = '' as $$
  select nullif(current_setting('gymshift.cover_clock_in', true), '')::uuid
$$;

create function private.cover_by() returns uuid
language sql stable set search_path = '' as $$
  select nullif(current_setting('gymshift.cover_by', true), '')::uuid
$$;

create or replace function private.shift_change() returns trigger
language plpgsql as $$
declare
  clocked boolean := exists (select 1 from public.clock_events e where e.shift_id = old.id and not private.is_voided(e.id));
  -- A cover is made by the scheduled job too, with nobody signed in: the person who covered made the change.
  actor uuid := coalesce(auth.uid(), private.cover_by());
  -- Set (transaction-local) by the swap decision function, so the log links back to the request.
  swap uuid := nullif(current_setting('gymshift.swap_id', true), '')::uuid;
  cover uuid := private.cover_clock_in();
  field text;
  before_value text;
  after_value text;
begin
  if tg_op = 'DELETE' then
    if old.status <> 'draft' then
      raise exception 'A published shift is never deleted. Cancel it instead.';
    end if;
    if clocked then
      raise exception 'Someone has clocked into this shift, so it stays on the roster.';
    end if;
    return old;
  end if;

  if old.status = 'cancelled' then
    raise exception 'This shift was cancelled';
  end if;
  if not (old.status = new.status or (old.status = 'draft' and new.status = 'published') or (old.status = 'published' and new.status = 'cancelled')) then
    raise exception 'A shift can go from draft to published, or from published to cancelled';
  end if;
  if new.id <> old.id or new.created_by <> old.created_by or new.created_at <> old.created_at then
    raise exception 'Who created a shift, and when, never changes';
  end if;
  if clocked and new.assigned_user_id <> old.assigned_user_id then
    raise exception 'Someone has clocked into this shift, so it can''t be reassigned. Correct the attendance instead.';
  end if;
  if clocked and new.status = 'cancelled' then
    raise exception 'Someone has clocked into this shift, so it stays on the roster.';
  end if;

  new.fortnight_start := private.fortnight_start_of(new.date);

  if old.status = 'published' then
    foreach field in array array['date', 'type', 'start_time', 'end_time', 'assigned_user_id', 'status'] loop
      before_value := to_jsonb(old) ->> field;
      after_value := to_jsonb(new) ->> field;
      if before_value is distinct from after_value then
        if actor is null then
          raise exception 'Changes to a published shift need a signed-in person, so the log says who';
        end if;
        -- Times read "19:00" like TimeString in src/types.
        if field in ('start_time', 'end_time') then
          before_value := left(before_value, 5);
          after_value := left(after_value, 5);
        end if;
        insert into public.shift_changes (shift_id, field, old_value, new_value, changed_by, swap_id, cover_clock_event_id)
        values (old.id, field::public.shift_change_field, before_value, after_value, actor, swap, cover);
      end if;
    end loop;
  end if;
  return new;
end $$;

-- ---- A covered shift's open no-show says who covered ----

create or replace function private.reset_no_show_on_move() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  moved boolean := new.date is distinct from old.date or new.start_time is distinct from old.start_time;
  reassigned boolean := new.assigned_user_id is distinct from old.assigned_user_id;
  covered_by text;
begin
  if old.status <> 'published' or new.status <> 'published' or not (moved or reassigned) then
    return null;
  end if;
  if private.cover_clock_in() is not null then
    select u.full_name into covered_by from public.users u where u.id = new.assigned_user_id;
  end if;
  update public.flags f
  set resolved_at = now(), resolved_by = coalesce(auth.uid(), private.cover_by()),
      resolved_note = coalesce('Covered by ' || covered_by,
        private.shift_moved_note(new, moved, reassigned, (select s.timezone from public.site_settings s)))
  where f.shift_id = new.id and f.kind = 'no_show' and f.resolved_at is null;
  return null;
end $$;

-- ---- The no-show time, shared by the job and covers (noShowDueAt() in src/lib/rules.ts) ----

create function private.no_show_due(sh public.shifts) returns timestamptz
language sql stable security definer set search_path = '' as $$
  select greatest(private.shift_start_at(sh, s.timezone), coalesce(late.arrive_by, '-infinity')) + make_interval(mins => s.no_show_after_min)
  from public.site_settings s
  left join lateral (
    select n.arrive_by from public.notes n
    where n.shift_id = sh.id and n.user_id = sh.assigned_user_id and n.tag = 'running_late'
    order by n.created_at desc limit 1
  ) late on true
$$;

-- ---- Which shift a clock-in may be covering ----

-- Any counting clock event on the shift, even one waiting on a void request: such a shift can't change hands.
create function private.has_clock_events(p_shift_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.clock_events e where e.shift_id = p_shift_id and not private.is_voided(e.id))
$$;

-- Someone else's published shift in the slot of a clock-in at p_at that nobody has clocked into: the nearest start
-- within the window. Nothing if there's none, or if two people's shifts start then (we can't tell whose).
-- The caller has already found no shift of p_user_id's own in the slot. coverShiftFor() in src/data/clockLinks.ts.
create function private.cover_shift_for(p_user_id uuid, p_at timestamptz) returns public.shifts
language plpgsql stable security definer set search_path = '' as $$
declare
  s public.site_settings;
  found_shift public.shifts;
  ties integer;
begin
  select * into s from public.site_settings;
  select sh.* into found_shift from public.shifts sh
  where sh.assigned_user_id <> p_user_id and sh.status = 'published'
    and sh.date between (p_at at time zone s.timezone)::date - 1 and (p_at at time zone s.timezone)::date + 1
    and abs(extract(epoch from p_at - private.shift_start_at(sh, s.timezone))) <= s.shift_link_window_min * 60
    and not private.has_clock_events(sh.id)
  order by abs(extract(epoch from p_at - private.shift_start_at(sh, s.timezone))), sh.date, sh.start_time
  limit 1;
  if found_shift.id is null then
    return null;
  end if;
  select count(*) into ties from public.shifts sh
  where sh.id <> found_shift.id and sh.assigned_user_id <> p_user_id and sh.status = 'published'
    and sh.date between found_shift.date - 1 and found_shift.date + 1
    and private.shift_start_at(sh, s.timezone) = private.shift_start_at(found_shift, s.timezone)
    and not private.has_clock_events(sh.id);
  if ties > 0 then
    return null;
  end if;
  return found_shift;
end $$;

-- ---- Linking: a cover isn't flagged as far from the start ----

create or replace function private.link_clock_in(p_in_id uuid, p_shift_id uuid, p_by uuid, p_reason text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  s public.site_settings;
  ev public.clock_events;
  sh public.shifts;
  out_id uuid;
  at timestamptz;
  start_at timestamptz;
  off_by integer;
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

  -- Far from the rostered start: only if the start was on the roster when they clocked in, and never for a cover
  -- (they came for someone else's shift, at whatever time they agreed).
  at := private.effective_time(ev.id);
  start_at := private.shift_start_at(sh, s.timezone);
  off_by := round(extract(epoch from at - start_at) / 60);
  if abs(off_by) > s.start_mismatch_min and greatest(sh.published_at, private.shift_moved_at(sh.id)) <= at
     and private.cover_clock_in() is distinct from ev.id then
    perform private.raise_flag('off_start', ev.user_id, sh.id, ev.id,
      format('Clock-in %s %s the %s start', private.fmt_min(abs(off_by)), case when off_by < 0 then 'before' else 'after' end, private.fmt_local_time(start_at, s.timezone)));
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

-- A cover links its own clock-in (cover_shift() below), not whichever one the roster trigger would pick.
create or replace function private.link_on_roster() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  newly boolean := tg_op = 'INSERT' or old.status <> 'published';
begin
  if new.status <> 'published' or private.cover_clock_in() is not null then
    return null;
  end if;
  if not newly and new.date = old.date and new.start_time = old.start_time and new.assigned_user_id = old.assigned_user_id then
    return null;
  end if;
  perform private.link_waiting_clock_ins(new.id, auth.uid(),
    case when newly then 'Linked when the shift was published' else 'Linked when the shift was moved' end);
  return null;
end $$;

-- ---- The cover itself ----

-- Gives the shift to whoever made clock-in p_in_id, logged as their change, and links their clock-in to it.
create function private.cover_shift(p_in_id uuid, p_shift_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  ev public.clock_events;
  rostered text;
begin
  select * into ev from public.clock_events e where e.id = p_in_id;
  select u.full_name into rostered from public.shifts sh join public.users u on u.id = sh.assigned_user_id where sh.id = p_shift_id;
  perform set_config('gymshift.cover_by', ev.user_id::text, true);
  perform set_config('gymshift.cover_clock_in', ev.id::text, true);
  update public.shifts sh set assigned_user_id = ev.user_id where sh.id = p_shift_id;
  perform private.link_clock_in(ev.id, p_shift_id, ev.user_id, 'Covered ' || rostered);
  perform set_config('gymshift.cover_by', '', true);
  perform set_config('gymshift.cover_clock_in', '', true);
end $$;

-- A clock-in waiting to see if it's a cover: off the roster, counting, and not yet called "not rostered".
create function private.is_waiting_cover(e public.clock_events) returns boolean
language sql stable security definer set search_path = '' as $$
  select e.kind = 'in' and e.shift_id is null and not private.is_voided(e.id)
    and not exists (select 1 from public.correction_requests q where q.clock_event_id = e.id and q.kind = 'void' and q.status = 'pending')
    and not exists (select 1 from public.flags f where f.clock_event_id = e.id and f.kind = 'unscheduled')
$$;

-- Each waiting clock-in, oldest first: a cover once the shift's no-show time has passed, "not rostered" once
-- there's no shift it could be covering (its person came, or it's ambiguous), else it keeps waiting.
-- Returns how many it settled. Run by clock_in() and by the scheduled job.
create function private.settle_covers(p_since timestamptz) returns integer
language plpgsql security definer set search_path = '' as $$
declare
  r record;
  sh public.shifts;
  settled integer := 0;
begin
  for r in
    select e.id, e.user_id, private.effective_time(e.id) as at from public.clock_events e
    where e.server_time > p_since and private.is_waiting_cover(e)
    order by e.server_time
  loop
    sh := private.cover_shift_for(r.user_id, r.at);
    if sh.id is null then
      perform private.raise_flag('unscheduled', r.user_id, null, r.id, 'Clock-in with no rostered shift');
      settled := settled + 1;
    elsif private.no_show_due(sh) <= now() then
      perform private.cover_shift(r.id, sh.id);
      settled := settled + 1;
    end if;
  end loop;
  return settled;
end $$;

-- ---- Clock in: a possible cover waits, an overdue one is covered at once ----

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
  start_at timestamptz;
  off_by integer;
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
    -- Far from the rostered start, early or late (minutesFromStart() in src/lib/rules.ts). Flag only.
    start_at := private.shift_start_at(linked, s.timezone);
    off_by := round(extract(epoch from ev.server_time - start_at) / 60);
    if no_shows > 0 or abs(off_by) > s.start_mismatch_min then
      perform private.raise_flag('off_start', me, linked.id, ev.id,
        format('Clock-in %s %s the %s start', private.fmt_min(abs(off_by)), case when off_by < 0 then 'before' else 'after' end, private.fmt_local_time(start_at, s.timezone)));
    end if;
  end if;
  return private.clock_result(ev);
end $$;

-- ---- The scheduled job: covers first, so a covered shift is never a no-show ----

create or replace function private.raise_due_flags() returns integer
language plpgsql security definer set search_path = '' as $$
declare
  s public.site_settings;
  -- Only recent shifts and sessions: switching the job on doesn't flag months of old test data.
  look_back constant interval := interval '2 days';
  raised integer := 0;
  r record;
begin
  -- One run at a time, if a run is ever slow.
  if not pg_try_advisory_xact_lock(hashtext('gymshift:raise_due_flags')) then
    return 0;
  end if;
  select * into s from public.site_settings;

  -- Covers: a shift taken by someone who came holds a clock-in, so the no-show check below skips it.
  raised := raised + private.settle_covers(now() - look_back - interval '1 day');

  -- No-show: still from the rostered start (or the "running late" note's time), noShowDueAt() in rules.ts.
  for r in
    select sh.id, sh.assigned_user_id, private.no_show_due(sh) as due,
      -- When they could first have known about the shift as it is now (rosteredInTime() in rules.ts).
      greatest(sh.published_at, moved.at) as noticed_at
    from public.shifts sh
    cross join lateral (select private.shift_moved_at(sh.id) as at) moved
    where sh.status = 'published'
      and sh.date between (now() at time zone s.timezone)::date - 3 and (now() at time zone s.timezone)::date
      and not exists (select 1 from public.clock_events e where e.shift_id = sh.id and e.kind = 'in' and not private.is_voided(e.id))
      -- Raised once per version of the shift: a no-show from before its last move doesn't count.
      and not exists (select 1 from public.flags f where f.shift_id = sh.id and f.kind = 'no_show' and f.created_at >= coalesce(moved.at, '-infinity'))
  loop
    continue when r.due > now() or r.due < now() - look_back;
    -- Rostered after it was due: they couldn't have come. Not a no-show.
    continue when r.noticed_at > r.due;
    perform private.raise_flag('no_show', r.assigned_user_id, r.id, null, 'No clock-in by ' || private.fmt_local_time(r.due, s.timezone));
    raised := raised + 1;
  end loop;

  -- Missing clock-out: from the expected finish, clock-in plus the approved length (missingOutDueAt()).
  for r in
    select e.id, e.user_id, e.shift_id, private.expected_end(e.id) + make_interval(mins => s.missing_out_after_min) as due
    from public.clock_events e
    where e.kind = 'in' and not private.is_voided(e.id)
      and e.server_time > now() - look_back - interval '1 day'
      -- Closed only when the person's very next counting clock event is a clock-out (as clock_out() pairs them).
      and private.paired_out(e.id) is null
      and not exists (select 1 from public.flags f where f.clock_event_id = e.id and f.kind = 'missing_clock_out')
  loop
    continue when r.due > now() or r.due < now() - look_back;
    perform private.raise_flag('missing_clock_out', r.user_id, r.shift_id, r.id, 'No clock-out by ' || private.fmt_local_time(r.due, s.timezone));
    raised := raised + 1;
  end loop;

  return raised;
end $$;

-- ---- Privileges ----

revoke all on function private.cover_clock_in() from public, anon, authenticated;
revoke all on function private.cover_by() from public, anon, authenticated;
revoke all on function private.no_show_due(public.shifts) from public, anon, authenticated;
revoke all on function private.has_clock_events(uuid) from public, anon, authenticated;
revoke all on function private.cover_shift_for(uuid, timestamptz) from public, anon, authenticated;
revoke all on function private.cover_shift(uuid, uuid) from public, anon, authenticated;
revoke all on function private.is_waiting_cover(public.clock_events) from public, anon, authenticated;
revoke all on function private.settle_covers(timestamptz) from public, anon, authenticated;
