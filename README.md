> **Greenfield collection iteration:** This tree removes the old checkout/World host, custom source probe and Python collectors. Windows and WSL filesystem observations now use scoped Watchexec through the host. Native process delivery uses upstream OTel batching; systemd owns the proposed WSL Tetragon service. These changed integrations require fresh paired qualification. Existing release instructions below do not establish that qualification. Git/revision inventory and independent durable filesystem delivery are not enabled by this iteration.

<p align="center">
  <img src="assets/banner.png" alt="Menu Nook Banner" width="100%" />
</p>

<p align="center">
  <a href="https://github.com/nshkrdotcom/menu-nook"><img src="https://img.shields.io/badge/GitHub-nshkrdotcom%2Fmenu--nook-181717?style=flat-square&logo=github" alt="GitHub Repository" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" /></a>
</p>

# Menu Nook

> [!WARNING]
> **The tray captures keyboard and mouse activity across applications.** Passwords, tokens and private text can appear in captured input. Menu Nook does not redact them. Use this experimental software only on a trusted, single-user Windows machine.
>
> The diagnostics buffer lives in memory. A paired installation also writes a private journal and a separate replay database to disk. Observation can start automatically when you sign in or unlock the desktop. Read [what gets stored](#what-gets-stored) before installing.

Menu Nook puts folder notifications, application status and local actions in the Windows tray. The tray is a native x64 C17 application. You can run it alone, connect your own application over loopback HTTP or install the Elixir dashboard.

| To do this | Start here |
| --- | --- |
| Watch a folder or inspect recent input | [Native tray](#quick-start) |
| Inspect the live event stream in a browser | [Generic Desktop Lab](#desktop-lab-example) |
| Review tasks and their supporting evidence | [Paired Jarvis journal](#paired-jarvis-journal) and [signed release](#build-a-signed-pair) |
| Add a provider | [Enrollment](#provider-framework) and [Elixir SDK](sdk/provider) |

## What gets stored

| Channel | Data | Retention |
| --- | --- | --- |
| [Diagnostics](#local-in-memory-capture) | Keyboard events, mouse input, application paths, titles, window geometry and system events | Bounded tray and dashboard buffers in memory. Connected consumers receive unencrypted JSON over an owner-only local pipe. |
| [Paired journal](#paired-jarvis-journal) | Supported commands, status changes, source evidence and task revisions | Private profile on disk. Foreground samples stay in memory. |
| [Activity Lab](#paired-activity-lab-experiment) | Mouse reports, window titles, geometry and changes to the desktop | Separate private replay database. Fictional typing and interpretation sessions stay in memory. |

Clearing the dashboard buffer leaves the journal and replay database intact. Clipboard previews require a separate setting and pipe. Keep private profiles, replay files and backups out of source archives.

## How the processes communicate

The tray reads Win32 events and contacts enrolled providers. Providers run in their own processes. The generic dashboard can stay up when the tray exits, though live capture stops. In a paired installation the tray starts the packaged provider and retries after an exit.

| Interface | Default address | Purpose |
| --- | --- | --- |
| Capture pipe | `\\.\pipe\menu-nook-capture` | Up to four local readers. The pipe rejects remote clients and restricts access to the owner. |
| Desktop provider | `127.0.0.1:43127` | Views, actions and WebSocket notifications |
| Status provider | `127.0.0.1:43128` | Read-only uptime example |
| Phoenix LiveView | `127.0.0.1:47291` | Diagnostics at `/` and paired reviews at `/jarvis` and `/activity-lab` |

Provider actions require a per-provider bearer token. The local console trusts other processes on the same machine. The packaged BEAM runs with `RELEASE_DISTRIBUTION=none` and needs no EPMD or inbound firewall rule. Paired inference uses the configured local model without cloud fallback.

Menu Nook Control (`--control`) checks the executable path and listener PID before stopping a process. The capture pipe uses an owner-only DACL, `PIPE_REJECT_REMOTE_CLIENTS` and `FILE_FLAG_FIRST_PIPE_INSTANCE` on its first slot.

## Quick start

### Prerequisites
- Windows 11 / 10 (x64)
- Visual Studio 2022 Build Tools (MSVC x64 C/C++ tools + Windows SDK)
- *(Optional, for Elixir providers)* Elixir 1.18+ and OTP 27+

### Build and run the tray

Run these commands in PowerShell from the repository root. The native tray needs no Elixir installation.

```powershell
.\build.ps1
.\scripts\install.ps1 -Start
```

If you need a signed build or Windows blocks the executable, see [Windows signing and troubleshooting](docs/windows-signing.md).

After installation, search **Menu Nook** in Windows Start to reopen the tray icon after choosing **Exit**. You can pin the shortcut for quicker access.

Or run directly from `out\`:

```powershell
.\out\menu-nook.exe
```

Right-click the **Menu Nook** icon in your system tray (check the `^` overflow chevron if Windows hides it):
- **Launch** - opens the target configured in `tray.ini` (defaults to Notepad).
- **Capture (Local RAM)** - live in-memory desktop event capture and debug inspector.
- **Exit** - cleanly shuts down the tray.

Hover over the tray icon to see the live count of folder notifications received (Windows may coalesce rapid filesystem changes).

---

## Local In-Memory Capture

Menu Nook includes an event-driven desktop capture module (`src/capture.c`) backed by an in-memory ring of 4,096 events and 256 deduplicated app/window contexts, with zero hot-path heap allocations. Up to four local clients can read the named pipe independently.

- **Raw Input (`RIDEV_INPUTSINK`)**: System-wide keyboard and mouse events (buttons, wheel, and 50 ms coalesced movement).
- **Window & App Context (`SetWinEventHook`)**: Active foreground app switches, exe path, window titles, and window geometry.
- **System Events**: Session lock/unlock (`WM_WTSSESSION_CHANGE`), power suspend/resume, and display changes.
- **Clipboard changes**: The dashboard shows formats and inspection status. **Last input** measures time since an observed keyboard or mouse event.

Clipboard contents are off by default. To allow a same-user consumer to read the latest text or file-path preview, set `clipboard_content=1` under `[capture]` in the installed `tray.ini` and restart the tray. The preview uses a separate owner-only pipe. The dashboard and regular capture pipe receive metadata only. See [clipboard capture](protocol/clipboard.md) for limits and access details.

Right-click the tray > **Capture (Local RAM)** > **Inspect Memory Buffer...** to open the live debug inspector, pause/resume capture, or clear the buffer. This control affects diagnostics only.

---

## Paired Activity Lab experiment

The paired release uses a separate WinSQLite3 recorder for
mouse reports and eligible top-level window notifications (including window state, display topology, sampled
screen coordinates, raw flags, buttons/wheel, application/title, geometry,
DPI, timestamps, incarnations and explicit gaps). It does not read, bridge or
persist the generic in-memory keyboard ring. The private store is the profile's
`.replay` sibling, normally `%LOCALAPPDATA%\Menu Nook\Jarvis.replay`, with seven-day
rolling retention, a 128 GiB ceiling, 16 GiB free-space floor and 16 MiB bounded
staging. Actual retention depends on rates and storage pressure. See
[format 1](protocol/replay.md) and [J4](protocol/jarvis-j4.md).

### Review a session

The paired provider starts a read-only cursor, deterministic fictional
typing source and bounded volatile interpretation session automatically. Open
**Activity Lab** at `/activity-lab` on the existing loopback endpoint; browser
connection is not required for acquisition or inference. Fictional events and
model payloads stay in RAM; there is no experimental publication to the journal,
current tasks or memory. Review detail is bounded (120 seconds context, 24,000
bytes per packet, one running and two pending requests, 2 MiB display, at most 100
results and 30 minutes). Live or retained 1x playback uses the same pipeline.
Lock, run reset, or provider restart clears review state. Each authorized
visible browser has one outstanding snapshot; slow browsers coalesce to the
next current view and hidden browsers receive no private snapshot. The browser
acknowledges a run, frame, revision and the newest result actually present in
its rendered view. The content-free session report separates visibility,
outstanding-frame age and exact published/acknowledged result revisions from
inference outcomes. A hidden tab is not an inference failure.

### Inspect progress and delete replay data

`scripts/inspect.ps1` shows first blocked stage and current progress; use `-History -From <UTC> -To
<UTC> -Attempt <id>` for bounded saved inspection. History is two 64 MiB files
with a 6 KiB/30-second rollup budget. `scripts/forget-replay.ps1 -ConfirmForgetAll`
forgets the independent store with both processes stopped. To forget a selected
UTC range, stop both processes and use `-ConfirmForgetRange -From <UTC> -To <UTC>`;
every intersecting page is removed in full and replaced by a content-free gap.
No journal data is changed. Live review displays incomplete baseline status while
continuing to consume committed observations. Historical playback starts its 1x
clock after reconstructing its baseline, and shows its terminal outcome separately
from model settlement. Do not copy the store,
WAL, private data or history into a source archive.

### Check the local model and replay writer

For current-format local-model qualification run
`./scripts/qualify-jarvis-product.ps1` (no installation). It uses the exact
installed local model identity in a disposable profile and exercises the
Activity Lab publication, review and lock boundary. The historical checkout
smoke is not a qualification entry point for journal format 1. The signed
native replay writer fixture is part of `./scripts/verify.ps1`; add
`-ReplayStress` for 480,000 and 1,048,593 synthetic reports at 8,000/s with a
stalled read-only snapshot, then forced writer pressure and reopen. These are
typed synthetic reports on a private desktop, not physical capture evidence.
The clipboard-only elevated fixture writes a token-named synthetic diagnostic
report; the interactive clipboard is never selected.

These fixtures exercise individual components. Qualify the signed pair separately before drawing conclusions about installed capture or long-term memory. The release build uses the exact Jarvis commit in `jarvis-pair.json`.

## Provider Framework

The [local provider protocol](protocol/provider-v1.md) is language-neutral HTTP/JSON over loopback (`127.0.0.1`). Nook's WinHTTP worker is only started when at least one provider is enrolled in `tray.ini`.

### Enrollment (`tray.ini`)

Configure up to 8 independent providers using `[provider1]` through `[provider8]` in your installed `tray.ini` (`%LOCALAPPDATA%\Programs\Menu Nook\tray.ini`):

| Key | Required | Description |
|---|---|---|
| `name` | No | Display name in the tray menu (defaults to `instance`). |
| `instance` | Yes | Stable provider identifier (e.g. `desktop-example`). |
| `port` | Yes | Local IPv4 loopback port (`127.0.0.1:<port>`). |
| `token` | Yes | Bearer token (`32-63` chars, `[A-Za-z0-9_.-]`). |
| `desktop_context` | No | Set to `1` to allow user-triggered desktop snapshots. |
| `desktop_hotkey` | No | Set to `1` to bind `Ctrl+Alt+N` to the first eligible provider. |
| `console_cmd` | No | Command line launched by **Open Console...** in the provider's submenu. |

Other `[launcher]` / `[watcher]` settings in `tray.ini`:
- `watcher.folder` - absolute path to watch (defaults to the executable's directory).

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

`-Demo` enrolls and starts the independent `desktop-example` release (detached, loopback-only, Erlang distribution disabled, no Windows Firewall rules). Right-click **Menu Nook** > **Desktop Lab (Elixir)** to:
- View live BEAM PID, uptime, process count, and memory usage.
- Run **Increment Elixir counter** or **Send desktop snapshot** (or press `Ctrl+Alt+N`).
- Click **Open LiveView Dashboard...** to see capture events, browser-local timestamps, window titles, and gaps in delivery. The default address is `http://127.0.0.1:47291/`. Set `NOOK_LIVEVIEW_PORT` when starting the provider to change the port.
- Click **Open Console...** to launch a live PowerShell + IEx session.
- Exit and relaunch Nook - the BEAM stays running and keeps its state.

### Start and stop Menu Nook without a terminal

Open **Menu Nook Control** from Windows Start after installing Desktop Lab with `-Demo`. The native window opens immediately and checks the tray and dashboard in the background. Starting a stopped provider uses Windows PowerShell and the same checkout lifecycle script as scripted startup. Keep the checkout in place. A paired release must match its signed manifest and installed tray before launch.

- **Start both** starts the tray and dashboard provider for live capture.
- **Start tray** and **Stop tray** control the capture source. The dashboard stays available when the tray stops.
- **Start dashboard** and **Stop dashboard** control the packaged provider. Click the displayed dashboard URL or use **Open dashboard**, which starts the provider if needed.

Click an app in the dashboard's **Top apps** panel to filter the event stream. **Reset filters** clears the app and category selections.

The **All** feed hides pointer movement by default. Toggle **Hide MOVE** to include it, or select **MOVE** to inspect movement alone. The event mix and totals always include movement. Key events show active modifiers in chords such as `Ctrl+Shift+P`.

Closing the control window leaves both processes in their current state. For a manual start after signing in, use **Start both**. The installer recreates both Start Menu shortcuts from the repo. Keep the generic release in `out/desktop-provider` or the selected pair in `out/pair-<id>` and rerun the installer if you move the checkout.

### Verify from the repo

Run `./scripts/verify.ps1` for the native build, Elixir tests, isolated named-pipe tests, and HTTP checks when Desktop Lab is running. If the logon session already owns the unnamed window station, add `-AllowClipboardFixtureElevation` to request UAC for the signed clipboard-only fixture. It creates an exclusive, noninteractive station; the interactive clipboard is never used. All other checks stay in the invoking account. Add `-Browser` with the current tray and release running, Edge and Node.js 22+ installed, and an unlocked desktop. The browser check opens a temporary input window and exercises **Clear buffer** on the running dashboard.

### Live IEx Development Loop

To develop interactively in the same BEAM that Nook talks to (without rebuilding Nook):

```powershell
.\scripts\desktop-iex.ps1 -ReplaceDemo
```

This stops the packaged demo, starts `examples/desktop` in foreground `iex -S mix` on the enrolled port, and lets you call `NookDesktop.snapshot()` or `recompile()` live. Click **Refresh integrations** in Nook after IEx boots. To return to the enrolled background release, use **Start dashboard** in Menu Nook Control.

### Status Example (Multi-Provider)

To run a second, read-only provider alongside Desktop Lab:

```powershell
Set-Location examples/status
$env:NOOK_EXAMPLE_TOKEN = "<your-32+-char-random-token>"
mix deps.get
mix run --no-halt
```

Enroll `instance=status-example` on `port=43128` with the same token in a free `[providerN]` section in `tray.ini`.

The [historical activity protocol](protocol/jarvis-activity-v1.md) describes a separate pinned-project stream. Current journal installations use the paired host below.

## Paired Jarvis journal

The installed provider uses a protected journal profile. The profile owner
starts the source manager, editor relay, owner session and native activity
worker. The console at `/jarvis` opens on an owner-facing collection
summary: recording status, enabled interpretation and memory, saved evidence,
selected scopes and guest inventory progress. Source details, technical
collection diagnostics, and experimental task review are expandable. Search
and recent activity use the existing authorized evidence reads; the activity
list labels recorded evidence and does not infer intent. Storage and maintenance
remain available from Manage recording. A task review can be bounded by
admission cut and effective time. See the
[Desktop guide](examples/desktop/README.md#reviewing-retained-tasks).

Install from the verified Windows pair with `./scripts/install.ps1 -Demo -Start`.
Windows Startup launches the tray for this user. The tray starts the
packaged provider and retries if it exits. Click the tray icon or open
[Jarvis](http://127.0.0.1:47291/jarvis) directly. There is no separate
account, pairing code, recording switch or clock confirmation during startup.

Observation starts automatically on an unlocked desktop, stops on lock or
connection loss and restarts with new window IDs on recovery. Foreground
samples stay in memory. Fresh profiles retain supported command invocations
and recognized status changes with time and opaque identifiers for local
interpretation and search. These events contain no typed text, window
titles, images or clipboard contents. The ordinary diagnostic capture
system is separate. Existing journal settings survive upgrades.

This development configuration trusts the local machine. Other local
processes able to reach the loopback console while the desktop is open
can read it. Keep it on a single-user machine. No remote service or other
application source is enrolled. Storage tools are under **Storage and
maintenance**. Stop the tray before stopping the dashboard for servicing.

### Desktop events and gaps

Run `./scripts/build-desktop.ps1 -Test` to check both settings on Windows.
The tests create a non-input desktop and exercise Windows UI Automation.
Replay tests run the J5 handler through a packet port with a temporary
delete-on-close JD4 file. Host tests use the signed bridge and native
named pipes with disposable profiles removed after the tests.
One case closes the journal before acknowledgement and checks replay.
They leave the installed tray and personal profile alone.

The reader accepts invocation events from buttons, split buttons, links and
menu items with a bounded UI Automation runtime ID. The foreground process
must match and the provider must report that the control is not a password
field. It recognizes exact English ItemStatus changes to Queued, Blocked
or Failed on the same control. A queue acknowledgement
leaves completion unknown. A gap marks overflow or an unverifiable window.
The tray registers for Windows foreground changes during an active arm.
Queued changes and control actions share a bounded live sequence. Only repeated
samples are coalesced. Delayed notifications that no longer match the current
window produce gaps. Short switches can still be missed during registration
or if notifications are unavailable. Focus alone does not trigger interpretation.
Recorder lifecycle entries stay on the timeline without replacing the most
recent work action. The private desktop test uses windows
activated by the fixture thread, including one with display exclusion, and
checks that local pause revokes reads. Interactive notification delivery
still needs verification. Controls without the required notifications remain
unclassified.

### Model and permissions

Fresh profiles record authorized desktop observations with no model or memory
configured. The owner can select current workstation sources at provisioning.
Desktop acquisition does not subscribe to the Explorer UI Automation provider
or activate Explorer through ShellWindows COM. Explorer-specific folder and
selection reads are not an available enrollment; normal foreground metadata
and selected Notepad document reads remain distinct. Failed UI Automation
subscriptions use bounded retry delays.

`./scripts/provision-jarvis-workstation.ps1` installs a signed pair with real
project roots, explicit filesystem metadata grants and independent WSL acquisition.
`-ResetRecorder` discards the old recorder profile, Journal, native replay and guest spool;
it does not migrate data. It leaves project files and signing credentials alone.
Finish maintenance in Jarvis to resume recording. Windows metadata is paged
(200,000 eligible files per scan); named build, secret-like and linked paths are
excluded. Filesystem reconciliation is not a complete event audit.

Shell wrappers and profile editing have been removed. Native process capture uses
qualified Sysmon, Windows Security 4689, Tetragon, and OpenTelemetry.
Fresh provisioning runs in **non-administrator owner** PowerShell and requires
both explicit `-ResetRecorder -EnableAccountProcessAudit` when replacing a
recorder. It requests elevation only for native sensor staging and activation.
The pinned configuration is validated before discarding the old recorder.
Profile and publication credentials are created by the ordinary owner token;
the privileged phase reads verified credentials without writing profile files.
This enrolls all processes for the selected Windows account and processes in
three selected WSL project roots. Sysmon retains command lines in its native
Windows log; enabling exit auditing changes one system-wide success bit.
The Windows collector uses an owned SYSTEM scheduled task with a private disk
queue. WSL uses a root-owned systemd unit and an argument-free bounded export
spool; both feed the existing authenticated loopback Journal endpoint.
Finish maintenance only after setup succeeds. Windows OS logging continues
during Journal maintenance; WSL export pauses. To stop and remove the owned
sensors and discard their queues, run `scripts/native-process-services.ps1
-Action Remove -DiscardNativeState` in elevated owner PowerShell. This restores
the original exit-audit setting when Jarvis changed it, leaves native Windows
logs intact and does not reset the Journal. See `integrations/observation/README.md`.
No personal shell profiles, linked targets, PATH or dotfiles are modified.
The installer never downloads a model or requests cloud inference.
Custom profiles can use the lower-level `scripts/enable-jarvis.ps1`.

The profile encoder runs before provisioning.
Test serialization without touching the installation from the repository root
with `./scripts/build-desktop.ps1 -Test`. The Windows settings case invokes
the encoder and checks the resulting grants through the paired host.

### Run the live activity checks

The live activity check requires a running local Ollama on loopback port
11434 with `qwen3:14b` already present at the digest in
`examples/desktop/test/test_helper.exs`. It makes no model downloads.
The paired HTTP client uses the Mint entry from Jarvis. Rebuild the dependency table with `./scripts/build-desktop.ps1 -Test -Dialyzer` when a lock changes.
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

### Optional Hindsight comparison

For the optional Hindsight comparison, use the same shell and stage, save
`$stage = (Get-Location).Path` and change to the paired Jarvis root. Run
`uv run --locked --script scripts/qualify_hindsight.py --desktop-stage $stage`.
To keep output across an interrupted console, set `$log = (Resolve-Path '../../../').Path + '/paired-hindsight.log'` in the staged desktop directory before changing to Jarvis. Append `2>&1 | Tee-Object -FilePath $log` to the uv command. This overwrites only the ignored trial log under Menu Nook `out`.
Use a disposable database and test-only key. Keep port 8888 free.
After both memory segments are published the disposable server returns
HTTP 503 for recall while the test searches for the editor note. The
console must identify local search results and count both failed requests.
The same run restores recall and checks correction, withdrawal and deletion.

Ollama may keep the already installed model in memory until its normal idle
timeout. The test leaves the installed profile and the interactive desktop untouched.

## Build a signed pair

For a paired release, check out the exact sibling Jarvis revision specified
in `jarvis-pair.json`. Commit tracked changes in both trees before building.
Run `./scripts/build-desktop.ps1` with the configured development signer,
then `./tests/paired_release_check.ps1`. The build stages Git archives,
signs the tray and a manifest binding both source revisions, the contract,
lockfiles, staged Jarvis package and provider tree. Each build has a new
directory under `out`. The release pointer changes only after verification.
Keep the selected directory in place. To install it and start the application
use `./scripts/install.ps1 -Demo -Start`. The generic build and installer
both take `-Generic`. The standalone tray build still uses `./build.ps1`.

### Verify the Windows build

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

## License

MIT - Copyright (c) 2026 nshkrdotcom. See [LICENSE](LICENSE).
