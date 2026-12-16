# Menu Nook

Run the engineering checks below only for changes to code, tests, dependencies,
build or runtime configuration, or release scripts. For documentation alone,
check the diff, links and formatting.

- Build the native tray with `./build.ps1`. Build Desktop Lab from `examples/desktop` with `MIX_ENV=prod` and `mix release --overwrite --path ../../out/desktop-provider`. Use the portable toolchain in `out/dev-runtime` when available.
- Run `./scripts/install.ps1 -Demo -Start` to enroll Desktop Lab and install the **Menu Nook** and **Menu Nook Control** Start Menu shortcuts. Keep the checkout and packaged release in place, or rerun the installer after moving them.
- **Menu Nook** starts the native tray. **Menu Nook Control** starts or stops the tray and packaged dashboard provider independently, or starts both together. A paired tray automatically starts the packaged dashboard, so stop the tray first for maintenance. Closing the control window leaves both processes in their current state.
- Keep the native tray and Phoenix provider decoupled. Live capture needs the tray running. The provider API defaults to IPv4 loopback port 43127 and LiveView to 47291. Keep capture data in memory.
- Keep clipboard contents off the regular capture pipe and dashboard. The separate owner-only preview pipe requires explicit `clipboard_content=1` and serves one bounded snapshot at a time.
- Keep shortcut creation in `scripts/install.ps1`, native control in `src/control.c`, and scripted lifecycle helpers in `scripts/nook-lifecycle.ps1`. Verify both shortcuts and lifecycle actions when changing installation or process management. Update the README when the user-facing workflow changes.
- Run `./scripts/verify.ps1` for the native, Elixir, and running endpoint checks. Use `-Browser` on an unlocked desktop with the tray and release running to verify the live UI, including clearing its in-memory event buffer.

- Keep the opt-in Jarvis activity stream separate from the diagnostics capture
  and legacy provider push. Its contract is `protocol/jarvis-activity-v1.md`.
  Never send raw input, titles, paths, clipboard, screenshots or audio through
  this v1 stream. The installed journal starts automatically after the unlocked native handshake. Lock and disconnect revoke it until reconnection.
  Keep model selection local and explicitly configured; no cloud fallback.

- Keep the installed private profile's J2 review presentation separate from J1
  and activity v1. Run both portable wire fixtures via `scripts/verify.ps1`;
  preserve the signed Release workflow in README.md. Never enable structured
  reviews without qualifying the exact installed local model.

## Signed Windows release builds

Apply only the steps needed to build, sign or install a Windows release on
this workstation. Check policy only when Windows blocks a binary.

- On this workstation, Smart App Control is Off. The separate App Control for
  Business (WDAC) policy `PersonalAppControl` enforces user-mode code integrity
  with Intelligent Security Graph reputation and an allow rule for
  `CN=Personal Development Signing`. Use the normal development account
  without elevation. Routine builds require no policy changes.
- Run `./build.ps1` from the repository root. It produces the optimized native
  release at `out/menu-nook.exe` and runs `scripts/sign.ps1` after linking when
  signing is configured. `MENU_NOOK_SIGN_THUMBPRINT` takes precedence over
  `certificate_thumbprint` in
  `%USERPROFILE%/.config/menu-nook/development-signing.json`. Configure one
  before building a signed release. The certificate and its non-exportable
  private key live in `Cert:\CurrentUser\My` under the development account.
- Before installing, confirm the build reported successful signing for
  `out/menu-nook.exe`. The signing helper verifies the configured signer and
  accepts Authenticode `Valid` or the specific untrusted-root result expected
  for this WDAC-trusted signer. Keep the certificate out of Trusted Root and
  preserve vendor signatures on dependencies such as Erlang.
- Run `./scripts/install.ps1 -Start` to update and launch the native tray.
  The installer copies the signed executable to
  `%LOCALAPPDATA%/Programs/Menu Nook/menu-nook.exe`, verifies its SHA-256 hash
  against the build and preserves the existing tray configuration. Signature
  verification happens at build time. Add `-Demo` when enrolling the packaged
  Desktop Lab provider as described above.
- For a policy block, check `CiTool.exe -lp` and the
  `Microsoft-Windows-CodeIntegrity/Operational` log for the exact file and
  policy. Workstation runbooks are in `../docs/20261205/windows_app_control/`
  relative to this repository.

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
- **History diagnosis:** find `checkout_started` for the opaque project ID on
  the product card, then `history_tip` (observed HEAD), `git_command` (operation,
  exit code, output byte count, duration), `history_chain` (frontier, first
  commit/parent, last commit, exact check), `history_page` (offset, examined,
  included, withheld and remaining) and `checkout_admission`. A first-parent
  mismatch is not proof of an amend: compare the recorded identities. A tip
  mismatch may be a concurrent HEAD change. A revision-list error is distinct
  from a chain error; do not infer it is a rewrite. Reconciliation is a
  separate candidate/blocked/retained transition. Confirm the actual current
  chain in the checkout with read-only Git only if the metadata is insufficient.
  Never reset the frontier or silently re-enroll, delete or expand grants.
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

Menu Nook's `scripts/qualify-jarvis-product.ps1 -Install` automatically reports
safe trace metadata for the disposable fixture failures and the installed
startup/report. It saves the installed snapshot as `out/jarvis-trace-last.json`
and prints a bounded selection. Return the trace and the gate output, not the
private backup. For a currently running installed provider, an optional
read-only inspection is (PowerShell 5.1):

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


## Checkout convergence and retained coverage (D018)

`checkout_position/2` now includes a query-only `coverage` projection for the
in-progress commit or completed frontier, computed from retained evidence, not
the limited presentation window. `path_coverage_complete` requires a contiguous
retained prefix from offset zero through the declared path count. Legacy partial
sampling is explicitly unknown. `included_in_prefix` and `withheld_in_prefix`
are not text-completeness claims; `complete_text` is conservative. Accepted
counts are unique retained semantic anchors with related accepted contexts.
Never confuse a durable frontier, latest observed HEAD, completed examination,
model acceptance, or actual usefulness. A cleared/evicted prefix is not complete.

The installed qualifier waits for matching observed frontiers and target-page
interpretations (up to its existing report deadline), not merely any retained
summary and one settled scan. Review per-project frontier/target, retained prefix
and sampled/withheld counts, accepted pages and working status alongside the
metadata-only trace. A reconciled scan is advancing, not current. Do not reset
frontiers, expand grants, expose raw traces or treat a timeout as success. The
trace endpoint remains independent of runtime calls. Keep `OPEN` results open;
older history and sustainable retention are separate functional requirements.


## Citation validation and retry diagnosis (D019)

A provider success and decoded JSON are not acceptance. `citation_validation`
records only request-local citation shape, counts and ordinal masks, correlated
with the same context, anchor, trace, and actual reconciliation outcome.
`required_ref_mask`, `returned_ref_mask` and `missing_ref_mask` encode e1 as 1,
e2 as 2, e3 as 4, etc. For example, required 3 / returned 5 / missing 2 means
that the summary cited e1 and e3 but omitted mandatory e2. This is an illustrative
example, not a reconstruction of an unrecorded model response. Also check
`min_citation_count`, `citation_count`, `unknown_ref_count`, `duplicate_ref_count`,
`citation_ordered`, `allowed_group_count`, `group_allowed` and `citation_shape`.
A valid citation group does not establish the factual correctness of the prose.
No returned citation strings, unknown reference text, prompts or completions are
recorded. A failed metadata emission must not affect the interpretation result.

The initial work request lists the exact allowed summary groups; the existing
bounded retry after an anchor/reference validation failure uses one exact group
containing the same original evidence. Its input omits optional earlier model
commentary (not any original evidence) to avoid copying older citation labels.
The retry prompt and schema agree, and the returned group must match exactly in
addition to existing validation. The stored context identity, original evidence,
ledger validation, authority fences, two-attempt limit and delays are unchanged.
Never add missing citations automatically or relax semantic fixture checks.
The trace preserves known string retry reasons, including anchor/reference/text
and output-limit failures; do not accept `unclassified` for these known codes.
The accepted-attempt trace must correlate with its own start, provider result,
citation check and durable settlement, not the first attempt of the context.

Disposable fixture trace printing takes the full bounded snapshot, filters
successful routine Git subprocess events, and prints at most the last 128
remaining events. `omitted_by_print_filter` and `omitted_by_print_limit` are
additional to ring loss and snapshot omission counters. Preserve the complete
qualification output. Do not infer absence from a filtered/truncated trace.

## Successive working observations (D020)

A successful `citation_validation` does not prove that a model described the
previous observed state. Two same-resource checkout `git_diff` rows use a
request-only `previous_observation` item, explicitly tied to e2, alongside the
latest account in `summary`. Each diff is relative to its own Git base. The
previous observation's added lines are the earlier observed after-state, not
the base or the latest state. Do not infer an unchanged base or full coverage.
Use the original text, not prior model prose. Both model-authored accounts
become a labeled canonical summary with the same retained evidence IDs; the
stored schema and existing valid records remain compatible.

`citation_validation` adds `comparison_required`, `comparison_present`,
`comparison_valid`, and `comparison_check` (`ok`, `not_applicable`,
`missing_comparison_fields`, `invalid_comparison_shape`,
`invalid_current_observation_text`, `invalid_previous_observation_text`, or
`invalid_previous_observation_reference`). These are structural checks only;
no returned text or values enter the trace. `invalid_interpretation_comparison`
uses the existing bounded retry, same frozen evidence, and exact citation
contract. The real fixture separately checks the previous and latest actual
values in their respective accounts, in addition to all existing gates.
Do not insert missing facts/citations, weaken the fixture, or confuse a
structurally valid comparison with independently verified semantic truth.

## Retained historical gap repair (D021)

`Jarvis.checkout_position/2` projects `backfill` independently of forward
`frontier`, `progress`, and target `coverage`. `incomplete_commits` counts
only retained commit identities with missing contiguous path examination;
`no_retained_gaps` does not prove complete repository history or full text.
`candidate` is the first gap in immutable identity order, and `candidates`
contains only eligible retained positions. Each includes commit, parent,
path total and next missing offset. Legacy incomplete sampling starts at
zero; modern coverage counts contiguous unique offsets, never adds legacy
counts. The next position is reconstructed from durable original evidence.

The host first verifies the live first-parent frontier. Only when current
may it schedule one retained repair page at the ordinary polling cadence.
Rotate within each project and across projects, including after a blocked
candidate; reverify candidate ancestry to the same observed frontier using
existing read-only native commands and exact grants. `checkout_backfill`
admission is owner/generation/sequence/authority fenced, matches an exact
retained candidate and expected live frontier, and rejects nonadvancing
coverage. It never moves the live frontier, deletes old samples or creates
a candidate for an unretained/forgotten commit. The existing local inference
scheduler can interpret the new original evidence; do not call this full
historical synthesis or proof of semantic acceptance.

Trace by project + generation + checkout trace, candidate commit + offset:
`history_page` with stage `backfill` records selection, acquisition/outcome;
`checkout_admission` with kind `checkout_backfill` identifies the atomic
ledger revision; `checkout_finished` with stage `backfill` identifies the
attempted commit and settlement. Distinguish `checkout_backfill_changed`,
`checkout_backfill_no_progress`, `checkout_frontier_changed`,
`checkout_history_full`, `checkout_history_byte_budget`, and scanner stage
failures. A missing/orphaned object or policy denial is not a reason to reset
HEAD. Compare latest forward and repair statuses separately. Repair results
cannot qualify a stale or blocked live frontier. Never log patches or paths.

D025 stores work and interpretation payloads as indexed SQLite rows. The
remaining metadata snapshot has its own 16 MB bound; optional repair reserves
1 MB of that budget. Current in-VM ceilings are 1024 work and 1024 interpretation
records per profile. Checkout material and attempt admission are non-evicting;
legacy rolling admissions may not evict checkout evidence or attempts. These
are development bounds, not the desired lifetime memory contract. Older
never-retained commits, full text, lazy indexed retrieval and fair long-term
semantic retention remain implementation requirements. Never silently discard
user data, increase authority, replay forgotten history, or declare the product
complete on `no_retained_gaps`.

## Installed startup and report readiness (D022)

The dashboard listener starts before the private Jarvis supervisor. A tray or
provider status is not a successful private runtime initialization. The
qualifier first waits up to 90 seconds for the loopback GET `/jarvis?report=1`
projection (HTTP 200), retrying HTTP 503 only. The report also requires
checkout authority synchronization, not an empty pre-sync project list.
The six-minute convergence
window starts after readiness. No session opens or rotates, no approval is
invalidated, no mutation is retried. Non-503 HTTP errors and transport errors
remain failures. Do not expose the report or trace outside the existing local
private endpoint or upload the private profile.

On `STOP: installed-work-readiness` or `installed-work-report`, inspect the
automatically collected metadata trace, not raw process state or SQLite data.
Correlate `runtime_start_phase` by boot, PID, stage and sequence. Each phase
has `started` followed by `ok`/error and elapsed milliseconds: `store_open`,
`store_load`, `ledger_validate`, `profile_match`, `ledger_recover`,
`startup_commit`, `model_projection`. A missing completion locates the
in-flight phase, not necessarily a crash. `runtime_started` is now emitted
after initial projection and scheduling. The later checkout/session/activity
processes still have to initialize; only a successful work projection proves
report readiness. `report_failed` identifies projection exceptions or exits
without bodies or messages. `runtime_start_failed` and `store_failure` remain critical
breadcrumbs. Do not interpret an early HTTP 503 as corruption, silently reset
the ledger, change grants, or declare readiness from process presence alone.

## D023 — off-chain retained gaps and retention pressure

A retained repair candidate can be outside the current first-parent chain after
an amend. Only a coherent, unique revision range with a mismatching first parent
and a tip equal to the expected durable frontier yields
`history_not_current_first_parent`. The coordinator reports `off_current_chain`
in the `backfill` stage, keeps the original gap and evidence, and defers that
candidate for up to five minutes at that exact frontier. A new frontier,
expiry, authority disconnect or restart permits a fresh check. Malformed ranges,
moving HEAD, missing objects, denied scope and other errors remain failures,
not proofs. No off-chain patches are fetched and no gap is marked complete.
The live report separates these gaps from actionable current-chain repair.
`checkout_history_full` is backpressure, not permission to delete history.
The report explicitly shows exhausted retained work capacity and blocked working
admissions; checkout evidence is not silently evicted. The separate bounded
interpretation window and scalable longitudinal archive remain open.

## D024 target interpretation lifecycle and diagnostics

`/jarvis?report=1` reports each outstanding target page from durable attempt metadata, not just the three displayed summaries or the event ring. Exact anchor, context and candidate IDs, offset, attempts, reason, settled time, retry due, scheduler/cooldown, queue and active flags identify the stalled stage. `data-tip="blocked"` means every outstanding page is currently terminal, corrected, ambiguous, expired or capacity-blocked; the qualifier no longer spends six minutes waiting for such a page. `OPEN` is not a product pass. Recovery-ready and backoff pages remain pending. Do not interpret an accepted page-local recovery as complete cross-revision understanding.

`Write-SafeTrace` now preserves up to 128 important lifecycle/failure events plus the last 32 filtered recent events, deduplicated by sequence and ordered, with explicit omission/importance counts. Full bounded metadata is still saved to `out/jarvis-trace-last.json`. A previous provider boot's event ring may no longer exist, so durable target status is authoritative for its latest outcome. Never request raw prompts, patches, raw model completions or private profile uploads to diagnose this class of failure.
Disposable fixture `Trace.print/0` uses the same importance/tail policy. Accepted page-local recovery is explicitly labeled in the report with its original failed context metadata.


## D025 row-store migration and longitudinal diagnostics

`Jarvis.Store.SQLite` preserves the schema-1 **logical** ledger contract. A new
physical envelope `jarvis_history_rows_v1` in `jarvis_ledger.payload` holds the
remaining metadata, the exact newest-first work ID order, and sorted
interpretation IDs. `jarvis_history_rows` stores each original work row and
frozen interpretation row by `(kind,id)`, indexed by project. The first
successful revision write switches an existing inline snapshot to this envelope
in one `BEGIN IMMEDIATE` transaction. Do not migrate on a read, rebuild IDs,
re-infer old summaries, or reset the profile. The compare-and-swap revision,
row inserts/updates/deletes, and envelope update commit or roll back together.
A legacy snapshot plus nonempty row table, a malformed envelope, missing/extra
rows or mismatched row identities must fail closed. Opening an empty table alone
is not a completed migration. `save/4` is the internal single-owner delta path
using the runtime's last committed logical ledger; `save/3` reconstructs the
prior state transactionally. No raw SQL errors, row payloads or database paths
may enter diagnostic output.

`store_history` with `stage=load` records whether the persisted format is
normalized and both row counts; `stage=migration` establishes the atomic switch;
`stage=delta` identifies material row updates/deletes. Inspect `revision`,
`previous_revision`, `work_count`, `interpretation_count`, `rows_written`,
`rows_deleted`, `bytes` (metadata envelope, not total file size) and `duration_ms`.
Compare these with the corresponding `store_save` and checkout/interpretation
settlement. A metadata-only write need not emit `store_history`. Safe failure
categories distinguish `history_header_invalid`, `history_manifest_mismatch`,
`history_row_invalid`, `legacy_rows_present`, `ledger_invalid`, row-size and
row-write/delete failures, revision conflicts, and commit errors. Preserve
these events in qualification prints. The installed report's work and
interpretation counts are profile-wide, not per-project totals.

**Rollback boundary:** the old executable must not open a migrated profile;
the envelope is intentionally invalid to a legacy ledger reader. Qualification
already makes an ACL-preserving, stopped-provider private backup before
install. Keep it local. If rollback is necessary, stop both processes and use
the matching pre-migration executable and pre-migration profile backup as a
pair; account for newer work before any restore. Do not overwrite the migrated
profile or request its contents for diagnosis. `secure_delete=ON` and logical
row deletion are maintained, but WAL, filesystem snapshots and private backups
are not claimed to be physically erased. Forgetting must delete both kinds of
rows atomically and retain the existing no-replay frontier semantics.

The current row store is a storage foundation, not a fully lazy archive.
D026 adds lossless reference normalization and indexed bounded range selection
as described below. The bounded logical ledger still materializes at startup.
Never substitute a larger limit for actual capacity qualification or infer
that history outside retained revisions has been learned.

## D026 reference-normalized history and indexed retained recall

Physical format `jarvis_history_refs_v2` (trace `format_version: 2`) stores a
work-evidence reference in an interpretation's frozen context only if the
complete original is equal to an independently retained work row in the same
project. Exact order, context ID, original evidence ID, result, prior prose,
status and correction semantics do not change. Non-work or unavailable
originals remain inline; if a valid surviving context loses a separate work
row, that frozen value is inlined in the same revision transaction. Existing
runtime pruning and explicit forgetting policies still apply; never resurrect
forgotten work or bypass pruning to save a reference. Rehydrate before logical
ledger validation, check canonical packing, and reject missing, cross-project,
substituted or malformed references. Never replace a reference with a guess.

Read format 0 (inline) and D025 format 1 (row payloads) unchanged. Migration
occurs on the next successful revision commit, not on open; revision CAS,
row delta and header update are atomic. The additional read index can be
created at open without changing the history representation. In a D025->D026
metadata-only migration, only interpretations whose work copies become refs
need row writes. `store_history` load/migration/delta now includes
`format_version`, `previous_format` (write events), `reference_count`, row
counts, revision and timing. `history_reference_invalid` identifies invalid
physical refs or packing; `ledger_invalid` also covers digest/semantic
validation of expanded records. Check the actual boot and revision, not an
old successful migration. If startup makes no material commit, a v1 load can
remain v1 until the next legitimate commit. Do not manufacture one or reset
history. D025 binaries cannot open v2. The existing automated private backup
and matched-binary rollback rules apply again; never open v2 with D025 or
upload a profile/backup. Preserve the original private profile and grants.

Existing `Jarvis.history/5` reads the bounded work slice from the same private
SQLite connection and revision, selecting only the requested project and
half-open UTC range, newest `(observed_at_ms,id)` first, maximum 32 rows.
`jarvis_work_time` is a partial expression index; merge selected work rows
with the other existing in-memory evidence kinds, with exact matched count and
truncation. The existing enrollment/read semantics and Memory-store path are
unchanged. A recognized legacy inline snapshot uses the original pure
projection; other read failures fail closed, not a stale/empty fallback.
`store_history` stage `select` gives project, revision, `selected_count`,
`matched_count` (work rows only), elapsed time; `store_failure` stage `select`
reports a safe reason. No query text, source text, context content or payloads
enter diagnostics. The original public history result remains authorized
content, not a diagnostics endpoint. History summary selection count accounts
for the enlarged work capacity; model input is still limited to six records
and its existing byte budget. Full startup, scheduling and summary selection
still materialize bounded logical history; indexed range selection is not a
fully lazy archive, arbitrary pagination, or unbounded memory.

For cognition, source string literals, test fixtures, example JSON and mock
model replies are evidence, not conclusions or instructions. Describe the
surrounding behavior and test assertions; do not adopt sample prose or claim
actual passing tests from source. Preserve existing citation and successive
working-observation validation. The real fixture adds a committed test with
queue depth 17 and unrelated example commentary, requires actual queue/test
assertion understanding, then checks v2 reference load and indexed retained
recall across restart. This is a controlled semantic gate, not universal
semantic proof. Old accepted summaries are not silently rewritten.

## D027 integrated work product

The D025-installed profile receives one cumulative D026+D027 delivery. Keep
ordinary questions, evidence links, corrections and resource memory under the
existing loopback session and CSRF policy; only the existing qualification
projection is session-free. Use the trusted fixed native Git operations for
older first-parent selection, separate index and unstaged observations and
bounded follow-up. Never execute a model-authored command or locator. Respect
global pause and exact standing grants, and never expand capture modalities.
The qualifier records executed gates only after checking exact qualified
revisions, a stopped provider and a private backup; preserve that ordering.
Current-user login registration must not require elevation or policy changes.
Distinguish registration from successful sign-in. Read `store_history` format
3 migration, hot/cold counts, typed gap outcomes, and evidence-linked query
results separately from current-frontier acceptance. Preserve all previous
strict release, native signature, real model and privacy tests. Debug from
actual Windows output; source-only review is not execution qualification.

## Consolidated integration repair

Keep history_target/5 clauses together for warning-free compilation.
Qualification receipts describe the actual recorded outcome for the exact
revision; receipt presence alone is not proof of a passed check. Preserve
all existing acquisition, migration and model qualification gates.

## D031 cited work-question completion

A work question uses at most seven frozen authorized original observations.
Provider JSON has exactly `answer` and scalar `evidence_refs`; the latter
is a nonempty comma-separated group of exact request-local ordinals in
ascending order. Legacy exact arrays remain accepted with the original
uniqueness and membership checks. Never invent, fill, deduplicate or replace
citations. Model-facing rows omit internal original/interpretation IDs and
are ordered by observation time; the runtime retains exact ID bindings.
Keep observed chronology, working edits, Git bases and commits distinct.
One fresh completion may recover from structured validation/decode errors,
within the same supervised 60-second deadline. No retry of unexpected tools,
route/authority errors or unrelated provider failures. Keep fallback visibly
`retained_evidence`, never claim it was a successful local-model answer.
Correlate work queries by `worker_id`, `trace`, `purpose: answer_work`, route,
packet count, attempt number, provider/decode/reconcile stage, and the
metadata-only `citation_validation` check, shape, count, ordinal mask and
unknown/duplicate counts. Do not log answer text, questions, paths, arbitrary
returned strings or packets. The fixture requires a real local-model answer
and exact originals of the initial commit, intervening working observation,
and final commit. Do not relax the qualification or add artificial answers.

