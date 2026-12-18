# Desktop provider

An independently running Elixir/OTP reference provider, with an optional
paired private Jarvis application. The generic build contains no Jarvis code.
The paired build supervises upstream collection and serves the private owner
console; it does not require an active tray or native acquisition heartbeat.

Use `scripts/build-desktop.ps1` and `scripts/install.ps1 -Demo -Start` from the
repository root. `-Test` runs the default isolated ExUnit suite. The native
profile-security utility belongs to the paired release, not the tray.
See the [root README](../../README.md) for collection and provisioning.
