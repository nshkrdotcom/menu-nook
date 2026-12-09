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
.\scripts\enable-jarvis.ps1 -Git $Git -Model 'qwen3:8b' -AutoReview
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
Right-click the tray and choose **Open Jarvis console**. The tray pauses raw
diagnostic capture and opens `http://127.0.0.1:47291/jarvis` directly.
The console is accessible to browsers and processes on this trusted PC.
Keep capture paused while entering private text.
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
- `NOOK_JARVIS_AUTO_BRIEF=1`: optional bounded review on a qualified grouped session close.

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

### Automatic desktop handoff

In the installed private console, enroll and pin one checkout, select a
configured local model (or deterministic only), and enable automatic reviews.
These preferences are retained separately from native recording consent. After
both processes are running, explicitly arm activity from the tray. Do not
auto-arm at startup, after lock/suspend, or after transport loss. Five minutes
of observed active time and three minutes of uninterrupted idle qualify a
session. Short idle intervals merge. The tray uses an amber pending dot and a
green ready dot; left click or the keyboard selection opens the card. Copy,
Dismiss, and Evidence/history are local controls; Save checkpoint opens the
private console with the exact review revision for edit and approval. Return to
the pinned project to see the last approved checkpoint. Use the manual review
and optional volatile note in the console to troubleshoot or refresh. A read-only
Git snapshot is labeled with observation time; it does not prove work performed.

The supported candidate tags are `qwen3:8b`, `qwen3:14b`,
`qwen3-vl:8b-instruct`, and `esc-qwen3:14b-nothink`. A model selection is not a readiness assertion. Until
one exact tag has been tested against the packaged local Ollama adapter, leave
`-StructuredReviewQualified` off. After qualification, provision only that tag
with the switch (or for the explicit isolated launch set
`NOOK_JARVIS_STRUCTURED_REVIEW_QUALIFIED=1`). The deterministic review remains
available when inference is unavailable. Never enable a remote fallback.
See [review presentation v1](../../protocol/jarvis-review-v1.md) for the separate
J2 contract. The signed build, SQLite migration, local inference, and native
walkthrough remain required before claiming platform qualification.


## WM-16 integration: Windows qualification and daily use

Use the installed private profile, not the older `NOOK_JARVIS_PROJECT`
WebSocket mode. The native J1 poll already reports explicitly armed coarse
active/idle states. The host now selects the WM-16 background route **before**
feeding the snapshot, and disables it on pause, disconnect, pin/model change,
or loss of consent. Ordinary closed activity episodes can therefore trigger
Inference 0.6.0 / Ollixir 0.2.1 automatically on the selected local structured
model, without waiting for the separate legacy grouped-session review threshold.
Native J2 cards can show accepted world-model commentary and citation IDs;
legacy checkpoint approval remains bound only to a legacy review revision.
The private console shows the latest interpretation, outcome and original
context. Activity alone does not establish what work was performed.

From the committed/pulled Windows checkout in Windows PowerShell 5.1:

```powershell
.\scripts\qualify-jarvis.ps1 -Install
```

Optionally pass `-Model 'esc-qwen3:14b-nothink'` or another supported **installed**
exact model tag. The script defaults to the first supported local installed
candidate, reports it, and refuses missing/remote candidates; it does not pull
models. The toolchain is the existing `out/dev-runtime` or Mix on PATH, and the
Jarvis path defaults to `$HOME/projects/jarvis`. Signing must already be configured.
It builds the signed native executable, checks the focused host tests, uses the
real native checkout validator and Git status with a synthetic checkout, runs
one actual local episode interpretation with the WM-16 citation contract, and
reopens both real SQLite databases. Evidence is in `out/jarvis-qualification-*`.
The temporary owner-only synthetic profile is removed after its gate passes;
on failure it is retained for local diagnosis. It then stops the owned
packaged dashboard before rebuilding it. `-Install` explicitly updates the
installed tray, provisions the selected qualified model, and restarts both
processes. Omit `-Install` to leave the new build uninstalled; the existing
packaged dashboard is still stopped before release overwrite.

Storage uses Exqlite 0.40.0, **not PostgreSQL**. The normal directory is
`%LOCALAPPDATA%/Menu Nook/Jarvis`: `jarvis.sqlite3` contains Jarvis's atomic
ledger (episodes, accepted interpretations, questions and other portable
records); `projects.sqlite3` contains the enrolled opaque-ID-to-checkout
mapping and host preferences. Both use WAL; the existing owner/System ACL
checker gates opening the profile. No raw key/mouse data enters either file.
Raw capture diagnostics remain independent and volatile. No private databases,
wire key or configuration are included in evidence archives.

After successful installation, open **Open Jarvis console** from the tray,
enroll a deliberately chosen local checkout if necessary, pin it, select the
qualified model and enable automatic reviews if the retained preference is off.
Explicitly choose **Resume Jarvis activity**. Use the computer briefly, then
leave it idle for 30 seconds (the existing native idle threshold). Refresh the
console after local inference settles. The **Continuous world model** panel
should show an accepted interpretation, an evidence citation and the actual
model. Pause from the tray to clear the live world view; retained knowledge is
not erased. This actual native walkthrough is separate from the synthetic
Windows smoke; no long soak or multimodal work is required.


### Automatic changed-file evidence

The existing private console exposes **Allow automatic changed-file evidence
for this checkout** for enrolled projects. This explicit permission enables
local bounded changed-resource evidence and retention during ordinary work
with a pinned checkout, armed activity and the qualified automatic model.
No per-file or application setup, manual scan, manual cognition or forced
idle is required. Deployment preserves the existing profile and model.
Revocation stops new acquisition; forgetting retained records is separate.

## Integrated private Jarvis work memory

The enrolled private profile and existing checkout grants drive independent
forward and backward history, split staged/unstaged observations, bounded
follow-up reads, durable archive and local structured-model understanding.
Ordinary `/jarvis` provides questions, original-evidence links, corrections,
resource threads and paged retained memory; settings and diagnostics remain
separate. No desktop capture, editor selection or manual idle gate is required.
All reads and answers remain within existing scope, persistent pause and
session checks. The root integrated qualifier preserves a private backup,
qualifies the model and native operations, records executed gate receipts for
exact revisions, and installs login startup registration. Actual D027 Windows
qualification remains pending.
