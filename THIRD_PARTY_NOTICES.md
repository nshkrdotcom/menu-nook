# Vendored native dependencies

- yyjson 0.13.0, files copied from the upstream release tag.
  https://github.com/ibireme/yyjson/tree/0.13.0
  The upstream MIT license is in vendor/yyjson/LICENSE.
  Built with JSON writing and utilities disabled and a bounded parser depth.
- WinHTTP is provided by Windows.
- The example's OTP dependencies are locked in examples/desktop/mix.lock.

## Separately provisioned workstation integrations

The archive versions and hashes are pinned in `integrations/observation/upstream.ps1`.
The existing binaries and their upstream notices are retained; no new dependency
is added by the current source changes. Source-tag license references:

- Watchexec 2.8.0: [Apache-2.0](https://github.com/watchexec/watchexec/blob/v2.8.0/LICENSE).
- OpenTelemetry Collector Contrib 0.167.0: [Apache-2.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/LICENSE).
- Tetragon 1.8.0: [top-level Apache-2.0](https://github.com/cilium/tetragon/blob/v1.8.0/LICENSE). Component-specific notices (including BPF components) still apply.
- Sysmon: [Microsoft Sysinternals terms](https://learn.microsoft.com/en-us/sysinternals/license-terms), not an open-source license.
- libsystemd: supplied by the guest operating system; the native reader links to its public library API.

This is a source-level inventory, not an audit of all notices or transitive
licenses in the installed binary archives. Scope and retention configuration
are described in `integrations/observation/README.md`.
