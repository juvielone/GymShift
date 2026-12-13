import type { ClockLink } from '@/types'
import { GLADYS, shiftId } from './ids'

// Gladys's cover of Josh's 4 Nov morning (shift-change-04): her clock-in waited with no shift until his no-show
// time, then took the shift. Her clock-out came after, so it was saved on the shift directly.
export const clockLinks: ClockLink[] = [
  { id: 'clock-link-01', clock_event_id: 'ce-11', shift_id: shiftId('2026-11-04', 'morning'), linked_by: GLADYS, linked_at: '2026-11-04T08:30:00+11:00', reason: 'Covered Josh Lagos' },
]
