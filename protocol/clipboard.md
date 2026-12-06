# Clipboard capture

Windows sends a change notification when clipboard contents change. Menu Nook timestamps the notification and inspects the clipboard on a worker. The notification does not identify a paste operation.

The regular `menu-nook-capture` pipe sends a `CLIP` event. Its fields are:

| Field | Meaning |
|---|---|
| `ts`, `utc_ms` | Windows tick and UTC time when the tray observed the notification |
| `a` | Windows clipboard sequence number as a 32-bit value |
| `b` | Format flags for text (1), files (2), image (4), and other (8) |
| `c` | Complete text length in UTF-8 bytes or file count if known, or -1 |
| `f` | 0 metadata, 1 captured, 2 truncated, 3 unavailable, 4 superseded |

Metadata-only capture checks available formats without opening the clipboard or requesting contents. A newer notification may supersede a pending sample. Clipboard lock contention or unreadable data can produce an unavailable result.

## Opt-in preview

Set `clipboard_content=1` in the installed `tray.ini` under `[capture]` and restart the tray. This creates `\\.\pipe\menu-nook-clipboard`. Any process running under the pipe owner's Windows account can read from it. Remote clients are rejected. Leave it disabled if other same-user apps should have no access to this preview.

Open the pipe for reading, read one newline-delimited JSON object, and close the connection. The listener serves one client at a time. Reads return the latest available clipboard sequence. The object has `type: "clipboard_snapshot"`, `sequence`, `utc_ms`, `truncated`, and either `text` or `paths`. If no current preview exists, the response has `type: "clipboard_snapshot"` and `status: "unavailable"`.

A preview contains at most 2 KiB of UTF-8 and up to ten complete Unicode file paths. For a clipboard with both files and text, files take priority. Images and other formats stay metadata-only. The tray retains one preview in memory and clears it on a newer notification, capture pause, or the native tray's **Clear buffer** action. Dashboard **Clear buffer** clears the dashboard event store.
