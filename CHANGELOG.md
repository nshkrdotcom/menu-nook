# Changelog

All notable changes to **Menu Nook** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]


- Integrate durable older first-parent traversal and retained gap repair.
- Capture verified changed-resource membership and separate index/unstaged
  observations; follow clipped originals through bounded typed reads.
- Present natural-language local work recall, exact original citations,
  resource timelines, explicit corrections and outstanding investigations.
- Support private archive-v3 migration, executed qualification receipts,
  current-user login registration and integrated product regression gates.
- Preserve standing grants, pause, origin/session/CSRF and native scope.

### Added
- Native x64 Windows 11 tray launcher and folder watcher (`src/tray.c`, `src/settings.c`) built with MSVC Build Tools and PowerShell (`build.ps1`).
- Language-neutral local HTTP provider protocol (`protocol/provider-v1.md`) with WinHTTP + vendored `yyjson` client (`src/providers.c`).
- Reusable Elixir/OTP provider SDK (`sdk/provider`) built on `Bandit` and `Plug` with loopback-only binding and Erlang distribution disabled by default.
- Independent example releases (`examples/desktop` and `examples/status`) and Windows installation script (`scripts/install.ps1`).
- Interactive development launcher (`scripts/desktop-iex.ps1`) for running the desktop provider in a foreground IEx session.
- **Local in-memory desktop capture (`src/capture.c`, `src/capture.h`)**:
  - Dedicated message-driven Win32 capture thread using Raw Input (`RIDEV_INPUTSINK` for keyboard and mouse), `SetWinEventHook` (foreground focus, window title, and coalesced geometry changes), `WTSRegisterSessionNotification` (lock/unlock), `WM_POWERBROADCAST`, and `WM_DISPLAYCHANGE`.
  - Fixed-size in-memory ring buffer (`4,096` events and `128` deduplicated app/window/monitor contexts, zero hot-path heap allocations).
  - Native **Capture Inspector** debug window accessible from the tray (`Capture (Local RAM)` → `Inspect Memory Buffer...`) with live stats, pause/resume, refresh, and clear controls.
- **BEAM runtime visibility (`sdk/provider/lib/nook/router.ex`, `src/providers.c`)**:
  - `Nook.Provider.Router` now includes an optional `"runtime"` summary (`BEAM PID | Uptime | Process count | Memory MB`) on `GET /nook/v1/views`, rendered automatically in the provider's tray submenu.
- **Generic `Open Console...` action (`src/providers.c`, `scripts/install.ps1`)**:
  - Providers can configure an optional `console_cmd` in `tray.ini` to launch an interactive console (such as `scripts/desktop-iex.ps1 -ReplaceDemo`) in a new terminal window without adding runtime-specific logic to the Win32 client.
- **Repository documentation & licensing**:
  - Added MIT `LICENSE`, `CHANGELOG.md`, `assets/banner.jpg`, and updated `README.md`.

### Fixed
- **Detached process startup (`scripts/install.ps1`)**:
  - Launch both `menu-nook.exe` (`-Start`) and the background Elixir demo release (`-Demo`) via `Win32_Process.Create` so they remain alive after the installer or parent shell exits.
