/* Existing private-profile Windows ACL, atomic file and lock operations, isolated from the tray. */
#include <windows.h>
#include <aclapi.h>
#include <strsafe.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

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

/* JournalProfile creates journal.sqlite3 and journal.create-<id>.sqlite3;
   Backup selects journal-<id>.sqlite3 on restore. All have SQLite sidecars. */
static BOOL journal_filename(const WCHAR *name)
{
    if (wcsncmp(name, L"journal", 7)) return FALSE;
    const WCHAR *suffix = name + 7;
    if (*suffix == L'-' || !wcsncmp(suffix, L".create-", 8)) {
        const WCHAR *id = suffix + (*suffix == L'-' ? 1 : 8);
        if (wcsspn(id, L"0123456789abcdef") != 32) return FALSE;
        suffix = id + 32;
    }
    return !wcscmp(suffix, L".sqlite3") || !wcscmp(suffix, L".sqlite3-wal") ||
        !wcscmp(suffix, L".sqlite3-shm") || !wcscmp(suffix, L".sqlite3-journal");
}

static BOOL profile_file_check(const WCHAR *full, const WCHAR *name)
{
    WCHAR checked[MAX_PATH];
    if (!ordinary_path(full, FALSE, checked)) {
        fwprintf(stderr, L"Unsafe profile file path: %ls\n", name);
        return FALSE;
    }
    if (!private_acl(checked)) {
        fwprintf(stderr, L"Profile file ACL rejected: %ls\n", name);
        return FALSE;
    }
    return TRUE;
}

static BOOL profile_check(const WCHAR *dir)
{
    WCHAR path[MAX_PATH], full[MAX_PATH];
    const WCHAR *files[] = {L"profile.json", L"native-collection.json", L"guest-collection.paused",
        L"journal-profile.json", L"identity.key", L"backup.json", L"settings.json", L"locators.json", L"guard.json", L"profile.lock"};
    if (!ordinary_path(dir, TRUE, path) || !private_acl(path)) {
        fputws(L"Profile directory path or ACL rejected\n", stderr);
        return FALSE;
    }
    for (unsigned i = 0; i < ARRAYSIZE(files); ++i) {
        if (FAILED(StringCchPrintfW(full, MAX_PATH, L"%s\\%s", path, files[i]))) return FALSE;
        DWORD attr = GetFileAttributesW(full);
        if (attr == INVALID_FILE_ATTRIBUTES) {
            if (GetLastError() != ERROR_FILE_NOT_FOUND) return FALSE;
            continue;
        }
        if (!profile_file_check(full, files[i])) return FALSE;
    }
    if (FAILED(StringCchPrintfW(full, MAX_PATH, L"%s\\journal*.sqlite3*", path))) return FALSE;
    WIN32_FIND_DATAW entry;
    HANDLE search = FindFirstFileW(full, &entry);
    if (search == INVALID_HANDLE_VALUE) return GetLastError() == ERROR_FILE_NOT_FOUND;
    BOOL valid = TRUE;
    do {
        const WCHAR *name = entry.cFileName;
        if (!journal_filename(name)) {
            fputws(L"Unexpected Journal database name\n", stderr);
            valid = FALSE;
            break;
        }
        if (FAILED(StringCchPrintfW(full, MAX_PATH, L"%s\\%s", path, name)) ||
            !profile_file_check(full, name)) { valid = FALSE; break; }
    } while (FindNextFileW(search, &entry));
    if (valid && GetLastError() != ERROR_NO_MORE_FILES) valid = FALSE;
    FindClose(search);
    return valid;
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
    else if (wcslen(selector) == 44 && !wcsncmp(selector, L"publication-", 12) && wcsspn(selector + 12, L"0123456789abcdef") == 32) {
        if (FAILED(StringCchPrintfW(candidate, MAX_PATH, L"%s\\delivery", root)) ||
            !ordinary_path(candidate, TRUE, folder) || !private_acl(folder)) return FALSE;
        return SUCCEEDED(StringCchPrintfW(path, MAX_PATH, L"%s\\publication-%s.page", folder, selector + 12));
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
    if (!private_target(dir, selector, path) || !wcscmp(selector, L"profile") ||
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

int wmain(int argc, WCHAR **argv)
{
    if (argc == 3 && !wcscmp(argv[1], L"--profile-check")) return ok_result(profile_check(argv[2]));
    if (argc == 3 && !wcscmp(argv[1], L"--profile-lock")) return hold_profile(argv[2]);
    if (argc == 4 && !wcscmp(argv[1], L"--private-read")) return read_private(argv[2], argv[3]);
    if (argc == 4 && !wcscmp(argv[1], L"--private-write")) return write_private(argv[2], argv[3]);
    return 1;
}
