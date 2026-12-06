<p align="center">
  <img src="assets/nook_desktop.svg" alt="Nook Desktop" width="200" height="200" />
</p>

# Nook Desktop (`nook_desktop`)

**Desktop Lab** â€” the reference Elixir/OTP provider and Phoenix LiveView telemetry dashboard for **Menu Nook**.

`nook_desktop` runs as an independent, loopback-only BEAM release (`RELEASE_DISTRIBUTION=none`, no EPMD, no Windows Firewall rules). It connects to Menu Nook's owner-only Named Pipe (`\\.\pipe\menu-nook-capture`), normalizes incoming desktop events in volatile memory, and streams them live to a dark-mode Phoenix LiveView console.

## Features

- **Real-Time LiveView Dashboard (`127.0.0.1:47291`)**: Streams keyboard chords (`Ctrl+S`, `Alt+Tab`), mouse clicks/wheels/moves, window focus/title/geometry changes, and system/session events in browser-local time with zero Node.js/esbuild build dependencies.
- **Bounded Volatile Store (`NookDesktop.CaptureStore`)**: Keeps the latest events and per-app activity totals strictly in memory (nothing written to disk) with monotonic sequence gap detection (`missed_events`).
- **Interactive Controls**: `Hide MOVE` default filter, category pills, per-app filter, Pause/Resume UI stream, and Clear buffer.
- **Menu Nook Tray Integration (`127.0.0.1:43127`)**: Exposes live BEAM runtime stats, counter/snapshot/push-notification actions, and **Open LiveView Dashboard...** directly in the tray submenu.

## Building & Running

From the repository root using the portable toolchain in `out/dev-runtime` (or Elixir 1.18+ / OTP 27+ on `PATH`):

```powershell
Set-Location examples/desktop
$env:MIX_ENV = 'prod'
mix deps.get
mix release --overwrite --path ../../out/desktop-provider
```

Install and start alongside Menu Nook:

```powershell
.\scripts\install.ps1 -Demo -Start
```

For an interactive `iex -S mix` session on the enrolled port:

```powershell
.\scripts\desktop-iex.ps1 -ReplaceDemo
```

## License

MIT License â€” Copyright (c) 2026 nshkrdotcom. See [LICENSE](LICENSE) for details.


## Opt-in Jarvis private console (implementation candidate)

Jarvis is a separate repository; Desktop Lab embeds its one portable runtime
inside the existing BEAM release. Keep its WSL development checkout separate
from the Windows build checkout and never share `_build` or `deps` across OSes.
Use the full sibling Windows checkout, including `core/`:

```powershell
$Jarvis = Join-Path $HOME 'projects\jarvis'
$Nook = Join-Path $HOME 'projects\menu-nook'
$env:NOOK_JARVIS_APP_PATH = Join-Path $Jarvis 'apps\jarvis'
Remove-Item Env:NOOK_JARVIS_GIT_REF -ErrorAction SilentlyContinue
Set-Location (Join-Path $Nook 'examples\desktop')
mix deps.get --check-locked
mix test
$env:MIX_ENV = 'prod'
mix release --overwrite --path ../../out/desktop-provider
Set-Location $Nook
.\build.ps1
```

After the Jarvis revision is qualified and pushed, an alternative reproducible
build uses `NOOK_JARVIS_GIT_REF` set to the exact 40-character commit SHA,
instead of `NOOK_JARVIS_APP_PATH`. This selects GitHub with `subdir: "apps/jarvis"`;
Mix resolves and records the Git lock in the Nook repo. Review the actual lock
change. No branch-floating dependency, Hex publish, WSL runtime or remote model
is required. The default build with neither variable remains diagnostics-only.

With permission to update the installed application, install the matching tray
and packaged release first, then stop both and explicitly provision Jarvis:

```powershell
.\scripts\install.ps1 -Demo
.\scripts\nook-control.ps1 -Action StopTray
.\scripts\nook-control.ps1 -Action StopDashboard
$Git = (Get-Command git.exe -CommandType Application).Source
ollama list
# Use an actual installed model name, or omit -Model for no inference.
.\scripts\enable-jarvis.ps1 -Git $Git -Model '<installed-local-model>'
.\scripts\nook-control.ps1 -Action StartBoth
```

Provisioning creates an owner-only local profile under
`%LOCALAPPDATA%\Menu Nook\Jarvis`; it refuses existing broad ACLs or reparse
points. Both the native Control launcher and scripted lifecycle find the same
opt-in profile via LOCALAPPDATA, without putting credentials in tray.ini. The
host validates existing files and parent before opening SQLite. Keep the
profile out of Git and delivery archives. `NOOK_JARVIS_DB` remains an explicit
run override for isolated qualification; on Windows use `jarvis.sqlite3` in a
validated private parent plus `NOOK_JARVIS_NATIVE` pointing to the matching
built executable, and `NOOK_JARVIS_GIT` for the explicit Git executable.
Native pairing uses the installed fixed profile and default dashboard port.

Right-click the tray, **Pair Jarvis console**, enter the short-lived code in
`http://127.0.0.1:47291/jarvis` after the next authenticated poll. The native
pair/open action pauses legacy raw capture to avoid recording private typing;
do not manually resume capture until ending the private browser session.
Enroll a deliberately selected ordinary local checkout (no UNC, junction or
symlink components, linked worktrees or repository-configured clean filters).
Pin it, scan, check the correlated receipt and save a reviewed checkpoint. The
real scan helper uses fixed Git status arguments, no optional locks or shell,
bounded output and a Windows kill-on-close Job Object. Select an exact local
Ollama model for briefing; facts are separate from commentary and no cloud
fallback is enabled. Enter reminder civil time with an explicit offset, review
the UTC instant and confirm. Named-zone DST validation is a remaining gate.
Save/simulate/edit/run the closed wrap-up recipe; `project.verify@0` is always
simulation-only. Use the durable inbox for detail; generic tray intent admission
is **not** a display receipt. Native pause stops its coarse producer independently
of BEAM; resume uses a new boot and snapshot. Host pause revokes pending work.

`/` and provider-v1 remain available independently. The dedicated Jarvis profile
is described in [protocol/jarvis-v1.md](../../protocol/jarvis-v1.md). Windows
build, SQLite driver, named pipe, local model and actual tray acceptance have
not been run in the source-authoring environment. Do not claim completion until
the real Windows walkthrough succeeds.

## Opt-in pinned activity stream

Before building the release, set `NOOK_JARVIS_APP_PATH` to the absolute
`apps/jarvis` directory in a separate full Jarvis checkout. Set the following
runtime settings on the provider launch. Setting a project selects this mode
in place of the private console for that launch. Use a separate database file
for the stream.

- `NOOK_JARVIS_DB`: absolute SQLite file inside a validated private local directory.
- `NOOK_JARVIS_PROJECT`: opaque operator-selected ID, e.g. `workbench` (not a path).
- `NOOK_JARVIS_OLLAMA_MODELS`: comma-separated local model candidates, e.g.
  `qwen3-vl:8b-instruct,qwen3:8b`. `NOOK_JARVIS_OLLAMA_MODEL` is a singular fallback.
- `NOOK_JARVIS_AUTO_BRIEF=1`: optional bounded briefing on a newly closed idle interval.

With the provider enrolled, add `jarvis_activity=1` to its private `tray.ini`
section and restart the native tray. This starts a separate authenticated,
loopback WebSocket; select **Start Jarvis activity (pinned project)** to consent.
The existing diagnostics pipe, dashboard `/`, and legacy provider push channel
remain independent. The new stream sends only coarse active/idle state; it
never forwards raw diagnostics, keystrokes, titles, paths or clipboard content.
Pause/lock/disconnect/restart disarms locally; explicitly re-arm to continue.
Select a configured model through the provider menu, then use **Brief latest
activity interval** and **Read latest local briefing...**. Without a model the
activity ledger still operates. See [the wire contract](../../protocol/jarvis-activity-v1.md).

This is source-level implementation; live Windows release, private ACLs,
SQLite driver, actual GPU completion and native display are qualification gates.
No file scanner, screenshot/audio adapter or browser pairing is added here.
