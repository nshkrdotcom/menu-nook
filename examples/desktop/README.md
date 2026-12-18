> **Greenfield collection iteration:** This tree removes the old checkout/World host, custom source probe and Python collectors. Windows and WSL filesystem observations now use scoped Watchexec through the host. Native process delivery uses upstream OTel batching; systemd owns the proposed WSL Tetragon service. These changed integrations require fresh paired qualification. Existing release instructions below do not establish that qualification. Git/revision inventory and independent durable filesystem delivery are not enabled by this iteration.

<p align="center">
  <img src="assets/nook_desktop.svg" alt="Nook Desktop" width="200" height="200" />
</p>

# Nook Desktop (`nook_desktop`)

Desktop Lab connects the Menu Nook tray to a Phoenix LiveView dashboard. The tray collects events. The provider runs in its own BEAM release and listens on IPv4 loopback. Closing the tray stops live capture while the dashboard remains available.

> [!WARNING]
> The diagnostic stream can include passwords, private keystrokes, titles and application paths. Use a trusted single-user machine. Other local processes can reach the console.

## Choose a build

- **Generic dashboard.** Inspect the recent event buffer at [Desktop capture](http://127.0.0.1:47291/). The generic build needs no Jarvis checkout.
- **Paired desktop.** [Build with Jarvis](#build-with-jarvis) for a persistent journal, task reviews and Activity Lab. The replay recorder has its own database. Clearing diagnostics leaves both stores intact.

## Inspect the live stream

`Nook.CapturePipe` reads the owner-only `\\.\pipe\menu-nook-capture` pipe. `NookDesktop.CaptureStore` keeps recent events and application totals in memory. The `missed_events` count indicates gaps in delivery.

The dashboard shows keyboard chords, clicks, wheel events, movement, focus, window geometry and session changes in browser-local time. Filter by application or category. **Hide MOVE** starts enabled. Pausing the view stops display updates. **Clear buffer** removes recent diagnostics.

The tray submenu uses `127.0.0.1:43127` for VM statistics, counter actions, snapshots, notifications and the dashboard shortcut. The packaged release disables Erlang distribution and needs no EPMD, firewall changes, Node.js or esbuild.

## Run the generic dashboard

Run the following commands from the Menu Nook root. Use `out/dev-runtime` or put Elixir 1.18+ and OTP 27+ on `PATH`. Build the native tray and the generic provider first.

```powershell
.\build.ps1
.\scripts\build-desktop.ps1 -Generic
```

Install and start alongside Menu Nook:

```powershell
.\scripts\install.ps1 -Demo -Generic -Start
```

For an interactive `iex -S mix` session on the enrolled port:

```powershell
.\scripts\desktop-iex.ps1 -ReplaceDemo
```

## Build with Jarvis

Keep a full Windows checkout of Jarvis beside Menu Nook, including `core/`. Use the exact commit in `jarvis-pair.json` for releases. Keep Windows and WSL build artifacts and dependencies separate. Follow the [signed release instructions](../../README.md#build-a-signed-pair) before installing.

```powershell
.\scripts\build-desktop.ps1 -Test
.\scripts\build-desktop.ps1
.\tests\paired_release_check.ps1
```

Feature tests use sibling working trees. A release uses the full revision in
`jarvis-pair.json` and committed Nook source, stages the provider SDK and
Jarvis package, then builds the signed pair under `out/pair-<id>`. Install
checks the signed manifest before using either artifact. Runtime files live
beside the provider tree. Pass `-Generic` to both build and install for the
standalone dashboard.

Install the Windows pair from the Menu Nook root with
`.\scripts\install.ps1 -Demo -Start`. Click the tray icon to open
[Jarvis](http://127.0.0.1:47291/jarvis). The local console trusts this
development machine and opens directly on an unlocked desktop.

Provisioning creates an owner-only local profile under
`%LOCALAPPDATA%\Menu Nook\Jarvis`; it refuses existing broad ACLs or reparse
points. Both the native Control launcher and scripted lifecycle find the same
journal profile via LOCALAPPDATA, without putting credentials in tray.ini. The
host validates existing files and parent before opening SQLite. Keep the
profile out of Git and delivery archives.

### What starts automatically

Windows Startup launches the tray. The tray brings up the packaged host
and retries after provider loss. An unlocked desktop starts observation
automatically, including after unlock. Fresh profiles are acquisition-only
unless the owner explicitly configures model and source purposes. Project
sources are selected at provisioning; independent WSL collection is explicitly
armed after maintenance. The installed journal requires no model or separate
account.

Locking the desktop or losing the connection stops desktop observation.
Independent WSL acquisition continues while its exact grant remains active.
The installer does not download models or switch to a cloud service.

For replay retention, deletion and inspection, read the [Activity Lab guide](../../README.md#paired-activity-lab-experiment). For the disposable local model check, use `./scripts/qualify-jarvis-product.ps1` from the repository root.

## Reviewing retained tasks

In the paired console open **Tasks**, expand the task and select
**What changed and where should I resume?** The review shows the next step
when the evidence supports one. It separates the selected revision’s claims
from earlier evidence. Expand a citation to see the exact passage and time.
Corrections require an active arm. Memory selection also requires an enrolled
service and permission to project the claim’s sources.

For a historical view, expand **Review an earlier point in time**.
Enter an admission cut and an ISO 8601 time with an
explicit offset, for example `2026-12-11T10:00:00-10:00`. The cut excludes
later discoveries even when their effective dates are earlier. The review
distinguishes owner declarations from inference and lists dated original
support and open questions. Current permissions and retention still apply.
Undated claims have a separate unresolved section in the working view.

## Historical fixtures

The standalone checkout coordinator uses its own grant and revalidated manifest. Its project registry and review panels sit outside the installed journal. The older checkout qualification, smoke and administration scripts reject current journal profiles. Do not use them for installation or upgrades.

### Pinned activity protocol

The [v1 wire contract](../../protocol/jarvis-activity-v1.md) describes a separate authenticated WebSocket with coarse active and idle observations. The operator enabled `jarvis_activity=1`, selected a project and explicitly armed the stream after each pause, lock, disconnect or restart. It carried no keystrokes, titles, paths or clipboard contents. The following settings identify that earlier fixture in old test reports. They do not configure the current journal.

- `NOOK_JARVIS_DB`: absolute SQLite file inside a validated private local directory.
- `NOOK_JARVIS_PROJECT`: opaque operator-selected ID, e.g. `workbench` (not a path).
- `NOOK_JARVIS_OLLAMA_MODELS`: comma-separated local model candidates, e.g.
  `qwen3-vl:8b-instruct,qwen3:8b`. `NOOK_JARVIS_OLLAMA_MODEL` is a singular fallback.
- `NOOK_JARVIS_AUTO_BRIEF=1`: optional bounded review on a qualified grouped session close.

### Checkout review

The WM-16 fixture used an isolated private directory, a portable ledger in `jarvis.sqlite3` and a checkout registry in `projects.sqlite3`. It checked owner access and used WAL. The Windows harness supplied the matching native helper and Git executable through `NOOK_JARVIS_NATIVE` and `NOOK_JARVIS_GIT`. Never include private databases, configuration or wire keys in evidence archives.

Enroll a deliberately selected ordinary local checkout (no UNC, junction or
symlink components, linked worktrees or repository-configured clean filters).
Pin it, scan, check the correlated receipt and save a reviewed checkpoint. The
real scan helper uses fixed Git status arguments, no optional locks or shell,
bounded output and a Windows kill-on-close Job Object. Select an exact local
Ollama model for briefing; facts are separate from commentary and no cloud
fallback is enabled. Enter reminder civil time with an explicit offset, review
the UTC instant and confirm. Named-zone DST validation is a remaining gate.
Save/simulate/edit/run the closed wrap-up recipe; `project.verify@0` is always
simulation-only. Use the durable inbox for reminder details. J4 does not acknowledge
reminder deliveries. Native pause revokes the live epoch independently of BEAM.
Host pause also stops checkout work.

`/` and provider-v1 remain available independently. The dedicated Jarvis profile
is described in [protocol/jarvis-j4.md](../../protocol/jarvis-j4.md). Windows
build, SQLite driver, named pipe, local model and actual tray acceptance have
not been run in the source-authoring environment. Do not claim completion until
the real Windows walkthrough succeeds.


The earlier `scripts/qualify-jarvis.ps1` workflow used a synthetic checkout, a signed native helper, a local episode interpretation and a reopen of both SQLite databases. The historical `-Install` option could replace the installed pair. A packet fixture alone cannot establish Windows capture coverage. See the [J4 contract](../../protocol/jarvis-j4.md) for the separate review channel.

## License

MIT - Copyright (c) 2026 nshkrdotcom. See [LICENSE](LICENSE).
