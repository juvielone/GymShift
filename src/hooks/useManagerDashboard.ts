// Everything Carly's dashboard shows, loaded through '@/data'. Server time only.
import { useCallback, useEffect, useState } from 'react'
import { getCurrentUser, getFlags, getFortnightHours, getNotes, getOpenIssues, getOpenSupplyAlerts, getSettings, getShiftAttendance, getShiftChanges, getShiftNotes, getShifts, getUnscheduledToday, getUsers, refreshData, serverNow } from '@/data'
import type { Note, SiteSettings, Timestamp, User } from '@/types'
import type { FlagView } from '@/components/manager/FlagSheet'
import type { TodayRow } from '@/components/manager/TodayPanel'
import { loadRequests, type RequestItem } from '@/hooks/requests'
import { addDays, compareTs, fortnightStartOf, localDate, recordsOldestDate } from '@/lib/rules'
import { zonedTimestamp } from '@/lib/format'

export interface ManagerDashboard {
  me: User
  settings: SiteSettings
  now: Timestamp
  requests: RequestItem[]
  flags: FlagView[]
  /** Open "Supplies low" and "Something wrong" notes, oldest first. */
  notes: { note: Note; user: User | null }[]
  today: TodayRow[]
  /** Fortnight start dates that have published shifts, oldest first, and the one containing today. */
  fortnights: string[]
  currentFortnight: string
  /** Worked minutes this fortnight across everyone (closed sessions only), for the one-line hours row. */
  fortnightMin: number
}

async function load(): Promise<ManagerDashboard> {
  const [me, settings] = await Promise.all([getCurrentUser(), getSettings()])
  const now = serverNow()
  const today = localDate(now, settings)
  const [users, shifts, flags, supplies, issues, late, requests] = await Promise.all([
    getUsers(),
    getShifts({ status: 'published' }),
    getFlags({ open: true }),
    getOpenSupplyAlerts(),
    getOpenIssues(),
    getNotes({ tag: 'running_late' }),
    loadRequests(me, settings),
  ])
  const userById = new Map(users.map((u) => [u.id, u]))
  const shiftById = new Map(shifts.map((s) => [s.id, s]))
  // Flags an extra-time card already shows (over approved time, no clock-out) aren't listed twice.
  const inCards = new Set(requests.flatMap((r) => (r.kind === 'extension' ? r.flags.map((f) => f.id) : [])))

  const todayShifts = shifts.filter((s) => s.date === today)
  const todayNotes = await getShiftNotes({ viewerId: me.id, shiftIds: todayShifts.map((s) => s.id) })
  const todayRows: TodayRow[] = []
  for (const shift of todayShifts) {
    const user = userById.get(shift.assigned_user_id)
    // Running late is information for this card only, never a task in the list. Newest note wins.
    const arriveBy = late.find((n) => n.shift_id === shift.id)?.arrive_by ?? null
    // Notes for the shift: seen once the person on it has tapped "Got it" on every one.
    const forShift = todayNotes.filter((n) => n.shift_id === shift.id)
    const noteSeen = forShift.length === 0 ? null : forShift.every((n) => n.seen_at !== null)
    const startsAt = zonedTimestamp(shift.date, shift.start_time, settings.timezone)
    // Came to them as a cover: whose it was.
    const cover = (await getShiftChanges(shift.id)).filter((c) => c.cover_clock_event_id !== null).at(-1)
    const coveredFor = cover ? (userById.get(cover.old_value) ?? null) : null
    if (user) todayRows.push({ id: shift.id, startsAt, shift, user, session: await getShiftAttendance(shift.id), arriveBy, noteSeen, coveredFor, mayCover: null })
  }
  // Clocked in off the roster: on the pass like everyone else, whether or not its flag is resolved.
  for (const r of await getUnscheduledToday(me.id)) {
    todayRows.push({ id: r.id, startsAt: r.starts_at, shift: null, user: r.user, session: r.session, arriveBy: null, noteSeen: null, coveredFor: null, mayCover: r.may_cover?.rostered ?? null })
  }
  todayRows.sort((a, b) => compareTs(a.startsAt, b.startsAt))

  // Every fortnight from the roster anchor (or the retention limit, if later) up to today's, empty ones too,
  // so earlier pay periods stay reachable; plus any later fortnight already on the roster.
  const currentFortnight = fortnightStartOf(today, settings)
  const oldest = fortnightStartOf(recordsOldestDate(today, settings), settings)
  const fortnightSet = new Set(shifts.map((s) => s.fortnight_start).filter((f) => f >= oldest))
  for (let f = currentFortnight; f >= oldest && f >= settings.roster_anchor_date; f = addDays(f, -14)) fortnightSet.add(f)
  const fortnights = [...fortnightSet].sort()

  const fortnightMin = (await getFortnightHours(currentFortnight)).reduce((sum, r) => sum + r.total_min, 0)

  return {
    me,
    settings,
    now,
    requests,
    // Oldest first, matching requests: the longest-waiting item is handled first.
    flags: flags
      .filter((f) => !inCards.has(f.id))
      .sort((a, b) => compareTs(a.created_at, b.created_at))
      .flatMap((flag) => {
        const user = userById.get(flag.user_id)
        return user ? [{ flag, user, shift: flag.shift_id ? (shiftById.get(flag.shift_id) ?? null) : null }] : []
      }),
    notes: [...supplies, ...issues].sort((a, b) => compareTs(a.created_at, b.created_at)).map((note) => ({ note, user: userById.get(note.user_id) ?? null })),
    today: todayRows,
    fortnights,
    currentFortnight,
    fortnightMin,
  }
}

/** Refreshes every 30 s so Today keeps up with clock-ins. */
export function useManagerDashboard() {
  const [data, setData] = useState<ManagerDashboard | null>(null)
  const [error, setError] = useState<string | null>(null)

  const refresh = useCallback(async () => {
    try {
      await refreshData()
      setData(await load())
      setError(null)
    } catch (e) {
      setError(e instanceof Error ? e.message : 'Something went wrong')
    }
  }, [])

  useEffect(() => {
    void refresh()
    const id = setInterval(() => void refresh(), 30_000)
    return () => clearInterval(id)
  }, [refresh])

  return { data, error, refresh }
}
