#include "capture_pipe.h"
#include "capture.h"
#include "clipboard.h"
#include <sddl.h>
#include <stdio.h>
#include <string.h>

#ifndef CAPTURE_PIPE_NAME
#define CAPTURE_PIPE_NAME L"\\\\.\\pipe\\menu-nook-capture"
#endif
#define CAPTURE_PIPE_BUF_SIZE 32768
#ifndef CLIPBOARD_PIPE_NAME
#define CLIPBOARD_PIPE_NAME L"\\\\.\\pipe\\menu-nook-clipboard"
#endif
#define CAPTURE_MASK_ALL (CAPTURE_MASK_KEYS | CAPTURE_MASK_MOUSE | CAPTURE_MASK_WINDOWS | CAPTURE_MASK_SYSTEM)
#define CAPTURE_FRAME_PREFIX "{\"bytes\":\"00000\","

typedef struct {
    HANDLE pipe;
    HANDLE wake;
    HANDLE thread;
    BOOL clipboard;
} PipeSlot;

static PipeSlot g_slots[CAPTURE_MAX_CLIENTS];
static PipeSlot g_clipboard_slot;
static HANDLE g_pipe_stop;
static char g_source[64];

static BOOL build_owner_only_sa(SECURITY_ATTRIBUTES *sa, PSECURITY_DESCRIPTOR *out_sd)
{
    ZeroMemory(sa, sizeof(*sa));
    *out_sd = NULL;

    /* Owner-only (current user SID) full access; everyone else denied. */
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"D:(A;;GA;;;OW)", SDDL_REVISION_1, out_sd, NULL)) {
        return FALSE;
    }
    sa->nLength = sizeof(*sa);
    sa->lpSecurityDescriptor = *out_sd;
    sa->bInheritHandle = FALSE;
    return TRUE;
}

static void cancel_io(HANDLE pipe, OVERLAPPED *operation)
{
    DWORD transferred;
    CancelIoEx(pipe, operation);
    GetOverlappedResult(pipe, operation, &transferred, TRUE);
}

static BOOL write_batch(HANDLE pipe, const char *data, DWORD len, HANDLE peer_closed, HANDLE write_done)
{
    OVERLAPPED operation = {.hEvent = write_done};
    DWORD written = 0;
    ResetEvent(write_done);
    if (WriteFile(pipe, data, len, &written, &operation))
        return written == len;
    if (GetLastError() != ERROR_IO_PENDING)
        return FALSE;

    HANDLE waits[] = {g_pipe_stop, peer_closed, write_done};
    if (WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, 2000) == WAIT_OBJECT_0 + 2)
        return GetOverlappedResult(pipe, &operation, &written, FALSE) && written == len;

    cancel_io(pipe, &operation);
    return FALSE;
}

static BOOL write_frame(HANDLE pipe, char *batch, size_t json_len, HANDLE peer_closed, HANDLE write_done)
{
    /* Count the bytes after the prefix, including the newline. The frame stays valid NDJSON. */
    char prefix[sizeof(CAPTURE_FRAME_PREFIX)];
    int len = _snprintf_s(prefix, sizeof(prefix), _TRUNCATE, "{\"bytes\":\"%05u\",", (unsigned)json_len);
    if (len != (int)sizeof(prefix) - 1)
        return FALSE;
    memcpy(batch, prefix, (size_t)len);
    size_t size = (size_t)len + json_len;
    batch[size - 1] = '\n';
    return write_batch(pipe, batch, (DWORD)size, peer_closed, write_done);
}

static void drain_capture(const PipeSlot *slot, HANDLE peer_closed, HANDLE write_done)
{
    HANDLE pipe = slot->pipe;
    uint64_t cursor = capture_current_seq();
    char batch[16384];
    char *json = batch + sizeof(CAPTURE_FRAME_PREFIX) - 2; /* Replace the opening brace. */
    size_t json_cap = sizeof(batch) - (size_t)(json - batch);
    int hello = _snprintf_s(json, json_cap, _TRUNCATE,
        "{\"type\":\"capture_batch\",\"source\":\"%s\",\"after_seq\":%llu,\"events\":[]}",
        g_source, (unsigned long long)cursor);
    if (hello <= 0 || !write_frame(pipe, batch, (size_t)hello, peer_closed, write_done))
        return;

    HANDLE waits[] = {g_pipe_stop, peer_closed, slot->wake};
    for (;;) {
        if (WaitForMultipleObjects(2, waits, FALSE, 0) != WAIT_TIMEOUT)
            break;
        size_t len = capture_read_batch_json(&cursor, CAPTURE_MASK_ALL, g_source, json, json_cap, 48);
        if (len) {
            if (!write_frame(pipe, batch, len, peer_closed, write_done))
                break;
        } else if (WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, INFINITE) != WAIT_OBJECT_0 + 2) {
            break;
        }
    }
}

static void serve_client(const PipeSlot *slot)
{
    HANDLE pipe = slot->pipe;
    HANDLE peer_closed = CreateEventW(NULL, TRUE, FALSE, NULL);
    HANDLE write_done = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (peer_closed && write_done) {
        /* The client only reads. A pending read wakes the writer when that client closes. */
        OVERLAPPED read_watch = {.hEvent = peer_closed};
        char unexpected;
        DWORD read_size = 0;
        if (!ReadFile(pipe, &unexpected, 1, &read_size, &read_watch) && GetLastError() == ERROR_IO_PENDING) {
            if (slot->clipboard) {
                char frame[CLIP_FRAME_MAX];
                size_t size = clipboard_snapshot_json(frame, sizeof(frame));
                if (size && write_batch(pipe, frame, (DWORD)size, peer_closed, write_done)) {
                    HANDLE waits[] = {g_pipe_stop, peer_closed};
                    WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, 2000);
                }
                SecureZeroMemory(frame, sizeof(frame));
            } else {
                drain_capture(slot, peer_closed, write_done);
            }
            cancel_io(pipe, &read_watch);
        }
    }
    if (write_done)
        CloseHandle(write_done);
    if (peer_closed)
        CloseHandle(peer_closed);
}

static BOOL connect_client(HANDLE pipe, HANDLE ready)
{
    ResetEvent(ready);
    OVERLAPPED operation = {.hEvent = ready};
    if (ConnectNamedPipe(pipe, &operation))
        return TRUE;

    DWORD error = GetLastError();
    if (error == ERROR_PIPE_CONNECTED)
        return TRUE;
    if (error != ERROR_IO_PENDING)
        return FALSE;

    HANDLE waits[] = {g_pipe_stop, ready};
    if (WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
        DWORD transferred;
        return GetOverlappedResult(pipe, &operation, &transferred, FALSE);
    }
    cancel_io(pipe, &operation);
    return FALSE;
}

static DWORD WINAPI pipe_worker(LPVOID param)
{
    const PipeSlot *slot = param;
    HANDLE ready = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ready)
        return 0;

    while (WaitForSingleObject(g_pipe_stop, 0) == WAIT_TIMEOUT) {
        if (connect_client(slot->pipe, ready))
            serve_client(slot);
        DisconnectNamedPipe(slot->pipe);
    }
    CloseHandle(ready);
    return 0;
}

void capture_pipe_start(void)
{
    if (g_pipe_stop)
        return;

    SECURITY_ATTRIBUTES sa;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!build_owner_only_sa(&sa, &sd))
        return;

    g_pipe_stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    FILETIME now;
    GetSystemTimePreciseAsFileTime(&now);
    ULARGE_INTEGER ticks = {.LowPart = now.dwLowDateTime, .HighPart = now.dwHighDateTime};
    _snprintf_s(g_source, sizeof(g_source), _TRUNCATE, "%lu-%llu", GetCurrentProcessId(), ticks.QuadPart);

    BOOL started = g_pipe_stop != NULL;
    for (UINT i = 0; started && i < ARRAYSIZE(g_slots); ++i) {
        PipeSlot *slot = &g_slots[i];
        // Guard creation of the namespace; subsequent slots join our first instance.
        DWORD mode = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED;
        if (i == 0)
            mode |= FILE_FLAG_FIRST_PIPE_INSTANCE;
        slot->pipe = CreateNamedPipeW(CAPTURE_PIPE_NAME, mode,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            CAPTURE_MAX_CLIENTS, CAPTURE_PIPE_BUF_SIZE, 4096, 0, &sa);
        slot->wake = CreateEventW(NULL, FALSE, FALSE, NULL);
        if (slot->pipe == INVALID_HANDLE_VALUE || !slot->wake) {
            started = FALSE;
            break;
        }

        capture_set_wake_event(i, slot->wake);
        slot->thread = CreateThread(NULL, 0, pipe_worker, slot, 0, NULL);
        started = slot->thread != NULL;
    }
    if (started && clipboard_content_enabled()) {
        g_clipboard_slot.clipboard = TRUE;
        g_clipboard_slot.pipe = CreateNamedPipeW(CLIPBOARD_PIPE_NAME,
            PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            1, CLIP_FRAME_MAX, 256, 0, &sa);
        if (g_clipboard_slot.pipe != INVALID_HANDLE_VALUE)
            g_clipboard_slot.thread = CreateThread(NULL, 0, pipe_worker, &g_clipboard_slot, 0, NULL);
        if (!g_clipboard_slot.thread && g_clipboard_slot.pipe != INVALID_HANDLE_VALUE) {
            CloseHandle(g_clipboard_slot.pipe);
            g_clipboard_slot.pipe = NULL;
        }
    }
    LocalFree(sd);
    if (!started)
        capture_pipe_stop();
}

static void close_slot(PipeSlot *slot)
{
    if (slot->thread) {
        WaitForSingleObject(slot->thread, INFINITE);
        CloseHandle(slot->thread);
    }
    if (slot->wake)
        CloseHandle(slot->wake);
    if (slot->pipe && slot->pipe != INVALID_HANDLE_VALUE)
        CloseHandle(slot->pipe);
    *slot = (PipeSlot){0};
}

void capture_pipe_stop(void)
{
    if (g_pipe_stop)
        SetEvent(g_pipe_stop);

    for (UINT i = 0; i < ARRAYSIZE(g_slots); ++i) {
        capture_set_wake_event(i, NULL);
        close_slot(&g_slots[i]);
    }
    close_slot(&g_clipboard_slot);
    if (g_pipe_stop) {
        CloseHandle(g_pipe_stop);
        g_pipe_stop = NULL;
    }
}
