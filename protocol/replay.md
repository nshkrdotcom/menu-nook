# Private replay format 1

The signed tray owns the only writer. `%LOCALAPPDATA%\Menu Nook\Jarvis.replay\replay.sqlite3` is an independent private sibling of the profile, not a journal or backup member. The signed helper verifies the profile hash and ACL/ordinary-path checks before the paired read-only cursor opens SQLite. WAL and SHM are part of the same protection and quota. No keyboard record exists. The writer is authorized by the existing J4 epoch, independent of generic capture. The authenticated state response carries only aggregate health.

## Mouse payload

All values little-endian, exactly 88 bytes per report, concatenated in source order. No native pointers or padded structures. IDs are scoped to the recording; zero means unresolved/not present. UTC is Unix microseconds, monotonic time is the tray's QPC converted to microseconds; `event_time` is the original Windows message time in milliseconds.

| Offset | Bytes | Field |
|---:|---:|---|
| 0 | 8 | source sequence |
| 8 | 8 | receipt monotonic microseconds |
| 16 | 8 | receipt UTC microseconds |
| 24 | 8 | device identity |
| 32 | 8 | foreground incarnation |
| 40 | 8 | pointer-window incarnation |
| 48 | 2 | raw mouse flags (relative/absolute/virtual desktop) |
| 50 | 2 | combined button/wheel flags |
| 52 | 2 | signed raw button data / wheel delta |
| 54 | 2 | sampled position valid (0 or 1) |
| 56 | 4 | signed raw X axis |
| 60 | 4 | signed raw Y axis |
| 64 | 4 | signed cursor screen X |
| 68 | 4 | signed cursor screen Y |
| 72 | 4 | raw buttons |
| 76 | 4 | extra information |
| 80 | 4 | original Windows event time |
| 84 | 4 | reserved, must be zero |

Combined reports are not split. Invalid positions do not support position claims. Window geometry and sampled positions use the DPI-aware tray's screen coordinates; raw absolute-axis flags retain their distinct basis. Unresolved metadata is not repaired from the current desktop.

## Relational contract

`src/replay.c` declares the authoritative schema. `identity` binds the format and profile hash. `recording` holds the random recording ID, profile hash, tray boot, epoch, UTC/QPC anchors and frequency, end time and controlled end reason. `page` uses an AUTOINCREMENT key, inclusive source and monotonic ranges, first UTC, format, counts, packed byte length and mouse BLOB. `window_event` stores each occurrence's source position, event code/time, incarnation and foreground IDs, title/app, nullable rectangle/monitor geometry, DPI, lookup status and observed time. Event codes are Windows WinEvent codes or the reserved codes below. `gap` is a content-free page with inclusive affected sequence/time bounds, known count and controlled reason. `progress` is one row per recording with the atomic committed cursor, totals, sampled queue bytes, sample UTC, preceding commit duration, physical bytes, volume free bytes, WAL and checkpoint counts, writer SQLite version, freelist bytes, completed commit histogram (<10, <50, <100, >=100 ms) and preceding SQLite result. Detailed counters are snapshots; live J4 totals and heartbeat may be newer.

| Reserved code | Meaning |
|---|---|
| `0x10000` | baseline begin |
| `0x10001` | baseline window |
| `0x10002` | complete enumeration end |
| `0x10003` | clock boundary |
| `0x10004` | display change |
| `0x10005` | queue gap (stored in gap table, not window_event) |
| `0x10006` | incomplete enumeration |
| `0x10007` | baseline foreground |
| `0x10008` | display enumeration begin |
| `0x10009` | monitor observation |
| `0x1000A` | display enumeration end |

Window observations with an incarnation may carry a controlled status suffix `;visible=0/1;placement=normal/minimized/maximized/unknown;cloak=-1/0..7`. The prefix remains the metadata lookup disposition. Visibility is the observed window style, not proof of actual unobscured pixels; placement and DWM cloak flags are separate observations made at `observed_us`, not inferred from the earlier notification. A missing suffix means state was not observed. The native WinEvent codes include show/hide, minimize/restore, cloak/uncloak, create/destroy, focus, name and location notifications. Notifications and delayed metadata observations are distinct facts.

A display group uses consecutive source rows, no native handles or persistent device names. A monitor row stores screen rectangle in `x,y,w,h`, work rectangle in `mx,my,mw,mh`, the monitor API's reported effective DPI (null if unavailable or axes disagree), and `primary`/`secondary` status. These are not window DPI values. End stores the number of monitor rows in `x` and `complete` or `partial` status. A complete group requires a begin, 1–32 valid monitor rows, exactly one primary and a matching complete end in the same recording without intervening loss/exclusion. Snapshots are sampled on authorized baseline and display notifications, and compared periodically for actual layout changes; absence of intermediate transitions is not inferred. Reader applies historical changes only as they become due. Display observations are private context, not physical input totals or inference material. No SQLite DDL, store reset or parallel reader is needed.

A usable complete baseline has its own end without intervening new begin, partial marker or unexpected gap. Intentional protected-context exclusions are explicit and never fabricated as observations. A recording boundary prevents joining incarnations. Readers never write or checkpoint and release the transaction before scheduling, assembly or rendering. Page/format/count/sequence checks refuse malformed pages. No migration or alternate reader is provided for the experimental store. If the store identity/schema is refused, diagnose it before an explicit stopped-pair reset.

## Storage and recovery

The writer measures database, WAL, SHM and volume free bytes before admission and again after maintenance. Capacity checks retain a 16 MiB transaction reserve and begin pressure maintenance with 64 MiB headroom. Checkpoint the WAL before deletion under pressure; a pinned WAL or insufficient volume headroom can defer cleanup. Expire bounded prefixes, preserving a complete baseline for an open recording, and use bounded incremental vacuum. On a storage pause, scrub staged report content and admit only an ordered, content-free reserved loss range until writes can resume. `storage_pressure`, `storage_or_queue_pressure` and `storage_pressure_epoch_boundary` are unknown-content gaps, not intentional exclusions or observed activity. A fresh baseline follows the gap when the queue recovers. On reopen, an interrupted recording ends at the actual last committed receipt (mouse, window or gap); its uncommitted tail remains unknown. If shutdown cannot safely write its closing metadata, reopen performs that recovery rather than inventing a clean stop. On revocation, scrub queued reports belonging to the old epoch and retain receipt identity for accounting. In-flight SQLite transactions still use the existing authority recheck before commit; neither this nor RAM scrubbing is a claim about OS paging or crash dumps.

## Owner operations

`/activity-lab` is paired-only and needs the current unlocked arm. Returning to live clears review RAM; lock, restart and invalidated authority do likewise. Historical selection uses the same read-only cursor and a frozen upper page, with monotonic pacing and a one-hour maximum selection. The native writer keeps running. Playback stops at unknown loss, clock or recording boundaries; known exclusions are explicit markers. `scripts/forget-replay.ps1 -ConfirmForgetAll` requires the installed pair to be stopped and deletes the entire independent store (not journal evidence), including SQLite sidecars. A stopped-pair `scripts/forget-replay.ps1 -ConfirmForgetRange -From <UTC ISO 8601> -To <UTC ISO 8601>` operation replaces every page containing an observation in the half-open range with an explicit `owner_forgotten` gap. It removes all payload and window rows on each affected page, including adjacent observations on that page, and preserves sequence positions and aggregate counts. It uses the same exclusive profile lock and tray singleton; no live writer or reader may remain running. A successful range operation also requires a successful WAL truncate checkpoint; a blocked checkpoint is reported as incomplete even if logical deletion already committed, and repeating the stopped range operation is idempotent. Neither operation promises physical secure erasure. Keep the exact Jarvis pair pin updated after committing/pushing the associated Jarvis changes. See the implementation docset for qualification and remaining limitations.
