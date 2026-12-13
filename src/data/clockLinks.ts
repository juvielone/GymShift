// Which shift a clock-in belongs to: its slot. Mirrors …25_link_clock_ins.sql.
// A clock-in belongs to the person's published shift whose rostered start is nearest, within shift_link_window_min
// either way, and that no other clock-in holds. The roster time is a guide: it picks Morning or Night, not punctuality.
// A shift rostered late (published, moved or reassigned after the person had clocked in) picks up that clock-in:
// clock_events.shift_id is filled from empty once, logged in clock_links (fill once). Times, places and photos
// never change; photos held by the clock-in show on the shift.
// Covers (…26_covers.sql): someone clocks in for another person's shift in the slot. It waits calmly until that
// shift's no-show time; if its person still hasn't come, the shift moves to whoever did (logged as their change).
import type { ClockEvent, Shift, Timestamp, Uuid } from '@/types'
import { approvedShiftMinutes, compareTs, expectedArrival, formatMinutes, isInShiftWindow, isOffStart, isOverApproved, minutesBetween, noShowDueAt, shiftStartAt, startGapDetail } from '@/lib/rules'
import { effectiveTime, hasPendingVoid, isVoided, pairedOut } from './attendance'
import { raiseFlag } from './flags'
import { db, newId } from './store'

/** A counting clock-in on the shift that isn't waiting on a void request (private.shift_is_held()). */
const isHeld = (shiftId: Uuid) => db.clockEvents.some((e) => e.shift_id === shiftId && e.kind === 'in' && !isVoided(e.id) && !hasPendingVoid(e.id))

/** The published shift a clock-in by `userId` at `at` belongs to, or undefined: time off the roster (private.slot_shift_for()). */
export function shiftForClockIn(userId: Uuid, at: Timestamp): Shift | undefined {
  const distance = (s: Shift) => Math.abs(minutesBetween(shiftStartAt(s, db.settings), at))
  return db.shifts
    .filter((s) => s.assigned_user_id === userId && s.status === 'published' && isInShiftWindow(at, shiftStartAt(s, db.settings), db.settings) && !isHeld(s.id))
    .sort((a, b) => distance(a) - distance(b) || (a.date + a.start_time).localeCompare(b.date + b.start_time))[0]
}

/** When the person could first have known the shift as it is: published, or last moved or reassigned (private.shift_moved_at()). */
function noticedAt(shift: Shift): Timestamp | null {
  const moves = db.shiftChanges
    .filter((c) => c.shift_id === shift.id && (c.field === 'date' || c.field === 'start_time' || c.field === 'assigned_user_id'))
    .map((c) => c.changed_at)
  return [shift.published_at, ...moves].filter((t): t is Timestamp => t !== null).sort(compareTs).at(-1) ?? null
}

function fillShift(event: ClockEvent, shiftId: Uuid, by: Uuid | null, reason: string, at: Timestamp) {
  db.clockLinks.push({ id: newId('clock-link'), clock_event_id: event.id, shift_id: shiftId, linked_by: by, linked_at: at, reason })
  event.shift_id = shiftId
}

/**
 * Gives a clock-in with no shift (and its clock-out) the shift, then settles its flags (private.link_clock_in()).
 * A cover is never "far from the start": they came for someone else's shift, at whatever time they agreed.
 */
function linkClockIn(clockIn: ClockEvent, shift: Shift, by: Uuid | null, reason: string, now: Timestamp, cover = false) {
  if (clockIn.kind !== 'in' || clockIn.shift_id !== null || clockIn.user_id !== shift.assigned_user_id) {
    throw new Error("That clock-in can't be linked to this shift")
  }
  const out = pairedOut(clockIn)
  fillShift(clockIn, shift.id, by, reason, now)
  if (out && out.shift_id === null) fillShift(out, shift.id, by, reason, now)

  if (by !== null) {
    const answer = (match: (f: (typeof db.flags)[number]) => boolean, note: string) => {
      for (const f of db.flags) {
        if (f.resolved_at === null && match(f)) Object.assign(f, { resolved_at: now, resolved_by: by, resolved_note: note })
      }
    }
    answer((f) => f.clock_event_id === clockIn.id && f.kind === 'unscheduled', 'Linked to the rostered shift')
    answer((f) => f.shift_id === shift.id && f.kind === 'no_show' && f.user_id === clockIn.user_id, 'Clocked in')
  }

  // Far from the expected start (the rostered one, or the time they gave): only if the start was on the roster
  // when they clocked in.
  const at = effectiveTime(clockIn)
  const start = shiftStartAt(shift, db.settings)
  const expected = expectedArrival(start, lateArriveBy(shift, clockIn.server_time))
  const known = noticedAt(shift)
  if (!cover && isOffStart(at, expected, db.settings) && known !== null && compareTs(known, at) <= 0) {
    raiseFlag({
      user_id: clockIn.user_id,
      shift_id: shift.id,
      clock_event_id: clockIn.id,
      kind: 'off_start',
      detail: startGapDetail(at, start, expected, db.settings),
    })
  }

  // Over the approved length: off the roster this was never checked. Flag only; every minute is paid.
  if (out && !db.flags.some((f) => f.clock_event_id === out.id && f.kind === 'over_without_extension')) {
    const worked = minutesBetween(at, effectiveTime(out))
    const approved = approvedShiftMinutes(
      db.extensions.filter((e) => e.shift_id === shift.id),
      db.settings,
    )
    if (isOverApproved(worked, approved, db.settings)) {
      raiseFlag({
        user_id: clockIn.user_id,
        shift_id: shift.id,
        clock_event_id: out.id,
        kind: 'over_without_extension',
        detail: `Recorded ${formatMinutes(worked)}; approved ${formatMinutes(approved)}`,
      })
    }
  }
}

/**
 * After a shift is published, moved or reassigned: links its person's clock-in in its slot that has no shift yet,
 * the nearest one, when it belongs to this shift and not another (private.link_waiting_clock_ins()).
 */
export function linkWaitingClockIn(shift: Shift, by: Uuid | null, reason: string, now: Timestamp): ClockEvent | null {
  if (shift.status !== 'published') return null
  const start = shiftStartAt(shift, db.settings)
  const dayMs = 86_400_000
  const candidates = db.clockEvents
    .filter(
      (e) =>
        e.user_id === shift.assigned_user_id &&
        e.kind === 'in' &&
        e.shift_id === null &&
        !isVoided(e.id) &&
        !hasPendingVoid(e.id) &&
        Math.abs(Date.parse(e.server_time) - Date.parse(start)) <= dayMs,
    )
    .map((e) => ({ e, at: effectiveTime(e) }))
    .sort((a, b) => Math.abs(minutesBetween(start, a.at)) - Math.abs(minutesBetween(start, b.at)) || compareTs(a.e.server_time, b.e.server_time))
  for (const { e, at } of candidates) {
    if (shiftForClockIn(shift.assigned_user_id, at)?.id !== shift.id) continue
    linkClockIn(e, shift, by, reason, now)
    return e
  }
  return null
}

// ---- Covers ----

/** Any counting clock event on the shift, even one waiting on a void request (private.has_clock_events()). */
const hasClockEvents = (shiftId: Uuid) => db.clockEvents.some((e) => e.shift_id === shiftId && !isVoided(e.id))

/** The shift's no-show time: its start, or a later "running late" time, plus the window (private.no_show_due()). */
export function shiftNoShowDue(shift: Shift): Timestamp {
  return noShowDueAt(shiftStartAt(shift, db.settings), lateArriveBy(shift), db.settings)
}

/**
 * The time given in the newest "running late" note by the person on the shift, written no later than `before`
 * (a clock-in), or null (the subquery in private.expected_arrival() / private.no_show_due()).
 */
export function lateArriveBy(shift: Shift, before?: Timestamp): Timestamp | null {
  const late = db.notes
    .filter((n) => n.shift_id === shift.id && n.user_id === shift.assigned_user_id && n.tag === 'running_late')
    .filter((n) => before === undefined || compareTs(n.created_at, before) <= 0)
    .sort((a, b) => compareTs(a.created_at, b.created_at))
    .at(-1)
  return late?.arrive_by ?? null
}

/**
 * Someone else's published shift in the slot of a clock-in by `userId` at `at` that nobody has clocked into: the
 * nearest start. Undefined if there's none, or if two people's shifts start then (we can't tell whose).
 * Call only when `userId` has no shift of their own in the slot. Mirrors private.cover_shift_for().
 */
export function coverShiftFor(userId: Uuid, at: Timestamp): Shift | undefined {
  const startOf = (s: Shift) => shiftStartAt(s, db.settings)
  const open = db.shifts.filter((s) => s.assigned_user_id !== userId && s.status === 'published' && isInShiftWindow(at, startOf(s), db.settings) && !hasClockEvents(s.id))
  const distance = (s: Shift) => Math.abs(minutesBetween(startOf(s), at))
  const nearest = [...open].sort((a, b) => distance(a) - distance(b) || (a.date + a.start_time).localeCompare(b.date + b.start_time))[0]
  if (!nearest) return undefined
  return open.some((s) => s.id !== nearest.id && compareTs(startOf(s), startOf(nearest)) === 0) ? undefined : nearest
}

/** A clock-in waiting to see if it's a cover: off the roster, counting, not yet called "not rostered" (private.is_waiting_cover()). */
export function isWaitingCover(e: ClockEvent): boolean {
  return (
    e.kind === 'in' &&
    e.shift_id === null &&
    !isVoided(e.id) &&
    !hasPendingVoid(e.id) &&
    !db.flags.some((f) => f.clock_event_id === e.id && f.kind === 'unscheduled')
  )
}

/** The shift a waiting clock-in may be covering, for the screens ("Covering Josh?"). Undefined once it's settled. */
export function possibleCoverOf(e: ClockEvent): Shift | undefined {
  return isWaitingCover(e) ? coverShiftFor(e.user_id, effectiveTime(e)) : undefined
}

/**
 * The shift moves to whoever made `clockIn`: logged as their change (with their clock-in), the shift's open no-show
 * closed with who covered, and their clock-in linked (private.cover_shift()).
 */
function coverShift(clockIn: ClockEvent, shift: Shift, now: Timestamp) {
  const rostered = db.users.find((u) => u.id === shift.assigned_user_id)
  const coverer = db.users.find((u) => u.id === clockIn.user_id)
  db.shiftChanges.push({
    id: newId('shift-change'),
    shift_id: shift.id,
    field: 'assigned_user_id',
    old_value: shift.assigned_user_id,
    new_value: clockIn.user_id,
    changed_by: clockIn.user_id,
    changed_at: now,
    swap_id: null,
    cover_clock_event_id: clockIn.id,
  })
  shift.assigned_user_id = clockIn.user_id
  for (const f of db.flags) {
    if (f.shift_id === shift.id && f.kind === 'no_show' && f.resolved_at === null) {
      Object.assign(f, { resolved_at: now, resolved_by: clockIn.user_id, resolved_note: `Covered by ${coverer?.full_name ?? 'someone else'}` })
    }
  }
  linkClockIn(clockIn, shift, clockIn.user_id, `Covered ${rostered?.full_name ?? 'someone else'}`, now, true)
}

/**
 * Each waiting clock-in, oldest first: a cover once the shift's no-show time has passed, "not rostered" once there's
 * no shift it could be covering (its person came, or it's ambiguous), else it keeps waiting. Returns how many it
 * settled. Run on clock-in, and in trial mode on start and each refresh (private.settle_covers()).
 */
export function settleCovers(now: Timestamp, since: Timestamp): number {
  let settled = 0
  const waiting = db.clockEvents.filter((e) => compareTs(e.server_time, since) > 0 && isWaitingCover(e)).sort((a, b) => compareTs(a.server_time, b.server_time))
  for (const e of waiting) {
    const shift = coverShiftFor(e.user_id, effectiveTime(e))
    if (!shift) {
      raiseFlag({ user_id: e.user_id, shift_id: null, clock_event_id: e.id, kind: 'unscheduled', detail: 'Clock-in with no rostered shift' })
      settled += 1
    } else if (compareTs(shiftNoShowDue(shift), now) <= 0) {
      coverShift(e, shift, now)
      settled += 1
    }
  }
  return settled
}
