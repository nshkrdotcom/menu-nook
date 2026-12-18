# Menu Nook agent instructions

## Greenfield development — mandatory

Both repositories are greenfield. There is no compatibility obligation to
any previous development implementation, profile, schema or recorded data.
Implement the intended current architecture directly.

- No backward compatibility, legacy readers, data migrations, adapters or
  shims for retired formats, dual writes, compatibility flags, staged or slow
  cutovers, old-data support, or fallback to superseded implementations.
- Delete replaced code, routes, dependencies, tests, build/provisioning scripts
  and documentation in the same increment. Keep independent, current features;
  do not keep obsolete implementations just because they once worked.
- Create a fresh current-format profile and stores when the format or source
  enrollment changes. Development recorder data is disposable; do not archive
  it or migrate it as part of a replacement. An explicit owner-authorized reset
  may remove only the application's exact recorder stores, after stopping their
  owners. Never delete workspaces, signing credentials or unrelated user data.
- Current-format restart, durable replay, commit-before-ACK, exact authorization,
  bounded storage, failure recovery, and privacy remain required. Fresh schema
  initialization and same-format recovery are not compatibility mechanisms.
- Use actual current source and external implementation docs. Do not resurrect
  retired architecture or implement a shim to satisfy a stale instruction.
- Own implementation across both repositories; deliver working code, tests,
  complete source ZIPs, a guarded deletion-aware PowerShell 5.1 application
  workflow, explicit verification results and a concrete next action. Downloads
  go to `C:\Users\Home\Downloads`. Exchange staging and returned diagnostics
  go under `C:\Users\Home\temp\jarvis-work`, never directly in `temp`.
  Do not stop at a recommendation when
  implementation is authorized. Never claim unexecuted tests passed.

## Current engineering rules

- The tray is a generic native provider host. Preserve provider discovery,
  views/actions/notifications, explicit context and process lifecycle control.
  No Jarvis-specific code, recording, evidence persistence or acquisition
  protocols in the tray. BEAM/OTP owns integration lifecycle; Jarvis owns
  authority, canonical Journal, functional core and cognition.
- Reuse upstream components and their existing protocols. Prefer existing
  services, then established libraries, then reusable extracted components.
  New generic collection infrastructure requires explicit owner approval;
  no Python collectors, new scanners, duplicate spools or compatibility paths.
- Current acquisition is Sysmon/Event Log/Tetragon/OpenTelemetry, Watchexec
  and a small libsystemd adapter. Preserve independent native acquisition,
  exact source authorization, commit-before-ACK and explicit coverage gaps.
- Profile-security is an isolated signed private-file/ACL/lock utility, not
  a collector. Do not weaken profile permissions or admission authority.
- Default tests must be fast, isolated and async where possible. No arbitrary
  sleeps, mandatory live qualification, repeated builds or dependency downloads.
  Build the signed committed pair using scripts/build-desktop.ps1. Exercise
  actual changed features, not synthetic demonstrations.
- Preserve loopback binding, signed release checks, Git history, unrelated
  features and user configuration. Never modify personal startup files,
  PATH, Git/IDE settings or .wslconfig. Disclose system changes.
- Deliver complete source ZIPs with guarded deletion-aware PowerShell 5.1
  application. Downloads: C:/Users/Home/Downloads. Staging and returns:
  C:/Users/Home/temp/jarvis-work. Commit locally and repin Jarvis as needed.
