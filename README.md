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
Set-Location examples/desktop
$env:MIX_ENV = 'prod'
mix deps.get
mix release --overwrite --path ../../out/desktop-provider
Set-Location ../..

.\build.ps1
.\scripts\install.ps1 -Demo -Start
```

`-Demo` enrolls and starts the independent `desktop-example` release (detached, loopback-only, Erlang distribution disabled, no Windows Firewall rules). Right-click **Menu Nook** → **Desktop Lab (Elixir)** to:
- View live BEAM PID, uptime, process count, and memory usage.
- Run **Increment Elixir counter** or **Send desktop snapshot** (or press `Ctrl+Alt+N`).
- Click **Open LiveView Dashboard...** to see capture events, browser-local timestamps, window titles, and gaps in delivery. The default address is `http://127.0.0.1:47291/`. Set `NOOK_LIVEVIEW_PORT` when starting the provider to change the port.
- Click **Open Console...** to launch a live PowerShell + IEx session.
- Exit and relaunch Nook — the BEAM stays running and keeps its state.

### Start and stop Menu Nook without a terminal

Open **Menu Nook Control** from Windows Start after installing Desktop Lab with `-Demo`. The native window opens immediately and checks the tray and dashboard in the background.

- **Start both** starts the tray and dashboard provider for live capture.
- **Start tray** and **Stop tray** control the capture source. The dashboard stays available when the tray stops.
- **Start dashboard** and **Stop dashboard** control the packaged provider. Click the displayed dashboard URL or use **Open dashboard**, which starts the provider if needed.

Click an app in the dashboard's **Top apps** panel to filter the event stream. **Reset filters** clears the app and category selections.

The **All** feed hides pointer movement by default. Toggle **Hide MOVE** to include it, or select **MOVE** to inspect movement alone. The event mix and totals always include movement. Key events show active modifiers in chords such as `Ctrl+Shift+P`.

Closing the control window leaves both processes in their current state. After signing in again, use **Start both**. The installer recreates both Start Menu shortcuts from the repo. Keep the packaged release in `out/desktop-provider` and rerun the installer if you move the checkout.

### Verify from the repo

Run `./scripts/verify.ps1` for the native build, Elixir tests, isolated named-pipe tests, and HTTP checks when Desktop Lab is running. Add `-Browser` with the current tray and release running, Edge and Node.js 22+ installed, and an unlocked desktop. The browser check opens a temporary input window and exercises **Clear buffer** on the running dashboard.

### Live IEx Development Loop

To develop interactively in the same BEAM that Nook talks to (without rebuilding Nook):

```powershell
.\scripts\desktop-iex.ps1 -ReplaceDemo
```

This stops the packaged demo, starts `examples/desktop` in foreground `iex -S mix` on the enrolled port, and lets you call `NookDesktop.snapshot()` or `recompile()` live. Click **Refresh integrations** in Nook after IEx boots. To return to the packaged background release, run `.\scripts\install.ps1 -Demo`.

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

### Jarvis continuous world model (opt-in candidate)

The installed private profile supports persisted project/model/automatic review
preferences, deterministic session cards, and a native review popout. Native
activity always requires explicit consent. See the [desktop build and private
profile walkthrough](examples/desktop/README.md#automatic-desktop-handoff) and
[review presentation protocol](protocol/jarvis-review-v1.md). Use the existing
signed native build and installation procedure; the Windows/Elixir/model
qualification gate is not satisfied by the portable decoder tests alone.
Use [the WM-16 Windows walkthrough](examples/desktop/README.md#wm-16-integration-windows-qualification-and-daily-use)
for the local inference, SQLite and native activity integration.

---

### Jarvis automatic checkout understanding

Installation and release construction are noninteractive. In the existing
private Jarvis console, select an enrolled project and use **Allow automatic
changed-file evidence for this checkout** once if you authorize local reading,
interpretation and retention of its non-sensitive changed text. No project ID,
application name or individual resource path needs to be entered in a shell.
Keep the project pinned, the existing qualified local model and automatic
reviews enabled, and native activity armed. Jarvis discovers changed files
from Git and updates its retained understanding during ordinary activity.
Use **Revoke changed-file access** or native pause to stop new acquisition;
existing retained knowledge remains until explicitly forgotten. No raw input,
window titles, unrestricted filesystem indexing, or cloud inference is added.

### Independent Jarvis checkout learning (product qualification)

The private provider now has a checkout coordinator that runs independently
of the native desktop observation stream. An enrolled checkout is not an
authorization to retain its content. Explicit standing checkout authorization
covers bounded committed and working-tree text, local retention, and local
inference. No pin, application or filename selection is needed. Existing
model preferences are preserved. The ordinary `/jarvis` page presents recent
accepted checkout interpretations; settings and diagnostics are separate.
Global pause is persistent; the native desktop observation control continues
to control that separate observation source.

After committing both source trees, `scripts/qualify-jarvis-product.ps1`
qualifies the real native/local-model/SQLite path using a disposable private
fixture. `-Install` deploys after qualification. The optional explicit
`-AuthorizeCheckoutHistoryAndLocalRetention` parameter authorizes only the
checkout roots supplied by the operator; it does not grant arbitrary commands
or other resources. Omit it to preserve current grants without changes.
The script reports actual installed work interpretations without opening a
browser. The initial history pass covers the newest twelve first-parent commits.
Independent backward traversal then discovers earlier authorized revisions;
intervening forward commits retain priority. Unavailable or withheld evidence
is explicitly reported.

## Jarvis: private work understanding

With the existing standing checkout grants and local model, Jarvis learns
continuously from authorized repositories, including when no browser is open
or desktop capture is active. Forward acquisition stays responsive while a
separate durable cursor walks older first-parent history. Retained history
gaps, exact staged/unstaged changes, clipped-source follow-up and verification
receipts are handled independently. Archive storage preserves earlier settled
work instead of replacing it with new observations.

Open the private Jarvis console from Menu Nook to see recent work, ask a
natural-language question across authorized projects, follow up on an answer,
open its original evidence, browse indexed work and resource timelines, or
retain a correction. Investigation notices identify the actual missing
resource or evidence and its receipt. No daily scan, pin, arm, idle, model
selection or approval is necessary for standing-authorized checkout learning.
Settings/diagnostics remain separate from the ordinary experience. Jarvis
cannot run arbitrary model-generated commands, extend its own grants or
send work to an external provider.

The existing integrated qualification installs the signed tray and local
provider, records actual passed qualification gates for the exact authorized
committed revisions, and registers a current-user login startup shortcut for
that enrolled private profile. No elevated service or execution-policy change
is introduced. Existing persistent pause and revocation settings are honored.
The shortcut is not proof of an actual subsequent sign-in; the console reports
runtime readiness separately.

For an existing qualified profile, apply the consolidated repo changes,
format and commit Jarvis, commit Menu Nook, then run:

```powershell
Set-Location "$HOME\projects\menu-nook"
.\scripts\qualify-jarvis-product.ps1 -Install
```

This keeps the existing scopes and makes a local private backup before
migration. Do not open the new archive-v3 database with an older executable.
The expanded fixture covers real older Git history, native staged/unstaged
reads, the configured local model, cross-session recall and original links,
clipped-patch investigation, and pause/revocation/restart. Qualification of
these new paths is pending the actual Windows run.

---

## License

[MIT](LICENSE) © 2026 nshkrdotcom
