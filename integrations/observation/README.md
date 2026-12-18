# Upstream workstation integrations

Pinned dependencies (version and archive digests in `upstream.ps1`): Watchexec 2.8.0,
OpenTelemetry Collector Contrib 0.167.0, Tetragon 1.8.0. Sysmon is Microsoft-signed.

- Windows and WSL filesystem notifications: upstream Watchexec, read by one
  enrolled OTP source worker. No inventory scanner, Rust probe, Python service,
  Git polling, or guest spool. Notifications are bounded, best-effort while the
  Windows provider runs; gap records mark restarts and local overflow.
- Process events: Sysmon and Windows audit plus scoped Tetragon export. The
  existing protected OpenTelemetry queue sends batches of at most 16 records.
  The host validates and commits a batch before acknowledging it.
- WSL process lifecycle: one root-owned systemd service, launched by a one-shot
  shell adapter that execs Tetragon; explicit owner start/stop on maintenance.
  The previous supervisor loop is gone. Rotation bounds retained export logs.

Only the explicit privileged provisioner installs OS services or alters Windows
process termination audit policy. Do not activate until the new filter and
field-mask configuration and scope are qualified on the actual workstation.
Windows native logging can continue outside Jarvis maintenance; WSL process
collection can continue when the provider is offline. Filesystem notification
coverage does not yet survive provider shutdown. No shell profile edits.

The Windows tray control and observation readers use persistent, caller-owned
OTP ports (`packet: 4`) to the existing signed native executable. They keep
the existing named-pipe authentication, consent and read/ACK protocol; there
is no new runtime or broker. The retired Git CLI scanner entry points are
removed. Process batches with malformed individual records retain explicit
incomplete gaps rather than retrying the entire batch indefinitely.
