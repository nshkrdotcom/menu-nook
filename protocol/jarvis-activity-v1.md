# Jarvis activity v1 (opt-in, local)

Separate from provider-v1 push and the existing diagnostics capture pipe.
A single existing Desktop Lab release hosts Jarvis; no second BEAM or cloud
route. Configure `jarvis_activity=1` on the enrolled Desktop Lab provider INI
section. The native client starts a separate WebSocket, but starts disarmed.
The user must choose **Start Jarvis activity (pinned project)** in the tray.
The menu status names the configured opaque project; it is not inferred from
foreground windows. The tooltip says Jarvis activity ON while armed.

Transport: IPv4 loopback, existing provider bearer credential, no redirects,
cookies or Origin; `GET /nook/v1/jarvis/stream`. A single socket owner may bind.
The existing bearer credential is not a proof of native process identity or an
OS isolation boundary. Restrict the INI, profile, DB and logs to the user;
verify native Windows ACL and peer threat model before broader deployment.

## Exact message shapes

Server sends one outstanding poll, with sequence starting at one and a fresh
32-character random lowercase hex challenge per poll:

```json
{"type":"jarvis.poll","version":1,"sequence":1,"challenge":"0123456789abcdef0123456789abcdef"}
```

Native responds with the same sequence and challenge:

```json
{"type":"jarvis.sample","version":1,"sequence":1,"challenge":"0123456789abcdef0123456789abcdef","epoch":1,"state":"active"}
```

`epoch` is a native consent counter (0..2147483647). `state` is `active`, `idle`,
`paused`, or `unknown`. Active means the user deliberately pinned the configured
project and the OS reports recent interactive input (<30s). It is not proof of
actual foreground project, file identity, work done or intent. No keystrokes,
mouse coordinates, clipboard, titles, screenshots or path content are sent.
The local native gate disarms on lock/disconnect/suspend, unknown input desktop,
transport close, 10s without acknowledgment, or deliberate stop. WTS and watchdog
setup must succeed to expose the new control. Reconnect does not re-arm.

The runtime maps the sample into three canonical observations with its own
generation and sequence; an epoch change closes the previous binding. It returns
one acknowledgment before the next 3s poll (5s reply deadline):

```json
{"type":"jarvis.ack","version":1,"sequence":1,"state":"idle","brief":"ready","job":"brief-example","commentary":"A local, unverified commentary preview."}
```

`brief` is none/pending/ready/failed/stale/uncertain/cancelled/deleted; job and
commentary are empty strings when absent. A nonempty commentary is only returned
with ready + a job ID + active/idle, and is limited to 512 Unicode codepoints.
Native only retains the preview in memory while armed and in the same consent
epoch. The user explicitly reads it through the tray menu. No native effect or
display receipt is implied. An already generated in-flight sample can arrive
after the native pause; next sample closes the runtime binding, or the source
TTL expires after 15s. Pending local cognitive work is cancelled on host release;
provider termination is not proven. There is no replay or cloud fallback.

Bad version/sequence/challenge/shape/state, unsolicited frame, oversize input or
timeout closes the channel. The server accepts up to 512 bytes of sample JSON;
provider WebSocket frame/message cap is 65,536 bytes for compatibility. Native
wire parser limits inbound JSON to 8191 bytes. Legacy stream stays independent.

## Local model and records

`NOOK_JARVIS_PROJECT` is a single deliberate opaque project ID at launch.
`NOOK_JARVIS_OLLAMA_MODELS` is an ordered comma-separated list of reviewed tags
(`qwen3:8b`, `qwen3:14b`, `qwen3-vl:8b-instruct`). The existing singular setting
is a fallback. First configured route is selected by default; tray actions select
another route when no briefing is pending. A change clears the displayed preview.
These are operator-configured candidates, not discovered installed models.
Actual provider/model availability is only established by local completion.
Use only local Ollama at 127.0.0.1:11434, cloud features disabled and verified.

`NOOK_JARVIS_AUTO_BRIEF=1` uses the existing activity poll to admit a single
session review after at least five minutes of observed active time and three
minutes of continuous idle. Nearby intervals are grouped. Manual review uses a
current cutoff. Jarvis owns durable scope-based deduplication, one active job
and one coalescing pending slot. The existing v1 preview and ack shape is
unchanged. Activity-only deterministic evidence works without a model. The
structured route is disabled until an operator qualifies one actual model.
Cancelled, uncertain and skipped jobs are not replayed. Generated text and
optional notes are volatile. No model tools or automatic effects.

`GET /nook/v1/jarvis/status` is an authenticated local, no-store inspection API,
not an unauthenticated browser console. It returns the selected model, current
state, job, optional truncated commentary and its evidence/route, and at most 12
closed episodes. Never publish the bearer token or private status output.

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
