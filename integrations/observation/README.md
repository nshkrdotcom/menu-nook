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
| WMI stop trace | native Windows facility, supplemental exit-status test only | [API](https://learn.microsoft.com/en-us/previous-versions/windows/desktop/krnlprov/win32-processstoptrace) |
| Tetragon | v1.8.0 | [Release](https://github.com/cilium/tetragon/releases/tag/v1.8.0), [daemon options](https://tetragon.io/docs/reference/daemon-configuration/), [export filters](https://tetragon.io/docs/concepts/events/) |
| OTel Collector Contrib | v0.167.0 | [Release](https://github.com/open-telemetry/opentelemetry-collector-releases/releases/tag/v0.167.0), [Windows receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/receiver/windowseventlogreceiver), [file receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/receiver/filelogreceiver), [storage](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/extension/storage/filestorage) |
| Watchexec | v2.8.0 | [Release](https://github.com/watchexec/watchexec/releases/tag/v2.8.0), [JSON event format](https://github.com/watchexec/watchexec/blob/v2.8.0/crates/cli/README.md) |

Python is only a fixture launcher and validator; it is not a new production sensor
or shipper. Each GitHub archive is selected by an exact release tag and asset name,
checked against GitHub's published SHA-256 release-asset digest, copied to a private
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
  parent and native process GUID. Check existing Security 4689 for exit 37 and
  independently test the WMI stop event. Do not enable or change global audit policy.
  If explicitly selected and no existing Sysmon facility is present, install the
  Microsoft-signed standalone driver with a configuration generated from its actual
  schema: every configurable category is default-deny except start/end of that exact
  synthetic image. Remove only this temporary installation afterward. Existing
  installations are never reconfigured or removed. Sysmon service/configuration and
  synthetic event records may remain in Windows event logs; never clear a log.
- Windows OTel: forward only the fixture's Sysmon event IDs through the Windows
  Event Log receiver; force-stop the Collector during a receiver outage, restart,
  require the two native records, and test commit-before-response deduplication.
- WSL: run Tetragon temporarily as root without installing its service, using a
  unique BPF pin directory and file export filter matching only a synthetic binary.
  Disable network listeners and environment-variable collection, restrict exported
  fields, check 0/1/37/255 and signal termination, ancestry and CWD. Tetragon observes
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
end-to-end Journal admission. Those tests follow integration. If Security 4689 is
unavailable, decide between an explicitly approved auditing change and the surveyed
TraceEvent exit source; WMI success by itself does not establish persistent replay.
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
exports before writing them. No global audit changes, open LAN listeners or personal
configuration modifications are implied by this qualification.

The previous automatic shell startup code is deleted. The working explicit adapters
remain in the current source and installed pair until the actual direct replacement
is ready; they are not fallback paths for the new production architecture. Remove
them, their schema, tests, enrollment and dashboard references in that replacement.
No interim profile reset or signed release is needed for this qualification gate.

Filelog replay passed on Windows and WSL at the initial workstation gate.
Use `--watchexec-only` for a targeted retry; the separate Windows Event Log
receiver test is still required.
