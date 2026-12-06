#include "clipboard.h"
#include "capture.h"
#include <shlobj.h>
#include <strsafe.h>
#include <string.h>

enum { PREVIEW_BYTES = 2048, PREVIEW_PATHS = 10 };

typedef struct {
    DWORD sequence;
    uint64_t generation;
    uint64_t tick;
    uint64_t utc;
} Change;

typedef struct {
    Change change;
    int32_t formats;
    int32_t count;
    uint16_t status;
    BOOL files;
    UINT items;
    char text[PREVIEW_BYTES + PREVIEW_PATHS];
} Preview;

static SRWLOCK gate = SRWLOCK_INIT;
static HANDLE wake, stop, thread;
static BOOL content;
static UINT png_format;
static uint64_t generation;
static Change pending;
static Change active;
static Preview latest;

static uint64_t wall_time(void)
{
    FILETIME time;
    GetSystemTimePreciseAsFileTime(&time);
    ULARGE_INTEGER ticks = {.LowPart = time.dwLowDateTime, .HighPart = time.dwHighDateTime};
    return (ticks.QuadPart - 116444736000000000ULL) / 10000ULL;
}

static void report(const Change *change, uint16_t status, int32_t formats, int32_t count)
{
    capture_record_clipboard(change->sequence, status, formats, count, change->tick, change->utc);
}

// Examine at most one extra UTF-16 unit beyond the preview. Convert the accepted
// prefix in one call, without splitting a surrogate pair or a UTF-8 character.
static int text_prefix(const WCHAR *text, size_t units, char *output, int limit, BOOL *complete)
{
    size_t used = 0;
    int bytes = 0;
    *complete = FALSE;
    while (used < units) {
        WCHAR first = text[used];
        if (!first) {
            *complete = TRUE;
            break;
        }
        size_t width = 1;
        int required = first < 0x80 ? 1 : first < 0x800 ? 2 : 3;
        if (first >= 0xd800 && first <= 0xdbff) {
            if (used + 1 >= units || text[used + 1] < 0xdc00 || text[used + 1] > 0xdfff)
                return -1;
            width = 2;
            required = 4;
        } else if (first >= 0xdc00 && first <= 0xdfff) {
            return -1;
        }
        if (required > limit - bytes)
            break;
        bytes += required;
        used += width;
    }
    if (used && WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text, (int)used,
            output, limit, NULL, NULL) != bytes)
        return -1;
    output[bytes] = '\0';
    return bytes;
}

static void read_text(Preview *preview, const WCHAR *text, size_t units)
{
    BOOL complete;
    int bytes = text_prefix(text, units, preview->text, PREVIEW_BYTES, &complete);
    if (bytes < 0)
        return;
    preview->items = 1;
    preview->status = complete ? CLIP_CAPTURED : CLIP_TRUNCATED;
    preview->count = complete ? bytes : -1;
}

static void read_files(Preview *preview, const BYTE *data, size_t length)
{
    if (length < sizeof(DROPFILES))
        return;
    DROPFILES header;
    memcpy(&header, data, sizeof(header));
    if (!header.fWide || header.pFiles < sizeof(header) || header.pFiles >= length ||
        header.pFiles % sizeof(WCHAR))
        return;

    const WCHAR *path = (const WCHAR *)(data + header.pFiles);
    size_t remaining = (length - header.pFiles) / sizeof(WCHAR);
    int bytes = PREVIEW_BYTES;
    char *output = preview->text;
    preview->files = TRUE;
    while (remaining && preview->items < PREVIEW_PATHS && *path) {
        BOOL complete;
        int used = text_prefix(path, remaining, output, bytes, &complete);
        if (used < 0)
            return;
        if (!complete)
            break; // A partial path is never returned as a real file.
        output += used + 1;
        bytes -= used;
        size_t units = wcslen(path) + 1; // Already bounded and validated by text_prefix.
        path += units;
        remaining -= units;
        preview->items++;
    }
    BOOL complete = remaining && !*path;
    preview->status = complete ? CLIP_CAPTURED : CLIP_TRUNCATED;
    preview->count = complete ? (int32_t)preview->items : -1;
}

static void inspect(Preview *preview)
{
    if (GetClipboardSequenceNumber() != preview->change.sequence) {
        preview->status = CLIP_SUPERSEDED;
        return;
    }

    if (IsClipboardFormatAvailable(CF_UNICODETEXT))
        preview->formats |= CLIP_FORMAT_TEXT;
    if (IsClipboardFormatAvailable(CF_HDROP))
        preview->formats |= CLIP_FORMAT_FILES;
    if (IsClipboardFormatAvailable(CF_BITMAP) || IsClipboardFormatAvailable(CF_DIB) ||
        IsClipboardFormatAvailable(CF_DIBV5) || (png_format && IsClipboardFormatAvailable(png_format)))
        preview->formats |= CLIP_FORMAT_IMAGE;
    if (!preview->formats && CountClipboardFormats() > 0)
        preview->formats |= CLIP_FORMAT_OTHER;

    UINT format = 0;
    if (content) {
        if (preview->formats & CLIP_FORMAT_FILES)
            format = CF_HDROP;
        else if (preview->formats & CLIP_FORMAT_TEXT)
            format = CF_UNICODETEXT;
    }
    if (format) {
        if (!OpenClipboard(NULL)) {
            if (WaitForSingleObject(stop, 20) != WAIT_TIMEOUT || !OpenClipboard(NULL))
                return;
        }
        if (GetClipboardSequenceNumber() != preview->change.sequence) {
            preview->status = CLIP_SUPERSEDED;
            CloseClipboard();
            return;
        }
        HANDLE data = GetClipboardData(format);
        const void *memory = data ? GlobalLock(data) : NULL;
        if (memory) {
            size_t length = GlobalSize(data);
            if (format == CF_HDROP)
                read_files(preview, memory, length);
            else
                read_text(preview, memory, length / sizeof(WCHAR));
            GlobalUnlock(data);
        }
        // Windows can advance this sequence when an owner renders the requested data.
        preview->change.sequence = GetClipboardSequenceNumber();
        CloseClipboard();
    } else {
        preview->status = CLIP_METADATA;
    }
}

static DWORD WINAPI clipboard_worker(void *unused)
{
    (void)unused;
    HANDLE waits[] = {stop, wake};
    while (WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
        AcquireSRWLockExclusive(&gate);
        Preview preview = {.change = pending, .count = -1, .status = CLIP_UNAVAILABLE};
        pending = (Change){0};
        active = preview.change;
        ReleaseSRWLockExclusive(&gate);
        if (!preview.change.generation)
            continue;

        inspect(&preview);
        AcquireSRWLockExclusive(&gate);
        if (preview.change.generation == active.generation) {
            if (preview.change.sequence != GetClipboardSequenceNumber())
                preview.status = CLIP_SUPERSEDED;
            if (content && (preview.status == CLIP_CAPTURED || preview.status == CLIP_TRUNCATED))
                latest = preview;
            report(&preview.change, preview.status, preview.formats, preview.count);
            active = (Change){0};
        }
        ReleaseSRWLockExclusive(&gate);
        SecureZeroMemory(&preview, sizeof(preview));
    }
    return 0;
}

void clipboard_start(const WCHAR *ini)
{
    content = GetPrivateProfileIntW(L"capture", L"clipboard_content", 0, ini) == 1;
    png_format = RegisterClipboardFormatW(L"PNG");
    wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (wake && stop)
        thread = CreateThread(NULL, 0, clipboard_worker, NULL, 0, NULL);
    if (!thread)
        clipboard_stop();
}

void clipboard_queue(void)
{
    if (!thread)
        return;
    Change change = {.sequence = GetClipboardSequenceNumber(), .tick = GetTickCount64(), .utc = wall_time()};
    AcquireSRWLockExclusive(&gate);
    change.generation = ++generation;
    if (pending.generation)
        report(&pending, CLIP_SUPERSEDED, 0, -1);
    if (active.generation) {
        report(&active, CLIP_SUPERSEDED, 0, -1);
        active = (Change){0};
    }
    pending = change;
    SecureZeroMemory(&latest, sizeof(latest));
    ReleaseSRWLockExclusive(&gate);
    SetEvent(wake);
}

void clipboard_reset(void)
{
    AcquireSRWLockExclusive(&gate);
    generation++;
    pending = (Change){0};
    active = (Change){0};
    SecureZeroMemory(&latest, sizeof(latest));
    ReleaseSRWLockExclusive(&gate);
}

void clipboard_stop(void)
{
    clipboard_reset();
    if (stop)
        SetEvent(stop);
    // Delayed rendering can be blocked inside the owner. Keep its handles alive
    // until the process exits instead of delaying tray shutdown on that owner.
    if (thread && WaitForSingleObject(thread, 100) != WAIT_OBJECT_0)
        return;
    if (thread)
        CloseHandle(thread);
    if (stop)
        CloseHandle(stop);
    if (wake)
        CloseHandle(wake);
    thread = stop = wake = NULL;
}

BOOL clipboard_content_enabled(void)
{
    return content && thread != NULL;
}

static char *quote(char *out, const unsigned char *text)
{
    static const char hex[] = "0123456789abcdef";
    *out++ = '"';
    for (; *text; ++text) {
        if (*text == '"' || *text == '\\') {
            *out++ = '\\';
            *out++ = (char)*text;
        } else if (*text < 32) {
            memcpy(out, "\\u00", 4);
            out += 4;
            *out++ = hex[*text >> 4];
            *out++ = hex[*text & 15];
        } else {
            *out++ = (char)*text;
        }
    }
    *out++ = '"';
    return out;
}

size_t clipboard_snapshot_json(char *buffer, size_t capacity)
{
    if (capacity < CLIP_FRAME_MAX)
        return 0;
    AcquireSRWLockShared(&gate);
    // Clear/stale samples cannot be retrieved even before the next WM_CLIPBOARDUPDATE runs.
    if (!latest.change.generation || latest.change.sequence != GetClipboardSequenceNumber()) {
        ReleaseSRWLockShared(&gate);
        const char empty[] = "{\"type\":\"clipboard_snapshot\",\"status\":\"unavailable\"}\n";
        memcpy(buffer, empty, sizeof(empty));
        return sizeof(empty) - 1;
    }
    int prefix = sprintf_s(buffer, capacity,
        "{\"type\":\"clipboard_snapshot\",\"sequence\":%lu,\"utc_ms\":%llu,\"truncated\":%s,\"%s\":",
        latest.change.sequence, (unsigned long long)latest.change.utc,
        latest.status == CLIP_TRUNCATED ? "true" : "false", latest.files ? "paths" : "text");
    char *out = buffer + prefix;
    if (latest.files) {
        *out++ = '[';
        const char *path = latest.text;
        for (UINT i = 0; i < latest.items; ++i) {
            if (i)
                *out++ = ',';
            out = quote(out, (const unsigned char *)path);
            path += strlen(path) + 1;
        }
        *out++ = ']';
    } else {
        out = quote(out, (const unsigned char *)latest.text);
    }
    *out++ = '}';
    *out++ = '\n';
    ReleaseSRWLockShared(&gate);
    return (size_t)(out - buffer);
}
