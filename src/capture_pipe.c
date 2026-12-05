#include "capture_pipe.h"
#include "capture.h"
#include <sddl.h>
#include <string.h>

#define CAPTURE_PIPE_NAME L"\\\\.\\pipe\\menu-nook-capture"
#define CAPTURE_PIPE_BUF_SIZE 32768
#define CAPTURE_MASK_ALL (CAPTURE_MASK_KEYS | CAPTURE_MASK_MOUSE | CAPTURE_MASK_WINDOWS | CAPTURE_MASK_SYSTEM)

static HANDLE g_pipe_thread;
static HANDLE g_pipe_stop;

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

static BOOL write_overlapped(HANDLE pipe, const char *data, DWORD len, HANDLE stop_event)
{
    OVERLAPPED ov;
    ZeroMemory(&ov, sizeof(ov));
    ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ov.hEvent)
        return FALSE;

    DWORD written = 0;
    BOOL ok = WriteFile(pipe, data, len, &written, &ov);
    if (!ok) {
        if (GetLastError() == ERROR_IO_PENDING) {
            HANDLE waits[2] = {stop_event, ov.hEvent};
            DWORD r = WaitForMultipleObjects(2, waits, FALSE, 2000);
            if (r == WAIT_OBJECT_0 + 1) {
                ok = GetOverlappedResult(pipe, &ov, &written, FALSE) && written == len;
            } else {
                CancelIoEx(pipe, &ov);
                ok = FALSE;
            }
        }
    } else {
        ok = (written == len);
    }

    CloseHandle(ov.hEvent);
    return ok;
}

static void serve_client(HANDLE pipe, HANDLE stop_event)
{
    uint64_t cursor = capture_current_seq();
    char batch[16384];

    while (WaitForSingleObject(stop_event, 200) == WAIT_TIMEOUT) {
        UINT count = capture_read_batch_json(&cursor, CAPTURE_MASK_ALL, batch, sizeof(batch) - 2, 48);
        if (count > 0) {
            size_t len = strlen(batch);
            batch[len++] = '\n';
            batch[len] = '\0';
            if (!write_overlapped(pipe, batch, (DWORD)len, stop_event))
                break;
        }
    }
}

static DWORD WINAPI pipe_server_proc(LPVOID param)
{
    (void)param;

    SECURITY_ATTRIBUTES sa;
    PSECURITY_DESCRIPTOR sd = NULL;
    BOOL has_sa = build_owner_only_sa(&sa, &sd);

    while (WaitForSingleObject(g_pipe_stop, 0) == WAIT_TIMEOUT) {
        HANDLE pipe = CreateNamedPipeW(
            CAPTURE_PIPE_NAME,
            PIPE_ACCESS_OUTBOUND | FILE_FLAG_OVERLAPPED,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            4,
            CAPTURE_PIPE_BUF_SIZE,
            4096,
            0,
            has_sa ? &sa : NULL);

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
                    CancelIoEx(pipe, &ov);
                    connected = FALSE;
                }
            }
        }
        CloseHandle(ov.hEvent);

        if (connected) {
            serve_client(pipe, g_pipe_stop);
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
    if (!g_pipe_stop)
        return;
    g_pipe_thread = CreateThread(NULL, 0, pipe_server_proc, NULL, 0, NULL);
    if (!g_pipe_thread) {
        CloseHandle(g_pipe_stop);
        g_pipe_stop = NULL;
    }
}

void capture_pipe_stop(void)
{
    if (g_pipe_stop)
        SetEvent(g_pipe_stop);
    if (g_pipe_thread) {
        WaitForSingleObject(g_pipe_thread, 2500);
        CloseHandle(g_pipe_thread);
        g_pipe_thread = NULL;
    }
    if (g_pipe_stop) {
        CloseHandle(g_pipe_stop);
        g_pipe_stop = NULL;
    }
}
