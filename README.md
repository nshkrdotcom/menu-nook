# Menu Nook

A lightweight native x64 Windows tray and generic provider host. Elixir/OTP
providers run in independent processes. The tray does not acquire or retain
Jarvis evidence and does not depend on Jarvis. Closing it does not stop the
provider or its upstream collectors.

## Native host

Build with `./build.ps1` using MSVC and the Windows SDK. Install using
`./scripts/install.ps1 -Start`. Menu Nook Control (`--control`) manages the
configured packaged provider, checks listener identity, and starts/stops the
tray. Provider views, actions and notifications use loopback HTTP/WebSocket
with a per-provider token. See [protocol](protocol/provider-v1.md) and
[Elixir SDK](sdk/provider/README.md). Explicit desktop context snapshots and
configured folder-change notifications are general tray features, not recorders.

## Paired provider

`./scripts/build-desktop.ps1` builds the pinned, signed Jarvis/BEAM pair.
`./scripts/install.ps1 -Demo -Start` installs and launches a verified pair.
Fresh enrollment is explicit via `scripts/provision-jarvis-workstation.ps1`.
Use a non-administrator PowerShell owner session; the native service setup
requests elevation separately. `-Test` runs paired ExUnit tests without live
collector installation. See [signing](docs/windows-signing.md).

The generic provider endpoint defaults to `127.0.0.1:43127`; the owner console
is `http://127.0.0.1:47291/jarvis`. Open **Jarvis** > **Open LiveView Dashboard...**
in the tray or Control's **Open dashboard** to go directly there. The paired
provider supervises collection
independently of tray lifetime. The signed `profile-security.exe` utility
provides ACL checks, exclusive lock and atomic private file operations; it
contains no acquisition code. No second BEAM runtime in WSL.

## Collection

| Source | Delivery |
| --- | --- |
| Windows process events and termination auditing | Sysmon / Windows Event Log -> OpenTelemetry -> BEAM HTTP |
| WSL process events | Tetragon JSON -> OpenTelemetry -> BEAM HTTP |
| Windows files | Watchexec -> BEAM port |
| WSL files | Watchexec/systemd journal -> libsystemd port -> BEAM |

Each path uses the same typed Jarvis admission and canonical Journal. WSL
file collection and OS process observation operate independently of the tray
and provider, subject to enrollment, maintenance and bounded upstream retention.
Windows file watches operate while the provider runs. Process command arguments
are not retained. No keyboard/mouse capture, native replay database, custom
publisher or application capture integration is supplied. Model and memory
integration are explicit opt-ins, not required for collection.

The private profile is under `%LOCALAPPDATA%/Menu Nook/Jarvis`. Evidence,
source identity and checkpoints are owned by Jarvis. Upstream logs/queues
provide independent bounded retention; gaps are possible and should be reported.
Do not put private data or credentials in source archives. No personal shell
startup or development-tool settings are modified.
