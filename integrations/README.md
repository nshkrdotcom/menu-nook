# Workstation acquisition

Build the Windows helper and run integrations/build-workstation.ps1 with Cargo installed. Use a fresh private profile. Pass a JSON array to scripts/enable-jarvis.ps1 with -ContinuousSources, -RetainDesktopActivity and the approved Git executable via -Git. No model is required.

    [{"kind":"git","id":"0123456789abcdef0123456789abcdef","binding":"project1","target":{"environment":"windows","root":"C:\\work\\demo"}}]

Generate a fresh 32-digit lowercase hex ID per lane. Share a binding only for verified related resources. Select small, non-sensitive workspaces. Filename filters cannot identify every secret.

* Windows roots support windows-files, file-revisions, git, powershell, runs, gh and agents. The Rust reader reconciles recursive snapshots every five seconds. Short-lived changes between polls can be missed. Oversized inventories (over 512 files or the byte budget) require narrowing the root. No second watcher or journal is required. Git uses the installed CLI.
* For ubuntu-files, file-revisions, bash or runs use environment wsl, distribution Ubuntu and an absolute root under /home/USER/. Build integrations/source-worker on Linux with cargo build --release --locked and install jarvis-source-probe in /usr/local/bin. Do not enroll aliases of the same tree.
* For notepad or explorer use environment windows, application notepad.exe or explorer.exe and occurrence from menu-nook.exe --jarvis-selected-window notepad (or explorer) while the intended control has focus. Reselect after reopening. Explorer uses Shell COM. Notepad uses UI Automation. Saved-file correlation and Explorer fallback are pending.
* For chrome-navigation and optional chrome-interaction and chrome-document use environment windows and origin such as https://example.org. See chrome/native-host.

In the selected directory import powershell/Jarvis.Recorder.psm1 and call Start-JarvisPublisher -Publisher PATH_TO_EXE -ProfileDirectory PROFILE -Source SHELL_ID -Runs RUNS_ID. Use Invoke-JarvisObserved -Tool git -ArgumentList @('--version') and Stop-JarvisShellObservation. Runs is optional. Get-JarvisGitHubState reads only number and state. Pipe selected Codex JSON lines to Send-JarvisCodexEvent with explicit publisher, profile directory, source, session and turn. Only event types and identifiers are published.

In Ubuntu source bash/jarvis-recorder.bash. Set JARVIS_SESSION (32 hex digits), JARVIS_WORKSPACE (source ID), JARVIS_DISTRO, JARVIS_ROOT, JARVIS_WINDOWS_PROFILE and JARVIS_PUBLISHER (interop path). Define jarvis_sink() { jarvis_publish "$@"; } and use jarvis_run git --version. Close the shell to unload.

Explicit wrappers preserve existing shell hooks and avoid history, command text and transcripts. History and PSReadLine lack reliable completion status. Atuin, bash-preexec and CASS would add installation or import scope. These choices are design comparisons. No third-party benchmark was performed.

The host authenticates local publication with a private per-source grant and retains one protected pending page per lane for replay until journal acknowledgment. Busy or offline producers have no upstream durable queue. An unconfirmed submission may already have committed. Use owner corpus inspection to check coverage before retrying. Run mix test --include workstation_live with NOOK_TEST_HELPER and NOOK_RECORDER_MODULE pointing to the built helper and module in a disposable test environment.
