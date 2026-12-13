// Clock in / clock out. clock_events is APPEND-ONLY: these functions only ever push new rows.
// Nothing here blocks: off-site, missing location and unscheduled clock-ins all save and are flagged.
// The one refusal: a second clock-in while one is open (AlreadyClockedInError), as clock_in() in the database.
import type { ClockEvent, ClockKind, Flag, LocationStatus, Shift, Timestamp, Uuid } from '@/types'
import {
  approvedShiftMinutes,
  compareTs,
  distanceMetres,
  expectedArrival,
  formatMinutes,
  isOffSite,
  isOffStart,
  isOverWithoutExtension,
  isShortSession,
  minutesBetween,
  shiftStartAt,
  startGapDetail,
} from '@/lib/rules'
import { formatClock } from '@/lib/format'
import { effectiveTime, openClockIn } from './attendance'
import { coverShiftFor, lateArriveBy, settleCovers, shiftForClockIn } from './clockLinks'
import { raiseFlag } from './flags'
import { copy, db, newId, requireFreshClock, requireUser, serverNow } from './store'

/** What the phone sends: a GPS fix, or why there isn't one. Never a timestamp. */
export type ClockLocation = { lat: number; lng: number; accuracy_m: number } | { status: Exclude<LocationStatus, 'ok'> }

export interface ClockResult {
  event: ClockEvent
  flags: Flag[]
}

/** Clocking in while already clocked in. The screen offers Clock out or Cancel. */
export class AlreadyClockedInError extends Error {
  /** Effective time of the open clock-in. */
  readonly since: Timestamp
  constructor(since: Timestamp, message: string) {
    super(message)
    this.name = 'AlreadyClockedInError'
    this.since = since
  }
}

export async function getClockEvents(filter: { userId?: Uuid; shiftId?: Uuid; from?: Timestamp; to?: Timestamp } = {}): Promise<ClockEvent[]> {
  return copy(
    db.clockEvents
      .filter(
        (e) =>
          (filter.userId === undefined || e.user_id === filter.userId) &&
          (filter.shiftId === undefined || e.shift_id === filter.shiftId) &&
          (filter.from === undefined || compareTs(e.server_time, filter.from) >= 0) &&
          (filter.to === undefined || compareTs(e.server_time, filter.to) <= 0),
      )
      .sort((a, b) => compareTs(a.server_time, b.server_time)),
  )
}

/** Saves one clock event at the server time, and its location flags. Internal to src/data. */
export function appendEvent(userId: Uuid, shiftId: Uuid | null, kind: ClockKind, location: ClockLocation): { event: ClockEvent; flags: Flag[] } {
  const server_time = serverNow()
  const base = { id: newId('ce'), user_id: userId, shift_id: shiftId, kind, server_time, source: 'phone', assumed_time: null } as const
  const event: ClockEvent =
    'status' in location
      ? { ...base, location_status: location.status, lat: null, lng: null, accuracy_m: null, distance_m: null }
      : {
          ...base,
          location_status: 'ok',
          lat: location.lat,
          lng: location.lng,
          accuracy_m: location.accuracy_m,
          distance_m: Math.round(distanceMetres(location.lat, location.lng, db.settings.gym_lat, db.settings.gym_lng)),
        }
  db.clockEvents.push(event)

  const flags: Flag[] = []
  const ref = { user_id: userId, shift_id: shiftId, clock_event_id: event.id }
  const label = kind === 'in' ? 'Clock-in' : 'Clock-out'
  if (event.location_status !== 'ok') {
    flags.push(raiseFlag({ ...ref, kind: 'no_location', detail: `${label}: location ${event.location_status}` }))
  } else if (isOffSite(event.distance_m, event.accuracy_m, db.settings)) {
    flags.push(raiseFlag({ ...ref, kind: 'off_site', detail: `${label} ${event.distance_m} m from gym (±${event.accuracy_m} m)` }))
  }
  return { event, flags }
}

/** The published shift a clock-in now would link to: the one in its slot (shiftForClockIn() in clockLinks.ts). */
export function shiftToLink(userId: Uuid, now: Timestamp): Shift | undefined {
  return shiftForClockIn(userId, now)
}

/** For the home screen: the shift a clock-in right now would belong to, if any. */
export async function getShiftToClockInto(userId: Uuid): Promise<Shift | null> {
  return copy(shiftToLink(userId, serverNow()) ?? null)
}

/**
 * Links to the user's shift in this slot with no clock-in holding it. Otherwise a possible cover (someone else's
 * shift in the slot nobody has clocked into): taken at once if its no-show time has passed, else it waits with no
 * flag. Otherwise unscheduled. Never a second open clock-in.
 */
export async function clockIn(userId: Uuid, location: ClockLocation): Promise<ClockResult> {
  requireUser(userId)
  await requireFreshClock()
  const open = openClockIn(userId)
  if (open) {
    const since = effectiveTime(open)
    throw new AlreadyClockedInError(since, `You're already clocked in since ${formatClock(since, db.settings.timezone)}`)
  }
  const shift = shiftToLink(userId, serverNow())

  const { event, flags } = appendEvent(userId, shift?.id ?? null, 'in', location)
  if (!shift) {
    if (!coverShiftFor(userId, event.server_time)) {
      flags.push(raiseFlag({ user_id: userId, shift_id: null, clock_event_id: event.id, kind: 'unscheduled', detail: 'Clock-in with no rostered shift' }))
    } else {
      // Covered now if the shift's no-show time has passed; otherwise it waits (trial mode's job settles it).
      const before = new Date(Date.parse(event.server_time) - 1000).toISOString()
      settleCovers(event.server_time, before)
    }
  } else {
    // Their own no-show on this shift becomes their late start: the no-show is resolved (by them, by arriving)
    // and the late start is flagged instead, so Carly sees one flag for one late arrival. Someone else's stays open.
    const noShows = db.flags.filter((f) => f.shift_id === shift.id && f.kind === 'no_show' && f.user_id === userId && f.resolved_at === null)
    for (const f of noShows) {
      f.resolved_at = event.server_time
      f.resolved_by = userId
      f.resolved_note = 'Clocked in'
    }
    // Far from the expected start (the rostered one, or the later time they gave), early or late: flag only.
    const start = shiftStartAt(shift, db.settings)
    const expected = expectedArrival(start, lateArriveBy(shift, event.server_time))
    if (noShows.length > 0 || isOffStart(event.server_time, expected, db.settings)) {
      const detail = startGapDetail(event.server_time, start, expected, db.settings)
      flags.push(raiseFlag({ user_id: userId, shift_id: shift.id, clock_event_id: event.id, kind: 'off_start', detail }))
    }
  }
  return copy({ event, flags })
}

/** Closes the user's open session. Over-length and a session of a minute or two are flagged — never cut. */
export async function clockOut(userId: Uuid, location: ClockLocation): Promise<ClockResult> {
  requireUser(userId)
  await requireFreshClock()
  const open = openClockIn(userId)
  const { event, flags } = appendEvent(userId, open?.shift_id ?? null, 'out', location)
  if (!open) return copy({ event, flags })

  // The clock-out a "no clock-out" flag asked about is here now. Time over the approved length is flagged below.
  for (const f of db.flags) {
    if (f.clock_event_id === open.id && f.kind === 'missing_clock_out' && f.resolved_at === null) {
      Object.assign(f, { resolved_at: event.server_time, resolved_by: userId, resolved_note: `Clocked out ${formatClock(event.server_time, db.settings.timezone)}` })
    }
  }

  const worked = minutesBetween(effectiveTime(open), event.server_time)
  if (isShortSession(worked, db.settings)) {
    flags.push(raiseFlag({ user_id: userId, shift_id: open.shift_id, clock_event_id: event.id, kind: 'short_session', detail: `Clocked out ${worked} min after clocking in` }))
  }
  if (open.shift_id) {
    const shiftExtensions = db.extensions.filter((e) => e.shift_id === open.shift_id)
    if (isOverWithoutExtension(worked, shiftExtensions, db.settings)) {
      flags.push(
        raiseFlag({
          user_id: userId,
          shift_id: open.shift_id,
          clock_event_id: event.id,
          kind: 'over_without_extension',
          detail: `Recorded ${formatMinutes(worked)}; approved ${formatMinutes(approvedShiftMinutes(shiftExtensions, db.settings))}`,
        }),
      )
    }
  }
  return copy({ event, flags })
}
