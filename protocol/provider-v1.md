# Nook provider v1 (local developer profile)

Nook is an HTTP client. A configured provider serves HTTP/1.1 on IPv4 loopback. This
profile is intended for cooperating local test apps and non-sensitive actions.
Enrollment uses a port, expected instance ID, and separately generated bearer
credential of 32 to 63 letters, digits, dots, underscores or hyphens. The
credential is stored in local tray.ini for the demo. CORS, proxies, redirects,
remote hosts and implicit enrollment are outside this profile. Production use
with sensitive operations requires authenticated TLS and separate credential storage.

HTTP routes use JSON. Names identifying instances, boots and actions use the same
ASCII character set, with lengths 1 to 63. Typed fields are required. Text is
UTF-8 and menu display is plain text. Nook reads at most 16 KiB per response,
supports up to 8 providers and 12 actions per provider, and issues one request
at a time on its integration worker.

## GET /nook/v1/views

```json
{"version":1,"instance":"desktop-example","boot":"random-per-adapter-start","status":"Ready","actions":[{"id":"counter.increment","label":"Increment"}]}
```

An action can declare `"context":"desktop"`. Nook exposes it only for a provider
whose enrollment explicitly enables desktop context. Use `desktop.snapshot` for
the optional Ctrl+Alt+N binding. The UI caches the last complete response in
memory and retains a stable menu mapping until the menu closes.

A provider may include an integer `dashboard_port` from 1 to 65535. Nook
uses it to offer **Open LiveView Dashboard...** in that provider's submenu.
The menu opens `http://127.0.0.1:<dashboard_port>/` in the default browser.

## POST /nook/v1/actions

```json
{"boot":"random-per-adapter-start","action":"counter.increment","request_id":"correlation-id","desktop":null}
```

Desktop context is an object with integer fields `x`, `y`, `window_width`,
`window_height`, `monitor_width`, and `monitor_height`. Capture happens when
the user opens an enabled menu or presses the bound hotkey. The snapshot is
sent only to the provider selected by that action. No passive input history,
text, or window titles are collected.

A successful response is HTTP 200 with `{"ok":true,"request_id":"correlation-id"}`.
401 means the credential was rejected, 409 means the action no longer applies
or the provider declined it, and 400 means malformed or unavailable input.
A failure to confirm a request never triggers replay. Boot ID detects adapter
replacement. Snapshot display changes alone do not invalidate a registered
action, and the provider rechecks its current capabilities before invocation.
