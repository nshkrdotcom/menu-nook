# Win32 Tray

A native x64 Windows tray launcher and folder watcher. The tray runs on one
thread and waits for Windows messages and filesystem notifications.

## Build and run

Use PowerShell with Visual Studio 2022 Build Tools, the MSVC x64 C/C++ tools,
and a Windows SDK installed. The script locates the compiler with vswhere.

```powershell
.\build.ps1
.\out\win32-tray.exe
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
