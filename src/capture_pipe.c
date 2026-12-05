#include "capture_pipe.h"
#include "capture.h"
#include <sddl.h>
#include <stdio.h>
#include <string.h>

#define CAPTURE_PIPE_NAME L"\\\\.\\pipe\\menu-nook-capture"
#define CAPTURE_PIPE_BUF_SIZE 32768
#define CAPTURE_MASK_ALL (CAPTURE_MASK_KEYS | CAPTURE_MASK_MOUSE | CAPTURE_MASK_WINDOWS | CAPTURE_MASK_SYSTEM)
#define CAPTURE_FRAME_PREFIX "{\"bytes\":\"00000\","

static HANDLE g_pipe_thread;
static HANDLE g_pipe_stop;
static HANDLE g_pipe_wake;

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

static void drain_capture(HANDLE pipe, const char *source, HANDLE peer_closed, HANDLE write_done)
{
    uint64_t cursor = capture_current_seq();
    char batch[16384];
    char *json = batch + sizeof(CAPTURE_FRAME_PREFIX) - 2; /* Replace the opening brace. */
    size_t json_cap = sizeof(batch) - (size_t)(json - batch);
    int hello = _snprintf_s(json, json_cap, _TRUNCATE,
        "{\"type\":\"capture_batch\",\"source\":\"%s\",\"after_seq\":%llu,\"events\":[]}",
        source, (unsigned long long)cursor);
    if (hello <= 0 || !write_frame(pipe, batch, (size_t)hello, peer_closed, write_done))
        return;

    HANDLE waits[] = {g_pipe_stop, peer_closed, g_pipe_wake};
    for (;;) {
        if (WaitForMultipleObjects(2, waits, FALSE, 0) != WAIT_TIMEOUT)
            break;
        size_t len = capture_read_batch_json(&cursor, CAPTURE_MASK_ALL, source, json, json_cap, 48);
        if (len) {
            if (!write_frame(pipe, batch, len, peer_closed, write_done))
                break;
        } else if (WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, INFINITE) != WAIT_OBJECT_0 + 2) {
            break;
        }
    }
}

static void serve_client(HANDLE pipe, const char *source)
{
    HANDLE peer_closed = CreateEventW(NULL, TRUE, FALSE, NULL);
    HANDLE write_done = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (peer_closed && write_done) {
        /* The client only reads. A pending read wakes the writer when that client closes. */
        OVERLAPPED read_watch = {.hEvent = peer_closed};
        char unexpected;
        DWORD read_size = 0;
        if (!ReadFile(pipe, &unexpected, 1, &read_size, &read_watch) && GetLastError() == ERROR_IO_PENDING) {
            drain_capture(pipe, source, peer_closed, write_done);
            cancel_io(pipe, &read_watch);
        }
    }
    if (write_done)
        CloseHandle(write_done);
    if (peer_closed)
        CloseHandle(peer_closed);
}

static DWORD WINAPI pipe_server_proc(LPVOID param)
{
    (void)param;

    SECURITY_ATTRIBUTES sa;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!build_owner_only_sa(&sa, &sd))
        return 0;

    FILETIME now;
    GetSystemTimePreciseAsFileTime(&now);
    ULARGE_INTEGER ticks = {.LowPart = now.dwLowDateTime, .HighPart = now.dwHighDateTime};
    char source[64];
    _snprintf_s(source, sizeof(source), _TRUNCATE, "%lu-%llu", GetCurrentProcessId(), ticks.QuadPart);

    while (WaitForSingleObject(g_pipe_stop, 0) == WAIT_TIMEOUT) {
        HANDLE pipe = CreateNamedPipeW(
            CAPTURE_PIPE_NAME,
            PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            1,
            CAPTURE_PIPE_BUF_SIZE,
            4096,
            0,
            &sa);

        if (pipe == INVALID_HANDLE_VALUE) {
            if (WaitForSingleObject(g_pipe_stop, 1000) == WAIT_OBJECT_0)
                break;
            continue;
        }

        OVERLAPPED ov;
        ZeroMemory(&ov, sizeof(ov));
        ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!ov.hEvent) {
            CloseHandle(pipe);
            break;
        }

        BOOL connected = ConnectNamedPipe(pipe, &ov);
        if (!connected) {
            DWORD err = GetLastError();
            if (err == ERROR_PIPE_CONNECTED) {
                connected = TRUE;
            } else if (err == ERROR_IO_PENDING) {
                HANDLE waits[2] = {g_pipe_stop, ov.hEvent};
                DWORD r = WaitForMultipleObjects(2, waits, FALSE, INFINITE);
                if (r == WAIT_OBJECT_0 + 1) {
                    DWORD dummy = 0;
                    connected = GetOverlappedResult(pipe, &ov, &dummy, FALSE);
                } else {
                    cancel_io(pipe, &ov);
                    connected = FALSE;
                }
            }
        }
        CloseHandle(ov.hEvent);

        if (connected) {
            serve_client(pipe, source);
            DisconnectNamedPipe(pipe);
        }
        CloseHandle(pipe);
    }

    if (sd)
        LocalFree(sd);
    return 0;
}

void capture_pipe_start(void)
{
    if (g_pipe_thread)
        return;
    g_pipe_stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    g_pipe_wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (g_pipe_stop && g_pipe_wake) {
        capture_set_wake_event(g_pipe_wake);
        g_pipe_thread = CreateThread(NULL, 0, pipe_server_proc, NULL, 0, NULL);
    }
    if (!g_pipe_thread)
        capture_pipe_stop();
}

void capture_pipe_stop(void)
{
    if (g_pipe_stop)
        SetEvent(g_pipe_stop);
    if (g_pipe_thread) {
        WaitForSingleObject(g_pipe_thread, INFINITE);
        CloseHandle(g_pipe_thread);
        g_pipe_thread = NULL;
    }
    capture_set_wake_event(NULL);
    if (g_pipe_wake) {
        CloseHandle(g_pipe_wake);
        g_pipe_wake = NULL;
    }
    if (g_pipe_stop) {
        CloseHandle(g_pipe_stop);
        g_pipe_stop = NULL;
    }
}
