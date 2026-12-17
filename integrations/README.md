# Workstation source qualification

First operational slice of the universal recorder. All admitted originals flow through
SourceWorker / ProfileGate / Journal. No independent application history store.

| Lane | Initial path | Compare / fallback |
| --- | --- | --- |
| Windows activity | existing C capture, coarse input categories | ActivityWatch focus/AFK |
| Chrome | MV3 selected-tab extension + Native Messaging | history recovery, ActivityWatch; rrweb/Readability on synthetic pages |
| Explorer | Shell COM probe + UIA | FlaUI and targeted UIA active view |
| Notepad | selected UIA TextPattern probe | ValuePattern / stable snapshots |
| PowerShell 5.1/7 | opt-in wrapper | Get-History + PSReadLine; preserve prompts |
| Ubuntu | opt-in Bash wrapper | bash-preexec / local Atuin history |
| Windows/Linux files | notify Rust probe | file_system; native watch and inventory reconciliation |
| Git/GH/builds | Git porcelain v2, selected structured results | Trace2 / tool-native reports |
| Coding agents | approved structured lifecycle | Codex JSONL / Claude hooks, CASS import trial |

The probes are NOT installed source services. Chrome native host registration and
per-publisher credentials, live shell hook composition, verified native identity,
recursive watchers and a supervised WSL worker are still implementation work.
Never connect a raw publisher payload directly to a Journal writer. The trusted
host issues a bounded ticket before read and advances only after a verified receipt.
Use the WorkstationPage encoder and WorkstationSpool for local trusted producers;
ContinuousSource defines JWS1 signed read/ACK for an independently bound broker.
The native desktop recorder is retained; its coarse events still need connecting
to authoritative admission. No raw keystrokes, form values, secret command lines,
credentials or unrestricted transcripts. Text originals only for authorized selected
documents/revisions, with explicit limits and gaps. Ordinary recordings use explicit
source enrollment; no hidden installation, incognito capture or unapproved origins.

Dependency manifest: `dependencies.json`; direct Rust pins in Cargo.toml are not
resolved locks. Generate and commit Cargo.lock on the target toolchain. Use exact
upstream versions, record checksums/licenses when vendoring; no floating downloads.
Use native Windows build scripts, existing Mix lockfiles, disposable test workspace,
Chrome test profile, and selected WSL distro. Keep alternative dependencies out of
production unless they materially improve measured coverage. WGC/microphone remain
separate deferred source skeletons.

Acceptance: run both repositories' workstation ExUnit tests, existing authority
and receipt tests, native content harness, shell smoke scripts, cargo tests and an
actual enrolled scenario. Assert true source -> ticket -> canonical original -> ACK
-> owner corpus retrieval. Exercise a failed ACK and process restart. Measure CPU,
bytes, gaps and load. Validate real Notepad/Explorer versions and PowerShell 5.1.
Do not count probe execution, fixture admission or a compile as live qualification.
