# Desktop provider

An independently running Elixir/OTP reference provider, with an optional
paired private Jarvis application. The generic build contains no Jarvis code.
The paired build supervises upstream collection and serves the private owner
console; the advertised dashboard root redirects directly to that console. The
generic target retains its ordinary dashboard and has no private modules or
stylesheet in its staged source. Neither target requires an active tray.

Use `scripts/build-desktop.ps1` and `scripts/install.ps1 -Demo -Start` from the
repository root. `-Test` runs the default isolated ExUnit suite. The native
profile-security utility belongs to the paired release, not the tray.
See the [root README](../../README.md) for collection and provisioning.

Structured model selection is owner intent, not proof of live provider availability; existing digest and execution checks remain mandatory.
