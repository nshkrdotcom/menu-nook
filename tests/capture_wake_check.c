#include "../src/capture.c"
#define CAPTURE_PIPE_NAME L"\\\\.\\pipe\\menu-nook-capture-wake-test"
#define CLIPBOARD_PIPE_NAME L"\\\\.\\pipe\\menu-nook-clipboard-test"
#include "../src/capture_pipe.c"
#include "../src/clipboard.c"
#include "../vendor/yyjson/yyjson.h"
#include <stdio.h>
#include <stdlib.h>
#include <sddl.h>
#include <wchar.h>

static HANDLE fixture_report = INVALID_HANDLE_VALUE;

static void report_line(const char *message)
{
    if (fixture_report != INVALID_HANDLE_VALUE) {
        DWORD written;
        (void)WriteFile(fixture_report,message,(DWORD)strlen(message),&written,NULL);
        (void)FlushFileBuffers(fixture_report);
    }
}

static void require_test(BOOL condition, const char *message)
{
    if (!condition) {
        DWORD error=GetLastError();
        char line[512];
        sprintf_s(line,sizeof(line),"%s (last Win32 error %lu)\n",message,error);
        fputs(line,stderr);
        report_line(line);
        fflush(stdout);
        fflush(stderr);
        ExitProcess(1);
    }
}

/* Elevated diagnostics are written to a fresh, token-named file in the
   invoking user's temp directory. No caller-supplied path or overwrite. */
static void open_report(const char *token)
{
    require_test(strlen(token)==32 && strspn(token,"0123456789abcdef")==32,"invalid report token");
    WCHAR path[MAX_PATH];
    DWORD n=GetTempPathW(ARRAYSIZE(path),path);
    require_test(n>0 && n<ARRAYSIZE(path),"fixture temp path unavailable");
    require_test(swprintf_s(path+n,ARRAYSIZE(path)-n,L"nook-clipboard-%hs.txt",token)>0,"fixture report name");
    fixture_report=CreateFileW(path,GENERIC_WRITE,FILE_SHARE_READ,NULL,CREATE_NEW,FILE_ATTRIBUTE_NORMAL,NULL);
    require_test(fixture_report!=INVALID_HANDLE_VALUE,"fixture report creation failed");
    report_line("Elevated clipboard fixture started.\n");
}

typedef struct {
    HANDLE pipe;
    char buffer[65536];
    DWORD used;
} Reader;

static void connect_test(Reader *reader, const WCHAR *name)
{
    for (int i = 0; i < 200; i++) {
        reader->pipe = CreateFileW(name, GENERIC_READ, 0, NULL, OPEN_EXISTING, 0, NULL);
        if (reader->pipe != INVALID_HANDLE_VALUE) {
            reader->used = 0;
            return;
        }
        Sleep(5);
    }
    require_test(FALSE, "pipe connection timed out");
}

static yyjson_doc *read_batch(Reader *reader, DWORD timeout)
{
    char *buffer = reader->buffer;
    ULONGLONG start = GetTickCount64();
    while (GetTickCount64() - start < timeout) {
        char *newline = memchr(buffer, '\n', reader->used);
        if (newline) {
            DWORD len = (DWORD)(newline - buffer);
            yyjson_doc *doc = yyjson_read(buffer, len, 0);
            require_test(doc != NULL, "invalid NDJSON");
            memmove(buffer, buffer + len + 1, reader->used - len - 1);
            reader->used -= len + 1;
            return doc;
        }
        DWORD ready;
        require_test(PeekNamedPipe(reader->pipe, NULL, 0, NULL, &ready, NULL), "pipe broke while reading");
        if (ready && reader->used < sizeof(reader->buffer)) {
            DWORD read = 0;
            DWORD remaining = (DWORD)sizeof(reader->buffer) - reader->used;
            require_test(ReadFile(reader->pipe, buffer + reader->used, ready < remaining ? ready : remaining, &read, NULL),
                "pipe read failed");
            reader->used += read;
        } else {
            Sleep(1);
        }
    }
    require_test(FALSE, "capture batch timed out");
    return NULL;
}

static yyjson_val *check_hello(yyjson_doc *doc, uint64_t cursor)
{
    yyjson_val *root = yyjson_doc_get_root(doc);
    require_test(yyjson_get_uint(yyjson_obj_get(root, "after_seq")) == cursor, "wrong hello cursor");
    require_test(yyjson_arr_size(yyjson_obj_get(root, "events")) == 0, "hello was not empty");
    return root;
}

static DWORD WINAPI inspect_metadata(void *preview)
{
    inspect(preview);
    return 0;
}

static DWORD WINAPI private_clipboard_worker(void *context)
{
    HDESK desktop = (HDESK)context;
    require_test(SetThreadDesktop(desktop), "could not attach fresh thread to private desktop");
    report_line("Fresh clipboard thread attached to private desktop.\n");
    HWND owner = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, NULL, NULL);
    require_test(owner != NULL, "private clipboard owner creation failed");
    require_test(OpenClipboard(owner), "private clipboard open failed");
    require_test(EmptyClipboard(), "private clipboard clear failed");
    const WCHAR value[] = L"clipboard fixture";
    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, sizeof(value));
    void *data = GlobalLock(memory);
    require_test(data != NULL, "clipboard allocation failed");
    memcpy(data, value, sizeof(value));
    GlobalUnlock(memory);
    require_test(SetClipboardData(CF_UNICODETEXT, memory) != NULL, "write private clipboard failed");
    Preview locked = {
        .change.sequence = GetClipboardSequenceNumber(),
        .count = -1,
        .status = CLIP_UNAVAILABLE
    };
    // An open clipboard still exposes format metadata.
    HANDLE metadata_thread = CreateThread(NULL, 0, inspect_metadata, &locked, 0, NULL);
    require_test(metadata_thread && WaitForSingleObject(metadata_thread, 1000) == WAIT_OBJECT_0,
        "metadata reader did not finish");
    CloseHandle(metadata_thread);
    require_test(locked.status == CLIP_METADATA && (locked.formats & CLIP_FORMAT_TEXT),
        "metadata unavailable while clipboard was open");
    CloseClipboard();

    WCHAR directory[MAX_PATH], ini[MAX_PATH];
    require_test(GetTempPathW(ARRAYSIZE(directory), directory) &&
        GetTempFileNameW(directory, L"nck", 0, ini), "temporary clipboard settings unavailable");
    require_test(WritePrivateProfileStringW(L"capture", L"clipboard_content", L"1", ini),
        "could not opt fixture into clipboard previews");
    clipboard_start(ini);
    DeleteFileW(ini);
    capture_pipe_start();
    static Reader metadata, preview;
    connect_test(&metadata, CAPTURE_PIPE_NAME);
    yyjson_doc_free(read_batch(&metadata, 1000));
    clipboard_queue();
    yyjson_doc *doc = read_batch(&metadata, 1000);
    yyjson_val *row = yyjson_arr_get_first(yyjson_obj_get(yyjson_doc_get_root(doc), "events"));
    const char *type = row ? yyjson_get_str(yyjson_obj_get(row, "t")) : NULL;
    require_test(type && !strcmp(type, "CLIP") &&
        yyjson_get_uint(yyjson_obj_get(row, "f")) == CLIP_CAPTURED &&
        !yyjson_obj_get(row, "text") && !yyjson_obj_get(row, "paths"), "generic pipe must expose only clipboard metadata");
    yyjson_doc_free(doc);
    connect_test(&preview, CLIPBOARD_PIPE_NAME);
    doc = read_batch(&preview, 1000);
    const char *text = yyjson_get_str(yyjson_obj_get(yyjson_doc_get_root(doc), "text"));
    require_test(text && !strcmp(text,"clipboard fixture"), "private clipboard content mismatch");
    yyjson_doc_free(doc);
    CloseHandle(preview.pipe);
    clipboard_reset();
    connect_test(&preview, CLIPBOARD_PIPE_NAME);
    doc = read_batch(&preview, 1000);
    const char *status = yyjson_get_str(yyjson_obj_get(yyjson_doc_get_root(doc), "status"));
    require_test(status && !strcmp(status,"unavailable"), "cleared clipboard preview remained accessible");
    yyjson_doc_free(doc);
    CloseHandle(preview.pipe);
    CloseHandle(metadata.pipe);
    capture_pipe_stop();
    clipboard_stop();
    DestroyWindow(owner);
    return 0;
}

static void check_clipboard_pipe(void)
{
    HWINSTA original_station = GetProcessWindowStation();
    // Explicitly named, fresh station only. Never open the logon station.
    // The creator's default security descriptor is used; CWF_CREATE_ONLY
    // guarantees we cannot attach to someone else's pre-existing clipboard.
    WCHAR name[96];
    require_test(swprintf_s(name,ARRAYSIZE(name),L"MenuNookClipboardTest-%lu-%llu",
        GetCurrentProcessId(),GetTickCount64())>0,"private station name failed");
    HWINSTA station=CreateWindowStationW(name,CWF_CREATE_ONLY,GENERIC_ALL,NULL);
    DWORD error=station?ERROR_SUCCESS:GetLastError();
    if (!station && (error==ERROR_ACCESS_DENIED || error==ERROR_PRIVILEGE_NOT_HELD) &&
        fixture_report==INVALID_HANDLE_VALUE) {
        fprintf(stderr,"Private named clipboard station requires elevation (Win32 %lu).\n",error);
        fflush(stdout); fflush(stderr); ExitProcess(77);
    }
    SetLastError(error);
    require_test(station!=NULL,"could not create exclusive test clipboard station");
    report_line("Exclusive station created.\n");
    require_test(SetProcessWindowStation(station),"could not select test clipboard station");
    USEROBJECTFLAGS flags={0};
    DWORD needed=0;
    WCHAR selected[96];
    HWINSTA current=GetProcessWindowStation();
    require_test(GetUserObjectInformationW(current,UOI_NAME,selected,sizeof(selected),&needed) &&
        !wcscmp(selected,name),"refusing clipboard on mismatched station");
    require_test(GetUserObjectInformationW(current,UOI_FLAGS,&flags,sizeof(flags),&needed) &&
        !(flags.dwFlags&WSF_VISIBLE),"refusing to use an interactive clipboard station");
    report_line("Exclusive noninteractive station selected.\n");
    /* Newly created threads that perform clipboard work must resolve the
       default desktop in this exclusive station, not WinSta0. The original
       console thread may already own windows and cannot switch desktops. */
    HDESK desktop = CreateDesktopW(L"Default", NULL, NULL, 0, GENERIC_ALL, NULL);
    require_test(desktop != NULL, "could not create private default desktop");
    report_line("Private default desktop created.\n");
    HANDLE worker = CreateThread(NULL, 0, private_clipboard_worker, desktop, 0, NULL);
    require_test(worker != NULL, "could not start private clipboard thread");
    require_test(WaitForSingleObject(worker, 15000) == WAIT_OBJECT_0,
        "private clipboard thread did not finish");
    DWORD result = 1;
    require_test(GetExitCodeThread(worker, &result) && result == 0,
        "private clipboard thread failed");
    CloseHandle(worker);
    require_test(CloseDesktop(desktop), "could not close private desktop");
    require_test(SetProcessWindowStation(original_station), "could not restore test window station");
    require_test(CloseWindowStation(station), "could not close private station");
    puts("Clipboard fixture passed: private clipboard, metadata isolation, opt-in snapshot and clear.");
    report_line("PASS: private clipboard, metadata isolation, opt-in snapshot and clear.\n");
}

int main(int argc, char **argv)
{
    if (argc == 3 && !strcmp(argv[1], "--clipboard-only")) {
        open_report(argv[2]);
        check_clipboard_pipe();
        CloseHandle(fixture_report);
        return 0;
    }
    if (argc != 1) return 2;
    WCHAR wide[PREVIEW_BYTES + 3] = {0};
    for (UINT i = 0; i < PREVIEW_BYTES - 1; ++i)
        wide[i] = L'x';
    wide[PREVIEW_BYTES - 1] = 0xd83d;
    wide[PREVIEW_BYTES] = 0xde00;
    Preview sample = {.count = -1, .status = CLIP_UNAVAILABLE};
    read_text(&sample, wide, ARRAYSIZE(wide));
    require_test(sample.status == CLIP_TRUNCATED && strlen(sample.text) == PREVIEW_BYTES - 1,
        "bounded clipboard text split a surrogate pair");
    unsigned char bytes[] = {'"', '\\', '\n', 0};
    char escaped[32] = {0};
    quote(escaped, bytes);
    require_test(!strcmp(escaped, "\"\\\"\\\\\\u000a\""), "clipboard JSON escaping");
    struct {
        DROPFILES header;
        WCHAR paths[16];
    } drop = {{.pFiles = sizeof(DROPFILES), .fWide = TRUE}, L"a\0b\0"};
    sample = (Preview){.count = -1, .status = CLIP_UNAVAILABLE};
    read_files(&sample, (const BYTE *)&drop, sizeof(drop));
    require_test(sample.files && sample.items == 2 && sample.count == 2 &&
        !strcmp(sample.text, "a") && !strcmp(sample.text + 2, "b"), "bounded clipboard file list");
    drop.header.pFiles = 1;
    sample = (Preview){.count = -1, .status = CLIP_UNAVAILABLE};
    read_files(&sample, (const BYTE *)&drop, sizeof(drop));
    require_test(sample.status == CLIP_UNAVAILABLE, "invalid file list offset accepted");

    RAWKEYBOARD key = {.VKey = VK_CONTROL, .Flags = RI_KEY_E0};
    require_test(capture_modifiers(&key) == KEY_MOD_CTRL, "right Ctrl make");
    key = (RAWKEYBOARD){.VKey = VK_SHIFT, .MakeCode = 0x36};
    require_test(capture_modifiers(&key) == (KEY_MOD_CTRL | KEY_MOD_SHIFT), "Ctrl plus right Shift");
    key = (RAWKEYBOARD){.VKey = VK_LSHIFT, .Flags = RI_KEY_BREAK};
    require_test(capture_modifiers(&key) == (KEY_MOD_CTRL | KEY_MOD_SHIFT), "left Shift break cleared right Shift");
    key = (RAWKEYBOARD){.VKey = VK_SHIFT, .MakeCode = 0x36, .Flags = RI_KEY_BREAK};
    require_test(capture_modifiers(&key) == KEY_MOD_CTRL, "right Shift break");
    key = (RAWKEYBOARD){.VKey = VK_CONTROL, .Flags = RI_KEY_E0 | RI_KEY_BREAK};
    require_test(capture_modifiers(&key) == 0, "right Ctrl break");

    capture_pipe_start();
    static Reader readers[CAPTURE_MAX_CLIENTS];
    Reader *client = &readers[0];
    connect_test(client, CAPTURE_PIPE_NAME);
    yyjson_doc *hello = read_batch(client, 1000);
    yyjson_val *first_root = check_hello(hello, 0);
    const char *source = yyjson_get_str(yyjson_obj_get(first_root, "source"));
    require_test(source && *source, "missing source ID");
    for (UINT slot = 1; slot < ARRAYSIZE(readers); ++slot) {
        connect_test(&readers[slot], CAPTURE_PIPE_NAME);
        yyjson_doc *doc = read_batch(&readers[slot], 1000);
        yyjson_val *root = check_hello(doc, 0);
        require_test(!strcmp(source, yyjson_get_str(yyjson_obj_get(root, "source"))), "different source");
        yyjson_doc_free(doc);
    }
    HANDLE extra = CreateFileW(CAPTURE_PIPE_NAME, GENERIC_READ, 0, NULL, OPEN_EXISTING, 0, NULL);
    require_test(extra == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY, "fifth client admitted");

    /* Fill several batches while holding the ring lock so draining starts with a real backlog. */
    AcquireSRWLockExclusive(&g_lock);
    for (int i = 0; i < 250; i++)
        push_event_locked(EV_MOUSE_MOVE, 0, i, 2, 3, 4);
    ULONGLONG start = GetTickCount64();
    ReleaseSRWLockExclusive(&g_lock);
    for (UINT slot = 0; slot < ARRAYSIZE(readers); ++slot) {
        uint64_t received = 0;
        while (received < 250) {
            yyjson_doc *doc = read_batch(&readers[slot], 1000);
            yyjson_val *root = yyjson_doc_get_root(doc);
            require_test(yyjson_get_uint(yyjson_obj_get(root, "after_seq")) == received, "bad batch cursor");
            yyjson_val *events = yyjson_obj_get(root, "events");
            size_t i, max;
            yyjson_val *row;
            yyjson_arr_foreach(events, i, max, row) {
                require_test(yyjson_get_uint(yyjson_obj_get(row, "seq")) == ++received, "missing or reversed row");
                require_test(yyjson_get_uint(yyjson_obj_get(row, "utc_ms")) > 1700000000000ULL, "missing UTC time");
            }
            yyjson_doc_free(doc);
        }
    }
    ULONGLONG elapsed = GetTickCount64() - start;
    CloseHandle(client->pipe);
    connect_test(client, CAPTURE_PIPE_NAME);
    yyjson_doc *reconnect = read_batch(client, 1000);
    yyjson_val *second_root = check_hello(reconnect, 250);
    require_test(!strcmp(source, yyjson_get_str(yyjson_obj_get(second_root, "source"))),
        "idle reconnect changed source");
    yyjson_doc_free(hello);
    yyjson_doc_free(reconnect);
    for (UINT slot = 1; slot < ARRAYSIZE(readers); ++slot)
        CloseHandle(readers[slot].pipe);

    clear_capture_buffer();
    require_test(capture_current_seq() == 250, "clear reset sequence");
    AcquireSRWLockExclusive(&g_lock);
    for (int i = 0; i < CAPTURE_RING_CAP + 22; i++)
        push_event_locked(EV_MOUSE_MOVE, 0, i, 0, 0, 0);
    ReleaseSRWLockExclusive(&g_lock);
    yyjson_doc *overflow = read_batch(client, 1000);
    yyjson_val *root = yyjson_doc_get_root(overflow);
    require_test(yyjson_get_uint(yyjson_obj_get(root, "after_seq")) == 250, "overflow lost previous cursor");
    yyjson_val *event = yyjson_arr_get_first(yyjson_obj_get(root, "events"));
    require_test(yyjson_get_uint(yyjson_obj_get(event, "seq")) == 273, "overflow did not expose exactly 22 losses");
    yyjson_doc_free(overflow);
    require_test(CreateFileW(CLIPBOARD_PIPE_NAME, GENERIC_READ, 0, NULL, OPEN_EXISTING, 0, NULL) ==
        INVALID_HANDLE_VALUE && GetLastError() == ERROR_FILE_NOT_FOUND, "content pipe must default off");
    /* Leave the client connected and stop with pending output, proving cancellation also terminates. */
    capture_pipe_stop();
    CloseHandle(client->pipe);
    printf("Four readers drained 250 events each in %llu ms; modifiers, fifth-client limit, reconnect, UTC, Clear and overflow passed.\n",
        elapsed);
    check_clipboard_pipe();
    return 0;
}
