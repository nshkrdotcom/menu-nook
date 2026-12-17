#include <winsock2.h>
#include <ws2tcpip.h>
#include "jarvis_native.h"
#include "jarvis_workstation.h"
#include "replay.h"
#include "jarvis_review_wire.h"
#include "jarvis_delivery.h"
#include "jarvis_uia.h"
#include <io.h>
#include <fcntl.h>
#include <inttypes.h>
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

#define DELIVERY_LIMIT (64ULL * 1024ULL * 1024ULL)
#define ACTIVITY_FRAME 512
#define FRAME JARVIS_REVIEW_FRAME
#define CONSENT_TTL 2000ULL
#define CARD_TTL 2000ULL
#define MAX_SCAN 262144u
#define CONSOLE L"http://127.0.0.1:47291/jarvis"

static CRITICAL_SECTION guard;
static HANDLE stop_event, server_thread, observation_thread;
static ULONGLONG last_observation_request, last_live_request;
static BOOL enabled, paused;
typedef enum { DESKTOP_UNKNOWN, DESKTOP_INACTIVE, DESKTOP_LOCKED, DESKTOP_UNLOCKED } DesktopState;
static DesktopState desktop_state;

static BOOL unlocked(void)
{
    return desktop_state == DESKTOP_UNLOCKED;
}
static WCHAR profile[MAX_PATH];
static char boot[33], last_key[65], host_session[33];
/* Longest signed J4 state frame: 500 bytes, including LF. */
enum { J4_STATE_WORST = 2 + 1 + 3*32 + 2*19 + 8 + 21*8 + 56*2 + 9 + 66 };
_Static_assert(J4_STATE_WORST == 500 && J4_STATE_WORST <= 512, "J4 state response exceeds transport budget");
static BOOL recorder_started;
static void try_replay_start(void);
static ULONGLONG revision, last_request, arm_until;
static ULONGLONG last_exchange, last_card_at;
static JarvisReviewFrame review_card;
static WCHAR review_label[JARVIS_REVIEW_LABEL + 1];
static HANDLE automation_thread;
static ActivityMonitor automation;

/* Only per-arm pseudonyms are queued. One head stays stable until the
   reader presents its next volatile cursor. Loss is an explicit gap. */
typedef struct {
    char window[33], target[33];
    ActivityRole role;
    uint64_t utc, first;
} Invocation;
typedef struct {
    Invocation items[32];
    unsigned start, count;
    uint64_t lost_at;
} ActionQueue;
static ActionQueue invocations, retained;
static volatile LONG metrics[STAT_COUNT];

void jarvis_count(ActivityMetric metric)
{
    InterlockedIncrement(&metrics[metric]);
}

/* Counters are cumulative for this tray process. Sample queue depths under
   the existing guard. No allocation or I/O in a UI Automation callback. */
static void sample_metrics(char *out)
{
    static const char hex_digits[] = "0123456789abcdef";
    for (int i = 0; i < STAT_COUNT; ++i) {
        DWORD value = i == STAT_LIVE_DEPTH ? invocations.count :
            i == STAT_RETAINED_DEPTH ? retained.count : (DWORD)InterlockedCompareExchange(&metrics[i], 0, 0);
        for (int shift = 28; shift >= 0; shift -= 4) *out++ = hex_digits[(value >> shift) & 15];
    }
    *out = 0;
}
static BOOL retaining;

static void set_retention_locked(BOOL enabled_for_arm)
{
    retaining = enabled_for_arm;
    if (!retaining) SecureZeroMemory(&retained, sizeof(retained));
}

static void clear_card_locked(void)
{
    SecureZeroMemory(&review_card, sizeof(review_card));
    SecureZeroMemory(review_label, sizeof(review_label));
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
    paused = TRUE;
    replay_authority(0);
    set_retention_locked(FALSE);
    SecureZeroMemory(&invocations, sizeof(invocations));
    arm_until = 0;
    clear_card_locked();
    ++revision;
}

static BOOL hex(const char *s, size_t len)
{
    return strlen(s) == len && strspn(s, "0123456789abcdef") == len;
}

static BOOL mac(const char *key, const char *body, char proof[65])
{
    BCRYPT_ALG_HANDLE algorithm = NULL;
    BCRYPT_HASH_HANDLE hash = NULL;
    UCHAR digest[32];
    static const char digits[] = "0123456789abcdef";
    BOOL ok = BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA256_ALGORITHM, NULL, key ? BCRYPT_ALG_HANDLE_HMAC_FLAG : 0) >= 0 &&
        BCryptCreateHash(algorithm, &hash, NULL, 0, (PUCHAR)key, key ? 64u : 0u, 0) >= 0 &&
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
    const WCHAR *files[] = {L"profile.json", L"guest-collection.json", L"guest-collection.paused", L"guest-collection.epoch", L"wire.key", L"jarvis.sqlite3", L"jarvis.sqlite3-wal",
        L"jarvis.sqlite3-shm", L"jarvis.sqlite3-journal", L"projects.sqlite3", L"projects.sqlite3-wal", L"projects.sqlite3-shm", L"projects.sqlite3-journal", L"journal.sqlite3", L"journal.sqlite3-wal", L"journal.sqlite3-shm", L"journal.sqlite3-journal", L"journal-profile.json", L"identity.key", L"backup.json", L"settings.json", L"locators.json"};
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
    if (FAILED(StringCchPrintfW(full, MAX_PATH, L"%s\\journal-*.sqlite3*", path))) return FALSE;
    WIN32_FIND_DATAW entry;
    HANDLE search = FindFirstFileW(full, &entry);
    if (search == INVALID_HANDLE_VALUE) return GetLastError() == ERROR_FILE_NOT_FOUND;
    BOOL valid = TRUE;
    do {
        const WCHAR *name = entry.cFileName;
        const WCHAR *suffix = wcslen(name) >= 40 ? name + 40 : L"";
        if (wcsncmp(name, L"journal-", 8) || wcsspn(name + 8, L"0123456789abcdef") != 32 ||
            (wcscmp(suffix, L".sqlite3") && wcscmp(suffix, L".sqlite3-wal") &&
             wcscmp(suffix, L".sqlite3-shm") && wcscmp(suffix, L".sqlite3-journal"))) { valid = FALSE; break; }
        WCHAR checked[MAX_PATH];
        if (FAILED(StringCchPrintfW(full, MAX_PATH, L"%s\\%s", path, name)) ||
            !ordinary_path(full, FALSE, checked) || !private_acl(checked)) { valid = FALSE; break; }
    } while (FindNextFileW(search, &entry));
    if (valid && GetLastError() != ERROR_NO_MORE_FILES) valid = FALSE;
    FindClose(search);
    return valid;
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

static BOOL connect_pipe_timeout(HANDLE pipe, DWORD timeout)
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
            if (WaitForMultipleObjects(2, events, FALSE, timeout) == WAIT_OBJECT_0)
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

static void expire_locked(ULONGLONG now)
{
    if ((arm_until && now >= arm_until) ||
        ((!paused || arm_until) && last_exchange && now - last_exchange >= CONSENT_TTL))
        revoke_locked();
    if (last_card_at && now - last_card_at >= CARD_TTL) clear_card_locked();
}

static BOOL answer(char *request, DWORD len, char response[FRAME])
{
    char key[65] = {0}, expected[65] = {0}, body[FRAME];
    JarvisControl f;
    BOOL ok = FALSE;
    if (len < 1 || len > ACTIVITY_FRAME || request[len - 1] != '\n' || memchr(request, 0, len)) return FALSE;
    request[len - 1] = 0;
    char *proof = strrchr(request, ' ');
    if (!proof || !hex(proof + 1, 64) || !read_key(key)) goto done;
    *proof++ = 0;
    if (!mac(key, request, expected) || !equals_secret(proof, expected, 64)) goto done;
    if (!jarvis_control_decode(request, strlen(request), &f)) goto done;
    EnterCriticalSection(&guard);
    ULONGLONG now = GetTickCount64();
    expire_locked(now);
    if (strcmp(last_key, key)) {
        if (f.verb != J4_HELLO) goto unlock;
        if (*last_key) revoke_locked();
        StringCchCopyA(last_key, ARRAYSIZE(last_key), key);
        StringCchCopyA(host_session, ARRAYSIZE(host_session), f.session);
        last_request = 0;
        last_observation_request = last_live_request = 0;
    }
    if (strcmp(host_session, f.session) || f.sequence <= last_request ||
        (f.verb != J4_HELLO && strcmp(boot, f.boot))) goto unlock;
    last_request = f.sequence;
    if (f.verb == J4_HELLO && last_exchange) revoke_locked();
    if (f.verb == J4_DISARM && (!paused || arm_until)) revoke_locked();
    /* Each fresh desktop or provider connection gets a new epoch. The host
       must prepare its journal before any observation can be delivered. */
    if (f.verb == J4_POLL && unlocked() && paused && !arm_until) {
        ++revision;
        arm_until = now + CONSENT_TTL;
    }
    if (f.verb == J4_CONFIRM) {
        if (!unlocked() || f.epoch != revision || !arm_until) goto unlock;
        paused = FALSE;
        arm_until = 0;
        try_replay_start();
        replay_authority(revision);
    }
    last_exchange = now;
    const char *state = desktop_state == DESKTOP_INACTIVE ? "inactive" :
        desktop_state == DESKTOP_UNKNOWN ? "unknown" :
        desktop_state == DESKTOP_LOCKED ? "locked" : arm_until ? "arming" : paused ? "disarmed" : "armed";
    char counts[STAT_COUNT * 8 + 1];
    sample_metrics(counts);
    char recorder[113];
    replay_health(recorder);
    HRESULT formatted = StringCchPrintfA(body, ARRAYSIZE(body), "J4 N %s %llu %s %s %llu %s %s %s",
        host_session, (unsigned long long)f.sequence, boot, f.challenge, revision, state, counts, recorder);
    LeaveCriticalSection(&guard);
    ok = SUCCEEDED(formatted) && mac(key, body, expected) &&
        SUCCEEDED(StringCchPrintfA(response, FRAME, "%s %s\n", body, expected));
    goto done;
unlock:
    LeaveCriticalSection(&guard);
done:
    SecureZeroMemory(key, sizeof(key));
    SecureZeroMemory(expected, sizeof(expected));
    return ok;
}

static BOOL answer_review(char *request, DWORD len, char response[FRAME])
{
    char key[65] = {0}, expected[65] = {0}, body[ACTIVITY_FRAME];
    JarvisReviewFrame frame = {0};
    WCHAR text[JARVIS_REVIEW_TEXT + 1] = {0}, label[JARVIS_REVIEW_LABEL + 1] = {0};
    BOOL ok = FALSE;
    if (len < 1 || len > FRAME || request[len - 1] != '\n' || memchr(request, 0, len)) return FALSE;
    request[len - 1] = 0;
    char *proof = strrchr(request, ' ');
    if (!proof || !hex(proof + 1, 64) || !read_key(key)) goto done;
    *proof++ = 0;
    if (!mac(key, request, expected) || !equals_secret(proof, expected, 64) ||
        !jarvis_review_decode(request, strlen(request), &frame)) goto done;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, frame.label, -1, label, (int)ARRAYSIZE(label)) ||
        (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, frame.text, -1, text, (int)ARRAYSIZE(text)))) goto done;
    EnterCriticalSection(&guard);
    if (paused || frame.epoch != revision || strcmp(last_key, key) || strcmp(frame.session, host_session) ||
        strcmp(frame.boot, boot) || frame.sequence <= last_request || !last_exchange ||
        GetTickCount64() - last_exchange >= CONSENT_TTL) {
        LeaveCriticalSection(&guard);
        goto done;
    }
    last_request = frame.sequence;
    if (!strcmp(frame.state, "rearm")) revoke_locked();
    else {
        SecureZeroMemory(&review_card, sizeof(review_card));
        review_card = frame;
        StringCchCopyW(review_label, ARRAYSIZE(review_label), label);
        last_card_at = GetTickCount64();
    }
    LeaveCriticalSection(&guard);
    ok = SUCCEEDED(StringCchPrintfA(body, ARRAYSIZE(body), "J4 N %s %llu %s %s %llu card %s accepted",
        frame.session, (unsigned long long)frame.sequence, frame.boot, frame.challenge, (unsigned long long)frame.epoch, frame.revision)) &&
        mac(key, body, expected) && SUCCEEDED(StringCchPrintfA(response, FRAME, "%s %s\n", body, expected));
done:
    SecureZeroMemory(key, sizeof(key));
    SecureZeroMemory(expected, sizeof(expected));
    SecureZeroMemory(&frame, sizeof(frame));
    SecureZeroMemory(text, sizeof(text));
    SecureZeroMemory(label, sizeof(label));
    return ok;
}

/* Identify the directory by its filesystem identity. A disposable pair and
   the installed tray must never route each other's activity requests. */
static BOOL pipe_name(const WCHAR *directory, BOOL observations, WCHAR name[128])
{
    WCHAR path[MAX_PATH];
    BY_HANDLE_FILE_INFORMATION info;
    if (!ordinary_path(directory, TRUE, path)) return FALSE;
    HANDLE dir = CreateFileW(path, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (dir == INVALID_HANDLE_VALUE) return FALSE;
    BOOL ok = GetFileInformationByHandle(dir, &info);
    CloseHandle(dir);
    return ok && !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
        SUCCEEDED(StringCchPrintfW(name, 128, L"\\\\.\\pipe\\menu-nook-jarvis-j%d-%08lx-%08lx%08lx",
            observations ? 5 : 4, info.dwVolumeSerialNumber, info.nFileIndexHigh, info.nFileIndexLow));
}

static DWORD WINAPI server(LPVOID unused)
{
    (void)unused;
    WCHAR name[128];
    if (!pipe_name(profile, FALSE, name)) return 1;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:P(A;;GA;;;OW)", SDDL_REVISION_1, &sd, NULL)) return 1;
    SECURITY_ATTRIBUTES sa = {sizeof(sa), sd, FALSE};
    HANDLE pipe = CreateNamedPipeW(name, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
        1, FRAME, FRAME, 500, &sa);
    LocalFree(sd);
    if (pipe == INVALID_HANDLE_VALUE) return 1;
    while (WaitForSingleObject(stop_event, 0) == WAIT_TIMEOUT) {
        char request[FRAME + 1], response[FRAME];
        DWORD n = 0, written = 0;
        if (connect_pipe_timeout(pipe, INFINITE)) {
            if (io(pipe, FALSE, request, FRAME, &n, 700, stop_event) &&
                ((request[n] = 0, strstr(request, " card ") != NULL) ? answer_review(request, n, response) : answer(request, n, response)) &&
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

/* One private retained producer and one consumer. No generic capture input.
   The installed profile must supply an ordinary protected delivery directory.
   Live focus reads use a distinct request sequence and never enter JD4. */
static const unsigned char desktop_stream[16] = {'d','e','s','k','t','o','p','-','m','e','a','s','u','r','e','d'};

static FILE *open_delivery(const WCHAR *path, DWORD creation)
{
    HANDLE h = CreateFileW(path, GENERIC_READ | GENERIC_WRITE | READ_CONTROL, FILE_SHARE_READ,
        NULL, creation, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (h == INVALID_HANDLE_VALUE) return NULL;
    BY_HANDLE_FILE_INFORMATION info;
    WCHAR final_path[MAX_PATH + 4];
    DWORD n = GetFinalPathNameByHandleW(h, final_path, ARRAYSIZE(final_path), FILE_NAME_NORMALIZED);
    if (!n || n <= 4 || n >= ARRAYSIZE(final_path) || _wcsicmp(final_path + 4, path) ||
        GetFileType(h) != FILE_TYPE_DISK || !GetFileInformationByHandle(h, &info) ||
        info.nNumberOfLinks != 1 || (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) ||
        !private_acl((WCHAR *)path)) {
        CloseHandle(h); return NULL;
    }
    int fd = _open_osfhandle((intptr_t)h, _O_RDWR | _O_BINARY);
    if (fd < 0) { CloseHandle(h); return NULL; }
    FILE *file = _fdopen(fd, "r+b");
    if (!file) _close(fd);
    return file;
}

static BOOL compact_delivery(JarvisDelivery *d, const WCHAR *path)
{
    WCHAR temp[MAX_PATH], checked[MAX_PATH];
    if (FAILED(StringCchPrintfW(temp, MAX_PATH, L"%s.new", path))) return FALSE;
    if (GetFileAttributesW(temp) != INVALID_FILE_ATTRIBUTES) {
        if (!ordinary_path(temp, FALSE, checked) || !private_acl(checked) || !DeleteFileW(checked)) return FALSE;
    }
    FILE *replacement = open_delivery(temp, CREATE_NEW);
    if (!replacement) return FALSE;
    BOOL prepared = delivery_repack(d, replacement);
    if (fclose(replacement)) prepared = FALSE;
    if (!prepared) { (void)DeleteFileW(temp); return FALSE; }
    fclose(d->file); d->file = NULL;
    BOOL published = MoveFileExW(temp, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    FILE *file = open_delivery(path, OPEN_EXISTING);
    if (!file) return FALSE;
    if (!delivery_open(d, file, desktop_stream, DELIVERY_LIMIT)) return FALSE;
    if (!published) (void)DeleteFileW(temp);
    return published;
}

static BOOL observation_binding(const JarvisObserve *f, const char *key, BOOL consume)
{
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    BOOL ok = unlocked() && !paused && !arm_until && revision == f->epoch &&
        !strcmp(boot, f->boot) && !strcmp(host_session, f->host) &&
        *last_key && equals_secret(last_key, key, 64);
    if (ok && consume) {
        ULONGLONG *last = f->verb == OBS_LIVE ? &last_live_request : &last_observation_request;
        ok = f->sequence > *last;
        if (ok) {
            *last = f->sequence;
            if (f->verb == OBS_COLLECT || f->verb == OBS_READ)
                set_retention_locked(f->verb == OBS_COLLECT);
        }
    }
    LeaveCriticalSection(&guard);
    return ok;
}

static uint64_t observation_time(void)
{
    FILETIME time; ULARGE_INTEGER ticks;
    GetSystemTimeAsFileTime(&time); ticks.LowPart = time.dwLowDateTime; ticks.HighPart = time.dwHighDateTime;
    if (ticks.QuadPart < 116444736000000000ULL) return 0;
    return (ticks.QuadPart - 116444736000000000ULL) / 10ULL;
}

/* Only a per-arm pseudonym crosses the pipe. Never read a title or control value.
   A disappearing, protected or unverifiable foreground becomes a coverage gap. */
static BOOL window_identity(HWND window, const JarvisObserve *f, const char *key, char id[65])
{
    DWORD pid = 0, affinity = 0;
    if (!window || !IsWindowVisible(window) || IsIconic(window) ||
        !GetWindowThreadProcessId(window, &pid) || !pid ||
        !GetWindowDisplayAffinity(window, &affinity) || affinity != WDA_NONE) return FALSE;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return FALSE;
    FILETIME created, exit_time, kernel, user;
    BOOL ok = GetProcessTimes(process, &created, &exit_time, &kernel, &user);
    CloseHandle(process);
    DWORD current = 0;
    if (!ok || !GetWindowThreadProcessId(window, &current) ||
        current != pid) return FALSE;
    char identity[160];
    int n = snprintf(identity, sizeof(identity), "focus %s %" PRIu64 " %p %lu %lu %lu",
        f->boot, f->epoch, (void *)window, pid, created.dwHighDateTime, created.dwLowDateTime);
    if (n <= 0 || (size_t)n >= sizeof(identity) || !mac(key, identity, id)) return FALSE;
    id[32] = 0;
    return TRUE;
}

static void enqueue_invocation(ActionQueue *q, const Invocation *event)
{
    if (q->lost_at || q->count == ARRAYSIZE(q->items)) {
        jarvis_count(STAT_OVERFLOW);
        if (!q->lost_at) q->lost_at = event->utc;
        return;
    }
    unsigned tail = (q->start + q->count) % ARRAYSIZE(q->items);
    q->items[tail] = *event;
    ++q->count;
}

static void accept_action_locked(const Invocation *event, BOOL eligible)
{
    enqueue_invocation(&invocations, event);
    jarvis_count(STAT_ACTIONS);
    if (eligible && retaining) {
        jarvis_count(STAT_RETAINED);
        enqueue_invocation(&retained, event);
    }
}

static void remove_head(ActionQueue *q)
{
    SecureZeroMemory(&q->items[q->start], sizeof(Invocation));
    q->start = (q->start + 1) % ARRAYSIZE(q->items);
    --q->count;
}

static void mark_loss(ActionQueue *q)
{
    if (q->lost_at && q->count < ARRAYSIZE(q->items)) {
        Invocation gap = {0};
        gap.utc = q->lost_at;
        q->lost_at = 0;
        enqueue_invocation(q, &gap);
    }
}

static BOOL next_invocation(uint64_t first, Invocation *event)
{
    if (invocations.count) {
        Invocation *head = &invocations.items[invocations.start];
        if (head->first && first != head->first) {
            if (first != head->first + 1) {
                SecureZeroMemory(&invocations, sizeof(invocations));
                invocations.lost_at = observation_time();
            } else {
                remove_head(&invocations);
            }
        }
    }
    mark_loss(&invocations);
    if (!invocations.count) return FALSE;
    Invocation *head = &invocations.items[invocations.start];
    head->first = first;
    *event = *head;
    return TRUE;
}

static BOOL active_window(ActivityWindow *binding)
{
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    binding->epoch = unlocked() && !paused && !arm_until && *last_key ? revision : 0;
    LeaveCriticalSection(&guard);
    if (!binding->epoch) return FALSE;
    binding->window = GetForegroundWindow();
    DWORD affinity = 0;
    return binding->window && IsWindowVisible(binding->window) && !IsIconic(binding->window) &&
        GetWindowThreadProcessId(binding->window, &binding->process) &&
        binding->process != GetCurrentProcessId() &&
        GetWindowDisplayAffinity(binding->window, &affinity) && affinity == WDA_NONE;
}

static BOOL current_window(const ActivityWindow *expected)
{
    ActivityWindow current = {0};
    return automation.current(&current) && current.window == expected->window &&
        current.process == expected->process && current.epoch == expected->epoch;
}

static BOOL identify_action(const ActivityWindow *binding, const int *ids, unsigned count,
                            const JarvisObserve *f, const char *key, Invocation *event)
{
    char id[65], target[65], material[320];
    DWORD pid = 0;
    if (!ids || count < 1 || count > 32 || binding->epoch != f->epoch ||
        !GetWindowThreadProcessId(binding->window, &pid) || pid != binding->process ||
        !window_identity(binding->window, f, key, id)) return FALSE;
    int len = snprintf(material, sizeof(material), "control %s ", id);
    if (len <= 0 || (size_t)len + 8 * count >= sizeof(material)) return FALSE;
    for (unsigned i = 0; i < count; ++i) {
        if (snprintf(material + len, sizeof(material) - len, "%08x", (unsigned)ids[i]) != 8)
            return FALSE;
        len += 8;
    }
    if (!mac(key, material, target)) return FALSE;
    memcpy(event->window, id, 33);
    memcpy(event->target, target, 32);
    event->target[32] = 0;
    event->utc = observation_time();
    return event->utc != 0;
}

static void observed_action(const ActivityWindow *binding, ActivityRole role, const int *ids, unsigned count)
{
    JarvisObserve f = {0};
    char key[65];
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    BOOL active = unlocked() && !paused && !arm_until && *last_key && revision == binding->epoch;
    BOOL eligible = retaining;
    if (active) {
        f.epoch = revision;
        memcpy(f.boot, boot, sizeof(f.boot));
        memcpy(key, last_key, sizeof(key));
    }
    LeaveCriticalSection(&guard);
    if (!active) { jarvis_count(STAT_STALE); return; }
    Invocation event = {0};
    event.role = role;
    BOOL ok = current_window(binding) &&
        identify_action(binding, ids, count, &f, key, &event);
    SecureZeroMemory(key, sizeof(key));
    if (!ok || !current_window(binding)) { jarvis_count(STAT_STALE); return; }
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    if (unlocked() && !paused && !arm_until && f.epoch == revision) accept_action_locked(&event, eligible);
    else jarvis_count(STAT_STALE);
    LeaveCriticalSection(&guard);
}

static Invocation focus_sample(const JarvisObserve *f, const char *key, HWND expected)
{
    Invocation event = {0};
    ActivityWindow current = {0};
    char id[65];
    if (automation.current(&current) && current.epoch == f->epoch &&
        (!expected || expected == current.window) &&
        window_identity(current.window, f, key, id) && current_window(&current))
        memcpy(event.window, id, 33);
    event.role = *event.window ? ACT_FOCUS : ACT_GAP;
    event.utc = observation_time();
    return event;
}

/* The tray message loop owns registration and removal. A late notification
   cannot identify an intervening foreground. Record the missing interval. */
static HWINEVENTHOOK focus_hook;
static ULONGLONG focus_epoch;

static void record_foreground(HWND expected, ULONGLONG epoch)
{
    JarvisObserve frame = {0};
    char key[65] = {0};
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    if (unlocked() && !paused && !arm_until && *last_key && revision == epoch) {
        frame.epoch = epoch;
        memcpy(frame.boot, boot, sizeof(frame.boot));
        memcpy(key, last_key, sizeof(key));
    }
    LeaveCriticalSection(&guard);
    if (!frame.epoch) return;
    Invocation event = focus_sample(&frame, key, expected);
    SecureZeroMemory(key, sizeof(key));
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    if (event.utc && unlocked() && !paused && !arm_until && revision == epoch)
        enqueue_invocation(&invocations, &event);
    LeaveCriticalSection(&guard);
}

static void CALLBACK foreground_changed(HWINEVENTHOOK hook, DWORD event, HWND window,
                                        LONG object, LONG child, DWORD thread, DWORD time)
{
    (void)object; (void)child; (void)thread; (void)time;
    if (hook == focus_hook && event == EVENT_SYSTEM_FOREGROUND && window) {
        jarvis_count(STAT_FOCUS_CHANGES);
        record_foreground(window, focus_epoch);
    }
}

static void track_foreground(ULONGLONG epoch)
{
    if (focus_hook && focus_epoch == epoch) return;
    if (focus_hook) UnhookWinEvent(focus_hook);
    focus_hook = NULL;
    focus_epoch = epoch;
    if (epoch)
        focus_hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND,
            NULL, foreground_changed, 0, 0, WINEVENT_OUTOFCONTEXT);
    if (epoch && !focus_hook) jarvis_count(STAT_HOOK_ERRORS);
}

static BOOL observation_answer(JarvisDelivery *delivery, char *request, DWORD len,
                               char *response, DWORD *size, JarvisObserve *f, char key[65])
{
    char proof[65], expected[65], header[256];
    if (!len || len >= JARVIS_OBSERVE_REQUEST || request[len - 1] != '\n' || memchr(request, 0, len)) return FALSE;
    request[len - 1] = 0;
    char *provided = strrchr(request, ' ');
    if (!provided || !hex(provided + 1, 64)) return FALSE;
    *provided++ = 0;
    if (!mac(key, request, expected) || !equals_secret(provided, expected, 64) ||
        !observe_decode(request, strlen(request), f) || !observation_binding(f, key, TRUE)) return FALSE;
    JarvisPage page = {0};
    const char *status = "empty";
    char *payload = response + 256;
    if (f->verb == OBS_LIVE) {
        Invocation event = {0};
        EnterCriticalSection(&guard);
        BOOL pending = unlocked() && !paused && !arm_until && revision == f->epoch &&
            next_invocation(f->first, &event);
        LeaveCriticalSection(&guard);
        if (!pending) event = focus_sample(f, key, NULL);
        page.length = (uint32_t)observe_live(payload, JARVIS_OBSERVE_BODY, f,
            *event.window ? event.window : NULL, event.role, *event.target ? event.target : NULL, event.utc);
        if (!page.length) return FALSE;
        page.first = f->first;
        page.count = 1;
        status = pending ? "live" : "sample";
    } else if (delivery->fault) status = "unavailable";
    else if ((f->verb == OBS_READ || f->verb == OBS_COLLECT) && delivery->pages) {
        if (delivery_read(delivery, &page, (unsigned char *)payload, JARVIS_OBSERVE_BODY)) status = "page";
        else status = "unavailable";
    } else if (f->verb == OBS_ACK) {
        JarvisPage committed = {f->first, f->count, f->length, f->checksum};
        if (delivery_ack(delivery, &committed)) status = "committed";
        else status = "unavailable";
    }
    if (strcmp(status, "page") && f->verb != OBS_LIVE) memset(&page, 0, sizeof(page));
    int h = snprintf(header, sizeof(header), "J5 N %s %s %" PRIu64 " %" PRIu64 " %s %" PRIu64 " %u %u %u\n",
        f->host, f->boot, f->epoch, f->sequence, status, page.first, page.count, page.length, page.checksum);
    if (h <= 0 || (size_t)h >= sizeof(header) || !observation_binding(f, key, FALSE)) return FALSE;
    memmove(response + h, payload, page.length);
    memcpy(response, header, (size_t)h);
    size_t body = (size_t)h + page.length;
    response[body] = 0;
    if (memchr(response, 0, body) || !mac(key, response, proof)) return FALSE;
    memcpy(response + body, proof, 64);
    *size = (DWORD)(body + 64);
    SecureZeroMemory(expected, sizeof(expected)); SecureZeroMemory(proof, sizeof(proof));
    return TRUE;
}

/* Only the observation server consumes this queue. Keep the head until JD4
   commits it, and never hold the consent lock across a filesystem operation. */
static void save_action(JarvisDelivery *d, ULONGLONG epoch)
{
    Invocation event = {0};
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    if (retaining && epoch == revision) {
        mark_loss(&retained);
        if (retained.count) event = retained.items[retained.start];
    }
    LeaveCriticalSection(&guard);
    if (!event.utc) return;
    char bytes[1024];
    size_t n = observe_action(bytes, sizeof(bytes), boot, d->next,
        *event.window ? event.window : NULL, event.role, *event.target ? event.target : NULL, event.utc);
    if (n && delivery_save(d, d->next, 1, (const unsigned char *)bytes, (uint32_t)n)) {
        EnterCriticalSection(&guard);
        jarvis_count(STAT_SAVED);
        if (retaining && epoch == revision && retained.count) remove_head(&retained);
        LeaveCriticalSection(&guard);
    } else jarvis_count(STAT_SAVE_ERRORS);
    SecureZeroMemory(bytes, sizeof(bytes));
}

static void observation_tick(JarvisDelivery *d, ULONGLONG *observed_epoch, BOOL *gap_saved)
{
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    ULONGLONG epoch = unlocked() && !paused && !arm_until ? revision : 0;
    LeaveCriticalSection(&guard);
    if (!epoch || d->fault) return;
    if (epoch == *observed_epoch) {
        save_action(d, epoch);
        return;
    }
    uint64_t utc = observation_time();
    if (!utc) return;
    char bytes[2048];
    if (!*gap_saved && d->next > 1) {
        size_t n = observe_lifecycle(bytes, sizeof(bytes), boot, epoch, d->next, utc, true);
        if (!n || !delivery_save(d, d->next, 1, (const unsigned char *)bytes, (uint32_t)n)) return;
        *gap_saved = TRUE;
    }
    size_t n = observe_lifecycle(bytes, sizeof(bytes), boot, epoch, d->next, utc, false);
    if (n && delivery_save(d, d->next, 2, (const unsigned char *)bytes, (uint32_t)n)) {
        *observed_epoch = epoch; *gap_saved = FALSE;
    }
    SecureZeroMemory(bytes, sizeof(bytes));
}

static DWORD WINAPI observation_server(LPVOID unused)
{
    (void)unused;
    WCHAR folder[MAX_PATH], path[MAX_PATH], checked[MAX_PATH], name[128];
    if (!pipe_name(profile, TRUE, name) || FAILED(StringCchPrintfW(folder, MAX_PATH, L"%s\\delivery", profile)) ||
        !ordinary_path(folder, TRUE, checked) || !private_acl(checked) ||
        FAILED(StringCchPrintfW(path, MAX_PATH, L"%s\\desktop.jd4", checked))) return 1;
    FILE *file = open_delivery(path, OPEN_ALWAYS);
    if (!file) return 1;
    JarvisDelivery d = {0};
    if (!delivery_open(&d, file, desktop_stream, DELIVERY_LIMIT)) { fclose(file); return 1; }
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:P(A;;GA;;;OW)", SDDL_REVISION_1, &sd, NULL)) { fclose(file); return 1; }
    SECURITY_ATTRIBUTES sa = {sizeof(sa), sd, FALSE};
    HANDLE pipe = CreateNamedPipeW(name, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
        1, JARVIS_OBSERVE_REPLY, JARVIS_OBSERVE_REQUEST, 500, &sa);
    LocalFree(sd);
    if (pipe == INVALID_HANDLE_VALUE) { fclose(file); return 1; }
    char *response = malloc(JARVIS_OBSERVE_REPLY);
    if (!response) { CloseHandle(pipe); fclose(file); return 1; }
    ULONGLONG epoch = 0; BOOL gap_saved = FALSE;
    while (WaitForSingleObject(stop_event, 0) == WAIT_TIMEOUT && d.file) {
        if (d.end > DELIVERY_LIMIT / 2 && d.head > DELIVERY_LIMIT / 4 && !compact_delivery(&d, path)) {
            d.fault = true;
        }
        observation_tick(&d, &epoch, &gap_saved);
        if (connect_pipe_timeout(pipe, 250)) {
            char request[JARVIS_OBSERVE_REQUEST], key[65] = {0};
            DWORD n = 0, size = 0, wrote = 0;
            JarvisObserve f;
            if (io(pipe, FALSE, request, sizeof(request), &n, 700, stop_event) &&
                read_key(key) && observation_answer(&d, request, n, response, &size, &f, key) &&
                observation_binding(&f, key, FALSE) &&
                io(pipe, TRUE, response, size, &wrote, 700, stop_event) && wrote == size) {
                char ack[2]; (void)io(pipe, FALSE, ack, sizeof(ack), &n, 700, stop_event);
            }
            SecureZeroMemory(request, sizeof(request)); SecureZeroMemory(key, sizeof(key));
            SecureZeroMemory(response, JARVIS_OBSERVE_REPLY);
            DisconnectNamedPipe(pipe);
        }
    }
    SecureZeroMemory(response, JARVIS_OBSERVE_REPLY); free(response);
    CloseHandle(pipe); if (d.file) fclose(d.file);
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

/* Separate owner-only sibling, outside the journal and its backup tree. */
static BOOL replay_location(const WCHAR *dir, WCHAR path[MAX_PATH], char identity[65], BOOL create)
{
    WCHAR folder[MAX_PATH], checked[MAX_PATH], key_path[MAX_PATH];
    if (!profile_check(dir) || FAILED(StringCchPrintfW(folder,MAX_PATH,L"%s.replay",dir)) ||
        FAILED(StringCchPrintfW(key_path,MAX_PATH,L"%s\\identity.key",dir))) return FALSE;
    HANDLE h = CreateFileW(key_path,GENERIC_READ,FILE_SHARE_READ,NULL,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,NULL);
    if (h == INVALID_HANDLE_VALUE) return FALSE;
    char key[65]={0}; DWORD n=0;
    BOOL ok=ReadFile(h,key,64,&n,NULL) && n==64 && GetFileSize(h,NULL)==64 && hex(key,64) && mac(NULL,key,identity);
    CloseHandle(h); SecureZeroMemory(key,sizeof(key));
    if (!ok) return FALSE;
    if (create && GetFileAttributesW(folder)==INVALID_FILE_ATTRIBUTES) {
        /* Copy the already validated user/System owner and inheritable DACL,
           protected from the broader sibling parent. OW is not the user SID. */
        PSECURITY_DESCRIPTOR sd=NULL; PSID owner=NULL; PACL acl=NULL;
        SECURITY_DESCRIPTOR descriptor;
        if (GetNamedSecurityInfoW((WCHAR *)dir,SE_FILE_OBJECT,OWNER_SECURITY_INFORMATION|DACL_SECURITY_INFORMATION,
            &owner,NULL,&acl,NULL,&sd)!=ERROR_SUCCESS || !owner || !acl) { if (sd) LocalFree(sd); return FALSE; }
        ok=InitializeSecurityDescriptor(&descriptor,SECURITY_DESCRIPTOR_REVISION) &&
            SetSecurityDescriptorOwner(&descriptor,owner,FALSE) && SetSecurityDescriptorDacl(&descriptor,TRUE,acl,FALSE) &&
            SetSecurityDescriptorControl(&descriptor,SE_DACL_PROTECTED,SE_DACL_PROTECTED);
        SECURITY_ATTRIBUTES sa={sizeof(sa),&descriptor,FALSE};
        if (ok) ok=CreateDirectoryW(folder,&sa) || GetLastError()==ERROR_ALREADY_EXISTS;
        LocalFree(sd); if (!ok) return FALSE;
    }
    if (!ordinary_path(folder,TRUE,checked) || !private_acl(checked)) return FALSE;
    const WCHAR *files[]={L"replay.sqlite3",L"replay.sqlite3-wal",L"replay.sqlite3-shm",L"replay.sqlite3-journal"};
    for (unsigned i=0;i<ARRAYSIZE(files);++i) {
        WCHAR item[MAX_PATH];
        if (FAILED(StringCchPrintfW(item,MAX_PATH,L"%s\\%s",folder,files[i]))) return FALSE;
        if (GetFileAttributesW(item)!=INVALID_FILE_ATTRIBUTES) {
            if (!ordinary_path(item,FALSE,checked) || !private_acl(checked)) return FALSE;
            HANDLE f=CreateFileW(checked,FILE_READ_ATTRIBUTES,FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,
                NULL,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,NULL);
            BY_HANDLE_FILE_INFORMATION info;
            BOOL single=f!=INVALID_HANDLE_VALUE && GetFileInformationByHandle(f,&info) && info.nNumberOfLinks==1 &&
                !(info.dwFileAttributes&(FILE_ATTRIBUTE_REPARSE_POINT|FILE_ATTRIBUTE_DIRECTORY));
            if (f!=INVALID_HANDLE_VALUE) CloseHandle(f);
            if (!single) return FALSE;
        }
    }
    return SUCCEEDED(StringCchPrintfW(path,MAX_PATH,L"%s\\replay.sqlite3",folder));
}

/* Explicit stopped-pair forget. Hold the same singleton and profile file
   handles used by the installed pair; no second running SQLite writer. */
static BOOL replay_forget(const WCHAR *dir, BOOL all, uint64_t from, uint64_t to)
{
    HANDLE tray=CreateMutexW(NULL,FALSE,L"Local\\MenuNook.36d5ac08-a0ce-4fe7-9fe3-8e489e38afa3");
    DWORD exists=GetLastError();
    if (!tray || exists==ERROR_ALREADY_EXISTS) { if (tray) CloseHandle(tray); return FALSE; }
    WCHAR root[MAX_PATH], lockpath[MAX_PATH], checked[MAX_PATH], path[MAX_PATH]; char identity[65];
    BOOL ok=ordinary_path(dir,TRUE,root) && private_acl(root) &&
        SUCCEEDED(StringCchPrintfW(lockpath,MAX_PATH,L"%s\\profile.lock",root));
    HANDLE lock=INVALID_HANDLE_VALUE;
    if (ok) {
        DWORD attr=GetFileAttributesW(lockpath);
        ok=attr==INVALID_FILE_ATTRIBUTES || (ordinary_path(lockpath,FALSE,checked) && private_acl(checked));
    }
    if (ok) {
        lock=CreateFileW(lockpath,GENERIC_READ|GENERIC_WRITE,0,NULL,OPEN_ALWAYS,FILE_FLAG_OPEN_REPARSE_POINT,NULL);
        BY_HANDLE_FILE_INFORMATION info;
        ok=lock!=INVALID_HANDLE_VALUE && GetFileInformationByHandle(lock,&info) && info.nNumberOfLinks==1 &&
            !(info.dwFileAttributes&(FILE_ATTRIBUTE_REPARSE_POINT|FILE_ATTRIBUTE_DIRECTORY));
    }
    if (ok) ok=replay_location(dir,path,identity,FALSE);
    if (ok && !all) ok=replay_forget_range(path,identity,from,to);
    else if (ok) {
        const WCHAR *suffixes[]={L"",L"-wal",L"-shm",L"-journal"};
        for (unsigned i=0;i<ARRAYSIZE(suffixes);++i) {
            WCHAR file[MAX_PATH];
            if (FAILED(StringCchPrintfW(file,MAX_PATH,L"%s%s",path,suffixes[i]))) { ok=FALSE; break; }
            if (!DeleteFileW(file) && GetLastError()!=ERROR_FILE_NOT_FOUND) { ok=FALSE; break; }
        }
    }
    if (lock!=INVALID_HANDLE_VALUE) CloseHandle(lock);
    SecureZeroMemory(identity,sizeof(identity));
    CloseHandle(tray); return ok;
}

static void try_replay_start(void)
{
    if (recorder_started) return;
    WCHAR replay_path[MAX_PATH]; char replay_identity[65];
    recorder_started = replay_location(profile,replay_path,replay_identity,TRUE) && replay_start(replay_path,replay_identity,boot);
    if (!recorder_started) replay_unavailable();
    SecureZeroMemory(replay_identity,sizeof(replay_identity));
}

BOOL jarvis_native_start(HWND window)
{
    if (!profile_location() || !random_hex(boot, 16)) return FALSE;
    InitializeCriticalSection(&guard);
    stop_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    revision = 1;
    paused = TRUE;
    desktop_state = DESKTOP_UNKNOWN;
    arm_until = 0;
    enabled = TRUE;
    if (!stop_event || !(server_thread = CreateThread(NULL, 0, server, NULL, 0, NULL))) {
        if (stop_event) CloseHandle(stop_event);
        enabled = FALSE;
        DeleteCriticalSection(&guard);
        return FALSE;
    }
    EnterCriticalSection(&guard);
    try_replay_start();
    LeaveCriticalSection(&guard);
    automation = (ActivityMonitor){stop_event, active_window, observed_action};
    observation_thread = CreateThread(NULL, 0, observation_server, NULL, 0, NULL);
    automation_thread = CreateThread(NULL, 0, jarvis_uia_monitor, &automation, 0, NULL);
    if (!automation_thread) jarvis_count(STAT_UIA_ERRORS);
    (void)window; /* tray owns WTS registration and watchdog */
    return TRUE;
}

void jarvis_native_stop(HWND window)
{
    if (!enabled) return;
    (void)window;
    replay_authority(0);
    track_foreground(0);
    SetEvent(stop_event);
    if (automation_thread) { WaitForSingleObject(automation_thread, INFINITE); CloseHandle(automation_thread); }
    WaitForSingleObject(server_thread, INFINITE);
    CloseHandle(server_thread);
    if (observation_thread) { WaitForSingleObject(observation_thread, INFINITE); CloseHandle(observation_thread); }
    replay_stop();
    recorder_started=FALSE;
    CloseHandle(stop_event);
    SecureZeroMemory(last_key, sizeof(last_key));
    clear_card_locked();
    DeleteCriticalSection(&guard);
    enabled = FALSE;
}

BOOL jarvis_native_enabled(void) { return enabled; }

static void revoke_desktop(DesktopState state)
{
    if (!enabled) return;
    EnterCriticalSection(&guard);
    desktop_state = state;
    revoke_locked();
    LeaveCriticalSection(&guard);
    track_foreground(0);
}

void jarvis_native_revoke(void)
{
    revoke_desktop(DESKTOP_UNKNOWN);
}

static DesktopState session_state(const WTSINFOEXW *info)
{
    if (info->Level != 1) return DESKTOP_UNKNOWN;
    if (info->Data.WTSInfoExLevel1.SessionState != WTSActive) return DESKTOP_INACTIVE;
    LONG flags = info->Data.WTSInfoExLevel1.SessionFlags;
    if (flags == WTS_SESSIONSTATE_LOCK) return DESKTOP_LOCKED;
    LASTINPUTINFO input = {sizeof(input), 0};
    if (flags == WTS_SESSIONSTATE_UNLOCK && GetLastInputInfo(&input)) return DESKTOP_UNLOCKED;
    return DESKTOP_UNKNOWN;
}

void jarvis_native_sample(UINT event)
{
    if (!enabled) return;
    if (event == WTS_SESSION_LOCK || event == WTS_CONSOLE_DISCONNECT ||
        event == WTS_REMOTE_DISCONNECT || event == WTS_SESSION_LOGOFF) {
        revoke_desktop(event == WTS_SESSION_LOCK ? DESKTOP_LOCKED : DESKTOP_INACTIVE);
        return;
    }
    EnterCriticalSection(&guard);
    expire_locked(GetTickCount64());
    ULONGLONG before = revision;
    LeaveCriticalSection(&guard);

    LPWSTR buffer = NULL;
    DWORD size = 0;
    DesktopState state = DESKTOP_UNKNOWN;
    if (WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION, WTSSessionInfoEx, &buffer, &size) &&
        buffer && size >= sizeof(WTSINFOEXW)) state = session_state((WTSINFOEXW *)buffer);
    if (buffer) WTSFreeMemory(buffer);

    EnterCriticalSection(&guard);
    if (before == revision) {
        desktop_state = state;
        if (!unlocked() && (!paused || arm_until)) revoke_locked();
    }
    ULONGLONG epoch = unlocked() && !paused && !arm_until && *last_key ? revision : 0;
    LeaveCriticalSection(&guard);
    track_foreground(epoch);
}

void jarvis_native_open(HWND window)
{
    if ((INT_PTR)ShellExecuteW(window, L"open", CONSOLE, NULL, NULL, SW_SHOWNORMAL) <= 32)
        MessageBoxW(window, L"Windows could not open the Jarvis page. Open http://127.0.0.1:47291/jarvis in your browser.",
            L"Jarvis", MB_OK | MB_ICONWARNING);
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
    const WCHAR *state = desktop_state == DESKTOP_LOCKED ? L"Locked" : !unlocked() ? L"Waiting for desktop" : paused ? L"Connecting" : !card_fresh_locked() ? L"Recording" :
        !strcmp(review_card.state, "pending") ? L"Review pending" :
        !strcmp(review_card.state, "ready") ? L"Review ready" : L"Recording";
    if (!paused && last_card_at && !strcmp(review_card.state, "paused")) state = L"Host paused";
    StringCchPrintfW(out, cap, L"Jarvis: %s%s%s", state, *review_label ? L" | " : L"", review_label);
    LeaveCriticalSection(&guard);
}

BOOL jarvis_native_connected(void)
{
    if (!enabled) return FALSE;
    EnterCriticalSection(&guard);
    BOOL connected = last_exchange && GetTickCount64() - last_exchange < CONSENT_TTL;
    LeaveCriticalSection(&guard);
    return connected;
}

static int exchange(BOOL observations, const WCHAR *directory)
{
    char request[FRAME + 1], response[JARVIS_OBSERVE_REPLY];
    DWORD capacity = observations ? JARVIS_OBSERVE_REPLY : FRAME;
    WCHAR name[128];
    if (!pipe_name(directory, observations, name)) return 1;
    DWORD n = 0, total = 0, written = 0;
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE), out = GetStdHandle(STD_OUTPUT_HANDLE);
    do {
        if (total >= FRAME || !ReadFile(in, request + total, FRAME - total, &n, NULL) || !n) return 1;
        total += n;
    } while (request[total - 1] != '\n');
    if (!WaitNamedPipeW(name, 400)) return 1;
    HANDLE pipe = CreateFileW(name, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
    if (pipe == INVALID_HANDLE_VALUE) return 1;
    DWORD mode = PIPE_READMODE_MESSAGE;
    BOOL ok = SetNamedPipeHandleState(pipe, &mode, NULL, NULL) &&
        io(pipe, TRUE, request, total, &written, 700, NULL) && written == total &&
        io(pipe, FALSE, response, capacity, &n, 700, NULL) && n && n < capacity &&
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

/* Fixed private selectors, never caller-chosen filenames. */
static BOOL private_target(const WCHAR *dir, const WCHAR *selector, WCHAR path[MAX_PATH])
{
    WCHAR root[MAX_PATH], folder[MAX_PATH], candidate[MAX_PATH];
    const WCHAR *name = NULL;
    if (!ordinary_path(dir, TRUE, root) || !private_acl(root)) return FALSE;
    if (!wcscmp(selector, L"manifest")) name = L"journal-profile.json";
    else if (!wcscmp(selector, L"backup-manifest")) name = L"backup.json";
    else if (!wcscmp(selector, L"backup-settings")) name = L"settings.json";
    else if (!wcscmp(selector, L"backup-locators")) name = L"locators.json";
    else if (!wcscmp(selector, L"identity")) name = L"identity.key";
    else if (!wcscmp(selector, L"guard")) name = L"guard.json";
    else if (!wcscmp(selector, L"profile")) name = L"profile.json";
    else if (!wcscmp(selector, L"memory-key")) name = L"hindsight.key";
    else if (wcslen(selector) == 39 && !wcsncmp(selector, L"editor-", 7) && wcsspn(selector + 7, L"0123456789abcdef") == 32) {
        if (FAILED(StringCchPrintfW(candidate, MAX_PATH, L"%s\\delivery", root)) ||
            !ordinary_path(candidate, TRUE, folder) || !private_acl(folder)) return FALSE;
        return SUCCEEDED(StringCchPrintfW(path, MAX_PATH, L"%s\\editor-%s.page", folder, selector + 7));
    } else if (wcslen(selector) == 44 && !wcsncmp(selector, L"workstation-", 12) && wcsspn(selector + 12, L"0123456789abcdef") == 32) {
        if (FAILED(StringCchPrintfW(candidate, MAX_PATH, L"%s\\delivery", root)) ||
            !ordinary_path(candidate, TRUE, folder) || !private_acl(folder)) return FALSE;
        return SUCCEEDED(StringCchPrintfW(path, MAX_PATH, L"%s\\workstation-%s.page", folder, selector + 12));
    } else if (wcslen(selector) == 44 && !wcsncmp(selector, L"publication-", 12) && wcsspn(selector + 12, L"0123456789abcdef") == 32) {
        if (FAILED(StringCchPrintfW(candidate, MAX_PATH, L"%s\\delivery", root)) ||
            !ordinary_path(candidate, TRUE, folder) || !private_acl(folder)) return FALSE;
        return SUCCEEDED(StringCchPrintfW(path, MAX_PATH, L"%s\\publication-%s.page", folder, selector + 12));
    } else if (wcslen(selector) == 39 && !wcsncmp(selector, L"export-", 7) && wcsspn(selector + 7, L"0123456789abcdef") == 32) {
        if (FAILED(StringCchPrintfW(candidate, MAX_PATH, L"%s\\imports", root)) ||
            !ordinary_path(candidate, TRUE, folder) || !private_acl(folder)) return FALSE;
        return SUCCEEDED(StringCchPrintfW(path, MAX_PATH, L"%s\\%s.json", folder, selector + 7));
    } else if (wcslen(selector) == 64 && wcsspn(selector, L"0123456789abcdef") == 64) {
        if (FAILED(StringCchPrintfW(candidate, MAX_PATH, L"%s\\settings", root)) ||
            !ordinary_path(candidate, TRUE, folder) || !private_acl(folder)) return FALSE;
        return SUCCEEDED(StringCchPrintfW(path, MAX_PATH, L"%s\\%s.json", folder, selector));
    } else return FALSE;
    return SUCCEEDED(StringCchPrintfW(path, MAX_PATH, L"%s\\%s", root, name));
}

static int read_private(const WCHAR *dir, const WCHAR *selector)
{
    WCHAR path[MAX_PATH], checked[MAX_PATH];
    if (!private_target(dir, selector, path) || !ordinary_path(path, FALSE, checked)) return 1;
    HANDLE file = CreateFileW(checked, GENERIC_READ | READ_CONTROL, FILE_SHARE_READ,
        NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (file == INVALID_HANDLE_VALUE) return 1;
    BY_HANDLE_FILE_INFORMATION info = {0}, after;
    WCHAR final_path[MAX_PATH + 4];
    DWORD length = GetFinalPathNameByHandleW(file, final_path, ARRAYSIZE(final_path), FILE_NAME_NORMALIZED);
    DWORD read = 0, written = 0;
    BOOL ok = length > 4 && length < ARRAYSIZE(final_path) && !_wcsicmp(final_path + 4, checked) &&
        GetFileType(file) == FILE_TYPE_DISK && GetFileInformationByHandle(file, &info) &&
        !(info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) &&
        info.nNumberOfLinks == 1 && !info.nFileSizeHigh && info.nFileSizeLow && info.nFileSizeLow <= 65536 &&
        private_acl(checked);
    char *data = ok ? malloc(info.nFileSizeLow) : NULL;
    ok = data && ReadFile(file, data, info.nFileSizeLow, &read, NULL) && read == info.nFileSizeLow &&
        GetFileInformationByHandle(file, &after) && after.nFileSizeLow == read && !after.nFileSizeHigh &&
        !CompareFileTime(&info.ftLastWriteTime, &after.ftLastWriteTime) && after.nNumberOfLinks == 1;
    CloseHandle(file);
    if (ok) ok = WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), data, read, &written, NULL) && written == read;
    if (data) SecureZeroMemory(data, info.nFileSizeLow);
    free(data);
    return ok ? 0 : 1;
}

static int write_private(const WCHAR *dir, const WCHAR *selector)
{
    WCHAR path[MAX_PATH], temp[MAX_PATH], checked[MAX_PATH];
    if (!private_target(dir, selector, path) || !wcscmp(selector, L"profile") || !wcscmp(selector, L"memory-key") || !wcsncmp(selector, L"export-", 7) ||
        FAILED(StringCchPrintfW(temp, MAX_PATH, L"%s.pending", path))) return 1;
    DWORD attr = GetFileAttributesW(path);
    if (attr != INVALID_FILE_ATTRIBUTES) {
        if (wcscmp(selector, L"guard") || !ordinary_path(path, FALSE, checked) || !private_acl(checked)) return 1;
    } else if (GetLastError() != ERROR_FILE_NOT_FOUND) return 1;
    DWORD n = 0, got, written;
    char c;
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    for (unsigned i = 0; ; ++i) {
        if (i > 6 || !ReadFile(in, &c, 1, &got, NULL) || got != 1) return 1;
        if (c == '\n') break;
        if (c < '0' || c > '9') return 1;
        n = n * 10 + (DWORD)(c - '0');
        if (n > 65536) return 1;
    }
    if (!n) return 1;
    char *buf = malloc(n);
    if (!buf) return 1;
    DWORD pos = 0;
    BOOL ok = TRUE;
    while (pos < n) {
        if (!ReadFile(in, buf + pos, n - pos, &got, NULL) || !got) { ok = FALSE; break; }
        pos += got;
    }
    HANDLE file = INVALID_HANDLE_VALUE;
    if (ok) file = CreateFileW(temp, GENERIC_WRITE, 0, NULL, CREATE_NEW,
        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_WRITE_THROUGH | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    ok = file != INVALID_HANDLE_VALUE && WriteFile(file, buf, n, &written, NULL) && written == n && FlushFileBuffers(file);
    SecureZeroMemory(buf, n);
    free(buf);
    if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
    if (!ok || !ordinary_path(temp, FALSE, checked) || !private_acl(checked)) return 1;
    DWORD flags = MOVEFILE_WRITE_THROUGH;
    if (!wcscmp(selector, L"guard")) flags |= MOVEFILE_REPLACE_EXISTING;
    if (!MoveFileExW(temp, path, flags)) return 1;
    return read_private(dir, selector);
}

static int hold_profile(const WCHAR *dir)
{
    WCHAR root[MAX_PATH], path[MAX_PATH], checked[MAX_PATH], final_path[MAX_PATH + 4];
    if (!ordinary_path(dir, TRUE, root) || !private_acl(root) ||
        FAILED(StringCchPrintfW(path, MAX_PATH, L"%s\\profile.lock", root))) return 1;
    DWORD attr = GetFileAttributesW(path);
    if (attr != INVALID_FILE_ATTRIBUTES && (!ordinary_path(path, FALSE, checked) || !private_acl(checked))) return 1;
    HANDLE file = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (file == INVALID_HANDLE_VALUE) return 1;
    BY_HANDLE_FILE_INFORMATION info;
    DWORD length = GetFinalPathNameByHandleW(file, final_path, ARRAYSIZE(final_path), FILE_NAME_NORMALIZED), n;
    BOOL ok = length > 4 && length < ARRAYSIZE(final_path) && !_wcsicmp(final_path + 4, path) &&
        GetFileInformationByHandle(file, &info) && info.nNumberOfLinks == 1 &&
        !(info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT));
    if (ok) ok = WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), "LOCKED\n", 7, &n, NULL) && n == 7;
    // Keep the same exclusive handle while serving bounded volume probes.
    char c;
    while (ok && ReadFile(GetStdHandle(STD_INPUT_HANDLE), &c, 1, &n, NULL) && n == 1) {
        ULARGE_INTEGER available;
        char reply[32];
        if (c != 'S' || !GetDiskFreeSpaceExW(root, &available, NULL, NULL) ||
            FAILED(StringCchPrintfA(reply, ARRAYSIZE(reply), "%llu\n", available.QuadPart))) {
            ok = FALSE;
            break;
        }
        DWORD size = (DWORD)strlen(reply);
        ok = WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), reply, size, &n, NULL) && n == size;
    }
    CloseHandle(file);
    return ok ? 0 : 1;
}

/* Explicit isolated editor relay. Only the fixed loopback listener is used;
   challenge authentication precedes forwarding any editor payload. */
static BOOL socket_write(SOCKET socket, const char *data, int size)
{
    while (size > 0) {
        int n = send(socket, data, size, 0);
        if (n <= 0) return FALSE;
        data += n; size -= n;
    }
    return TRUE;
}
static BOOL socket_line(SOCKET socket, char *data, int capacity)
{
    for (int i = 0; i < capacity - 1; ++i) {
        if (recv(socket, data + i, 1, 0) != 1) return FALSE;
        if (data[i] == '\n') { data[i] = 0; return TRUE; }
    }
    return FALSE;
}
static DWORD WINAPI editor_forward(LPVOID argument)
{
    SOCKET socket = *(SOCKET *)argument;
    char bytes[4096]; DWORD read;
    while (ReadFile(GetStdHandle(STD_INPUT_HANDLE), bytes, sizeof(bytes), &read, NULL) && read &&
           socket_write(socket, bytes, (int)read)) { }
    SecureZeroMemory(bytes, sizeof(bytes));
    shutdown(socket, SD_BOTH);
    return 0;
}
static int editor_relay(const WCHAR *selector)
{
    if (wcslen(selector) != 32 || wcsspn(selector, L"0123456789abcdef") != 32) return 1;
    WCHAR local[MAX_PATH]; DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", local, MAX_PATH);
    if (!n || n >= MAX_PATH || FAILED(StringCchPrintfW(profile, MAX_PATH, L"%s\\Menu Nook\\Jarvis", local)) || !profile_check(profile)) return 1;
    char key[65] = {0}, id[33], challenge[80], response[80], request[200], proof[65];
    if (!read_key(key) || WideCharToMultiByte(CP_UTF8, 0, selector, -1, id, sizeof(id), NULL, NULL) != 33) return 1;
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2,2), &wsa)) { SecureZeroMemory(key, sizeof(key)); return 1; }
    SOCKET socket = INVALID_SOCKET;
    HANDLE input = NULL;
    BOOL ok = FALSE;
    struct sockaddr_in endpoint = {0};
    endpoint.sin_family = AF_INET; endpoint.sin_port = htons(47293); endpoint.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    /* The relay reads and writes concurrently. Winsock also requires the
       overlapped attribute for the handshake receive timeout to take effect. */
    socket = WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_OVERLAPPED);
    if (socket == INVALID_SOCKET || connect(socket, (struct sockaddr *)&endpoint, sizeof(endpoint))) goto done;
    DWORD timeout = 2000;
    if (setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, (const char *)&timeout, sizeof(timeout)) ||
        !socket_line(socket, challenge, sizeof(challenge)) || !hex(challenge, 32)) goto done;
    int length = snprintf(request, sizeof(request), "JER1 %s %s", id, challenge);
    if (length < 0 || (size_t)length >= sizeof(request) || !mac(key, request, proof)) goto done;
    int total = snprintf(request + length, sizeof(request) - (size_t)length, " %s\n", proof);
    if (total <= 0 || (size_t)(length + total) >= sizeof(request) || !socket_write(socket, request, length + total) ||
        !socket_line(socket, response, sizeof(response))) goto done;
    length = snprintf(request, sizeof(request), "JER1 OK %s %s", id, challenge);
    if (length <= 0 || (size_t)length >= sizeof(request) || !mac(key, request, proof) ||
        strncmp(response, "OK ", 3) || !hex(response + 3, 64) || !equals_secret(response + 3, proof, 64)) goto done;
    SecureZeroMemory(key, sizeof(key)); SecureZeroMemory(proof, sizeof(proof));
    timeout = 0;
    if (setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, (const char *)&timeout, sizeof(timeout))) goto done;
    input = CreateThread(NULL, 0, editor_forward, &socket, 0, NULL);
    if (!input) goto done;
    char bytes[4096]; int got; DWORD written;
    while ((got = recv(socket, bytes, sizeof(bytes), 0)) > 0 &&
           WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), bytes, (DWORD)got, &written, NULL) && written == (DWORD)got) { }
    SecureZeroMemory(bytes, sizeof(bytes));
    ok = TRUE;
done:
    SecureZeroMemory(key, sizeof(key)); SecureZeroMemory(proof, sizeof(proof)); SecureZeroMemory(request, sizeof(request));
    if (socket != INVALID_SOCKET) shutdown(socket, SD_BOTH);
    if (input) { CancelSynchronousIo(input); WaitForSingleObject(input, INFINITE); CloseHandle(input); }
    if (socket != INVALID_SOCKET) closesocket(socket);
    WSACleanup();
    return ok ? 0 : 1;
}

static BOOL replay_utc(const WCHAR *value,uint64_t *out)
{
    uint64_t result=0;
    if (!*value) return FALSE;
    for (;*value;++value) {
        if (*value<L'0' || *value>L'9') return FALSE;
        unsigned digit=(unsigned)(*value-L'0');
        if (result>(UINT64_MAX-digit)/10) return FALSE;
        result=result*10+digit;
    }
    *out=result;
    return result>0 && result<=INT64_MAX;
}

int jarvis_native_helper(int argc, WCHAR **argv)
{
    WCHAR checked[MAX_PATH];
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-selected-window")) return jarvis_selected_window(argv[2], NULL);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-window-read")) return jarvis_selected_window(argv[2], argv[3]);
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-editor-relay")) return editor_relay(argv[2]);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-settings-read")) return read_private(argv[2], argv[3]);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-private-read")) return read_private(argv[2], argv[3]);
    if (argc == 4 && !wcscmp(argv[1], L"--jarvis-private-write")) return write_private(argv[2], argv[3]);
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-profile-lock")) return hold_profile(argv[2]);
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-exchange")) return exchange(FALSE, argv[2]);
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-observe")) return exchange(TRUE, argv[2]);
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-replay-reset")) return ok_result(replay_forget(argv[2],TRUE,0,0));
    if (argc == 5 && !wcscmp(argv[1], L"--jarvis-replay-forget-range")) {
        uint64_t from,to;
        return ok_result(replay_utc(argv[3],&from) && replay_utc(argv[4],&to) && from<to && replay_forget(argv[2],FALSE,from,to));
    }
    if (argc == 3 && !wcscmp(argv[1], L"--jarvis-replay-check")) {
        WCHAR path[MAX_PATH]; char identity[65];
        if (!replay_location(argv[2],path,identity,FALSE)) return 1;
        DWORD written=0;
        return WriteFile(GetStdHandle(STD_OUTPUT_HANDLE),identity,64,&written,NULL) && written==64 ? 0 : 1;
    }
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
