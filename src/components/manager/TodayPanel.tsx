// Today's shifts on a black pass: who is on, done, not started, or not in yet. Anyone who clocked in off the
// roster is here too ("Not rostered"), so they never drop out of sight once Carly resolves the flag. Someone who
// came for another person's shift reads "Covering Josh?" until Josh's no-show time, then the shift is theirs ("for Josh").
import { Check, ChevronRight, ClipboardList } from 'lucide-react'
import type { AttendanceSession } from '@/data'
import type { Shift, SiteSettings, Timestamp, User } from '@/types'
import { shortName, formatClock, formatDuration, formatTime, formatTimeRange } from '@/lib/format'
import { compareTs, minutesBetween, noShowDueAt } from '@/lib/rules'
import { cn } from '@/lib/utils'

export interface TodayRow {
  /** The shift's id, or the clock-in's id off the roster: what onOpen gets. */
  id: string
  /** Rostered start, or the clock-in off the roster (the pass is in this order). */
  startsAt: Timestamp
  /** null = clocked in off the roster. */
  shift: Shift | null
  user: User
  session: AttendanceSession | null
  /** From a "running late" note: when they said they'd arrive. */
  arriveBy: Timestamp | null
  /** Notes for the shift from Carly or the team lead: true once all are seen, false if any isn't, null for none. */
  noteSeen: boolean | null
  /** The shift came to `user` as a cover: who it was rostered to. */
  coveredFor: User | null
  /** Off the roster, maybe covering: whose shift it may be. */
  mayCover: User | null
}

/** Each row opens its record (times, photos, notes) when onOpen is given. */
export function TodayPanel({ rows, settings, now, onOpen }: { rows: TodayRow[]; settings: SiteSettings; now: Timestamp; onOpen?: (recordId: string) => void }) {
  const tz = settings.timezone
  const rostered = rows.filter((r) => r.shift).length
  const offRoster = rows.filter((r) => !r.shift && !r.mayCover).length
  return (
    <section aria-labelledby="today-title" className="rounded-[18px] bg-pass p-[18px] text-pass-foreground shadow-[0_8px_24px_-12px_rgb(0_0_0/0.45)]">
      <h2 id="today-title" className="text-[15px] font-medium text-pass-muted">
        Today{rostered > 0 && ` · ${rostered} ${rostered === 1 ? 'shift' : 'shifts'}`}
        {offRoster > 0 && ` · ${offRoster} not rostered`}
      </h2>
      {rows.length === 0 ? (
        <p className="mt-2 text-base">No shifts today.</p>
      ) : (
        <ul className="mt-1 divide-y divide-pass-line">
          {rows.map(({ id, startsAt, shift, user, session, arriveBy, noteSeen, coveredFor, mayCover }) => {
            const inAt = session?.clock_in?.effective_time
            const outAt = session?.clock_out?.effective_time
            const startTs = startsAt
            const started = compareTs(now, startTs) >= 0
            // A late note keeps the row calm until its time plus the no-show window has passed.
            const lateCalm = arriveBy !== null && compareTs(now, noShowDueAt(startTs, arriveBy, settings)) < 0
            let chip: { label: string; tone: 'live' | 'done' | 'quiet' | 'warn' }
            let line: string
            if (inAt && outAt) {
              chip = { label: 'Done', tone: 'done' }
              line = `In ${formatClock(inAt, tz)} · Out ${formatClock(outAt, tz)}`
            } else if (inAt) {
              chip = { label: 'On shift', tone: 'live' }
              line = `In ${formatClock(inAt, tz)} · ${formatDuration(minutesBetween(inAt, now))}`
            } else if (!shift) {
              // Off the roster there's always a clock-in; this only keeps the types honest.
              chip = { label: 'Not rostered', tone: 'quiet' }
              line = 'Not rostered'
            } else if (started && lateCalm) {
              chip = { label: 'Running late', tone: 'quiet' }
              line = `Said about ${formatClock(arriveBy, tz)}`
            } else if (started) {
              // The roster start is a guide: calm until the no-show window has passed, then a warning.
              chip = { label: 'Not in yet', tone: compareTs(now, noShowDueAt(startTs, arriveBy, settings)) >= 0 ? 'warn' : 'quiet' }
              line = arriveBy ? `Was due ${formatTime(shift.start_time)} · said about ${formatClock(arriveBy, tz)}` : `Was due ${formatTime(shift.start_time)}`
            } else {
              chip = { label: `Starts ${formatTime(shift.start_time)}`, tone: 'quiet' }
              line = arriveBy ? `Running late · about ${formatClock(arriveBy, tz)}` : formatTimeRange(shift.start_time, shift.end_time)
            }
            // A note matters until the shift is done: one quiet line under the status, never a second chip.
            const noteLine = noteSeen === null || (inAt && outAt) ? null : noteSeen ? 'Note seen' : 'Note not seen yet'
            return (
              <li key={id}>
                <button
                  type="button"
                  disabled={!onOpen}
                  onClick={() => onOpen?.(id)}
                  className="-mx-2 flex w-[calc(100%+1rem)] items-center justify-between gap-3 rounded-[12px] px-2 py-3 text-left transition-colors enabled:hover:bg-white/[0.06] enabled:active:bg-white/10"
                >
                  <span className="min-w-0 flex-1">
                    <span className="block text-base font-medium">
                      {shortName(user.full_name)}{' '}
                      <span className="font-normal text-pass-muted">
                        · {!shift ? (mayCover ? `Covering ${shortName(mayCover.full_name)}?` : 'Not rostered') : shift.type === 'morning' ? 'Morning' : 'Night'}
                        {coveredFor && `, for ${shortName(coveredFor.full_name)}`}
                      </span>
                    </span>
                    <span className="block text-sm text-pass-muted">{line}</span>
                    {noteLine && (
                      <span className="mt-0.5 flex items-center gap-1.5 text-sm text-pass-muted">
                        <ClipboardList aria-hidden className="size-3.5 shrink-0" />
                        {noteLine}
                      </span>
                    )}
                  </span>
                  <span
                    className={cn(
                      'flex shrink-0 items-center gap-1.5 rounded-full px-2.5 py-1.5 text-[13px] leading-none font-semibold',
                      chip.tone === 'live' && 'bg-pass-foreground text-pass',
                      chip.tone === 'done' && 'bg-pass-line text-pass-foreground',
                      chip.tone === 'quiet' && 'bg-pass-line text-pass-foreground',
                      chip.tone === 'warn' && 'bg-warn-soft text-warn',
                    )}
                  >
                    {chip.tone === 'live' && <span aria-hidden className="size-[7px] rounded-full bg-brand" />}
                    {chip.tone === 'done' && <Check aria-hidden className="size-3.5" strokeWidth={3} />}
                    {chip.label}
                  </span>
                  {onOpen && <ChevronRight aria-hidden className="-mr-1 size-5 shrink-0 text-pass-muted" />}
                </button>
              </li>
            )
          })}
        </ul>
      )}
    </section>
  )
}
