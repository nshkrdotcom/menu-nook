# Independent observation qualification

This directory is a **qualification harness**, not a replacement production recorder.
The surveyed upstream stack is selected: Sysmon and Security 4689 on Windows,
Tetragon on stock WSL, OpenTelemetry Collector Contrib for ingestion/retry, and
Watchexec for scoped filesystem notifications. ActivityWatch and libgit2 are
subsequent integration work. Do not deploy a new production sensor on the strength
of documentation or these synthetic unit tests alone.

## Selected components and upstream contracts

| Component | Pinned test version | Source |
|---|---|---|
| Sysmon | existing Windows facility or Microsoft-signed standalone download | [Microsoft documentation](https://learn.microsoft.com/en-us/sysinternals/downloads/sysmon) |
| Security Event 4689 | native Windows policy | [Event specification](https://learn.microsoft.com/en-us/windows/security/threat-protection/auditing/event-4689) |
| Tetragon | v1.8.0 | [Release](https://github.com/cilium/tetragon/releases/tag/v1.8.0), [daemon options](https://tetragon.io/docs/reference/daemon-configuration/), [export filters](https://tetragon.io/docs/concepts/events/) |
| OTel Collector Contrib | v0.167.0 | [Release](https://github.com/open-telemetry/opentelemetry-collector-releases/releases/tag/v0.167.0), [Windows receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/receiver/windowseventlogreceiver), [file receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/receiver/filelogreceiver), [storage](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/extension/storage/filestorage) |
| Watchexec | v2.8.0 | [Release](https://github.com/watchexec/watchexec/releases/tag/v2.8.0), [JSON event format](https://github.com/watchexec/watchexec/blob/v2.8.0/crates/cli/README.md) |

Python is only a fixture launcher and validator; it is not a new production sensor
or shipper. Each GitHub archive is selected by an exact release tag and asset name,
checked against the locked SHA-256 release-asset digest verified at the workstation
gate (new downloads must also match GitHub's published digest), copied to a private
working directory and verified again before extraction/execution. Sysmon's binary
is checked using Authenticode and the Microsoft publisher. No cloud export, remote
script execution, installer-based package changes or PATH changes are used.

## Runtime gate

Run the supplied exchange script in an elevated Windows PowerShell 5.1 window.
The gate runs independently on Windows and `ubuntu26-dev` and reports every result;
a failure in one component does not prevent qualification of the other components.
The release binaries are downloaded to the owner's Downloads cache. Temporary
fixture working files are kept in application-owned/temporary directories and removed.

- Windows: query only a unique copied `cmd.exe` fixture; validate start, end, CWD,
  parent and native process GUID. Security 4689 is the persistent exit-status
  source. With the explicit `-TemporaryExitAudit` switch on a non-domain-joined
  machine, read the existing Process Termination setting, enable only its success
  bit if necessary, launch the fixture, restore the prior bit in `finally`, and
  verify the original policy before further tests. Without the switch, policy
  is not changed. The brief policy change logs process terminations system-wide
  in the native Security channel (not command arguments); only the fixture is
  queried/exported. Do not close or force-kill the test shell during the change.
  If it is forcibly killed, use the printed emergency restore command only
  when the script reported the prior success bit was disabled. Windows logs
  are never cleared.
  If explicitly selected and no existing Sysmon facility is present, install the
  Microsoft-signed standalone driver with a configuration generated from its actual
  schema: every configurable category is default-deny except start/end of that exact
  synthetic image. Remove only this temporary installation afterward. Existing
  installations are never reconfigured or removed. Sysmon service/configuration and
  synthetic event records may remain in Windows event logs; never clear a log.
- Windows OTel: forward only the fixture's Sysmon event IDs through the Windows
  Event Log receiver, plus the exact 4689 record when present. Use separate
  query-only receivers, not both `channel` and `query` (the pinned upstream
  implementation rejects that). Include the channel in each record identity.
  Request raw XML (documented receiver mode), validate the native System and
  named EventData fields directly, and reject anything outside the exact fixture
  identities. Force-stop the Collector during an outage, restart, require every
  expected native record, and test commit-before-response deduplication. Failure
  diagnostics report only fixed validation categories, never event contents.
- WSL: run Tetragon temporarily as root without installing its service, using a
  unique BPF pin directory and file export filter matching only a synthetic binary.
  Disable network listeners and environment-variable collection, restrict exported
  fields, check 0/1/37/255 and signal termination, ancestry and CWD. Match a
  unique synthetic argv marker to the native execution ID, not a local PID:
  WSL distributions have separate PID namespaces, and Tetragon reports host
  PIDs. Enable namespace metadata and compare PID and mount namespace inodes
  against the fixture's actual distribution. Tetragon observes
  kernel process events in memory while it runs; the fixture filter restricts its
  file export, not kernel acquisition. Existing Tetragon installs/configuration
  block the test rather than being overwritten. Kernel pseudo-filesystems may be
  mounted as needed by the upstream sensor; no kernel or WSL configuration edits.
- Both systems: exercise the real Watchexec JSON event stream in a fresh synthetic
  directory. Require create, modify, old/new rename path evidence, and removal;
  decode `Modify(Name(...))` from the structured JSON tag; do not infer rename
  pairing from order alone. Separate each fixture operation from the previous
  debounced batch.
- Both systems: real OTel filelog receiver, persistent file storage and exporter
  queue with a local synthetic HTTP sink. Kill the collector while the sink
  rejects requests, remove the source temporarily, restart and verify all 64
  records replay. Lose one response after fixture SQLite commit and verify retry
  deduplication. Restore the source, append 8 records, verify all arrive and report
  duplicate deliveries. The fixture SQLite store is temporary, not another Journal.

This does not claim a production durability guarantee, 24-hour outage or throughput
qualification, Tetragon file tracing, complete desktop/browser acquisition, or
end-to-end Journal admission. Those tests follow integration. If the explicitly enabled Security 4689 fixture fails, qualify the surveyed
TraceEvent exit source instead of inventing a kernel process sensor.
If Tetragon's stock-kernel capabilities fail, evaluate the actual reason before
qualifying Falco/libscap/libsinsp. If OTel recovery fails, use the surveyed Vector
pipeline rather than inventing a new queue or keeping two production shippers.

## Qualified upstream components

The workstation synthetic gate passed on the pinned releases:

- OTel filelog replay on Windows and WSL: 64 recovered + 8 appended records,
  forced stop, and lost-ACK deduplication. Windows replayed duplicates.
- Watchexec on Windows and WSL: create, modify, rename and delete.
- Sysmon and Security 4689: process GUID, image, parent, CWD and exit 37.
  The temporary audit policy was restored.
- Tetragon: stock WSL kernel 6.18.58.1, BTF, exit 0/1/37/255, SIGTERM,
  scoped export and exact mount/PID namespace matching for six executions.
- Windows native Event Log delivery: three exact raw XML records recovered
  through OTel after collector termination and a lost acknowledgment.

These results establish the upstream components, not the installed Jarvis
production delivery path. Watchexec filesystem replacement, ActivityWatch and
libgit2 remain independent work, not prerequisites to process admission.

## Native process production deployment

`native-process-services.ps1` stages signed Sysmon and digest-pinned OTel and
Tetragon from the owner's Downloads cache. It validates the generated OTel
configuration before a fresh recorder reset. The profile selects a Windows
account and SID, and one WSL UID/distribution with disjoint roots. Native selection is
validated before staging and activation against the current Windows owner and
actual default WSL UID, using explicit Windows PowerShell 5.1 array enumeration.
`tests/native_process_selection_check.ps1` exercises the full mixed selection
and rejects mismatched owner, SID, UID, distribution and duplicate IDs. A private
per-source bearer key is published using the signed native helper while the
recorder is paused, under the ordinary user token. `prepare-jarvis-native-process.ps1`
creates or verifies those immutable credentials before activation. The privileged
phase reads the exact credentials with the signed helper, generates and validates
the actual collector config, and sets the enrollment cutoff at activation. It
never creates profile files. The fresh provisioner elevates only Stage and Enable;
`enable-jarvis.ps1`, guest consent and paired install refuse an elevated or
wrong-default-owner token. Tests cover selection and credential identity.
No personal configuration changes are required.

Windows uses Sysmon create/terminate and Security 4689 queries scoped to the
selected account/SID, with a fixed enrollment cutoff. The native Sysmon event
log can contain command lines (including secrets); Security exit auditing is
system-wide. Existing unmanaged Sysmon and domain-managed audit changes are
refused. The OTel transform strips standard command-line XML elements before
export queue persistence; it is not a guarantee against every sensitive native
field or XML encoding. The private queue may contain other native metadata.
The canonical Journal admits only the existing normalized fields, not raw XML
or JSON or command arguments. Exit status is an independent original and is
correlated only against matching retained executions.

Tetragon's upstream CEL filters select the enrolled UID, project CWD and actual
PID and mount namespace. Its field allowlist excludes arguments and environment.
The installer tests that exact policy with synthetic in/out-of-scope executions
before enabling the root-owned unit. This filters export, not in-kernel acquisition.
It watches the exact profile hash and maintenance epoch, and stops Tetragon when
that authority is paused or unavailable. Linux-native source data is written to
a private mounted Windows spool, in boot/namespace-specific directories.
Rotating files (8 MiB plus 3 backups per namespace epoch, maximum 8 epochs) and
private OTel disk queues (8192 requests per exporter, 256 MiB maximum per
storage database) are finite. Rotation, full queues, lost or oversized native
events and WSL downtime can create coverage gaps. An exhausted epoch budget
requires explicit operator review; no automatic deletion of unacknowledged epochs.
The filelog receiver attaches original namespace and boot identity and routes by
root. Windows native receivers read bounded batches of up to 32 records; this
changes neither the enrollment cutoff nor the persistent bookmark identity.
OTel sends one record per request (the current ingress is byte-bounded; do not
increase the export batch without qualifying its worst-case wire size) to the authenticated loopback-only
Journal endpoint and retries until commit. No new LAN endpoint or firewall rule.

Windows native logging remains active during ordinary Jarvis maintenance; only
admission pauses. The WSL sensor pauses when the marker changes. For a full stop
use `scripts/native-process-services.ps1 -Action Remove -DiscardNativeState` in
an elevated PowerShell of the same owner. That stops the owned task and WSL
service, removes the owned Sysmon installation, restores the audit success bit
if Jarvis changed it, and removes the owned native queue/spool. It does not
clear Windows event channels or delete the canonical Journal. Do not force-stop
an install or removal in progress. Ownership markers permit explicit cleanup
of a partial installation; never remove an unmanaged sensor.

Production qualification still requires the actual pinned config validator,
real installed task/unit and Journal admission from both upstream sensors.

Validate the production collector configuration without installing sensors or
reading an owner profile: `python -I -B production.py validate-fixture <cache>`.
The command invokes only the pinned collector validation subcommand with
synthetic values in a disposable directory. It does not start receivers.
