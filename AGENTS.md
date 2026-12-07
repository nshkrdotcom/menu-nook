# Menu Nook

- Build the native tray with `./build.ps1`. Build Desktop Lab from `examples/desktop` with `MIX_ENV=prod` and `mix release --overwrite --path ../../out/desktop-provider`. Use the portable toolchain in `out/dev-runtime` when available.
- Run `./scripts/install.ps1 -Demo -Start` to enroll Desktop Lab and install the **Menu Nook** and **Menu Nook Control** Start Menu shortcuts. Keep the checkout and packaged release in place, or rerun the installer after moving them.
- **Menu Nook** starts the native tray. **Menu Nook Control** starts or stops the tray and packaged dashboard provider independently, or starts both together. Closing the control window leaves both processes in their current state.
- Keep the native tray and Phoenix provider decoupled. Live capture needs the tray running. The provider API defaults to IPv4 loopback port 43127 and LiveView to 47291. Keep capture data in memory.
- Keep clipboard contents off the regular capture pipe and dashboard. The separate owner-only preview pipe requires explicit `clipboard_content=1` and serves one bounded snapshot at a time.
- Keep shortcut creation in `scripts/install.ps1`, native control in `src/control.c`, and scripted lifecycle helpers in `scripts/nook-lifecycle.ps1`. Verify both shortcuts and lifecycle actions when changing installation or process management. Update the README when the user-facing workflow changes.
- Run `./scripts/verify.ps1` for the native, Elixir, and running endpoint checks. Use `-Browser` on an unlocked desktop with the tray and release running to verify the live UI, including clearing its in-memory event buffer.

- Keep the opt-in Jarvis activity stream separate from the diagnostics capture
  and legacy provider push. Its contract is `protocol/jarvis-activity-v1.md`.
  Never send raw input, titles, paths, clipboard, screenshots or audio through
  this v1 stream. Native consent begins disarmed and is revoked independently.
  Keep model selection local and explicitly configured; no cloud fallback.

- Keep the installed private profile's J2 review presentation separate from J1
  and activity v1. Run both portable wire fixtures via `scripts/verify.ps1`;
  preserve the signed Release workflow in README.md. Never enable structured
  reviews without qualifying the exact installed local model.

## Signed Windows release builds

- On this workstation, Smart App Control is Off. The separate App Control for
  Business (WDAC) policy `PersonalAppControl` enforces user-mode code integrity
  with Intelligent Security Graph reputation and an allow rule for
  `CN=Personal Development Signing`. Use the normal development account
  without elevation. Routine builds require no policy changes.
- Run `./build.ps1` from the repository root. It produces the optimized native
  release at `out/menu-nook.exe` and runs `scripts/sign.ps1` after linking when
  signing is configured. `MENU_NOOK_SIGN_THUMBPRINT` takes precedence over
  `certificate_thumbprint` in
  `%USERPROFILE%/.config/menu-nook/development-signing.json`. Configure one
  before building a signed release. The certificate and its non-exportable
  private key live in `Cert:\CurrentUser\My` under the development account.
- Before installing, confirm the build reported successful signing for
  `out/menu-nook.exe`. The signing helper verifies the configured signer and
  accepts Authenticode `Valid` or the specific untrusted-root result expected
  for this WDAC-trusted signer. Keep the certificate out of Trusted Root and
  preserve vendor signatures on dependencies such as Erlang.
- Run `./scripts/install.ps1 -Start` to update and launch the native tray.
  The installer copies the signed executable to
  `%LOCALAPPDATA%/Programs/Menu Nook/menu-nook.exe`, verifies its SHA-256 hash
  against the build and preserves the existing tray configuration. Signature
  verification happens at build time. Add `-Demo` when enrolling the packaged
  Desktop Lab provider as described above.
- For a policy block, check `CiTool.exe -lp` and the
  `Microsoft-Windows-CodeIntegrity/Operational` log for the exact file and
  policy. Workstation runbooks are in `../docs/20261205/windows_app_control/`
  relative to this repository.
