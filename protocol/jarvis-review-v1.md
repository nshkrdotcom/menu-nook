# Installed private profile review presentation v1 (J2)

J2 is a separate native/host presentation message over the existing owner-only
named pipe; J1 and the legacy activity-v1 WebSocket retain their exact grammar.
Use the existing private wire key, HMAC-SHA256, lowercase hexadecimal MAC, host
session and monotonically increasing sequence, current native boot, one LF.
The request body before its MAC is:

```text
J2 H <host> <seq> <boot> <state> <revision> <project> <review-revision> <label> <text>
```

Host and boot are 32 lowercase hex characters; revisions are 64 lowercase hex
characters. Project is a bounded opaque identifier or `-`. Review revision is
`-` or the portable current card digest. Label and text are lowercase hex of
UTF-8, or `-` for empty. Label is at most 128 bytes, text at most 3400 bytes,
frame at most 8192 bytes. Text `=` indicates unchanged presentation at the
already accepted revision. States: recording, pending, ready, paused, rearm.
Paused and rearm messages carry no review text; rearm revokes native consent.
No NUL, executable markup, or executable command interpretation. Invalid or
expired state is rejected; cards are volatile, cleared on consent loss and
expire without refresh. The native UI validates UTF-8 before display.

```text
J2 N <host> <seq> <boot> <revision> accepted
```

The response is signed over the exact body. A successful ACK means native
admission of a projection, not display, human reading, or effect approval.
The host checks the exact expected response, and sends full content on cache
miss or changed revision. HMAC does not establish process identity against
other processes running as the same trusted user. Never log card text or keys.

Copy is explicit local clipboard use; Dismiss suppresses the current ready
indicator until a new revision. Save opens the private console carrying only
opaque project and revision IDs. Edit and confirm use ordinary same-origin,
CSRF-bound forms; the runtime rechecks the live source and card revision and
binds the exact text. No J2 frame can authorize an effect. The console owns
history, evidence, session deletion, and preferences. The pre-existing reminder
inbox is separate; no automatic reminder or daily review is added here.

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
