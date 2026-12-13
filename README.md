<p align="center">
  <img src="assets/banner.png" alt="Menu Nook Banner" width="100%" />
</p>

<p align="center">
  <a href="https://github.com/nshkrdotcom/menu-nook"><img src="https://img.shields.io/badge/GitHub-nshkrdotcom%2Fmenu--nook-181717?style=flat-square&logo=github" alt="GitHub Repository" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" /></a>
</p>

# Menu Nook

> [!WARNING]
> **Experimental Software — Full Desktop Activity Capture Notice**
>
> Menu Nook is an **experimental**, local-first desktop assistant and telemetry prototype intended solely for personal development on a trusted machine:
> - **Full system-wide capture**: While running, `menu-nook.exe` captures **all** system-wide keyboard input (including modifier chords), mouse clicks/wheels/movement, active application paths, window titles, window/monitor geometry, and session/power/display events.
> - **No PII or password redaction yet**: Passwords, tokens, and private text typed into any application are **not** filtered or redacted at this stage.
> - **Unencrypted local IPC**: Raw capture events are streamed **unencrypted** as framed JSON over an owner-only local Windows Named Pipe (`\\.\pipe\menu-nook-capture`) directly into connected local BEAM providers (such as `examples/desktop`).
> - **Volatile RAM only**: Capture data is kept in bounded in-memory buffers only — nothing is written to disk or transmitted off-machine by default. Do not run on shared, managed, or untrusted systems.

A lightweight, native x64 Windows system tray client for independent local applications — with built-in folder watching, local in-memory desktop capture, and a language-neutral HTTP provider protocol (shipping with an Elixir/OTP SDK).

- **Tiny native footprint**: Pure C17 / Win32 (`~265 KB` `.exe`, zero Electron/Qt/WebView2).
- **100% decoupled**: Menu Nook never spawns, supervises, or kills your background apps. Close or restart Nook and your providers keep running untouched.
- **Zero-cruft extensibility**: Providers expose views, runtime health, and named actions over `127.0.0.1` HTTP/JSON — update or restart a provider without rebuilding Nook.

---

## Architecture & Security Boundaries

Menu Nook separates the native Windows desktop surface from independent Elixir/OTP applications across explicit local IPC seams:

```text
Interactive Windows 11 Session (Single-User Trust Boundary)
│
├── menu-nook.exe (Signed C17 / Win32)
│   ├── Tray Mode (default)
│   │   ├── Raw Input + WinEvent + WTS capture ──► Fixed RAM ring (4,096 events / 256 contexts)
│   │   ├── Named Pipe Server (\\.\pipe\menu-nook-capture, up to 4 concurrent local readers)
│   │   └── WinHTTP Client (127.0.0.1 HTTP/JSON views & actions + receive-only push WS)
│   └── Control Mode (--control, <20 ms native Win32 dialog)
│       └── Independent Start/Stop for Tray & Dashboard (GetExtendedTcpTable PID verification)
│
├── Independent BEAM Providers (RELEASE_DISTRIBUTION=none, no EPMD, no firewall rules)
│   ├── examples/desktop (nook_desktop)
│   │   ├── Nook.CapturePipe ◄── \\.\pipe\menu-nook-capture (NDJSON framed stream)
│   │   ├── Nook.Provider    ──► 127.0.0.1:43127 (Bearer-authenticated v1 API + push WS)
│   │   └── LiveView Console ──► 127.0.0.1:47291 (real-time browser-local telemetry UI)
│   ├── examples/status (nook_status)
│   │   └── Nook.Provider    ──► 127.0.0.1:43128 (read-only multi-BEAM example)
│   └── [Planned] jarvis (Single standalone BEAM release, separate Mix project)
│       ├── Tier 0: Pure-Elixir Activity Aggregator (pipe → semantic episodes in ETS)
│       ├── Tier 1: Local 16 GB GPU (`inference` + `ollixir`/`llama_cpp_sdk`, require_local: true)
│       └── Tier 2: Cloud (`inference` / `codex_sdk` — sanitized :cloud_safe summaries only)
```

### Security Boundaries
- **OS User SID & Owner-Only Pipe**: `\\.\pipe\menu-nook-capture` is created with an owner-only SDDL DACL (`D:(A;;GA;;;OW)`), `PIPE_REJECT_REMOTE_CLIENTS`, and `FILE_FLAG_FIRST_PIPE_INSTANCE` on slot 0 to prevent pipe-squatting.
- **Loopback-Only HTTP/WS**: All provider endpoints (`43127`, `43128`, `47291`) bind strictly to `127.0.0.1` with `RELEASE_DISTRIBUTION=none` (no EPMD, no LAN exposure, no Windows Firewall rules). Provider actions require a 32–63 char per-provider Bearer token.
- **Process Ownership Verification**: `menu-nook.exe --control` verifies the exact executable path (`QueryFullProcessImageNameW`) and TCP listener PID (`GetExtendedTcpTable`) before stopping either the tray or a BEAM release.
- **Code Integrity**: Local builds auto-sign `out\menu-nook.exe` via `scripts/sign.ps1` using your Windows App Control for Business development certificate without weakening OS security policies.
- **Planned Locality Gate (Jarvis)**: Future LLM routing enforces privacy by **endpoint locality** (`require_local: true` → `127.0.0.1` only for raw/`:local_only` context) rather than by library name.

---

## Quick Start

### Prerequisites
- Windows 11 / 10 (x64)
- Visual Studio 2022 Build Tools (MSVC x64 C/C++ tools + Windows SDK)
- *(Optional, for Elixir providers)* Elixir 1.18+ and OTP 27+

### Build & Run (Native Tray Only)

No BEAM or Elixir installation is required to build or run Menu Nook.

```powershell
.\build.ps1
.\scripts\install.ps1 -Start
```

After installation, search **Menu Nook** in Windows Start to reopen the tray icon after choosing **Exit**. You can pin the shortcut for quicker access.

Or run directly from `out\`:

```powershell
.\out\menu-nook.exe
```

Right-click the **Menu Nook** icon in your system tray (check the `^` overflow chevron if Windows hides it):
- **Launch** — opens the target configured in `tray.ini` (defaults to Notepad).
- **Capture (Local RAM)** — live in-memory desktop event capture and debug inspector.
- **Exit** — cleanly shuts down the tray.

Hover over the tray icon to see the live count of folder notifications received (Windows may coalesce rapid filesystem changes).

---

## Local In-Memory Capture

Menu Nook includes an event-driven desktop capture module (`src/capture.c`) backed by an in-memory ring of 4,096 events and 256 deduplicated app/window contexts, with zero hot-path heap allocations. Up to four local clients can read the named pipe independently.

- **Raw Input (`RIDEV_INPUTSINK`)**: System-wide keyboard and mouse events (buttons, wheel, and 50 ms coalesced movement).
- **Window & App Context (`SetWinEventHook`)**: Active foreground app switches, exe path, window titles, and window geometry.
- **System Events**: Session lock/unlock (`WM_WTSSESSION_CHANGE`), power suspend/resume, and display changes.
- **Clipboard changes**: The dashboard shows formats and inspection status. **Last input** measures time since an observed keyboard or mouse event.

Clipboard contents are off by default. To allow a same-user consumer to read the latest text or file-path preview, set `clipboard_content=1` under `[capture]` in the installed `tray.ini` and restart the tray. The preview uses a separate owner-only pipe. The dashboard and regular capture pipe receive metadata only. See [clipboard capture](protocol/clipboard.md) for limits and access details.

Right-click the tray → **Capture (Local RAM)** → **Inspect Memory Buffer...** to open the live debug inspector, pause/resume capture, or clear the buffer. Nothing leaves local RAM.

---

## Provider Framework

The [local provider protocol](protocol/provider-v1.md) is language-neutral HTTP/JSON over loopback (`127.0.0.1`). Nook's WinHTTP worker is only started when at least one provider is enrolled in `tray.ini`.

### Enrollment (`tray.ini`)

Configure up to 8 independent providers using `[provider1]` through `[provider8]` in your installed `tray.ini` (`%LOCALAPPDATA%\Programs\Menu Nook\tray.ini`):

| Key | Required | Description |
|---|---|---|
| `name` | No | Display name in the tray menu (defaults to `instance`). |
| `instance` | Yes | Stable provider identifier (e.g. `desktop-example`). |
| `port` | Yes | Local IPv4 loopback port (`127.0.0.1:<port>`). |
| `token` | Yes | Bearer token (`32–63` chars, `[A-Za-z0-9_.-]`). |
| `desktop_context` | No | Set to `1` to allow user-triggered desktop snapshots. |
| `desktop_hotkey` | No | Set to `1` to bind `Ctrl+Alt+N` to the first eligible provider. |
| `console_cmd` | No | Command line launched by **Open Console...** in the provider's submenu. |

Other `[launcher]` / `[watcher]` settings in `tray.ini`:
- `watcher.folder` — absolute path to watch (defaults to the executable's directory).

Restart Nook to reload `tray.ini`, or click **Refresh integrations** to re-fetch provider views at any time.

---

## Elixir / OTP SDK & Examples

Add the reusable Mix adapter from [`sdk/provider`](sdk/provider) to any Elixir application:

1. Implement the `Nook.Provider` behaviour (`snapshot/0` and `invoke/2`).
2. Add `{Nook.Provider, handler: YourApp, instance: "...", port: ..., token: ...}` to your supervision tree (or mount `Nook.Provider.Router` in an existing Plug/Bandit server).
3. `Nook.Provider.Router` automatically reports a live `runtime` health line (`BEAM PID | Uptime | Process count | Memory MB`) in the tray submenu.

### Desktop Lab Example

Build the standalone Elixir release and install it alongside Menu Nook:

```powershell
.\scripts\build-desktop.ps1 -Generic

.\build.ps1
.\scripts\install.ps1 -Demo -Generic -Start
```

`-Demo` enrolls and starts the independent `desktop-example` release (detached, loopback-only, Erlang distribution disabled, no Windows Firewall rules). Right-click **Menu Nook** → **Desktop Lab (Elixir)** to:
- View live BEAM PID, uptime, process count, and memory usage.
- Run **Increment Elixir counter** or **Send desktop snapshot** (or press `Ctrl+Alt+N`).
- Click **Open LiveView Dashboard...** to see capture events, browser-local timestamps, window titles, and gaps in delivery. The default address is `http://127.0.0.1:47291/`. Set `NOOK_LIVEVIEW_PORT` when starting the provider to change the port.
- Click **Open Console...** to launch a live PowerShell + IEx session.
- Exit and relaunch Nook — the BEAM stays running and keeps its state.

### Start and stop Menu Nook without a terminal

Open **Menu Nook Control** from Windows Start after installing Desktop Lab with `-Demo`. The native window opens immediately and checks the tray and dashboard in the background. Starting a stopped provider uses Windows PowerShell and the same checkout lifecycle script as scripted startup. Keep the checkout in place. A paired release must match its signed manifest and installed tray before launch.

- **Start both** starts the tray and dashboard provider for live capture.
- **Start tray** and **Stop tray** control the capture source. The dashboard stays available when the tray stops.
- **Start dashboard** and **Stop dashboard** control the packaged provider. Click the displayed dashboard URL or use **Open dashboard**, which starts the provider if needed.

Click an app in the dashboard's **Top apps** panel to filter the event stream. **Reset filters** clears the app and category selections.

The **All** feed hides pointer movement by default. Toggle **Hide MOVE** to include it, or select **MOVE** to inspect movement alone. The event mix and totals always include movement. Key events show active modifiers in chords such as `Ctrl+Shift+P`.

Closing the control window leaves both processes in their current state. After signing in again, use **Start both**. The installer recreates both Start Menu shortcuts from the repo. Keep the generic release in `out/desktop-provider` or the selected pair in `out/pair-<id>` and rerun the installer if you move the checkout.

### Verify from the repo

Run `./scripts/verify.ps1` for the native build, Elixir tests, isolated named-pipe tests, and HTTP checks when Desktop Lab is running. Add `-Browser` with the current tray and release running, Edge and Node.js 22+ installed, and an unlocked desktop. The browser check opens a temporary input window and exercises **Clear buffer** on the running dashboard.

### Live IEx Development Loop

To develop interactively in the same BEAM that Nook talks to (without rebuilding Nook):

```powershell
.\scripts\desktop-iex.ps1 -ReplaceDemo
```

This stops the packaged demo, starts `examples/desktop` in foreground `iex -S mix` on the enrolled port, and lets you call `NookDesktop.snapshot()` or `recompile()` live. Click **Refresh integrations** in Nook after IEx boots. To return to the enrolled background release, use **Start dashboard** in Menu Nook Control.

### Status Example (Multi-Provider)

To run a second, completely independent read-only provider alongside Desktop Lab:

```powershell
Set-Location examples/status
$env:NOOK_EXAMPLE_TOKEN = "<your-32+-char-random-token>"
mix deps.get
mix run --no-halt
```

Enroll `instance=status-example` on `port=43128` with the same token in a free `[providerN]` section in `tray.ini`.

### Opt-in Jarvis activity

A separately consented, minimized bidirectional stream can be enabled on a
Desktop Lab provider. See [Desktop Lab configuration](examples/desktop/README.md#opt-in-jarvis-host)
and [Jarvis activity v1](protocol/jarvis-activity-v1.md). The feature is off by
default and does not forward the existing raw diagnostics pipe to Jarvis.

### Paired Jarvis journal

The installed provider uses a protected journal profile. The profile owner
starts the source manager, editor relay, owner session and native activity
worker. The console at `/jarvis` shows retained evidence, processing coverage
and inferred tasks according to the selected purposes. A task review can
be bounded by admission cut and effective time. See the
[Desktop guide](examples/desktop/README.md#reviewing-retained-tasks).

The tray starts disarmed. Choose **Resume desktop observation** to enable
foreground notifications, foreground sampling and Windows UI Automation. Pair the console and open
**Current activity** to see recent opaque window IDs, button invocations
and observation times. A new arm assigns new IDs. **Pause desktop observation**
revokes the reader and clears live results. These samples carry no title,
typed text or image. Live samples stay out of the journal.

On a new profile, `scripts/enable-jarvis.ps1 -RetainDesktopActivity` (with
the required `-Git` path) separately permits saving button invocations
and recognized status changes. The default is off. After tray resume and
the first authorized collection request, the retained reader records
time, per-arm window and control IDs, and event type. Earlier activity
cannot be promoted. Pause discards pending in-memory events. Committed
pages survive restart and drain in order. The native source also reports
arm state and gaps. Foreground samples remain volatile. Use a fresh
profile for this development build. The delivery checksum and protected
settings format changed.

Run `./scripts/build-desktop.ps1 -Test` to check both settings on Windows.
The tests create a non-input desktop and exercise Windows UI Automation.
Replay tests run the J5 handler through a packet port with a temporary
delete-on-close JD4 file. Host tests use the signed bridge and native
named pipes with disposable profiles removed after the tests.
One case closes the journal before acknowledgement and checks replay.
They leave the installed tray and personal profile alone.

Only buttons that expose invocation events and an eligible automation ID
can be identified. The reader recognizes exact English ItemStatus changes
to Queued, Blocked or Failed on the same button. A queue acknowledgement
leaves completion unknown. A gap marks overflow or an unverifiable window.
The tray registers for Windows foreground changes during an active arm.
Queued changes and button actions share a bounded live sequence. Only repeated
samples are coalesced. Delayed notifications that no longer match the current
window produce gaps. Short switches can still be missed during registration
or if notifications are unavailable. The private desktop test uses windows
activated by the fixture thread, including one with display exclusion, and
checks that local pause revokes reads. Interactive notification delivery
still needs verification. Controls without the required notifications remain
unclassified.

To allow automatic local interpretation on a fresh profile, pass
`-SourcePurposes` to `scripts/enable-jarvis.ps1` with a UTF-8 JSON file.
The following selection permits the live activity stream only.

```json
[{"stream":["desktop","native","live"],"purposes":["interpret"]}]
```

Use the tested local `-Model`, `-StructuredReviewQualified` and its
`-ContextModelDigest` together. A configured model alone grants no access.
Live events accept only `interpret`. To let the owner search retained
events after restart, use the separate retention switch above and include
this entry in the selection array.

```json
[{"stream":["desktop","native","measured"],"purposes":["answer","saved_read"]}]
```

Here `answer` enables local indexing and retrieval. `saved_read` permits
review while disarmed. Neither permits model interpretation or memory
publication. Search `invoke blocker queue` for the recorded event roles.
A window has its own resource ID within each arm.
The profile encoder runs before provisioning.
Test serialization without touching the installation from the repository root
with `./scripts/build-desktop.ps1 -Test`. The Windows settings case invokes
the encoder and checks the resulting grants through the paired host.

The live activity check requires a running local Ollama on loopback port
11434 with `qwen3:14b` already present at the digest in
`examples/desktop/test/test_helper.exs`. It makes no model downloads.
The paired HTTP client uses the Mint entry from Jarvis. See Jarvis `docs/QUALIFICATION.md` for the coordinated lockfile update. Rebuild the dependency table with `./scripts/build-desktop.ps1 -Test -Dialyzer` when a lock changes.
Run `./scripts/build-desktop.ps1 -Test`. Use the paired stage printed
by the script. From its `examples/desktop` directory in the same build
toolchain run the following in a fresh PowerShell process.

```powershell
$env:MIX_TARGET = 'host'
$env:MIX_ENV = 'test'
$env:NOOK_TEST_HELPER = (Resolve-Path '../../../menu-nook.exe').Path
mix test --include live --include slow --warnings-as-errors
```

The Git tests use Git for Windows on PATH, create their own temporary repositories with empty hooks and remove them on exit. The tests include synthetic roles and real Windows UI Automation
notifications on a private desktop. The retained case uses the current host
supervisor and both automatic readers. It drives the native J4 and J5
handlers through the signed helper and named pipes scoped to the profile
directory. A private window selector confines this test to synthetic windows.
The test checks retry and queue citations through a paired session, corrects
a claim, restarts disarmed, compares both revisions and withdraws the
shared invocation. A second case holds the UI Automation status until the
first retry has been interpreted. Before releasing the status, the test
opens an unrelated garden plan through a separately enrolled editor relay.
It requires one independent task citing the plan. The later acknowledgement
must update the export task and preserve its retry claim. A separate case
uses an absent model digest to check that the console keeps the four measured
actions visible and marks the unsuccessful attempt without inferring a task.
Interactive foreground selection and the installed tray
still need a separate check. ExUnit removes the disposable profile.
The cross-session editor check uses the same paired build, the signed
`--jarvis-editor-relay` helper and a disposable profile in a temporary
`Menu Nook/Jarvis` directory. It requires loopback port 47293 to be free.
Only the relay child receives `LOCALAPPDATA` set to that temporary root.
The delayed queue case confirms the disposable profile clock through the
owner interface, starts a second session and links an editor passage to the
existing task. A second restart checks the new advice and both originals.
The garden plan must remain searchable and absent from the export evidence.
A separate case opens a plan through two enrolled editor bindings with the
same exact document URI, restarting between them. The host assigns a shared
opaque resource within this enrollment while each binding keeps its own
permissions and receipts. The test requires the local model to continue one
task with both originals cited and the console to highlight the new sentence.
The comparison describes two observed buffers. Saving the file is a separate event.
The test sends standard LSP notifications for a synthetic URI, closes the
relay and removes the profile on exit. No editor extension or global
environment change is required. Run the full host command above or select
the case by its name in `test/jarvis_profile_creation_test.exs`.

For the optional Hindsight comparison, use the same shell and stage, save
`$stage = (Get-Location).Path` and change to the paired Jarvis root. Run
`uv run --locked --script scripts/qualify_hindsight.py --desktop-stage $stage`.
To keep output across an interrupted console, set `$log = (Resolve-Path '../../../').Path + '/paired-hindsight.log'` in the staged desktop directory before changing to Jarvis. Append `2>&1 | Tee-Object -FilePath $log` to the uv command. This overwrites only the ignored trial log under Menu Nook `out`.
Jarvis `docs/QUALIFICATION.md` lists the locked service, disposable database,
test-only key, cleanup and cache requirements. Keep port 8888 free.
After both memory segments are published the disposable server returns
HTTP 503 for recall while the test searches for the editor note. The
console must identify local search results and count both failed requests.
The same run restores recall and checks correction, withdrawal and deletion.

Ollama may keep the already installed model in memory until its normal idle
timeout. The test leaves the installed profile and the interactive desktop untouched.

For a paired release, check out the exact sibling Jarvis revision specified
in `jarvis-pair.json`. Both trees must have committed tracked changes.
Run `./scripts/build-desktop.ps1` with the configured development signer,
then `./tests/paired_release_check.ps1`. The build stages Git archives,
signs the tray and a manifest binding both source revisions, the contract,
lockfiles, staged Jarvis package and provider tree. Each build has a new
directory under `out`. The release pointer changes only after verification.
Keep the selected directory in place. To install it and start the application
use `./scripts/install.ps1 -Demo -Start`. The generic build and installer
both take `-Generic`. The standalone tray build still uses `./build.ps1`.

Run `./scripts/verify.ps1 -Dialyzer` from this repository with a sibling
Jarvis checkout to check the paired host, generic dashboard and native
fixtures. This check uses disposable profiles. It does not install the app
or qualify a real model, interactive recording or sign-in startup.

The native clipboard fixture requires exclusive creation of a separate
window station. [Windows derives its name from the logon session](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-createwindowstationw).
Error 183 means that station already exists. The fixture fails before
opening the clipboard. Use a fresh logon session with the same build
prerequisites for that check. The paired host, generic tests and Dialyzer
run independently of clipboard access with
`./scripts/build-desktop.ps1 -Test -Dialyzer` and
`./scripts/build-desktop.ps1 -Generic -Test`.

For the Windows identity check alone, run `./build.ps1` and then
`./tests/jarvis_focus_check.ps1` at the repository root with the same
Visual Studio toolchain. This compiles under `out` and creates two synthetic
windows on a private non-input desktop that closes with the test process.
It checks repeat identity, distinct windows, and separation across arms.
The host test uses authenticated synthetic replies to exercise automatic
delivery, duplicate suppression, owner reads and pause. Neither check
switches the user's desktop or enables an installed profile.

The separate checkout coordinator is exercised in integration fixtures.
Its registry grant and manifest have no effect on journal source enrollment.
The historical checkout qualifier and administration scripts reject current
profiles. Do not run them as installation or upgrade procedures.

---

## License

[MIT](LICENSE) © 2026 nshkrdotcom
