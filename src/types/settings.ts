// Table: site_settings (single row, one site in v1). All business-rule numbers come from here — never hardcode them.
import type { Timestamp, Uuid } from './common'

export interface SiteSettings {
  site_name: string
  timezone: string
  gym_lat: number
  gym_lng: number
  /** Geofence radius in metres (default 150). */
  radius_m: number
  /** Minutes after shift start with no clock-in before a no-show flag (default 90: the roster start is a guide). */
  no_show_after_min: number
  /** Minutes after the expected finish (clock-in plus approved length) with no clock-out before a missing-clock-out flag (default 30). */
  missing_out_after_min: number
  /** Standard shift length in minutes (180 = 3h). */
  standard_shift_min: number
  /** Maximum shift length with approved extension(s), in minutes (210 = 3.5h). */
  max_shift_min: number
  /** Maximum minutes in a single extension request (30). */
  max_extension_request_min: number
  /** A Monday that starts a fortnight; every roster/pay fortnight is counted from it in 14-day steps. */
  roster_anchor_date: string
  default_morning_start: string
  default_night_start: string
  max_photos_per_shift: number
  /** Minutes after clock-out during which photos can still be added (default 180). */
  photo_upload_window_min: number
  /** Minutes after adding a photo during which the cleaner can remove it themselves (default 10). */
  photo_remove_window_min: number
  photo_retention_months: number
  /** Late photos are allowed until the end of the fortnight, and at least to the end of this many days after the shift (default 2). */
  late_photo_min_days: number
  /** A clock-in further than this from the rostered start asks first, and is flagged (default 90). */
  start_mismatch_min: number
  /**
   * How far a clock-in may be from a shift's rostered start, either way, and still belong to that shift (default 360).
   * Decides Morning or Night, not punctuality: further away, it is time off the roster.
   */
  shift_link_window_min: number
  /** A session shorter than this is flagged (default 2). */
  /** Minutes over the approved length allowed before the over-length flag (default 10). Flag only: every minute is paid. */
  over_length_grace_min: number
  short_session_flag_min: number
  /** A session still open this long after its expected finish is closed at that finish (default 120). */
  auto_close_after_min: number
  /** Who last changed the gym location or radius, and when. null = never changed in the app. */
  updated_by: Uuid | null
  updated_at: Timestamp | null
}
