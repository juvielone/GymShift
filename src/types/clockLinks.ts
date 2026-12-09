// Table: clock_links — APPEND-ONLY. A clock event given its shift after it was saved: a shift rostered (published,
// moved or reassigned) after the person had already clocked in for it. clock_events.shift_id is filled from empty
// exactly once, and only with one of these rows saying which shift, who and why. Nothing else on the event changes.
import type { Timestamp, Uuid } from './common'

export interface ClockLink {
  id: Uuid
  /** One link per event. A clock-in's clock-out is linked with it. */
  clock_event_id: Uuid
  shift_id: Uuid
  /** Whoever published or moved the shift. */
  linked_by: Uuid | null
  linked_at: Timestamp
  /** "Linked when the shift was published" / "Linked when the shift was moved" / "Covered Josh Lagos". */
  reason: string
}
