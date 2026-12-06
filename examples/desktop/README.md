<p align="center">
  <img src="assets/nook_desktop.svg" alt="Nook Desktop" width="200" height="200" />
</p>

# Nook Desktop (`nook_desktop`)

**Desktop Lab** — the reference Elixir/OTP provider and Phoenix LiveView telemetry dashboard for **Menu Nook**.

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

MIT License — Copyright (c) 2026 nshkrdotcom. See [LICENSE](LICENSE) for details.


## Opt-in Jarvis host

Before building the release, set `NOOK_JARVIS_APP_PATH` to the absolute
`apps/jarvis` directory in a separate full Jarvis checkout. Set the following
runtime settings only for an explicitly selected private profile:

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
