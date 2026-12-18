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

## Production replacement boundary

Menu Nook owns privileged installation coordination and sensor configuration, not
custom process interception. Jarvis owns purpose grants and the canonical Journal.
The final increment replaces shell-specific lanes with native process lifecycle
records and source-native stable identities; no raw command lines, environment
variables, input, or transcripts in the Journal. Exit correlation must not guess
on PID alone. Durable source/queue replay is acknowledged only after Journal commit.
For the Windows native log, Sysmon includes command lines even if OTel later removes
them: a production configuration must explicitly resolve its native scope, field
retention and access controls before activation. Tetragon must filter its JSON
exports before writing them. No permanent audit changes, open LAN listeners or personal configuration
modifications are implied by this qualification. The temporary exit-audit
switch affects only the named policy bit during the synthetic process launch.

The previous automatic shell startup code is deleted. The working explicit adapters
remain in the current source and installed pair until the actual direct replacement
is ready; they are not fallback paths for the new production architecture. Remove
them, their schema, tests, enrollment and dashboard references in that replacement.
No interim profile reset or signed release is needed for this qualification gate.

## Recorded qualification results

- OpenTelemetry filelog replay: Windows and WSL passed forced-stop recovery,
  64 initial and 8 appended events, and lost-ACK deduplication. Windows replayed
  64 old records when the source returned; do not assume exactly-once delivery.
- Watchexec 2.8.0: Windows and WSL passed create/modify/rename/delete fixtures.
- Sysmon: temporary scoped install, process create/terminate, CWD, parent and
  process GUID passed. Security 4689 returned exit status 37; temporary audit
  policy restoration verified. The OTel native event input reached the fixture
  sink, but the fixture rejected a decoded request; exact cause not established.
  The revised test uses documented raw XML instead of assuming decoded fields.
- Tetragon 1.8.0: stock WSL kernel 6.18.58.1 with BTF passed lifecycle, CWD,
  parent identity, exit 0/1/37/255, SIGTERM and scoped export. All six test
  executions matched the expected PID and mount namespace inodes despite host
  and distro PID differences.

Only the Windows Event Log delivery fixture remains to qualify. The native
Windows fixture creates a new exact event set for this test; do not rerun the
previously passed WSL, filesystem or filelog replay checks. Native channel
recovery is not proof that the event-log queue can replay with the source
unavailable; the separate filelog test established that queue behavior.


Upstream evidence: [Windows receiver configuration source at v0.167.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/pkg/stanza/operator/input/windows/config_windows.go),
[WSL distribution namespace documentation](https://github.com/microsoft/WSL/blob/master/doc/docs/technical-documentation/init.md),
[Tetragon v1.8.0 process schema](https://github.com/cilium/tetragon/blob/v1.8.0/api/v1/tetragon/tetragon.proto),
[Microsoft auditpol get](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/auditpol-get),
[auditpol set](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/auditpol-set).

[OpenTelemetry v0.167.0 raw XML receiver contract](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/receiver/windowseventlogreceiver/README.md).

## Native process Journal admission

The workstation synthetic gate passed with Sysmon, Security 4689, Tetragon,
OpenTelemetry and Watchexec. Native process ingestion now has its own
`windows-processes` (explicit account and SID) and `ubuntu-processes`
(explicit UID, distro, project root) selections. Exporters must authenticate
with the protected per-source publication key, send uncompressed OTLP/HTTP
JSON to `/jarvis/otlp/<source-id>/v1/logs` over loopback, and limit batches
to four records and 64 KiB. The Linux resource must carry the distro, boot ID,
PID namespace and mount namespace; the native process UID and namespaces
must independently match. No raw arguments or XML/JSON payloads are retained
in the Journal. Native source logs may retain sensitive arguments.

A Windows exit-status event is an independent original, not a fabricated
Sysmon GUID. Source-derived stable occurrence identities make retries
idempotent at new delivery positions. This is a source-only integration
gate: persistent service provisioning, raw-log privacy and retention,
maintenance stop, authenticated WSL transport, and real end-to-end delivery
remain required before production activation. Do not deploy this increment
as a replacement for the installed recorder.
