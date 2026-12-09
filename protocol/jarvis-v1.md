# Jarvis private native profile v1

This is independent of `menu-nook-capture`, `menu-nook-clipboard`, provider-v1
and the public diagnostics LiveView. The single owner-scoped local pipe is
`\\.\pipe\menu-nook-jarvis-v1` (message mode, remote rejection, first-instance
flag, one connection at a time). Same Windows user and local SYSTEM are trusted;
this is not protection against a malicious same-user process or administrator.
The installed owner-only profile is `%LOCALAPPDATA%\Menu Nook\Jarvis`.

Desktop Lab rotates a 64-hex-character random credential in `wire.key` on each
activity-adapter launch. The tray reads it only from the validated local private
profile, and both roles authenticate with HMAC-SHA256 over the exact ASCII body
using those 64 ASCII bytes as the key. No credential is sent in the wire body,
URL, provider request, `tray.ini`, log or prompt. The native helper is a bounded
stdio bridge to the pipe, not a server or a second BEAM. The helper has only
fixed private-profile check, checkout check, config and read-only scan modes.

```text
J1 H host_session request_seq native_boot_or_- reminder_id_or_- mac\n
J1 N host_session request_seq boot revision state engaged paused pair_or_- pair_ms accepted_or_- mac\n
```

A single space separates fields; the MAC is lower-case hex over everything
before the space that precedes it. Frame cap 512 bytes. Host session and native
boot: 32 lower-case hex characters. Host request sequence is strictly increasing
with the launch credential; no arbitrary argument or extra field. Native
revision increases on real coarse state changes; heartbeats can repeat the
revision. States: `active`, `idle`, `locked`, `unknown`; engagement is `0`/`1`,
true only when active. Native pause stops sampling, discards queued intent,
rotates boot; resume rotates boot and samples current state.
A request with a stale boot can discover the current boot but cannot admit a
reminder. The host rejects stale challenge/role/version/revision, invalidates the
canonical generation on loss/gap and uses a fresh `Jarvis.Host.Activity.seed/5`.
The UI pin is not transmitted by native activity. On transport loss, the host
pauses portable work; after a fresh authenticated unpaused snapshot it may
resume unless the user explicitly paused the host. No queue of native samples.

The former pairing fields are reserved and the native sender emits `- 0`.
The tray opens the loopback console directly. Browser sessions still expire
after 30 minutes and bind previews to exact approvals.
The console uses ordinary POST forms, same-origin and separate CSRF token;
private data is escaped and never uses a LiveView reconnect or provider action.

The response's accepted ID means the native generic presentation intent was
admitted or already deduplicated, **not that Windows displayed a balloon**.
The tray has a bounded in-memory 2,048-ID dedup set and one queued intent. The
host acknowledges only `delivered_to_host` after a matching authenticated
response. The actual native UI requests generic Shell notification text and
opens the fixed route on click. There is no reliable correlated display receipt
on the shared legacy tray icon yet. If tray and host both die between native
admission and durable host acknowledgment, an at-least-once retry can display
again; detail remains in the durable private inbox. Never manufacture `displayed`.

The raw diagnostics feature is still opt-in at the provider and independent of
this wire. Opening the console from the tray or balloon deliberately pause the legacy raw input
producer before private typing. Do not manually resume raw capture until the
private browser session is ended; complete separation during deliberate raw
capture reenablement is a pending platform/privacy gate. Clipboard preview and
provider-v1 contracts are unchanged.

## Qualification status

Source implementation candidate, not a qualified Windows protocol. Run native
`/W4 /WX` build, real named pipe authentication, pause while BEAM is stalled,
restart, actual shell notification and replay tests on the Windows host.
Explicit-offset civil time is supported; named timezone/DST validation is not.
See Desktop Lab README and the 00120 acceptance packet for exact commands.


## J3 — scoped work observation (V1-D001 candidate)

The installed host uses J3 only for an explicit private-profile `work_grant`
with `project_id`, `application`, `resource`, `retain: true`, and
`local_inference: true`. Both existing native consent and the exact qualified
local background model must be enabled for the pinned project. No grant means
J1. J1 and J2 retain their existing grammars.

```
J3 H <session> <sequence> <boot-or-> <reminder-or-> <approved-alias> <hmac>

J3 N <session> <sequence> <boot> <revision> <state> <engaged> <paused> - 0 <accepted-or-> <alias-or-> <hmac>

```

The requested alias is exactly `code`, `notepad` or `devenv`. The native
response returns that alias only on an active engaged, armed matching boot
and a matching foreground executable basename; otherwise `-`. No title,
PID, other app identity, input content or path travels on the pipe. Foreground
identity is sampled, not continuous, and basename matching is not executable
attestation or editor-document focus. Native revision remains the coarse
consent/activity revision; the host separately compares the app sample.

The host schedules one bounded worker no more often than every ten seconds
while the exact grant and native binding are active. The native helper
`--jarvis-work-read <enrolled-root> <relative-resource>` opens a single ordinary
non-reparse, non-hardlinked local file, with a bounded 2048-byte read; the host
checks the exact registry/grant, text/extension limits and nearby verified
Git status, and compares reads around the scan. No generated command or path,
filesystem indexing, or raw diagnostics capture. Results require a subsequent
valid native poll on the same grant and binding. Jarvis accepts a typed
`work_sample` only on a contiguous authorized source with matching app.
The SHA-256 content revision detects edits even if Git counts do not change.
Only material samples are retained; the model receives bounded original
records and optionally prior qualified commentary. A successful model result
requires a subsequent admitted source observation before durable acceptance.
Revocation is effective at the trusted host/runtime boundary as observed by
the authenticated polls; native pause disarms independently. Historical data
is retained until explicit project history deletion. No claim of continuous
focus, atomic file+Git snapshot, or proof that the user made the change.

## Checkout-scoped changed-file observation (V1-D002)

The ordinary J1 consent/activity binding suffices for project-content work.
The private project's explicit changed-file permission is persisted in its
existing registry. Existing exact J3 grants are not broadened; a project
permission decision overrides that legacy grant. No application identity is
invented for checkout evidence. The host discovers paths from fixed Git
porcelain-v2 status, then rotates over the safe changed candidates. It uses
`--jarvis-work-status` to enumerate untracked files and
`--jarvis-work-diff <git> <root> <relative>` for literal-path tracked diffs
relative to HEAD. The diff has no external diff, text conversion, pager,
renames, or submodule expansion; the native helper validates and holds an
ordinary, single-linked target handle. `--jarvis-work-excerpt <root> <relative>`
reads ordinary local text with the existing 262144-byte process-output budget.
No model-supplied path or command is accepted. Path and text filters are
conservative defense in depth, not proof of non-sensitive content.

The resulting evidence records distinguish a Git diff, a file excerpt, or
metadata-only status, with nullable application identity, a full acquisition
SHA-256, completeness and a bounded excerpt. Four candidates per worker cycle
are a rotating scheduling budget, not a fixed file grant. The ordinary status
counts keep their previous semantics. A verified status-only observation also
updates the world model for a clean checkout or withheld content. Status and
new material work samples are admitted as one contiguous generation-bound
batch after a fresh native poll. Unchanged content does not schedule duplicate
interpretations; separate resources retain separate attention identities.


### V1-D002 checkout permission

The existing private console persists explicit changed-file permission per
enrolled checkout in the local registry. No application or filename is
selected during deployment. Existing exact-file grants are not expanded.
While the checkout is pinned, native activity is armed and qualified local
automatic cognition is enabled, Git status discovers changed resources,
and eligible literal paths are sampled in rotating batches. A separate
project_status observation carries repository counts even when no resource
content is available. The model cannot choose paths or execute commands.
External diff, text conversion, lazy fetch and network Git protocols are
disabled. Native file handles reject reparse points and hardlinks. Original
acquisitions are bounded at 256 KiB; retained checkout excerpts at 4 KiB.
Partial excerpts preserve a separate original digest. A null application
means identity was not measured, and metadata is not file content. A fresh
authorized native poll is required before admitting acquired evidence.
Revocation disconnects the old generation and cancels pending work.


### V1-D003 native Git completion and failure reporting

For Git helper commands, success requires both complete stdout EOF and a
successful child exit within the existing deadline and output budget. A pipe
can close before the process signals; child exit alone is not EOF. The helper
returns no output on failure. Fixed non-content exit classes 10–20 distinguish
invalid root/target, command limit, pipe setup, child startup/job admission,
timeout, pipe read, output limit, child failure and output write. The bridge
reports the failed discovery stage and class without including Git stderr,
paths or source text. Partial resource results explicitly identify failed
reads; a valid status observation remains usable. Permission and scope
checks still apply before acquisition and result admission.

## D027 checkout work integration

No change to the existing native observation/review wire or its permission
boundary is implied by work memory. The trusted provider's independent
checkout source submits validated manifest, backward-page, investigation and
executed-verification observations to the single Jarvis runtime under its
existing registration/generation. Fixed native Git reads select exact
revision/ancestor, index and unstaged evidence; they are not a generic command
channel. Original evidence, local answers, corrections and archive remain
private to the authorized provider; a review or desktop grant is not checkout
content authorization. Model output is never a locator or executable action.
The ordinary local web projection exposes evidence links and questions; the
existing session-free qualification report does not create an answer session.
