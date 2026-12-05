<p align="center">
  <img src="assets/banner.jpg" alt="Menu Nook Banner" width="100%" />
</p>

<p align="center">
  <a href="https://github.com/nshkrdotcom/menu-nook"><img src="https://img.shields.io/badge/GitHub-nshkrdotcom%2Fmenu--nook-181717?style=flat-square&logo=github" alt="GitHub Repository" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" /></a>
</p>

# Menu Nook

A native x64 Windows tray launcher and folder watcher. The tray runs on one
thread and waits for Windows messages and filesystem notifications.

## Build and run

Use PowerShell with Visual Studio 2022 Build Tools, the MSVC x64 C/C++ tools,
and a Windows SDK installed. The script locates the compiler with vswhere.

```powershell
.\build.ps1
.\out\menu-nook.exe
```

Right-click the notification icon (look in the taskbar overflow if needed).
**Launch** opens the configured target and **Exit** closes the app. Hover over
the icon to see the number of folder notifications received. Windows can group
multiple changes into one notification.

Edit `out/tray.ini` and restart to apply changes. The default launcher opens
Notepad and the default watcher monitors the executable's folder. Set
`watcher.folder` to an absolute directory to watch a different folder.

The tray host and launcher settings are separate C source files. This version
uses raw Win32 as a baseline for future toolkit comparisons. Networking is
deferred until its requirements are defined.

## Provider framework

The Windows build and installation need no BEAM. Build `build.ps1` and run
`scripts/install.ps1 -Start` to install the tray. The provider worker is enabled
only when at least one provider is enrolled in the installed `tray.ini`.

The [local provider protocol](protocol/provider-v1.md) is language-neutral.
Elixir developers can add the [Mix adapter](sdk/provider) to an independent
release. Implement `snapshot/0` to return status and registered action IDs, and
`invoke/2` to route the selected action to application code. Add
`{Nook.Provider, handler: YourApp, instance: "...", port: ..., token: ...}` as
an optional child. Mounting the Plug in an existing server is also possible
using the documented SDK config in the source.

### Desktop Lab example

With Elixir 1.18+ and OTP 27+ on PATH, use PowerShell from this repository:

```powershell
Set-Location examples/desktop
$env:MIX_ENV = 'prod'
mix deps.get
mix release --overwrite --path ../../out/desktop-provider
Set-Location ../..
.\build.ps1
.\scripts\install.ps1 -Demo -Start
```

The explicit `-Demo` option enrolls and starts an independent example release.
It is never bundled with Nook or launched by the tray. Right-click Nook and
open **Desktop Lab (Elixir)**. Try **Increment Elixir counter** or
**Send desktop snapshot**. The demo also enables **Ctrl+Alt+N** for that
snapshot. Look in the submenu or `out/desktop-provider.log` for the result.
Exit Nook and relaunch it from Start. The example stays running and restores
its current counter and last snapshot to the menu.

For another provider, use a free `[provider1]` through `[provider8]` section in
the installed configuration. Provide `name`, `instance`, `port`, and `token`.
`desktop_context=1` allows user-triggered desktop snapshots.
`desktop_hotkey=1` additionally enables the hotkey for the first eligible
provider. Restart Nook to reload enrollment. Use **Refresh integrations** to
fetch current provider views after starting a provider or changing its code.

For the separate read-only example, start a shell in `examples/status`. Set
`NOOK_EXAMPLE_TOKEN` to your own random credential, then run `mix deps.get` and
`mix run --no-halt`. Enroll instance `status-example` on port `43128` with that
credential in a free provider section. It publishes uptime without using the
desktop example's process, port, or state.

Both example releases disable Erlang distribution. The desktop demo binds
only to `127.0.0.1`. Installation creates no Windows Firewall rules.

To work in the live provider from IEx, run
`.\scripts\desktop-iex.ps1 -ReplaceDemo` in PowerShell from the repository.
This explicitly replaces the packaged demo, resetting its in-memory state,
and starts the development provider on the same enrolled endpoint. In Nook
choose **Refresh integrations**, then use `NookDesktop.snapshot()` or
`recompile()` in IEx. Changes to the provider do not require a native rebuild.
Closing that IEx session stops the development provider. To return to the
packaged demo, run `.\scripts\install.ps1 -Demo` and restart Nook if desired;
the installer with `-Start` starts it for you.
