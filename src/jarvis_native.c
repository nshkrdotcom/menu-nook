#include "jarvis_native.h"
#include <aclapi.h>
#include <sddl.h>
#include <bcrypt.h>
#include <wtsapi32.h>
#include <shellapi.h>
#include <strsafe.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define PIPE_NAME L"\\\\.\\pipe\\menu-nook-jarvis-v1"
#define FRAME 512
#define MAX_SCAN 262144u
#define REMINDERS 2048u
#define CONSOLE L"http://127.0.0.1:47291/jarvis"

static CRITICAL_SECTION guard;
static HANDLE stop_event, server_thread;
static BOOL enabled, paused, queued;
static WCHAR profile[MAX_PATH];
static char boot[33], pair_code[17], last_key[65], host_session[33];
static char seen[REMINDERS][65];
static unsigned seen_count;
static ULONGLONG pair_until, revision, last_request;
static const char *session_state = "unknown";
static BOOL engaged;

static BOOL random_hex(char *output, ULONG bytes)
{
    static const char digits[] = "0123456789abcdef";
    UCHAR value[32];
    if (bytes > sizeof(value) || BCryptGenRandom(NULL, value, bytes, BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
        return FALSE;
    for (ULONG i = 0; i < bytes; ++i) {
        output[2u * i] = digits[value[i] >> 4];
        output[2u * i + 1] = digits[value[i] & 15u];
    }
    output[2u * bytes] = 0;
    SecureZeroMemory(value, sizeof(value));
    return TRUE;
}

static BOOL hex(const char *s, size_t len)
{
    return strlen(s) == len && strspn(s, "0123456789abcdef") == len;
}

static BOOL identifier(const char *s)
{
    size_t n = strlen(s);
    return n > 0 && n <= 64 && strspn(s, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-") == n &&
        strspn(s, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") > 0;
}

static BOOL mac(const char *key, const char *body, char proof[65])
{
    BCRYPT_ALG_HANDLE algorithm = NULL;
    BCRYPT_HASH_HANDLE hash = NULL;
    UCHAR digest[32];
    static const char digits[] = "0123456789abcdef";
    BOOL ok = BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA256_ALGORITHM, NULL, BCRYPT_ALG_HANDLE_HMAC_FLAG) >= 0 &&
        BCryptCreateHash(algorithm, &hash, NULL, 0, (PUCHAR)key, 64, 0) >= 0 &&
        BCryptHashData(hash, (PUCHAR)body, (ULONG)strlen(body), 0) >= 0 &&
        BCryptFinishHash(hash, digest, sizeof(digest), 0) >= 0;
    if (ok) {
        for (unsigned i = 0; i < sizeof(digest); ++i) {
            proof[2u * i] = digits[digest[i] >> 4];
            proof[2u * i + 1] = digits[digest[i] & 15u];
        }
        proof[64] = 0;
    }
    if (hash) BCryptDestroyHash(hash);
    if (algorithm) BCryptCloseAlgorithmProvider(algorithm, 0);
    SecureZeroMemory(digest, sizeof(digest));
    return ok;
}

static BOOL equals_secret(const char *a, const char *b, size_t n)
{
    unsigned diff = 0;
    for (size_t i = 0; i < n; ++i) diff |= (unsigned)(unsigned char)a[i] ^ (unsigned)(unsigned char)b[i];
    return diff == 0;
}

/* Conservative local-root policy: fixed drive, ordinary directories and files;
   reject every reparse component rather than follow a junction/symlink. */
static BOOL ordinary_path(const WCHAR *input, BOOL directory, WCHAR out[MAX_PATH])
{
    if (!input || wcslen(input) < 3 || wcslen(input) >= MAX_PATH || input[1] != L':' ||
        (input[2] != L'\\' && input[2] != L'/') || wcspbrk(input + 2, L":\"\r\n")) return FALSE;
    DWORD n = GetFullPathNameW(input, MAX_PATH, out, NULL);
    if (!n || n >= MAX_PATH) return FALSE;
    WCHAR root[] = {out[0], L':', L'\\', 0};
    if (GetDriveTypeW(root) != DRIVE_FIXED) return FALSE;
    for (WCHAR *p = out + 3; ; ++p) {
        if (*p != L'\\' && *p != L'/' && *p != 0) continue;
        WCHAR saved = *p;
        *p = 0;
        DWORD attrs = GetFileAttributesW(out);
        *p = saved;
        if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_REPARSE_POINT) ||
            ((saved || directory) && !(attrs & FILE_ATTRIBUTE_DIRECTORY)) ||
            (!saved && !directory && (attrs & FILE_ATTRIBUTE_DIRECTORY))) return FALSE;
        if (!saved) break;
    }
    return TRUE;
}

/* Require an owner-only (plus LocalSystem) DACL. Same-user processes remain a
   trusted OS principal, not a sandbox. Fail closed on unrecognized ACEs. */
static BOOL private_acl(WCHAR *path)
{
    HANDLE token = NULL;
    DWORD bytes = 0;
    TOKEN_USER *user = NULL;
    PSECURITY_DESCRIPTOR sd = NULL;
    PSID owner = NULL;
    PACL acl = NULL;
    BOOL ok = FALSE, user_ace = FALSE;
    BYTE system_sid[SECURITY_MAX_SID_SIZE];
    DWORD system_size = sizeof(system_sid);
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) goto done;
    GetTokenInformation(token, TokenUser, NULL, 0, &bytes);
    user = malloc(bytes);
    if (!user || !GetTokenInformation(token, TokenUser, user, bytes, &bytes) ||
        !CreateWellKnownSid(WinLocalSystemSid, NULL, system_sid, &system_size) ||
        GetNamedSecurityInfoW(path, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &owner, NULL, &acl, NULL, &sd) != ERROR_SUCCESS || !owner || !acl ||
        !EqualSid(owner, user->User.Sid)) goto done;
    for (DWORD i = 0; i < acl->AceCount; ++i) {
        void *entry = NULL;
        if (!GetAce(acl, i, &entry) || ((ACE_HEADER *)entry)->AceType != ACCESS_ALLOWED_ACE_TYPE) goto done;
        PSID sid = &((ACCESS_ALLOWED_ACE *)entry)->SidStart;
        if (EqualSid(sid, user->User.Sid)) user_ace = TRUE;
        else if (!EqualSid(sid, system_sid)) goto done;
    }
    ok = user_ace;
done:
    if (sd) LocalFree(sd);
    free(user);
    if (token) CloseHandle(token);
    return ok;
}

static BOOL profile_check(const WCHAR *dir)
{
    WCHAR path[MAX_PATH], full[MAX_PATH];
    const WCHAR *files[] = {L"profile.json", L"wire.key", L"jarvis.sqlite3", L"jarvis.sqlite3-wal",
        L"jarvis.sqlite3-shm", L"jarvis.sqlite3-journal", L"projects.sqlite3", L"projects.sqlite3-wal", L"projects.sqlite3-shm", L"projects.sqlite3-journal"};
    if (!ordinary_path(dir, TRUE, path) || !private_acl(path)) return FALSE;
    for (unsigned i = 0; i < ARRAYSIZE(files); ++i) {
        if (FAILED(StringCchPrintfW(full, MAX_PATH, L"%s\\%s", path, files[i]))) return FALSE;
        DWORD attr = GetFileAttributesW(full);
        if (attr == INVALID_FILE_ATTRIBUTES) {
            if (GetLastError() != ERROR_FILE_NOT_FOUND) return FALSE;
            continue;
        }
        WCHAR checked[MAX_PATH];
        if (!ordinary_path(full, FALSE, checked) || !private_acl(checked)) return FALSE;
    }
    return TRUE;
}

static BOOL checkout(const WCHAR *root, WCHAR checked[MAX_PATH])
{
    WCHAR meta[MAX_PATH], full[MAX_PATH];
    return ordinary_path(root, TRUE, checked) && wcslen(checked) > 3 &&
        checked[wcslen(checked) - 1] != L'\\' && checked[wcslen(checked) - 1] != L'/' &&
        SUCCEEDED(StringCchPrintfW(meta, MAX_PATH, L"%s\\.git", checked)) && ordinary_path(meta, TRUE, full) &&
        SUCCEEDED(StringCchPrintfW(meta, MAX_PATH, L"%s\\.git\\config", checked)) && ordinary_path(meta, FALSE, full);
}

static BOOL read_key(char key[65])
{
    WCHAR path[MAX_PATH], checked[MAX_PATH];
    if (FAILED(StringCchPrintfW(path, MAX_PATH, L"%s\\wire.key", profile)) ||
        !ordinary_path(path, FALSE, checked) || !private_acl(checked)) return FALSE;
    HANDLE file = CreateFileW(checked, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (file == INVALID_HANDLE_VALUE) return FALSE;
    LARGE_INTEGER size;
    DWORD read = 0;
    BOOL ok = GetFileSizeEx(file, &size) && size.QuadPart == 64 && ReadFile(file, key, 64, &read, NULL) && read == 64;
    CloseHandle(file);
    key[64] = 0;
    return ok && hex(key, 64);
}

/* One bounded overlapped I/O operation. Stop does not depend on BEAM. */
static BOOL io(HANDLE pipe, BOOL write, char *buf, DWORD length, DWORD *done, DWORD timeout, HANDLE stop)
{
    OVERLAPPED ov = {0};
    ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ov.hEvent) return FALSE;
    BOOL ok = write ? WriteFile(pipe, buf, length, done, &ov) : ReadFile(pipe, buf, length, done, &ov);
    if (!ok && GetLastError() == ERROR_IO_PENDING) {
        HANDLE events[] = {ov.hEvent, stop};
        DWORD result = WaitForMultipleObjects(stop ? 2u : 1u, events, FALSE, timeout);
        if (result == WAIT_OBJECT_0) ok = GetOverlappedResult(pipe, &ov, done, FALSE);
        else {
            CancelIoEx(pipe, &ov);
            (void)GetOverlappedResult(pipe, &ov, done, TRUE);
        }
    }
    CloseHandle(ov.hEvent);
    return ok;
}

static BOOL connect_pipe(HANDLE pipe)
{
    OVERLAPPED ov = {0};
    ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ov.hEvent) return FALSE;
    BOOL ok = ConnectNamedPipe(pipe, &ov);
    if (!ok) {
        DWORD error = GetLastError(), transferred = 0;
        if (error == ERROR_PIPE_CONNECTED) ok = TRUE;
        else if (error == ERROR_IO_PENDING) {
            HANDLE events[] = {ov.hEvent, stop_event};
            if (WaitForMultipleObjects(2, events, FALSE, INFINITE) == WAIT_OBJECT_0)
                ok = GetOverlappedResult(pipe, &ov, &transferred, FALSE);
            else {
                CancelIoEx(pipe, &ov);
                (void)GetOverlappedResult(pipe, &ov, &transferred, TRUE);
            }
        }
    }
    CloseHandle(ov.hEvent);
    return ok;
}

/* HMAC covers role, version, host session, request sequence, native boot and
   the sole allowed presentation intent. A wrong/stale boot can only discover
   the current snapshot; it cannot admit a reminder. */
static BOOL answer(char *request, DWORD len, char response[FRAME])
{
    char key[65] = {0}, expected[65] = {0}, body[FRAME];
    char *tokens[6], *context = NULL;
    BOOL ok = FALSE;
    if (len < 1 || len >= FRAME || request[len - 1] != '\n' || memchr(request, 0, len)) return FALSE;
    request[len - 1] = 0;
    char *proof = strrchr(request, ' ');
    if (!proof || !hex(proof + 1, 64) || !read_key(key)) goto done;
    *proof++ = 0;
    if (!mac(key, request, expected) || !equals_secret(proof, expected, 64)) goto done;
    if (!request[0] || strstr(request, "  ") || request[0] == ' ' || request[strlen(request)-1] == ' ') goto done;
    for (unsigned i = 0; i < ARRAYSIZE(tokens); ++i) {
        tokens[i] = strtok_s(i == 0 ? request : NULL, " ", &context);
        if (!tokens[i]) goto done;
    }
    if (strtok_s(NULL, " ", &context) || strcmp(tokens[0], "J1") || strcmp(tokens[1], "H") ||
        !hex(tokens[2], 32) || (strcmp(tokens[4], "-") && !hex(tokens[4], 32)) ||
        (strcmp(tokens[5], "-") && !identifier(tokens[5])) ||
        tokens[3][0] == '0' || strspn(tokens[3], "0123456789") != strlen(tokens[3]) || strlen(tokens[3]) > 18) goto done;
    ULONGLONG sequence = _strtoui64(tokens[3], NULL, 10);
    if (!sequence) goto done;
    EnterCriticalSection(&guard);
    if (strcmp(last_key, key)) {
        StringCchCopyA(last_key, ARRAYSIZE(last_key), key);
        StringCchCopyA(host_session, ARRAYSIZE(host_session), tokens[2]);
        last_request = 0;
        pair_code[0] = 0;
    }
    if (strcmp(host_session, tokens[2]) || sequence <= last_request) {
        LeaveCriticalSection(&guard);
        goto done;
    }
    last_request = sequence;
    const char *accepted = "-";
    if (!paused && !strcmp(tokens[4], boot) && strcmp(tokens[5], "-")) {
        BOOL duplicate = FALSE;
        for (unsigned i = 0; i < seen_count; ++i)
            if (!strcmp(seen[i], tokens[5])) { duplicate = TRUE; break; }
        if (duplicate) accepted = tokens[5];
        else if (!queued && seen_count < REMINDERS) {
            StringCchCopyA(seen[seen_count++], 65, tokens[5]);
            queued = TRUE;
            accepted = tokens[5];
        }
    }
    ULONGLONG now = GetTickCount64();
    DWORD pair_ms = !paused && pair_code[0] && now < pair_until ? (DWORD)(pair_until - now) : 0;
    const char *pair = pair_ms ? pair_code : "-";
    HRESULT formatted = StringCchPrintfA(body, ARRAYSIZE(body), "J1 N %s %s %s %llu %s %u %u %s %lu %s",
        host_session, tokens[3], boot, revision, paused ? "unknown" : session_state,
        (unsigned)(!paused && engaged), (unsigned)paused, pair, pair_ms, accepted);
    LeaveCriticalSection(&guard);
    ok = SUCCEEDED(formatted) && mac(key, body, expected) &&
        SUCCEEDED(StringCchPrintfA(response, FRAME, "%s %s\n", body, expected));
done:
    SecureZeroMemory(key, sizeof(key));
    SecureZeroMemory(expected, sizeof(expected));
    return ok;
}

static DWORD WINAPI server(LPVOID unused)
{
    (void)unused;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:P(A;;GA;;;OW)", SDDL_REVISION_1, &sd, NULL)) return 1;
    SECURITY_ATTRIBUTES sa = {sizeof(sa), sd, FALSE};
    HANDLE pipe = CreateNamedPipeW(PIPE_NAME, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
        1, FRAME, FRAME, 500, &sa);
    LocalFree(sd);
    if (pipe == INVALID_HANDLE_VALUE) return 1;
    while (WaitForSingleObject(stop_event, 0) == WAIT_TIMEOUT) {
        char request[FRAME], response[FRAME];
        DWORD n = 0, written = 0;
        if (connect_pipe(pipe)) {
            if (io(pipe, FALSE, request, sizeof(request), &n, 700, stop_event) && answer(request, n, response) &&
                io(pipe, TRUE, response, (DWORD)strlen(response), &written, 700, stop_event)) {
                /* Wait for the bridge to read before disconnect discards buffered bytes. */
                char ack[2];
                (void)io(pipe, FALSE, ack, sizeof(ack), &n, 700, stop_event);
            }
        }
        SecureZeroMemory(request, sizeof(request));
        SecureZeroMemory(response, sizeof(response));
        DisconnectNamedPipe(pipe);
    }
    CloseHandle(pipe);
    return 0;
}

static BOOL profile_location(void)
{
    WCHAR local[MAX_PATH], settings[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", local, MAX_PATH);
    return n && n < MAX_PATH && SUCCEEDED(StringCchPrintfW(profile, MAX_PATH, L"%s\\Menu Nook\\Jarvis", local)) &&
        SUCCEEDED(StringCchPrintfW(settings, MAX_PATH, L"%s\\profile.json", profile)) &&
        GetFileAttributesW(settings) != INVALID_FILE_ATTRIBUTES && profile_check(profile);
}

BOOL jarvis_native_start(HWND window)
{
    if (!profile_location() || !random_hex(boot, 16)) return FALSE;
    InitializeCriticalSection(&guard);
    stop_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    revision = 1;
    paused = FALSE;
    enabled = TRUE;
    if (!stop_event || !(server_thread = CreateThread(NULL, 0, server, NULL, 0, NULL))) {
        if (stop_event) CloseHandle(stop_event);
        enabled = FALSE;
        DeleteCriticalSection(&guard);
        return FALSE;
    }
    WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION);
    jarvis_native_sample(0);
    return TRUE;
}

void jarvis_native_stop(HWND window)
{
    if (!enabled) return;
    WTSUnRegisterSessionNotification(window);
    SetEvent(stop_event);
    WaitForSingleObject(server_thread, INFINITE);
    CloseHandle(server_thread);
    CloseHandle(stop_event);
    SecureZeroMemory(last_key, sizeof(last_key));
    SecureZeroMemory(pair_code, sizeof(pair_code));
    DeleteCriticalSection(&guard);
    enabled = FALSE;
}

BOOL jarvis_native_enabled(void) { return enabled; }
BOOL jarvis_native_paused(void) { return paused; } /* UI thread owns writes. */

void jarvis_native_sample(UINT event)
{
    if (!enabled || paused) return;
    const char *state = "unknown";
    BOOL active = FALSE;
    if (event == WTS_SESSION_LOCK) state = "locked";
    else if (event == WTS_CONSOLE_DISCONNECT || event == WTS_REMOTE_DISCONNECT || event == WTS_SESSION_LOGOFF) state = "unknown";
    else {
        LPWSTR buffer = NULL;
        DWORD size = 0;
        if (WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION, WTSSessionInfoEx, &buffer, &size) &&
            buffer && size >= sizeof(WTSINFOEXW)) {
            WTSINFOEXW *info = (WTSINFOEXW *)buffer;
            if (info->Level == 1 && info->Data.WTSInfoExLevel1.SessionState == WTSActive) {
                LONG flags = info->Data.WTSInfoExLevel1.SessionFlags;
                if (flags == WTS_SESSIONSTATE_LOCK) state = "locked";
                else if (flags == WTS_SESSIONSTATE_UNLOCK) {
                    LASTINPUTINFO input = {sizeof(input), 0};
                    if (GetLastInputInfo(&input)) {
                        active = GetTickCount() - input.dwTime < 60u * 1000u;
                        state = active ? "active" : "idle";
                    }
                }
            }
        }
        if (buffer) WTSFreeMemory(buffer);
    }
    EnterCriticalSection(&guard);
    if (strcmp(state, session_state) || active != engaged) {
        session_state = state;
        engaged = active;
        ++revision;
    }
    LeaveCriticalSection(&guard);
}

void jarvis_native_toggle_pause(void)
{
    if (!enabled) return;
    char next[33];
    BOOL fresh = random_hex(next, 16);
    EnterCriticalSection(&guard);
    paused = !paused || !fresh;
    engaged = FALSE;
    session_state = "unknown";
    pair_code[0] = 0;
    queued = FALSE;
    if (fresh) StringCchCopyA(boot, ARRAYSIZE(boot), next);
    ++revision;
    LeaveCriticalSection(&guard);
    if (!paused) jarvis_native_sample(0);
}

void jarvis_native_open(HWND window)
{
    (void)ShellExecuteW(window, L"open", CONSOLE, NULL, NULL, SW_SHOWNORMAL);
}

void jarvis_native_pair(HWND window)
{
    if (!enabled || paused) return;
    char code[17];
    if (!random_hex(code, 8)) return;
    EnterCriticalSection(&guard);
    StringCchCopyA(pair_code, ARRAYSIZE(pair_code), code);
    pair_until = GetTickCount64() + 60000u;
    LeaveCriticalSection(&guard);
    jarvis_native_open(window);
    WCHAR message[256];
    StringCchPrintfW(message, ARRAYSIZE(message), L"Enter this one-use code in the fixed Jarvis console after a few seconds:\n\n%hs\n\nExpires within one minute. Never share it. Raw diagnostic capture was paused; do not resume it while using private console.", code);
    MessageBoxW(window, message, L"Pair Jarvis console", MB_OK | MB_ICONINFORMATION);
    SecureZeroMemory(code, sizeof(code));
    SecureZeroMemory(message, sizeof(message));
}

BOOL jarvis_native_take_reminder(void)
{
    if (!enabled) return FALSE;
    EnterCriticalSection(&guard);
    BOOL result = queued && !paused;
    queued = FALSE;
    LeaveCriticalSection(&guard);
    return result;
}

static int exchange(void)
{
    char request[FRAME], response[FRAME];
    DWORD n = 0, total = 0, written = 0;
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE), out = GetStdHandle(STD_OUTPUT_HANDLE);
    do {
        if (total >= FRAME || !ReadFile(in, request + total, FRAME - total, &n, NULL) || !n) return 1;
        total += n;
    } while (request[total - 1] != '\n');
    if (!WaitNamedPipeW(PIPE_NAME, 400)) return 1;
    HANDLE pipe = CreateFileW(PIPE_NAME, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
    if (pipe == INVALID_HANDLE_VALUE) return 1;
    DWORD mode = PIPE_READMODE_MESSAGE;
    BOOL ok = SetNamedPipeHandleState(pipe, &mode, NULL, NULL) &&
        io(pipe, TRUE, request, total, &written, 700, NULL) && written == total &&
        io(pipe, FALSE, response, FRAME, &n, 700, NULL) && n && n < FRAME &&
        io(pipe, TRUE, "A\n", 2, &written, 700, NULL) && written == 2 &&
        WriteFile(out, response, n, &written, NULL) && written == n;
    CloseHandle(pipe);
    SecureZeroMemory(request, sizeof(request));
    SecureZeroMemory(response, sizeof(response));
    return ok ? 0 : 1;
}

/* Only the fixed Git status invocation is supported. Create suspended, place in
   kill-on-close job, then run; cap bytes and deadline before returning output. */
static int scan(const WCHAR *git, const WCHAR *root, BOOL config)
{
    WCHAR exe[MAX_PATH], path[MAX_PATH], command[2048];
    if (!ordinary_path(git, FALSE, exe) || !checkout(root, path) || _wcsicmp(wcsrchr(exe, L'\\') ? wcsrchr(exe, L'\\') + 1 : exe, L"git.exe") ||
        FAILED(StringCchPrintfW(command, ARRAYSIZE(command), L"\"%s\" --no-optional-locks -c core.fsmonitor=false -c core.untrackedCache=false -c status.submoduleSummary=false -C \"%s\" --git-dir=\"%s\\.git\" --work-tree=\"%s\" %s", exe, path, path, path, config ? L"config --local --null --list --no-includes" : L"status --porcelain=v2 -z --branch --untracked-files=normal --ignore-submodules=all --no-renames --no-ahead-behind"))) return 1;
    HANDLE job = CreateJobObjectW(NULL, NULL), read = NULL, write = NULL, nul = INVALID_HANDLE_VALUE;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    PROCESS_INFORMATION child = {0};
    STARTUPINFOW startup = {0};
    startup.cb = sizeof(startup);
    char *output = malloc(MAX_SCAN);
    DWORD total = 0, written = 0, exit_code = 1;
    int result = 1;
    if (!output || !job || !SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) ||
        !CreatePipe(&read, &write, &sa, 0) || !SetHandleInformation(read, HANDLE_FLAG_INHERIT, 0)) goto done;
    nul = CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);
    if (nul == INVALID_HANDLE_VALUE) goto done;
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdInput = nul;
    startup.hStdOutput = write;
    startup.hStdError = nul;
    if (!CreateProcessW(exe, command, NULL, NULL, TRUE, CREATE_SUSPENDED | CREATE_NO_WINDOW,
            NULL, path, &startup, &child)) goto done;
    CloseHandle(write); write = NULL;
    if (!AssignProcessToJobObject(job, child.hProcess) || ResumeThread(child.hThread) == (DWORD)-1) {
        TerminateProcess(child.hProcess, 1);
        goto done;
    }
    ULONGLONG deadline = GetTickCount64() + (config ? 2000u : 10000u);
    while (GetTickCount64() < deadline) {
        DWORD available = 0, n = 0;
        BOOL finished = WaitForSingleObject(child.hProcess, 0) == WAIT_OBJECT_0;
        if (!PeekNamedPipe(read, NULL, 0, NULL, &available, NULL)) {
            if (GetLastError() != ERROR_BROKEN_PIPE || !finished) break;
            available = 0;
        }
        if (available > MAX_SCAN - total) break;
        if (available) {
            if (!ReadFile(read, output + total, available, &n, NULL) || n != available) break;
            total += n;
        } else if (finished) {
            if (GetExitCodeProcess(child.hProcess, &exit_code) && exit_code == 0) result = 0;
            break;
        } else Sleep(10);
    }
done:
    if (job) CloseHandle(job); /* kills all remaining descendants before output */
    if (child.hProcess) { WaitForSingleObject(child.hProcess, 1000); CloseHandle(child.hProcess); }
    if (child.hThread) CloseHandle(child.hThread);
    if (read) CloseHandle(read);
    if (write) CloseHandle(write);
    if (nul != INVALID_HANDLE_VALUE) CloseHandle(nul);
    if (result == 0 && (!WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), output, total, &written, NULL) || written != total)) result = 1;
    free(output);
    return result;
}

static int ok_result(BOOL valid)
{
    DWORD n = 0;
    if (!valid) return 1;
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    /* Installed GUI provisioning checks the exit code; the BEAM bridge also
       requires the exact OK response from its redirected standard output. */
    if (out && out != INVALID_HANDLE_VALUE) (void)WriteFile(out, "OK", 2, &n, NULL);
    return 0;
}

int jarvis_native_helper(int argc, WCHAR **argv)
{
    WCHAR checked[MAX_PATH];
    if (argc == 2 && !wcscmp(argv[1], L"--jarvis-exchange")) return exchange();
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-profile-check")) return ok_result(profile_check(argv[2]));
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-checkout")) return ok_result(checkout(argv[2], checked));
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-scan")) return scan(argv[2], argv[3], FALSE);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-config")) return scan(argv[2], argv[3], TRUE);
    return 1;
}
