-- Clock-ins find their shift by its slot, and a shift rostered late picks up the clock-in that already happened
-- (found 3 Dec 2026: the 16–29 Nov fortnight was published on 18 Nov, after Kyle, Josh and Angel had worked
-- shifts in it. Their clock-ins were saved as "Not rostered" and the slots then read "Didn't clock in": one shift
-- shown as two. Pay was right all along; hours follow the clock-in.)
--
-- 1. The slot. A clock-in belongs to the person's published shift whose rostered start is nearest to it, within
--    shift_link_window_min (default 6h) either way, and that no other clock-in holds yet. The roster time is a
--    guide: early or late is fine, it only decides Morning or Night. With 9 am / 9 pm starts, 3 am to 3 pm is
--    the Morning slot and 3 pm to 3 am the Night, so 12:30 am still belongs to the evening before.
--    (Before: a published shift dated today, any time, the earliest first.)
-- 2. Rostered late. When a shift is published, or a published shift is moved or given to someone else, the
--    person's clock-in in that slot that has no shift yet is linked to it.
-- 3. Fill once. clock_events stays append-only: times, places and sources never change. The one exception is
--    shift_id, which may go from empty to a shift exactly once, and only with a clock_links row saying which
--    shift, who and why (the trigger checks it). Its clock-out is linked with it. Photos keep their rows: those
--    held by the clock-in show on the shift.
--    On linking: the "not rostered" flag is resolved with a note, an open no-show of theirs becomes "Clocked in",
--    over-length is checked (time off the roster never was), and a start far from the roster is flagged only if
--    they could have known the start (the shift was on the roster before they clocked in).
-- 4. A clock-out closes its own "no clock-out" flag ("Clocked out 11:05 pm"). Before, a late clock-out left the
--    flag open beside the clock-out it asked about.
-- Replaces clock_in() (23), clock_out() (18) and add_photo() (20); only the parts above change.

-- ---- Settings ----

alter table site_settings
  -- How far a clock-in may be from a shift's rostered start, either way, and still belong to it.
  add column shift_link_window_min integer not null default 360 check (shift_link_window_min > 0);

-- ---- clock_links: a clock event given its shift after it was saved ----

create table clock_links (
  id uuid primary key default gen_random_uuid(),
  clock_event_id uuid not null unique references clock_events (id),
  shift_id uuid not null references shifts (id),
  -- Who caused it (whoever published or moved the shift). Null only when run by hand without a signed-in person.
  linked_by uuid references users (id),
  linked_at timestamptz not null default now(),
  reason text not null check (btrim(reason) <> '')
);
create index clock_links_shift_idx on clock_links (shift_id);

create trigger clock_links_append_only before update or delete on clock_links for each row execute function private.forbid();
create trigger clock_links_no_truncate before truncate on clock_links execute function private.forbid();

alter table clock_links enable row level security;
create policy clock_links_read on clock_links for select to authenticated
  using (exists (select 1 from public.clock_events e where e.id = clock_event_id and private.can_view_records_of(e.user_id)));
revoke all on public.clock_links from anon, authenticated;
grant select on public.clock_links to authenticated;

-- ---- clock_events: still never deleted; updated only to fill an empty shift once, with its log row ----

drop trigger clock_events_append_only on clock_events;
create trigger clock_events_never_deleted before delete on clock_events for each row execute function private.forbid();

create function private.clock_event_fill_shift() returns trigger
language plpgsql as $$
begin
  if old.shift_id is null and new.shift_id is not null
     and (to_jsonb(new) - 'shift_id') = (to_jsonb(old) - 'shift_id')
     and exists (select 1 from public.clock_links l where l.clock_event_id = new.id and l.shift_id = new.shift_id) then
    return new;
  end if;
  raise exception 'clock_events rows are never updated';
end $$;

create trigger clock_events_fill_shift_once before update on clock_events
  for each row execute function private.clock_event_fill_shift();

-- ---- The slot ----

-- Holding a shift: a counting clock-in on it that isn't waiting on a void request (as clock_in() has linked since 12).
create function private.shift_is_held(p_shift_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.clock_events e
    where e.shift_id = p_shift_id and e.kind = 'in' and not private.is_voided(e.id)
      and not exists (select 1 from public.correction_requests r where r.clock_event_id = e.id and r.kind = 'void' and r.status = 'pending'))
$$;

-- The person's published shift a clock-in at p_at belongs to: the nearest rostered start within the window,
-- not held by another clock-in. Nothing when there's none (time off the roster). shiftForClockIn() in src/data.
create function private.slot_shift_for(p_user_id uuid, p_at timestamptz) returns public.shifts
language sql stable security definer set search_path = '' as $$
  select sh.* from public.shifts sh cross join public.site_settings s
  where sh.assigned_user_id = p_user_id and sh.status = 'published'
    and sh.date between (p_at at time zone s.timezone)::date - 1 and (p_at at time zone s.timezone)::date + 1
    and abs(extract(epoch from p_at - private.shift_start_at(sh, s.timezone))) <= s.shift_link_window_min * 60
    and not private.shift_is_held(sh.id)
  order by abs(extract(epoch from p_at - private.shift_start_at(sh, s.timezone))), sh.date, sh.start_time
  limit 1
$$;

-- ---- Linking ----

-- Gives a clock-in with no shift (and its clock-out) the shift, logged in clock_links, then settles its flags.
-- p_by resolves the flags it answers; with no p_by they stay open for Carly.
create function private.link_clock_in(p_in_id uuid, p_shift_id uuid, p_by uuid, p_reason text) returns void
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

  -- Far from the rostered start: only if the start was on the roster when they clocked in.
  at := private.effective_time(ev.id);
  start_at := private.shift_start_at(sh, s.timezone);
  off_by := round(extract(epoch from at - start_at) / 60);
  if abs(off_by) > s.start_mismatch_min and greatest(sh.published_at, private.shift_moved_at(sh.id)) <= at then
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

-- After a shift is published, moved or reassigned: links its person's clock-in in its slot that has no shift yet
-- (the nearest one, when it belongs to this shift and not another). Returns the clock-in linked, or null.
create function private.link_waiting_clock_ins(p_shift_id uuid, p_by uuid, p_reason text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  s public.site_settings;
  sh public.shifts;
  start_at timestamptz;
  r record;
begin
  select * into s from public.site_settings;
  select * into sh from public.shifts x where x.id = p_shift_id;
  if sh.id is null or sh.status <> 'published' then
    return null;
  end if;
  start_at := private.shift_start_at(sh, s.timezone);
  for r in
    select e.id, private.effective_time(e.id) as at from public.clock_events e
    where e.user_id = sh.assigned_user_id and e.kind = 'in' and e.shift_id is null and not private.is_voided(e.id)
      and e.server_time between start_at - interval '1 day' and start_at + interval '1 day'
      and not exists (select 1 from public.correction_requests q where q.clock_event_id = e.id and q.kind = 'void' and q.status = 'pending')
    order by abs(extract(epoch from private.effective_time(e.id) - start_at)), e.server_time
  loop
    continue when (private.slot_shift_for(sh.assigned_user_id, r.at)).id is distinct from sh.id;
    perform private.link_clock_in(r.id, sh.id, p_by, p_reason);
    return r.id;
  end loop;
  return null;
end $$;

create function private.link_on_roster() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  newly boolean := tg_op = 'INSERT' or old.status <> 'published';
begin
  if new.status <> 'published' then
    return null;
  end if;
  if not newly and new.date = old.date and new.start_time = old.start_time and new.assigned_user_id = old.assigned_user_id then
    return null;
  end if;
  perform private.link_waiting_clock_ins(new.id, auth.uid(),
    case when newly then 'Linked when the shift was published' else 'Linked when the shift was moved' end);
  return null;
end $$;

-- Named to run before shifts_reset_no_show (after-triggers fire in name order).
create trigger shifts_link_clock_ins after insert or update on shifts
  for each row execute function private.link_on_roster();

-- ---- Clock in: by slot ----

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
    perform private.raise_flag('unscheduled', me, null, ev.id, 'Clock-in with no rostered shift');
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

-- ---- Clock out: closes its own "no clock-out" flag ----

create or replace function public.clock_out(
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
  ev public.clock_events;
  worked integer;
  approved integer;
begin
  select * into s from public.site_settings;
  ev := private.append_clock_event(me, open_in.shift_id, 'out', p_location_status, p_lat, p_lng, p_accuracy_m);

  if open_in.id is not null then
    -- The clock-out the flag asked about is here now. Time over the approved length is flagged below, as ever.
    update public.flags f set resolved_at = now(), resolved_by = me, resolved_note = 'Clocked out ' || private.fmt_local_time(ev.server_time, s.timezone)
    where f.clock_event_id = open_in.id and f.kind = 'missing_clock_out' and f.resolved_at is null;

    worked := private.session_min(open_in.id, ev.id);
    if worked < s.short_session_flag_min then
      perform private.raise_flag('short_session', me, open_in.shift_id, ev.id, format('Clocked out %s min after clocking in', worked));
    end if;
    if open_in.shift_id is not null then
      approved := private.approved_shift_min(open_in.shift_id);
      if private.is_over_length(worked, approved) then
        perform private.raise_flag('over_without_extension', me, open_in.shift_id, ev.id, format('Recorded %s; approved %s', private.fmt_min(worked), private.fmt_min(approved)));
      end if;
    end if;
  end if;
  return private.clock_result(ev);
end $$;

-- ---- Photos: a linked shift also counts the photos its clock-in already holds ----

create or replace function public.add_photo(p_shift_id uuid, p_storage_path text) returns public.photos
language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  s public.site_settings;
  sh public.shifts;
  last_out uuid;
  late boolean;
  size_bytes integer;
  saved public.photos;
begin
  if not private.is_staff() then
    raise exception 'Sign in first' using errcode = '42501';
  end if;
  select * into s from public.site_settings;
  select * into sh from public.shifts x where x.id = p_shift_id;
  if not found then
    raise exception 'That shift is no longer on the roster';
  end if;
  if sh.assigned_user_id <> me then
    raise exception 'Photos can only be added to your own shift' using errcode = '42501';
  end if;
  -- Counted one upload at a time per shift, so two at once can't both take the last place.
  perform pg_advisory_xact_lock(hashtext('photos:' || p_shift_id::text));

  if not exists (select 1 from public.clock_events e where e.shift_id = p_shift_id and e.kind = 'in' and not private.is_voided(e.id)) then
    raise exception 'Photos can be added once you clock in';
  end if;
  select e.id into last_out from public.clock_events e
  where e.shift_id = p_shift_id and e.kind = 'out' and not private.is_voided(e.id)
  order by e.server_time desc limit 1;
  late := private.photo_lateness(
    case when last_out is null then null else private.photo_window_from(last_out) + make_interval(mins => s.photo_upload_window_min) end,
    sh.date);
  if (select count(*) from public.photos p
      where p.removed_at is null
        and (p.shift_id = p_shift_id
          or p.clock_event_id in (select e.id from public.clock_events e where e.shift_id = p_shift_id and e.kind = 'in'))) >= s.max_photos_per_shift then
    raise exception 'A shift can have at most % photos', s.max_photos_per_shift;
  end if;

  if split_part(p_storage_path, '/', 2) <> p_shift_id::text or not private.is_own_photo_path(p_storage_path) then
    raise exception 'That photo isn''t in this shift''s folder';
  end if;
  -- The size Storage recorded, not what the phone says.
  select (o.metadata ->> 'size')::integer into size_bytes
  from storage.objects o where o.bucket_id = 'shift-photos' and o.name = p_storage_path;
  if size_bytes is null or size_bytes <= 0 then
    raise exception 'The photo didn''t upload. Try again.';
  end if;

  begin
    insert into public.photos (shift_id, user_id, storage_path, size_bytes, expires_at, added_late)
    values (p_shift_id, me, p_storage_path, size_bytes, now() + make_interval(months => s.photo_retention_months), late)
    returning * into saved;
  exception when unique_violation then
    raise exception 'That photo is already saved';
  end;
  return saved;
end $$;

-- ---- Privileges ----

revoke all on function private.clock_event_fill_shift() from public, anon, authenticated;
revoke all on function private.shift_is_held(uuid) from public, anon, authenticated;
revoke all on function private.slot_shift_for(uuid, timestamptz) from public, anon, authenticated;
revoke all on function private.link_clock_in(uuid, uuid, uuid, text) from public, anon, authenticated;
revoke all on function private.link_waiting_clock_ins(uuid, uuid, text) from public, anon, authenticated;
revoke all on function private.link_on_roster() from public, anon, authenticated;
