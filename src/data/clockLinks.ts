// Which shift a clock-in belongs to: its slot. Mirrors …24_link_clock_ins.sql.
// A clock-in belongs to the person's published shift whose rostered start is nearest, within shift_link_window_min
// either way, and that no other clock-in holds. The roster time is a guide: it picks Morning or Night, not punctuality.
// A shift rostered late (published, moved or reassigned after the person had clocked in) picks up that clock-in:
// clock_events.shift_id is filled from empty once, logged in clock_links (fill once). Times, places and photos
// never change; photos held by the clock-in show on the shift.
import type { ClockEvent, Shift, Timestamp, Uuid } from '@/types'
import { approvedShiftMinutes, compareTs, formatMinutes, isInShiftWindow, isOffStart, isOverApproved, minutesBetween, minutesFromStart, shiftStartAt } from '@/lib/rules'
import { formatClock } from '@/lib/format'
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

/** Gives a clock-in with no shift (and its clock-out) the shift, then settles its flags (private.link_clock_in()). */
function linkClockIn(clockIn: ClockEvent, shift: Shift, by: Uuid | null, reason: string, now: Timestamp) {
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

  // Far from the rostered start: only if the start was on the roster when they clocked in.
  const at = effectiveTime(clockIn)
  const start = shiftStartAt(shift, db.settings)
  const known = noticedAt(shift)
  if (isOffStart(at, start, db.settings) && known !== null && compareTs(known, at) <= 0) {
    const off = minutesFromStart(at, start)
    raiseFlag({
      user_id: clockIn.user_id,
      shift_id: shift.id,
      clock_event_id: clockIn.id,
      kind: 'off_start',
      detail: `Clock-in ${formatMinutes(Math.abs(off))} ${off < 0 ? 'before' : 'after'} the ${formatClock(start, db.settings.timezone)} start`,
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
