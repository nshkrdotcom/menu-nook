#include "jarvis_native.h"
#include "jarvis_review_wire.h"
#include "../res/resource.h"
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
#define ACTIVITY_FRAME 512
#define FRAME JARVIS_REVIEW_FRAME
#define CONSENT_TTL 10000ULL
#define CARD_TTL 10000ULL
#define MAX_SCAN 262144u
#define REMINDERS 2048u
#define CONSOLE L"http://127.0.0.1:47291/jarvis"

static CRITICAL_SECTION guard;
static HANDLE stop_event, server_thread;
static BOOL enabled, paused, queued;
static WCHAR profile[MAX_PATH];
static char boot[33], last_key[65], host_session[33];
static char seen[REMINDERS][65];
static unsigned seen_count;
static ULONGLONG revision, last_request;
static const char *session_state = "unknown";
static BOOL engaged;
static ULONGLONG last_exchange, last_card_at;
static JarvisReviewFrame review_card;
static WCHAR review_text[JARVIS_REVIEW_TEXT * 2 + 1], review_label[JARVIS_REVIEW_LABEL + 1];
static char dismissed_revision[65], displayed_revision[65];
static HWND card_window;

static void clear_card_locked(void)
{
    SecureZeroMemory(&review_card, sizeof(review_card));
    SecureZeroMemory(review_text, sizeof(review_text));
    SecureZeroMemory(review_label, sizeof(review_label));
    SecureZeroMemory(dismissed_revision, sizeof(dismissed_revision));
    last_card_at = 0;
}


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

/* Called only with guard held. Native consent is independent of BEAM. */
static void revoke_locked(void)
{
    char next[33];
    paused = TRUE;
    engaged = FALSE;
    session_state = "unknown";
    queued = FALSE;
    clear_card_locked();
    if (random_hex(next, 16)) StringCchCopyA(boot, ARRAYSIZE(boot), next);
    ++revision;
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

/* Return only the explicitly requested approved alias, never a window title,
   process ID, full executable path, or the identity of an unapproved app. */
static const WCHAR *approved_application(const char *alias)
{
    if (!strcmp(alias, "code")) return L"Code.exe";
    if (!strcmp(alias, "notepad")) return L"notepad.exe";
    if (!strcmp(alias, "devenv")) return L"devenv.exe";
    return NULL;
}

static BOOL foreground_matches(const char *alias)
{
    const WCHAR *expected = approved_application(alias);
    HWND foreground = GetForegroundWindow();
    DWORD pid = 0;
    if (!expected || !foreground || !GetWindowThreadProcessId(foreground, &pid) || !pid) return FALSE;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return FALSE;
    WCHAR path[MAX_PATH];
    DWORD size = (DWORD)ARRAYSIZE(path);
    BOOL ok = FALSE;
    if (QueryFullProcessImageNameW(process, 0, path, &size) && size && size < (DWORD)ARRAYSIZE(path)) {
        const WCHAR *name = wcsrchr(path, L'\\');
        ok = name && !_wcsicmp(name + 1, expected) && GetForegroundWindow() == foreground;
    }
    SecureZeroMemory(path, sizeof(path));
    CloseHandle(process);
    return ok;
}

/* HMAC covers role, version, host session, request sequence, native boot and
   the sole allowed presentation intent. A wrong/stale boot can only discover
   the current snapshot; it cannot admit a reminder. */
static BOOL answer(char *request, DWORD len, char response[FRAME])
{
    char key[65] = {0}, expected[65] = {0}, body[FRAME];
    char *tokens[7], *context = NULL;
    BOOL ok = FALSE;
    if (len < 1 || len >= ACTIVITY_FRAME || request[len - 1] != '\n' || memchr(request, 0, len)) return FALSE;
    request[len - 1] = 0;
    char *proof = strrchr(request, ' ');
    if (!proof || !hex(proof + 1, 64) || !read_key(key)) goto done;
    *proof++ = 0;
    if (!mac(key, request, expected) || !equals_secret(proof, expected, 64)) goto done;
    if (!request[0] || strstr(request, "  ") || request[0] == ' ' || request[strlen(request)-1] == ' ') goto done;
    BOOL work = !strncmp(request, "J3 ", 3);
    unsigned fields = work ? 7u : 6u;
    for (unsigned i = 0; i < fields; ++i) {
        tokens[i] = strtok_s(i == 0 ? request : NULL, " ", &context);
        if (!tokens[i]) goto done;
    }
    if (strtok_s(NULL, " ", &context) || strcmp(tokens[0], work ? "J3" : "J1") || strcmp(tokens[1], "H") ||
        (work && !approved_application(tokens[6])) ||
        !hex(tokens[2], 32) || (strcmp(tokens[4], "-") && !hex(tokens[4], 32)) ||
        (strcmp(tokens[5], "-") && !identifier(tokens[5])) ||
        tokens[3][0] == '0' || strspn(tokens[3], "0123456789") != strlen(tokens[3]) || strlen(tokens[3]) > 18) goto done;
    ULONGLONG sequence = _strtoui64(tokens[3], NULL, 10);
    if (!sequence) goto done;
    EnterCriticalSection(&guard);
    if (strcmp(last_key, key)) {
        if (!paused) revoke_locked();
        StringCchCopyA(last_key, ARRAYSIZE(last_key), key);
        StringCchCopyA(host_session, ARRAYSIZE(host_session), tokens[2]);
        last_request = 0;
    }
    if (strcmp(host_session, tokens[2]) || sequence <= last_request) {
        LeaveCriticalSection(&guard);
        goto done;
    }
    last_request = sequence;
    last_exchange = GetTickCount64();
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
    const char *application = "-";
    if (work && !paused && engaged && !strcmp(session_state, "active") && !strcmp(tokens[4], boot)) {
        /* Only a bounded Win32 identity query, no content or native raw capture. */
        if (foreground_matches(tokens[6])) application = tokens[6];
    }
    HRESULT formatted;
    if (work)
        formatted = StringCchPrintfA(body, ARRAYSIZE(body), "J3 N %s %s %s %llu %s %u %u - 0 %s %s",
            host_session, tokens[3], boot, revision, paused ? "unknown" : session_state,
            (unsigned)(!paused && engaged), (unsigned)paused, accepted, application);
    else
        formatted = StringCchPrintfA(body, ARRAYSIZE(body), "J1 N %s %s %s %llu %s %u %u - 0 %s",
            host_session, tokens[3], boot, revision, paused ? "unknown" : session_state,
            (unsigned)(!paused && engaged), (unsigned)paused, accepted);
    LeaveCriticalSection(&guard);
    ok = SUCCEEDED(formatted) && mac(key, body, expected) &&
        SUCCEEDED(StringCchPrintfA(response, FRAME, "%s %s\n", body, expected));
done:
    SecureZeroMemory(key, sizeof(key));
    SecureZeroMemory(expected, sizeof(expected));
    return ok;
}

/* Separate authenticated J2 presentation request; no changes to J1 grammar. */
static BOOL answer_review(char *request, DWORD len, char response[FRAME])
{
    char key[65] = {0}, expected[65] = {0}, body[ACTIVITY_FRAME];
    JarvisReviewFrame frame = {0};
    WCHAR text[JARVIS_REVIEW_TEXT + 1] = {0}, label[JARVIS_REVIEW_LABEL + 1] = {0};
    BOOL ok = FALSE;
    if (len < 1 || len >= FRAME || request[len - 1] != '\n' || memchr(request, 0, len)) return FALSE;
    request[len - 1] = 0;
    char *proof = strrchr(request, ' ');
    if (!proof || !hex(proof + 1, 64) || !read_key(key)) goto done;
    *proof++ = 0;
    if (!mac(key, request, expected) || !equals_secret(proof, expected, 64) ||
        !jarvis_review_decode(request, strlen(request), &frame)) goto done;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, frame.label, -1, label, (int)ARRAYSIZE(label)) ||
        (!frame.unchanged && !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, frame.text, -1, text, (int)ARRAYSIZE(text)))) goto done;
    EnterCriticalSection(&guard);
    if (paused || strcmp(last_key, key) || strcmp(frame.session, host_session) ||
        strcmp(frame.boot, boot) || frame.sequence <= last_request || !last_exchange ||
        GetTickCount64() - last_exchange >= CONSENT_TTL) {
        LeaveCriticalSection(&guard);
        goto done;
    }
    if (frame.unchanged && (strcmp(frame.revision, review_card.revision) ||
        strcmp(frame.state, review_card.state) || strcmp(frame.project, review_card.project) ||
        strcmp(frame.review_revision, review_card.review_revision) || strcmp(frame.label, review_card.label))) {
        LeaveCriticalSection(&guard);
        goto done;
    }
    last_request = frame.sequence;
    if (!strcmp(frame.state, "rearm")) revoke_locked();
    else {
        if (!frame.unchanged) {
            if (strcmp(frame.revision, review_card.revision)) SecureZeroMemory(dismissed_revision, sizeof(dismissed_revision));
            SecureZeroMemory(&review_card, sizeof(review_card));
            review_card = frame;
            StringCchCopyW(review_label, ARRAYSIZE(review_label), label);
            SecureZeroMemory(review_text, sizeof(review_text));
            size_t j = 0;
            for (size_t i = 0; text[i] && j + 2 < ARRAYSIZE(review_text); ++i) {
                if (text[i] == L'\n' && (i == 0 || text[i - 1] != L'\r')) review_text[j++] = L'\r';
                review_text[j++] = text[i];
            }
            review_text[j] = 0;
        }
        last_card_at = GetTickCount64();
    }
    LeaveCriticalSection(&guard);
    ok = SUCCEEDED(StringCchPrintfA(body, ARRAYSIZE(body), "J2 N %s %llu %s %s accepted",
        frame.session, (unsigned long long)frame.sequence, frame.boot, frame.revision)) &&
        mac(key, body, expected) && SUCCEEDED(StringCchPrintfA(response, FRAME, "%s %s\n", body, expected));
done:
    SecureZeroMemory(key, sizeof(key));
    SecureZeroMemory(expected, sizeof(expected));
    SecureZeroMemory(&frame, sizeof(frame));
    SecureZeroMemory(text, sizeof(text));
    SecureZeroMemory(label, sizeof(label));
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
            if (io(pipe, FALSE, request, sizeof(request), &n, 700, stop_event) &&
                (n > 3 && !memcmp(request, "J2 ", 3) ? answer_review(request, n, response) : answer(request, n, response)) &&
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
    paused = TRUE; /* startup never grants consent */
    enabled = TRUE;
    if (!stop_event || !(server_thread = CreateThread(NULL, 0, server, NULL, 0, NULL))) {
        if (stop_event) CloseHandle(stop_event);
        enabled = FALSE;
        DeleteCriticalSection(&guard);
        return FALSE;
    }
    (void)window; /* tray owns WTS registration and watchdog */
    return TRUE;
}

void jarvis_native_stop(HWND window)
{
    if (!enabled) return;
    (void)window;
    SetEvent(stop_event);
    WaitForSingleObject(server_thread, INFINITE);
    CloseHandle(server_thread);
    CloseHandle(stop_event);
    SecureZeroMemory(last_key, sizeof(last_key));
    if (card_window) DestroyWindow(card_window);
    clear_card_locked();
    DeleteCriticalSection(&guard);
    enabled = FALSE;
}

BOOL jarvis_native_enabled(void) { return enabled; }
BOOL jarvis_native_paused(void)
{
    if (!enabled) return TRUE;
    EnterCriticalSection(&guard);
    BOOL result = paused;
    LeaveCriticalSection(&guard);
    return result;
}

void jarvis_native_revoke(void)
{
    if (!enabled) return;
    EnterCriticalSection(&guard);
    if (!paused) revoke_locked();
    LeaveCriticalSection(&guard);
    if (card_window) DestroyWindow(card_window);
}

static void refresh_dialog(void);

void jarvis_native_sample(UINT event)
{
    if (!enabled) return;
    if (event == WTS_SESSION_LOCK || event == WTS_CONSOLE_DISCONNECT ||
        event == WTS_REMOTE_DISCONNECT || event == WTS_SESSION_LOGOFF) {
        jarvis_native_revoke();
        return;
    }
    EnterCriticalSection(&guard);
    ULONGLONG now = GetTickCount64();
    if (!paused && (!last_exchange || now - last_exchange >= CONSENT_TTL)) revoke_locked();
    if (last_card_at && now - last_card_at >= CARD_TTL) clear_card_locked();
    BOOL stopped = paused;
    LeaveCriticalSection(&guard);
    if (stopped) { refresh_dialog(); return; }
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
                        active = GetTickCount() - input.dwTime < 30u * 1000u;
                        state = active ? "active" : "idle";
                    }
                }
            }
        }
        if (buffer) WTSFreeMemory(buffer);
    }
    EnterCriticalSection(&guard);
    if (!paused && (strcmp(state, "locked") == 0 || strcmp(state, "unknown") == 0)) revoke_locked();
    else if (!paused && (strcmp(state, session_state) || active != engaged)) {
        session_state = state;
        engaged = active;
        ++revision;
    }
    LeaveCriticalSection(&guard);
}

void jarvis_native_toggle_pause(void)
{
    if (!enabled) return;
    if (!jarvis_native_paused()) { jarvis_native_revoke(); return; }
    char next[33];
    EnterCriticalSection(&guard);
    if (last_exchange && GetTickCount64() - last_exchange < CONSENT_TTL && random_hex(next, 16)) {
        paused = FALSE;
        engaged = FALSE;
        session_state = "unknown";
        queued = FALSE;
        clear_card_locked();
        StringCchCopyA(boot, ARRAYSIZE(boot), next);
        ++revision;
    }
    LeaveCriticalSection(&guard);
    jarvis_native_sample(0);
}

void jarvis_native_open(HWND window)
{
    (void)ShellExecuteW(window, L"open", CONSOLE, NULL, NULL, SW_SHOWNORMAL);
}

static BOOL card_fresh_locked(void)
{
    return !paused && last_card_at && GetTickCount64() - last_card_at < CARD_TTL &&
        strcmp(review_card.state, "paused") != 0;
}

void jarvis_native_status(WCHAR *out, size_t cap)
{
    if (!enabled || !cap) return;
    EnterCriticalSection(&guard);
    const WCHAR *state = paused ? L"Paused" : !card_fresh_locked() ? L"Waiting" :
        !strcmp(review_card.state, "pending") ? L"Review pending" :
        !strcmp(review_card.state, "ready") && strcmp(dismissed_revision, review_card.revision) ? L"Review ready" : L"Recording";
    if (!paused && last_card_at && !strcmp(review_card.state, "paused")) state = L"Host paused";
    StringCchPrintfW(out, cap, L"Jarvis: %s%s%s", state, *review_label ? L" | " : L"", review_label);
    LeaveCriticalSection(&guard);
}

static void refresh_dialog(void)
{
    if (!card_window) return;
    WCHAR status[180], body[ARRAYSIZE(review_text)];
    char revision_copy[65];
    BOOL valid, save;
    jarvis_native_status(status, ARRAYSIZE(status));
    EnterCriticalSection(&guard);
    valid = card_fresh_locked();
    save = valid && *review_card.review_revision && *review_card.project;
    StringCchCopyA(revision_copy, ARRAYSIZE(revision_copy), valid ? review_card.revision : "-");
    StringCchCopyW(body, ARRAYSIZE(body), valid ? review_text : L"No current review. Open the private console to configure Jarvis or resume activity.");
    LeaveCriticalSection(&guard);
    if (strcmp(displayed_revision, revision_copy)) {
        SetDlgItemTextW(card_window, IDC_JARVIS_BODY, body);
        SendDlgItemMessageW(card_window, IDC_JARVIS_BODY, EM_SETSEL, 0, 0);
        StringCchCopyA(displayed_revision, ARRAYSIZE(displayed_revision), revision_copy);
    }
    SetDlgItemTextW(card_window, IDC_JARVIS_STATE, status);
    EnableWindow(GetDlgItem(card_window, IDC_JARVIS_COPY), valid && *body);
    EnableWindow(GetDlgItem(card_window, IDC_JARVIS_SAVE), save);
    SecureZeroMemory(body, sizeof(body));
}

void jarvis_native_refresh(void)
{
    if (!enabled) return;
    refresh_dialog();
}

static void card_copy(HWND window)
{
    WCHAR text[ARRAYSIZE(review_text)];
    EnterCriticalSection(&guard);
    BOOL valid = card_fresh_locked() && !strcmp(displayed_revision, review_card.revision);
    StringCchCopyW(text, ARRAYSIZE(text), valid ? review_text : L"");
    LeaveCriticalSection(&guard);
    if (*text && OpenClipboard(window)) {
        SIZE_T bytes = (wcslen(text) + 1) * sizeof(WCHAR);
        HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, bytes);
        if (memory) {
            void *target = GlobalLock(memory);
            if (target) {
                memcpy(target, text, bytes);
                GlobalUnlock(memory);
                if (EmptyClipboard() && SetClipboardData(CF_UNICODETEXT, memory)) memory = NULL;
            }
            if (memory) GlobalFree(memory);
        }
        CloseClipboard();
    }
    SecureZeroMemory(text, sizeof(text));
}

static void card_console(HWND window, BOOL save)
{
    char project[65], revision_copy[65];
    EnterCriticalSection(&guard);
    BOOL valid = card_fresh_locked() && !strcmp(displayed_revision, review_card.revision);
    StringCchCopyA(project, ARRAYSIZE(project), valid ? review_card.project : "");
    StringCchCopyA(revision_copy, ARRAYSIZE(revision_copy), valid ? review_card.review_revision : "");
    LeaveCriticalSection(&guard);
    WCHAR url[512];
    if (save && (!*project || !*revision_copy)) return;
    if (*project && SUCCEEDED(StringCchPrintfW(url, ARRAYSIZE(url), L"%s?project=%hs%s%hs",
        CONSOLE, project, save ? L"&review=" : L"", save ? revision_copy : "")))
        (void)ShellExecuteW(window, L"open", url, NULL, NULL, SW_SHOWNORMAL);
    else jarvis_native_open(window);
}

static INT_PTR CALLBACK card_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
    (void)lparam;
    switch (message) {
    case WM_INITDIALOG:
        card_window = window;
        displayed_revision[0] = 0;
        refresh_dialog();
        return TRUE;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case IDC_JARVIS_COPY: card_copy(window); return TRUE;
        case IDC_JARVIS_SAVE: card_console(window, TRUE); return TRUE;
        case IDC_JARVIS_HISTORY: card_console(window, FALSE); return TRUE;
        case IDC_JARVIS_DISMISS:
            EnterCriticalSection(&guard);
            if (card_fresh_locked() && !strcmp(displayed_revision, review_card.revision))
                StringCchCopyA(dismissed_revision, ARRAYSIZE(dismissed_revision), review_card.revision);
            LeaveCriticalSection(&guard);
            /* fall through */
        case IDCANCEL: DestroyWindow(window); return TRUE;
        }
        break;
    case WM_CLOSE: DestroyWindow(window); return TRUE;
    case WM_DESTROY:
        SetDlgItemTextW(window, IDC_JARVIS_BODY, L"");
        card_window = NULL;
        displayed_revision[0] = 0;
        return TRUE;
    }
    return FALSE;
}

void jarvis_native_card(HWND owner)
{
    if (!enabled) return;
    if (!card_window) {
        card_window = CreateDialogParamW(GetModuleHandleW(NULL), MAKEINTRESOURCEW(IDD_JARVIS_CARD), owner, card_proc, 0);
        if (!card_window) return;
        POINT point;
        if (GetCursorPos(&point)) {
            MONITORINFO monitor = {sizeof(monitor)};
            RECT bounds;
            if (GetMonitorInfoW(MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST), &monitor) && GetWindowRect(card_window, &bounds)) {
                int width = bounds.right - bounds.left, height = bounds.bottom - bounds.top;
                int x = point.x - width, y = point.y - height;
                if (x < monitor.rcWork.left) x = monitor.rcWork.left;
                if (y < monitor.rcWork.top) y = monitor.rcWork.top;
                if (x + width > monitor.rcWork.right) x = monitor.rcWork.right - width;
                if (y + height > monitor.rcWork.bottom) y = monitor.rcWork.bottom - height;
                SetWindowPos(card_window, HWND_TOP, x, y, 0, 0, SWP_NOSIZE);
            }
        }
    }
    refresh_dialog();
    ShowWindow(card_window, SW_SHOW);
    SetForegroundWindow(card_window);
}

BOOL jarvis_native_dialog_message(MSG *message)
{
    return card_window && IsDialogMessageW(card_window, message);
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

/* All Git operations use fixed read-only commands. The work diff is a
   literal pathspec, with external diff and text conversion disabled. Keep a
   verified ordinary target handle open while Git reads the worktree. */
typedef enum {
    SCAN_STATUS, SCAN_CONFIG, SCAN_WORK_STATUS, SCAN_WORK_DIFF,
    SCAN_HISTORY, SCAN_COMMIT_PATHS, SCAN_COMMIT_DIFF,
    SCAN_HISTORY_ONE, SCAN_HISTORY_DISTANCE, SCAN_HISTORY_ANCESTOR,
    SCAN_INDEX_DIFF, SCAN_UNSTAGED_DIFF
} ScanKind;
/* Fixed, non-content failure classes. Do not return Git stderr, which can
   contain private checkout names or configuration values. */
enum {
    SCAN_INVALID_ROOT = 10, SCAN_INVALID_TARGET, SCAN_COMMAND_LIMIT,
    SCAN_PIPE_SETUP, SCAN_CHILD_START, SCAN_CHILD_JOB, SCAN_TIMEOUT,
    SCAN_PIPE_READ, SCAN_OUTPUT_LIMIT, SCAN_CHILD_FAILED, SCAN_OUTPUT_WRITE
};
static HANDLE open_work_file(const WCHAR *root, const WCHAR *relative, BOOL project,
    BY_HANDLE_FILE_INFORMATION *info);

static BOOL safe_relative(const WCHAR *relative, BOOL project);

static BOOL revision_id(const WCHAR *value)
{
    if (!value) return FALSE;
    size_t length = wcslen(value);
    if (length != 40 && length != 64) return FALSE;
    for (size_t i = 0; i < length; ++i) {
        WCHAR c = value[i];
        if (!((c >= L'0' && c <= L'9') || (c >= L'a' && c <= L'f'))) return FALSE;
    }
    return TRUE;
}

static int scan(const WCHAR *git, const WCHAR *root, ScanKind kind, const WCHAR *relative,
    const WCHAR *commit_revision)
{
    WCHAR exe[MAX_PATH], path[MAX_PATH], command[2048], tail[512];
    HANDLE target = INVALID_HANDLE_VALUE;
    if (!ordinary_path(git, FALSE, exe) || !checkout(root, path) ||
        _wcsicmp(wcsrchr(exe, L'\\') ? wcsrchr(exe, L'\\') + 1 : exe, L"git.exe")) return SCAN_INVALID_ROOT;
    if (kind == SCAN_HISTORY || kind == SCAN_COMMIT_PATHS || kind == SCAN_COMMIT_DIFF ||
        kind == SCAN_HISTORY_ONE || kind == SCAN_HISTORY_DISTANCE || kind == SCAN_HISTORY_ANCESTOR) {
        WCHAR metadata[MAX_PATH], checked[MAX_PATH];
        const WCHAR *directories[] = {L"objects", L"objects\\pack", L"refs"};
        for (size_t i = 0; i < ARRAYSIZE(directories); ++i) {
            if (FAILED(StringCchPrintfW(metadata, MAX_PATH, L"%s\\.git\\%s", path, directories[i])) ||
                !ordinary_path(metadata, TRUE, checked)) return SCAN_INVALID_ROOT;
        }
    }
    if (kind == SCAN_HISTORY) {
        if (!commit_revision) return SCAN_INVALID_TARGET;
        if (!wcscmp(commit_revision, L"-")) {
            if (FAILED(StringCchCopyW(tail, ARRAYSIZE(tail),
                L"rev-list --first-parent --parents --max-count=12 HEAD --"))) return SCAN_COMMAND_LIMIT;
        } else {
            if (!revision_id(commit_revision)) return SCAN_INVALID_TARGET;
            if (FAILED(StringCchPrintfW(tail, ARRAYSIZE(tail),
                L"rev-list --first-parent --parents --reverse %s..HEAD --", commit_revision))) return SCAN_COMMAND_LIMIT;
        }
    } else if (kind == SCAN_HISTORY_ONE) {
        if (!revision_id(commit_revision)) return SCAN_INVALID_TARGET;
        if (FAILED(StringCchPrintfW(tail, ARRAYSIZE(tail),
            L"rev-list --first-parent --parents --max-count=1 %s --", commit_revision))) return SCAN_COMMAND_LIMIT;
    } else if (kind == SCAN_HISTORY_DISTANCE) {
        if (!revision_id(commit_revision) || !revision_id(relative)) return SCAN_INVALID_TARGET;
        if (FAILED(StringCchPrintfW(tail, ARRAYSIZE(tail),
            L"rev-list --first-parent --count %s..%s --", relative, commit_revision))) return SCAN_COMMAND_LIMIT;
    } else if (kind == SCAN_HISTORY_ANCESTOR) {
        if (!revision_id(commit_revision) || !relative || !wcslen(relative) || wcslen(relative) > 9) return SCAN_INVALID_TARGET;
        for (const WCHAR *digit = relative; *digit; ++digit) {
            if (*digit < L'0' || *digit > L'9') return SCAN_INVALID_TARGET;
        }
        if (FAILED(StringCchPrintfW(tail, ARRAYSIZE(tail),
            L"rev-parse --verify %s~%s^{commit}", commit_revision, relative))) return SCAN_COMMAND_LIMIT;
    } else if (kind == SCAN_COMMIT_PATHS) {
        if (!revision_id(commit_revision)) return SCAN_INVALID_TARGET;
        if (FAILED(StringCchPrintfW(tail, ARRAYSIZE(tail),
            L"diff-tree --root --no-commit-id -r --name-only --no-renames --diff-merges=first-parent -z %s --", commit_revision))) return SCAN_COMMAND_LIMIT;
    } else if (kind == SCAN_COMMIT_DIFF) {
        if (!revision_id(commit_revision) || !relative || !safe_relative(relative, TRUE)) return SCAN_INVALID_TARGET;
        if (FAILED(StringCchPrintfW(tail, ARRAYSIZE(tail),
            L"show --format= --no-ext-diff --no-textconv --no-color --no-renames --no-relative --ignore-submodules=all --diff-merges=first-parent --unified=3 %s -- \"%s\"", commit_revision, relative))) return SCAN_COMMAND_LIMIT;
    } else if (kind == SCAN_WORK_DIFF || kind == SCAN_INDEX_DIFF || kind == SCAN_UNSTAGED_DIFF) {
        BY_HANDLE_FILE_INFORMATION info;
        target = open_work_file(path, relative, TRUE, &info);
        if (target == INVALID_HANDLE_VALUE) return SCAN_INVALID_TARGET;
        if (FAILED(StringCchPrintfW(tail, ARRAYSIZE(tail),
                L"diff --no-ext-diff --no-textconv --no-color --no-renames --no-relative --ignore-submodules=all --unified=3 %s -- \"%s\"",
                kind == SCAN_INDEX_DIFF ? L"--cached HEAD" : kind == SCAN_UNSTAGED_DIFF ? L"" : L"HEAD", relative))) {
            CloseHandle(target);
            return SCAN_COMMAND_LIMIT;
        }
    } else {
        const WCHAR *args = kind == SCAN_CONFIG ? L"config --local --null --list --no-includes" :
            kind == SCAN_WORK_STATUS ? L"status --porcelain=v2 -z --branch --untracked-files=all --ignore-submodules=all --no-renames --no-ahead-behind" :
            L"status --porcelain=v2 -z --branch --untracked-files=normal --ignore-submodules=all --no-renames --no-ahead-behind";
        if (FAILED(StringCchCopyW(tail, ARRAYSIZE(tail), args))) return SCAN_COMMAND_LIMIT;
    }
    if (FAILED(StringCchPrintfW(command, ARRAYSIZE(command),
            L"\"%s\" --no-replace-objects --no-optional-locks --literal-pathspecs --no-pager -c core.fsmonitor=false -c core.untrackedCache=false -c status.submoduleSummary=false -C \"%s\" --git-dir=\"%s\\.git\" --work-tree=\"%s\" %s", exe, path, path, path, tail))) {
        if (target != INVALID_HANDLE_VALUE) CloseHandle(target);
        return SCAN_COMMAND_LIMIT;
    }
    HANDLE job = CreateJobObjectW(NULL, NULL), read = NULL, write = NULL, nul = INVALID_HANDLE_VALUE;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    PROCESS_INFORMATION child = {0};
    STARTUPINFOW startup = {0};
    startup.cb = sizeof(startup);
    char *output = malloc(MAX_SCAN);
    DWORD total = 0, written = 0, exit_code = 1;
    int result = SCAN_PIPE_SETUP;
    if (!output || !job || !SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) ||
        !CreatePipe(&read, &write, &sa, 0) || !SetHandleInformation(read, HANDLE_FLAG_INHERIT, 0)) goto done;
    nul = CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);
    if (nul == INVALID_HANDLE_VALUE) goto done;
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdInput = nul;
    startup.hStdOutput = write;
    startup.hStdError = nul;
    result = SCAN_CHILD_START;
    if (!CreateProcessW(exe, command, NULL, NULL, TRUE, CREATE_SUSPENDED | CREATE_NO_WINDOW,
            NULL, path, &startup, &child)) goto done;
    CloseHandle(write); write = NULL;
    result = SCAN_CHILD_JOB;
    if (!AssignProcessToJobObject(job, child.hProcess) || ResumeThread(child.hThread) == (DWORD)-1) {
        TerminateProcess(child.hProcess, 1);
        goto done;
    }
    ULONGLONG deadline = GetTickCount64() + (kind == SCAN_CONFIG ? 2000u : kind == SCAN_WORK_DIFF ? 3000u : 10000u);
    /* EOF and process termination are independent events. In particular a
       Windows Git launcher can close stdout before its process is signaled,
       or its child can still own stdout after the launcher exits. Do not
       reject a clean early EOF or accept a partial result on exit alone. */
    BOOL eof = FALSE;
    result = SCAN_TIMEOUT;
    while (GetTickCount64() < deadline) {
        if (!eof) {
            DWORD available = 0, n = 0;
            if (!PeekNamedPipe(read, NULL, 0, NULL, &available, NULL)) {
                if (GetLastError() != ERROR_BROKEN_PIPE) {
                    result = SCAN_PIPE_READ;
                    break;
                }
                eof = TRUE;
            } else if (available > MAX_SCAN - total) {
                result = SCAN_OUTPUT_LIMIT;
                break;
            } else if (available) {
                if (!ReadFile(read, output + total, available, &n, NULL) || n != available) {
                    result = SCAN_PIPE_READ;
                    break;
                }
                total += n;
                continue;
            }
        }
        DWORD state = WaitForSingleObject(child.hProcess, 0);
        if (state == WAIT_FAILED) {
            result = SCAN_CHILD_FAILED;
            break;
        }
        if (eof && state == WAIT_OBJECT_0) {
            result = GetExitCodeProcess(child.hProcess, &exit_code) && exit_code == 0
                ? 0 : SCAN_CHILD_FAILED;
            break;
        }
        Sleep(10);
    }
done:
    if (job) CloseHandle(job); /* kills all remaining descendants before output */
    if (child.hProcess) { WaitForSingleObject(child.hProcess, 1000); CloseHandle(child.hProcess); }
    if (child.hThread) CloseHandle(child.hThread);
    if (read) CloseHandle(read);
    if (write) CloseHandle(write);
    if (nul != INVALID_HANDLE_VALUE) CloseHandle(nul);
    if (result == 0 && (!WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), output, total, &written, NULL) || written != total)) result = SCAN_OUTPUT_WRITE;
    if (target != INVALID_HANDLE_VALUE) CloseHandle(target);
    if (output) SecureZeroMemory(output, MAX_SCAN);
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

/* Bounded local resource observation. The host resolves an explicitly
   authorized checkout and a literal relative path. Reject reparse components,
   alternate streams, device names, multi-linked files and nonordinary handles. */
static BOOL safe_relative(const WCHAR *relative, BOOL project)
{
    size_t len = wcslen(relative);
    if (!len || len > 128 || relative[0] == L'/' || relative[len - 1] == L'/') return FALSE;
    const WCHAR *part = relative;
    for (const WCHAR *p = relative; ; ++p) {
        WCHAR c = *p;
        if (c == L'/' || c == 0) {
            size_t n = (size_t)(p - part);
            if (!n || part[0] == L'.' || part[0] == L' ' || part[n - 1] == L'.' || part[n - 1] == L' ') return FALSE;
            size_t stem = 0;
            while (stem < n && part[stem] != L'.') ++stem;
            if ((stem == 3 && (!_wcsnicmp(part, L"con", 3) || !_wcsnicmp(part, L"prn", 3) ||
                 !_wcsnicmp(part, L"aux", 3) || !_wcsnicmp(part, L"nul", 3))) ||
                (stem == 4 && (!_wcsnicmp(part, L"com", 3) || !_wcsnicmp(part, L"lpt", 3)) &&
                 part[3] >= L'0' && part[3] <= L'9')) return FALSE;
            if (!c) break;
            part = p + 1;
        } else if (!((c >= L'a' && c <= L'z') || (c >= L'A' && c <= L'Z') ||
                     (c >= L'0' && c <= L'9') || c == L'_' || c == L'-' || c == L'.' ||
                     (project && c == L' '))) return FALSE;
    }
    if (project) return TRUE;
    const WCHAR *ext = wcsrchr(part, L'.');
    return ext && (!_wcsicmp(ext, L".ex") || !_wcsicmp(ext, L".exs") || !_wcsicmp(ext, L".c") ||
        !_wcsicmp(ext, L".h") || !_wcsicmp(ext, L".md") || !_wcsicmp(ext, L".txt") || !_wcsicmp(ext, L".py") ||
        !_wcsicmp(ext, L".js") || !_wcsicmp(ext, L".ts"));
}

static HANDLE open_work_file(const WCHAR *root, const WCHAR *relative, BOOL project,
    BY_HANDLE_FILE_INFORMATION *info)
{
    WCHAR base[MAX_PATH], full[MAX_PATH], checked[MAX_PATH], final[MAX_PATH + 4], expected[MAX_PATH + 4];
    if (!safe_relative(relative, project) || !checkout(root, base) ||
        FAILED(StringCchPrintfW(full, MAX_PATH, L"%s\\%s", base, relative))) return INVALID_HANDLE_VALUE;
    for (WCHAR *p = full; *p; ++p) if (*p == L'/') *p = L'\\';
    if (!ordinary_path(full, FALSE, checked) || _wcsicmp(full, checked) ||
        FAILED(StringCchPrintfW(expected, ARRAYSIZE(expected), L"\\\\?\\%s", checked))) return INVALID_HANDLE_VALUE;
    HANDLE file = CreateFileW(checked, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN, NULL);
    if (file == INVALID_HANDLE_VALUE) return file;
    DWORD name_len = GetFinalPathNameByHandleW(file, final, (DWORD)ARRAYSIZE(final), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    if (!name_len || name_len >= (DWORD)ARRAYSIZE(final) || _wcsicmp(final, expected) ||
        GetFileType(file) != FILE_TYPE_DISK || !GetFileInformationByHandle(file, info) ||
        (info->dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)) ||
        info->nNumberOfLinks != 1 || !ordinary_path(full, FALSE, checked)) {
        CloseHandle(file);
        return INVALID_HANDLE_VALUE;
    }
    return file;
}

static int work_read(const WCHAR *root, const WCHAR *relative, BOOL project)
{
    BY_HANDLE_FILE_INFORMATION info;
    HANDLE file = open_work_file(root, relative, project, &info);
    if (file == INVALID_HANDLE_VALUE) return 1;
    DWORD limit = project ? MAX_SCAN : 2048u;
    DWORD read = 0, written = 0;
    BOOL ok = info.nFileSizeHigh == 0 && info.nFileSizeLow <= limit &&
        (project || info.nFileSizeLow > 0);
    char *data = ok ? malloc(info.nFileSizeLow ? info.nFileSizeLow : 1u) : NULL;
    if (!data) ok = FALSE;
    if (ok) ok = ReadFile(file, data, info.nFileSizeLow, &read, NULL) && read == info.nFileSizeLow;
    CloseHandle(file);
    if (ok) ok = WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), data, read, &written, NULL) && written == read;
    if (data) SecureZeroMemory(data, info.nFileSizeLow);
    free(data);
    return ok ? 0 : 1;
}

int jarvis_native_helper(int argc, WCHAR **argv)
{
    WCHAR checked[MAX_PATH];
    if (argc == 2 && !wcscmp(argv[1], L"--jarvis-exchange")) return exchange();
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-profile-check")) return ok_result(profile_check(argv[2]));
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-checkout")) return ok_result(checkout(argv[2], checked));
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-work-read")) return work_read(argv[2], argv[3], FALSE);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-work-excerpt")) return work_read(argv[2], argv[3], TRUE);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-scan")) return scan(argv[2], argv[3], SCAN_STATUS, NULL, NULL);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-work-status")) return scan(argv[2], argv[3], SCAN_WORK_STATUS, NULL, NULL);
    if (argc == 5 && !wcscmp(argv[1], L"--jarvis-work-diff")) return scan(argv[2], argv[3], SCAN_WORK_DIFF, argv[4], NULL);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-config")) return scan(argv[2], argv[3], SCAN_CONFIG, NULL, NULL);
    if (argc == 5 && !wcscmp(argv[1], L"--jarvis-history")) return scan(argv[2], argv[3], SCAN_HISTORY, NULL, argv[4]);
    if (argc == 5 && !wcscmp(argv[1], L"--jarvis-history-one")) return scan(argv[2], argv[3], SCAN_HISTORY_ONE, NULL, argv[4]);
    if (argc == 6 && !wcscmp(argv[1], L"--jarvis-history-distance")) return scan(argv[2], argv[3], SCAN_HISTORY_DISTANCE, argv[5], argv[4]);
    if (argc == 6 && !wcscmp(argv[1], L"--jarvis-history-ancestor")) return scan(argv[2], argv[3], SCAN_HISTORY_ANCESTOR, argv[5], argv[4]);
    if (argc == 5 && !wcscmp(argv[1], L"--jarvis-index-diff")) return scan(argv[2], argv[3], SCAN_INDEX_DIFF, argv[4], NULL);
    if (argc == 5 && !wcscmp(argv[1], L"--jarvis-unstaged-diff")) return scan(argv[2], argv[3], SCAN_UNSTAGED_DIFF, argv[4], NULL);
    if (argc == 5 && !wcscmp(argv[1], L"--jarvis-commit-paths")) return scan(argv[2], argv[3], SCAN_COMMIT_PATHS, NULL, argv[4]);
    if (argc == 6 && !wcscmp(argv[1], L"--jarvis-commit-diff")) return scan(argv[2], argv[3], SCAN_COMMIT_DIFF, argv[5], argv[4]);
    return 1;
}
