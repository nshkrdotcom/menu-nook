# Menu Nook agent instructions

## Greenfield development — mandatory

Both repositories are greenfield. There is no compatibility obligation to
any previous development implementation, profile, schema or recorded data.
Implement the intended current architecture directly.

- No backward compatibility, legacy readers, data migrations, adapters or
  shims for retired formats, dual writes, compatibility flags, staged or slow
  cutovers, old-data support, or fallback to superseded implementations.
- Delete replaced code, routes, dependencies, tests, build/provisioning scripts
  and documentation in the same increment. Keep independent, current features;
  do not keep obsolete implementations just because they once worked.
- Create a fresh current-format profile and stores when the format or source
  enrollment changes. Development recorder data is disposable; do not archive
  it or migrate it as part of a replacement. An explicit owner-authorized reset
  may remove only the application's exact recorder stores, after stopping their
  owners. Never delete workspaces, signing credentials or unrelated user data.
- Current-format restart, durable replay, commit-before-ACK, exact authorization,
  bounded storage, failure recovery, and privacy remain required. Fresh schema
  initialization and same-format recovery are not compatibility mechanisms.
- Use actual current source and external implementation docs. Do not resurrect
  retired architecture or implement a shim to satisfy a stale instruction.
- Own implementation across both repositories; deliver working code, tests,
  complete source ZIPs, a guarded deletion-aware PowerShell 5.1 application
  workflow, explicit verification results and a concrete next action. Downloads
  go to `C:\Users\Home\Downloads`. Exchange staging and returned diagnostics
  go under `C:\Users\Home\temp\jarvis-work`, never directly in `temp`.
  Do not stop at a recommendation when
  implementation is authorized. Never claim unexecuted tests passed.

## Current engineering rules

- Menu Nook owns Windows acquisition, signed native helpers, host-side transport,
  profile provisioning and UI. Jarvis owns canonical Journal and purpose grants.
  Independent Linux acquisition uses Tetragon and Watchexec under systemd.
  Filesystem replay uses a bounded native journal namespace and libsystemd; the
  canonical Journal checkpoint owns the acknowledged cursor. No private spool.
- Reserve authority before source reads and acknowledge only after canonical
  admission. Exact source targets and independent purpose grants control capture,
  retention, owner display, interpretation, indexing, memory and actions. No
  indiscriminate command arguments, terminal transcripts, credentials or raw
  input. Keep clipboard preview separate from diagnostics and Jarvis capture.
- Prefer product-facing summaries with understandable limitations and recording
  status. Raw source counters, gap codes and trace metadata belong in diagnostics.
- Use `scripts/build-desktop.ps1 -Test` for fast paired tests. Native/live
  focus fixtures are explicit via `-NativeTest`, not part of default tests. Build the signed committed pair using
  `scripts/build-desktop.ps1`. Run Dialyzer and `scripts/verify.ps1` when relevant;
  do not assert model/installed qualification from fixture tests. Use the locked
  dependencies and current portable toolchain if present. Documentation-only
  changes require diff, links and formatting checks, not application test churn.
- `scripts/install.ps1 -Demo -Start` installs the selected verified pair. Explicit
  provisioning defines fresh source selections; do not implicitly enable AI.
  Menu Nook Control owns process lifecycle; stop tray before provider. Keep
  signed pair inputs, installed native executable and provider identity matched.
- Preserve loopback-only endpoints (provider 43127, console 47291), owner profile
  ACLs, native arm boundaries and current-format recovery. Update README for
  actual workflow changes. Never edit, replace, relink or modify the targets of personal shell profiles,
  dotfiles, PATH configuration, Git/IDE/agent settings or `.wslconfig`.
  Own all acquisition configuration and service lifecycles within the application.
  Reuse established upstream sensors and durable delivery components; qualify
  them before writing equivalent acquisition code. Explicitly disclose privileged
  installation effects and native source retention.
- Keep the checkout and packaged release in place. Do not reset or clean source
  workspaces or bypass signing. Commit Jarvis and repin Menu Nook when necessary.

## Development observability (Jarvis + Menu Nook)

The installed provider owns `Jarvis.Diagnostics` under its existing Jarvis host
supervisor. Standalone Jarvis can opt in by supervising `Jarvis.Diagnostics`;
without it tracing is a no-op. No extra package, service, cloud route or native
stream is required. Trace is operational evidence, never permission or proof of
semantic correctness. Do not add arbitrary `inspect`/Logger dumps to diagnose
failures. Use the existing trace schema and add explicit safe fields if needed.

- **First response to any qualification or live failure:** read the returned
  `JARVIS_TRACE_BEGIN`/`END` records. Identify boot ID, sequence range, UTC time,
  monotonic duration, BEAM PID, component, operation, stage, status and reason.
  Correlate checkout work by project + trace, and admission by project +
  generation + sequence. Correlate interpretation by context/anchor + trace;
  distinguish queued, started, provider, decode, reconcile, worker return and
  durable settlement. `retained: true` means the durable transition succeeded;
  an accepted model response alone is not a durable result. SQLite revision
  and stage identify the last write/CAS. Exception class and up to four code
  frames (module/function/arity/line, no arguments) identify code failures.
- **BEAM health:** snapshot includes scheduler/process/port/run-queue/memory
  counters and selected registered-process alive/status/mailbox length/memory/
  reductions/PID. Compare two snapshots to distinguish inactivity from work in
  progress. `boot_id` changes when the trace owner restarts. The 1,024-event
  in-memory ring is bounded: `overwritten`, `omitted_by_limit`, `snapshot_gaps`
  and `last_seq` indicate lost/in-flight events. Do not interpret a missing
  event as proof an action did not happen. Critical store/start/worker exception
  breadcrumbs also use the existing provider logs with `jarvis_trace` prefix.
  A fatal VM exit before emission cannot be reconstructed from this ring.
- **Privacy and safety:** all fields are allowlisted and bounded in
  `Jarvis.Diagnostics`. IDs are opaque revision/project/context IDs or hashes;
  codes are controlled atoms, counts and booleans. No raw Git output, paths,
  source text, captured input, prompt/completion, tokens, SQL, exception
  message, process state/dictionary/messages, profile database or backup.
  Keep ordinary product summaries and trace separate. Never print/upload raw
  provider logs or private profile files. Do not use `:sys.get_state`, process
  message tracing, broad Logger inspection or arbitrary VM process dumps as
  substitutes. Do not add user-controlled atoms or place arbitrary strings in
  identifier fields. Use `Trace.exception` for class/code location and
  `Trace.outcome` for safe result categories. No credential collection.
- **Adding instrumentation:** extend event/field allowlists and privacy tests
  deliberately; pass correlation with `with_context` across spawned tasks.
  Use monotonic elapsed time; emit at boundaries and failures, not per byte,
  capture event or polling iteration. Keep the optional trace nonblocking,
  bounded, failure-isolated, and never let it influence authorization,
  persistence or the task's return value. Assert admission/settlement, retry,
  restart, bounded retention and absence of private markers in tests.

For live diagnosis use the current local, metadata-only trace endpoint:

```powershell
$t = Invoke-RestMethod 'http://127.0.0.1:47291/jarvis?trace=1'
$t | ConvertTo-Json -Depth 12
```

For a focused last-event view, keep the header for boot/loss accounting and use
`$t.events | Select-Object -Last 30 | ConvertTo-Json -Depth 12`. The endpoint
is GET-only, IPv4 loopback with exact Host/port and same-origin checks, does not
create a session or call the runtime, and responds `no-store`. It is a local
development metadata surface, not an authentication boundary against other
local processes. Never bind it to a non-loopback interface. The operator does
not need to open the UI, attach a remote BEAM shell or hand-create a fixture.

Native acquisition must not modify personal shell profiles, dotfiles, linked targets, global PATH, Git/editor settings or WSL configuration. Use qualified upstream collectors, with explicitly approved OS policy and application-owned service configuration.

## Collection implementation

- Greenfield: remove superseded code and tests in the replacement increment; no compatibility shims or old data migrations.
- Preserve useful functional-core and Mix composition; delete dependency islands on evidence.
- Prefer existing upstream libraries and OS facilities. Obtain owner approval before creating generic infrastructure that should be reusable upstream. No Python collection or supervision.
- Default tests must be fast, isolated and deterministic; no arbitrary sleeps or mandatory live qualification.
- Identify exact scopes, privileges, retention, delivery guarantees and unqualified features before deploying collectors.
