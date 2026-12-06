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

Set `NOOK_JARVIS_APP_PATH` to the absolute path to `apps/jarvis` in a full
Jarvis checkout before running `mix deps.get` and building the release. Set
`NOOK_JARVIS_DB` at runtime to an absolute SQLite file path inside an existing
directory restricted to the desktop user. Set `NOOK_JARVIS_OLLAMA_MODEL` to
configure an installed model on the local Ollama service at
`http://127.0.0.1:11434`.

This wiring starts one named Jarvis instance inside the existing release. The
native activity transport, authenticated console, project enrollment and tray
receipt integration are follow-up host work.
