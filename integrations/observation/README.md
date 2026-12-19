# Upstream workstation integrations

Pinned dependencies (version and archive digests in `upstream.ps1`): Watchexec 2.8.0,
OpenTelemetry Collector Contrib 0.167.0, Tetragon 1.8.0. Sysmon is Microsoft-signed.

- Windows filesystem notifications: Watchexec, read by the enrolled OTP worker.
  WSL: one user-owned Watchexec unit per enrolled root, systemd supervision and
  a dedicated persistent journal namespace (64 MiB target, seven-day retention).
  A narrow unprivileged libsystemd reader uses the existing port framing and the
  canonical committed Journal cursor. No inventory scanner, private queue or
  database. Upstream notifications remain best-effort; gaps report known boundaries.
- Process events: Sysmon and Windows audit plus scoped Tetragon export. The
  existing protected OpenTelemetry queue sends batches of at most four records.
  The host validates and commits a batch before acknowledging it.
- WSL process lifecycle: one root-owned systemd service, launched by a one-shot
  shell adapter that execs Tetragon; explicit owner start/stop on maintenance.
  The previous supervisor loop is gone. Rotation bounds retained export logs.

Only the explicit privileged provisioner installs OS services or alters Windows
process termination audit policy. Do not activate until the new filter and
field-mask configuration and scope are qualified on the actual workstation.
Windows native logging can continue outside Jarvis maintenance; WSL process
and file collection can continue while WSL is running and the provider is offline.
The owner pause stops the collection target and all enrolled guest units. Windows
filesystem coverage remains host-connected. No shell profile edits.

## Integration disposition

| Component | Current boundary and decision |
|---|---|
| Sysmon / Windows Security Event Log | Keep Microsoft-signed OS process lifecycle events (Sysmon 1/5, audit 4689), scoped by configured user/SID and cutoff. Observed December 18, 2026: Sysmon 15.31.0.0; Sysmon log 64 MiB circular, Security log 20 MiB circular. These are OS limits, not a guaranteed time horizon. Raw OS events may contain more information than the retained normalized representation. |
| OpenTelemetry Collector Contrib 0.167.0 | Keep upstream Windows service/task and persistent delivery queue. The configured Windows receivers poll at 250 ms. Field transforms and source-specific loopback credentials precede host admission. Export queue uses file_storage with fsync, configured max_size 268435456, 8192 queue entries, one consumer, batches of four items and 200 ms flush. These are configuration limits, not measured occupancy or an end-to-end lossless guarantee. Host ACK follows commit. |
| Tetragon 1.8.0 | Keep the existing root-owned guest systemd service, UID/namespace/root scope and field masking. A single export set rotates across boots: 8 MiB per file and 31 backups. The native exported node name carries boot/namespace identity, independently of the rotating file name. Guest availability and rotation can bound coverage. No second guest BEAM or new shipper. |
| Watchexec 2.8.0 | Keep Windows direct OTP port and WSL user-owned units. Windows pending normalized buffer is bounded (256); an oversized line, normalized overflow or observed 256-message mailbox high-water closes the port and attempts to commit an overflow gap before the existing source retry. This is not a hard raw mailbox limit while blocked on admission. A file worker stops at durable storage capacity and remains halted until explicit activation; source history may be incomplete. WSL units write to dedicated journal namespace with configured 64 MiB and seven-day target, not a private spool. |
| libsystemd adapter | Keep existing narrow reader, remove hidden process-dictionary port cache. Each enrolled WSL filesystem worker owns one framed port, requests at most 16 native rows / 262144 response bytes after read credit; idle interval is 1 second. Resume from the committed cursor, represent known discontinuities as gaps, and restart the worker on transport failure. The current reader requires libsystemd v254 or later for native sequence identity and is rebuilt using the existing guest provisioner. |
| profile-security | Keep existing signed Win32 utility, separate from tray and acquisition. Owner ACL, no-reparse checks, share-exclusive lock and atomic private-file replacement are security requirements, not interchangeable with ordinary path-based file IO. Validate the actual `journal.sqlite3`, operation-owned `journal.create-<id>.sqlite3`, restored `journal-<id>.sqlite3` and their SQLite sidecars before opening the Journal under the existing profile lock; the same check covers backup roots. The host config takes a profile directory, not a fictitious database path. |

Source of pins and digests: `upstream.ps1`; OS scope, deployment and retention: `native-guest.sh`, `watchexec.args`, and the scripts in `../../scripts`. Host transport and normalization: `examples/desktop/lib/jarvis_host/{native_process_ingress,source_worker,workstation_page,watchexec,journal_watch,process}.ex` from repository root. The host passes bounded originals and explicit gaps to Jarvis; Jarvis owns committed receipts and authorization. No old pipe-based observation protocol remains.

Upstream alternatives reviewed: the [pinned OTel journald receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/receiver/journaldreceiver) uses Linux journalctl and its own cursor/storage configuration. Equivalence to the committed Jarvis cursor, guest namespace and rotation handling has not been established; a guest collector adds another runtime and queue. Do not introduce it just to unify transports. [systemd cursor semantics](https://www.freedesktop.org/software/systemd/man/262/sd_journal_test_cursor.html) require testing an exact cursor after seek, as the retained native reader does. [Win32 CreateFileW](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-createfilew) supplies no-reparse and sharing flags used by the private-file helper. No superior replacement established.

Upstream references: [Sysmon](https://learn.microsoft.com/en-us/sysinternals/downloads/sysmon), [Tetragon](https://tetragon.io/docs/), [Watchexec](https://github.com/watchexec/watchexec), [OTel](https://github.com/open-telemetry/opentelemetry-collector-contrib). Pinned archive licenses/installed binary versions are not independently requalified in this source-only review; retain existing notices and binaries. No collector upgrades. The current-format reader, protected-file helper, profile and native export configuration have been deployed and reconciled. The signed helper rejected unsafe Journal ACLs and reopened a current store. The latest sender correction changes only the existing Collector configuration, not its task, credentials, queue, guest service or recorder identity. No new service or upstream binary. Do not infer lossless retention or registration readiness from configured limits.

### Current native-process ingress bounds

The pinned, uncompressed OTLP/HTTP JSON sender uses known-length HTTP requests.
Each process stream reserves 512 KiB encoded input and 128 KiB normalized
admission capacity before reading; the persistent WSL file reader reserves its
256 KiB response maximum plus 128 KiB normalized capacity. The Gate admits at
most four pages and 1 MiB of combined declared capacity. A nominated HTTP
request PID retains its reservation until release or monitored termination,
independently of worker/lease expiry. Permanent invalid envelopes and pages are
rejected with 400, oversized bodies with 413, and transient unavailability with
503. Valid selected originals require a durable commit before success; malformed
members in a valid batch retain the existing explicit incomplete-gap treatment.

The sender's four-item batch reduces request-size multiplication but is not a
JSON byte-size guarantee. An authenticated malformed or oversized request is
permanently rejected only after a committed incomplete-gap row; this records a
known loss boundary, not the number of missing events. A capacity failure or
identity-integrity failure stops the affected source and leaves the request
unacknowledged (503). The existing upstream queue retains retry ownership. Bandit, VM/OS buffers,
JSON/XML parser allocations and the Watchexec mailbox are not globally bounded
by these admission reservations. The filelog receiver truncates oversized native rows instead of splitting them.
Parser failures and unscopable rows (including invalid UID/PID, malformed absolute CWD, missing or inconsistent native namespace/node identity) are replaced upstream by the fixed
`jarvis:incomplete` body before entering the exporter queue. All enrolled WSL
process streams receive that content-free boundary because the shared producer
cannot identify the affected root from a malformed row. The existing admission
path commits an incomplete gap, without claiming an exact lost-event count;
Only proven out-of-scope UID and root attribution is silently excluded. The host independently verifies attribution, canonical process fields and native occurrence identity; malformed individual observations become sanitized incomplete gaps without poisoning valid neighboring observations. Windows acquisition remains account/SID scoped; project CWD is only optional classification. This does not account for data lost
before filelog sees it, or for upstream silent loss. Sender-size, raw mailbox
pressure and finite-retention coverage limits remain explicit.


### Watch readiness and pressure

The pinned Watchexec CLI does not expose the Rust library's `fs_ready` receiver
in its event-only interface. The library signal itself denotes settled
reconciliation, not success of every directory registration. No new probe,
registration delay or scanner is used. `idle` denotes a connected/quiet reader,
not verified producer coverage; `Admission armed` is an authority state.
An observed source restart/overflow or malformed record is an explicit gap.
The current reader supplies the systemd invocation ID and exact native sequence identity. Producer changes and a missing exact cursor report known discontinuities. Filtered-only reads advance through a durable checkpoint receipt rather than an invented observation. The format-2 reader was built against installed systemd 259.9; exact cursor advance and missing-cursor detection passed. The installed reader and launcher matched their validated artifacts, and all three WSL file scopes retained representative creates on December 18, 2026.

References: https://github.com/watchexec/watchexec/blob/v2.8.0/crates/cli/src/lib.rs
and https://docs.rs/watchexec/8.4.4/watchexec/config/struct.Config.html#method.fs_ready .

### Tetragon epoch retention

The pinned upstream `pkg/reader/node/node.go` exports `HUBBLE_NODE_NAME` as
`node_name`. Use that supported field for the existing boot and two namespace
inodes; the host independently checks the process namespace fields and enrolled
UID/root. Remove epoch-directory creation, filename parsing, and the eight-epoch
hard stop. Tetragon's own rotation owns the shared export set. Rotation can evict
unread records during a prolonged outage; neither the new shared 256 MiB nominal
limit nor the old per-epoch limit guarantees full coverage. The installed export field and shared input path were confirmed, with a retained native process observation in each enrolled WSL scope on December 18, 2026. Rotation under an extended outage has not been exercised.
