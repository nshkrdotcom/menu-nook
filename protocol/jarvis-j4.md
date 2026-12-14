# Private control and presentation

The matched Desktop and tray use the owner-only local message pipe
`\\.\pipe\menu-nook-jarvis-j4`. Generic diagnostics and activity-v1 are
independent. Each ASCII frame ends in one space, a lowercase HMAC-SHA256
hex digest over the preceding body and one LF. The key is the 64 ASCII bytes
of the protected wire.key. Each exchange uses a fresh 16-byte challenge.
Host, boot and challenge use 32 lowercase hex characters.
Sequence increases across both operations.
Positive decimals are canonical signed int64 values.

```
J4 H host seq boot challenge verb epoch_arg
J4 N host seq boot challenge epoch state counts recorder
J4 H host seq boot challenge card epoch state revision project review label text
J4 N host seq boot challenge epoch card revision accepted
```

The authenticated state reply includes 21 fixed-width unsigned
32-bit values, each eight lowercase hex digits, high digit first, concatenated
in this order.

```
focus_changes hook_errors uia_errors subscribed subscription_errors status_errors invocations statuses unrecognized_status wrong_process unsupported_control protected_control invalid_identity stale actions retained overflow saved save_errors live_depth retained_depth
```

The final two fields are queue depths. Other fields count since tray start
and wrap modulo 2^32. Counts are observational and confer no authority.
The card acknowledgement is unchanged.

The final `recorder` field is exactly 112 lowercase hex digits (56 bytes),
high byte first. Five uint64 values: mouse reports received, window notifications
received, excluded, committed, known lost. Four uint32 values: queued bytes,
oldest pending age in milliseconds, writer heartbeat age in milliseconds, state.
The latter is 0 waiting, 1 recording, 2 locked, 3 queue pressure, 4 storage
fault, 5 space pressure, 6 hook fault, 7 schema fault, 8 stopped. Age saturates
at uint32 maximum. Counts are per tray boot and exclude generated baselines.
The worst signed state frame is 500 bytes of the 512-byte transport limit.
No legacy state decoder is retained. Detailed progress belongs to the private
[replay database](replay.md), not J4.

Hello uses a zero boot and argument 0. Poll uses the returned boot and 0.
Only confirm_arm with the arming epoch completes the handshake. Disarm sends
the last observed epoch. States are locked, inactive, unknown, disarmed, arming, armed
and stopping. Inactive indicates a non-active Windows session. Unknown
means the desktop could not be verified. Both close the gate exactly as
locked does. Bound control to 512 bytes and presentation to 8192. Cards use
recording, pending, ready, paused or rearm. Only ready carries a project,
review digest, hex UTF-8 label or text. Empty fields use a dash. No delta
encoding. Receipt indicates acceptance only. Stop clears the card locally.

The tray and provider start together. On the first poll with an unlocked
desktop the tray advances the epoch and requests recording. The host
confirms after preparing the journal. Lock and lost contact revoke that
epoch. The next healthy connection repeats the handshake automatically.
During maintenance the host sends disarm instead of poll.

Open Jarvis goes directly to the loopback console. Local GET requests share
a form session tied to the current desktop binding. It ends on lock,
disconnect or epoch change. POST requires same-origin and a fresh form.
The counters carry no individual activity, notifications or source content.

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
