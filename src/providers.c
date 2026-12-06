#include "providers.h"
#include "jarvis_wire.h"
#include "../vendor/yyjson/yyjson.h"
#include <winhttp.h>
#include <shellapi.h>
#include <strsafe.h>
#include <stdlib.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

enum { MAX_PROVIDERS = 8, MAX_ACTIONS = 12, MAX_BODY = 16384 };
enum {
    PROVIDER_CONSOLE = PROVIDER_COMMAND + MAX_PROVIDERS * MAX_ACTIONS,
    PROVIDER_DASHBOARD = PROVIDER_CONSOLE + MAX_PROVIDERS,
    PROVIDER_JARVIS_ACTIVITY = PROVIDER_DASHBOARD + MAX_PROVIDERS,
    PROVIDER_JARVIS_BRIEF = PROVIDER_JARVIS_ACTIVITY + MAX_PROVIDERS
};

typedef struct {
    char id[64];
    WCHAR label[96];
    BOOL desktop;
} Action;

typedef struct {
    WCHAR name[96];
    WCHAR token[96];
    WCHAR console_cmd[512];
    char instance[64];
    INTERNET_PORT port;
    BOOL hotkey;
    BOOL desktop;
    BOOL stream;
    BOOL jarvis_activity;
} Profile;

typedef struct {
    char boot[64];
    WCHAR status[128];
    WCHAR runtime[128];
    INTERNET_PORT dashboard_port;
    Action actions[MAX_ACTIONS];
    UINT count;
} View;

typedef struct {
    UINT provider;
    char action[64];
    char boot[64];
    BOOL refresh;
    BOOL desktop;
    POINT pointer;
    RECT foreground;
    RECT monitor;
} Request;

static Profile profiles[MAX_PROVIDERS];
static View views[MAX_PROVIDERS];
static UINT profile_count;
static BOOL busy;
static BOOL registered_hotkey;
static BOOL stopping;
static Request request;
static SRWLOCK gate = SRWLOCK_INIT;
static HANDLE wake, worker;
static HWND surface;

typedef struct {
    UINT index;
    BOOL jarvis_activity;
    HANDLE thread;
    HINTERNET ws;
    BOOL activity_ready;
    BOOL activity_armed;
    LONG activity_epoch;
    char activity_status[16];
    char brief_status[16];
    WCHAR brief_text[1100];
    ULONGLONG last_ack;
} StreamSlot;

static StreamSlot streams[MAX_PROVIDERS];
static StreamSlot jarvis_streams[MAX_PROVIDERS];
static HANDLE stream_stop_event;

static BOOL notify_pending;
static BOOL notify_warn;
static WCHAR notify_title[64];
static WCHAR notify_body[256];

static BOOL text_field(WCHAR *out, int capacity, const char *value);

static void push_notification(const char *title, const char *body, BOOL warn)
{
    AcquireSRWLockExclusive(&gate);
    notify_warn = warn;
    if (!text_field(notify_title, ARRAYSIZE(notify_title), title))
        StringCchCopyW(notify_title, ARRAYSIZE(notify_title), L"Menu Nook");
    if (!text_field(notify_body, ARRAYSIZE(notify_body), body))
        StringCchCopyW(notify_body, ARRAYSIZE(notify_body), L"Provider notification");
    notify_pending = TRUE;
    ReleaseSRWLockExclusive(&gate);
    PostMessageW(surface, PROVIDER_NOTIFY, 0, 0);
}

BOOL providers_pop_notification(WCHAR *title, size_t title_cap, WCHAR *body, size_t body_cap, BOOL *warn)
{
    AcquireSRWLockExclusive(&gate);
    BOOL has = notify_pending;
    if (has) {
        StringCchCopyW(title, title_cap, notify_title);
        StringCchCopyW(body, body_cap, notify_body);
        if (warn) *warn = notify_warn;
        notify_pending = FALSE;
    }
    ReleaseSRWLockExclusive(&gate);
    return has;
}

static BOOL identifier(const char *value)
{
    if (!value || !*value || strlen(value) >= 64)
        return FALSE;
    return strspn(value, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.") ==
        strlen(value);
}

static const char *field(yyjson_val *object, const char *name)
{
    yyjson_val *value = yyjson_obj_get(object, name);
    const char *string = yyjson_get_str(value);
    return string && strlen(string) == yyjson_get_len(value) ? string : NULL;
}

static BOOL text_field(WCHAR *out, int capacity, const char *value)
{
    if (!value || !*value ||
        !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value, -1, out, capacity))
        return FALSE;
    for (WCHAR *p = out; *p; ++p) {
        if (*p < 32 || *p == L'&')
            *p = L' ';
    }
    return TRUE;
}

static BOOL parse_view(const Profile *profile, const char *body, size_t length, View *out)
{
    yyjson_doc *doc = yyjson_read(body, length, 0);
    yyjson_val *root = yyjson_doc_get_root(doc);
    const char *instance = field(root, "instance");
    const char *boot = field(root, "boot");
    yyjson_val *items = yyjson_obj_get(root, "actions");
    BOOL ok = yyjson_get_int(yyjson_obj_get(root, "version")) == 1 &&
        instance && !strcmp(instance, profile->instance) &&
        identifier(boot) && yyjson_is_arr(items) && yyjson_arr_size(items) <= MAX_ACTIONS &&
        text_field(out->status, ARRAYSIZE(out->status), field(root, "status"));

    if (ok) {
        text_field(out->runtime, ARRAYSIZE(out->runtime), field(root, "runtime"));
        uint64_t dashboard_port = yyjson_get_uint(yyjson_obj_get(root, "dashboard_port"));
        if (dashboard_port > 0 && dashboard_port <= 65535)
            out->dashboard_port = (INTERNET_PORT)dashboard_port;
        strcpy_s(out->boot, sizeof(out->boot), boot);
        size_t i, max;
        yyjson_val *item;
        yyjson_arr_foreach(items, i, max, item) {
            const char *id = field(item, "id");
            const char *context = field(item, "context");
            Action *action = &out->actions[out->count];
            if (!identifier(id) || (context && strcmp(context, "desktop")) ||
                !text_field(action->label, ARRAYSIZE(action->label), field(item, "label"))) {
                ok = FALSE;
                break;
            }
            for (UINT j = 0; j < out->count; ++j)
                if (!strcmp(out->actions[j].id, id))
                    ok = FALSE;
            strcpy_s(action->id, sizeof(action->id), id);
            action->desktop = context != NULL;
            if (action->desktop && !profile->desktop)
                continue;
            ++out->count;
        }
    }
    yyjson_doc_free(doc);
    return ok;
}

static BOOL exchange(HINTERNET session, const Profile *profile, const char *payload,
    char *body, size_t *length)
{
    *length = 0;
    HINTERNET connection = WinHttpConnect(session, L"127.0.0.1", profile->port, 0);
    if (!connection)
        return FALSE;
    HINTERNET handle = WinHttpOpenRequest(connection, payload ? L"POST" : L"GET",
        payload ? L"/nook/v1/actions" : L"/nook/v1/views", NULL,
        WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0);
    BOOL ok = FALSE;
    if (handle) {
        DWORD disabled = WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_AUTHENTICATION;
        WCHAR headers[180];
        StringCchPrintfW(headers, ARRAYSIZE(headers),
            L"Authorization: Bearer %s\r\nContent-Type: application/json\r\n", profile->token);
        DWORD size = payload ? (DWORD)strlen(payload) : 0;
        DWORD status = 0, status_size = sizeof(status);
        if (WinHttpSetOption(handle, WINHTTP_OPTION_DISABLE_FEATURE, &disabled, sizeof(disabled)) &&
            WinHttpSendRequest(handle, headers, (DWORD)-1, (LPVOID)payload, size, size, 0) &&
            WinHttpReceiveResponse(handle, NULL) &&
            WinHttpQueryHeaders(handle, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                WINHTTP_HEADER_NAME_BY_INDEX, &status, &status_size, WINHTTP_NO_HEADER_INDEX) &&
            status == 200) {
            ULONGLONG deadline = GetTickCount64() + 2500;
            while (*length <= MAX_BODY && GetTickCount64() < deadline) {
                DWORD read = 0;
                if (!WinHttpReadData(handle, body + *length, (DWORD)(MAX_BODY + 1 - *length), &read))
                    break;
                if (!read) {
                    ok = TRUE;
                    break;
                }
                *length += read;
            }
        }
        WinHttpCloseHandle(handle);
    }
    WinHttpCloseHandle(connection);
    return ok;
}

BOOL providers_desktop_probe(USHORT port, const WCHAR *token, USHORT *dashboard_port,
    WCHAR *runtime, size_t runtime_cap)
{
    Profile profile = {.port = port};
    strcpy_s(profile.instance, sizeof(profile.instance), "desktop-example");
    StringCchCopyW(profile.token, ARRAYSIZE(profile.token), token);
    HINTERNET session = WinHttpOpen(L"Menu Nook Control/1", WINHTTP_ACCESS_TYPE_NO_PROXY,
        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!session)
        return FALSE;

    View view = {0};
    char body[MAX_BODY + 1];
    size_t length;
    WinHttpSetTimeouts(session, 250, 250, 250, 250);
    BOOL ok = exchange(session, &profile, NULL, body, &length) &&
        parse_view(&profile, body, length, &view);
    WinHttpCloseHandle(session);
    if (ok) {
        *dashboard_port = view.dashboard_port;
        StringCchCopyW(runtime, runtime_cap, view.runtime);
    }
    return ok;
}

static BOOL invoke(HINTERNET session, const Request *job)
{
    static unsigned long sequence;
    char payload[512], id[64], context[230] = "null", body[MAX_BODY + 1];
    size_t length;
    sprintf_s(id, sizeof(id), "%lu-%llu-%lu", GetCurrentProcessId(), GetTickCount64(), ++sequence);
    if (job->desktop)
        sprintf_s(context, sizeof(context),
            "{\"x\":%ld,\"y\":%ld,\"window_width\":%ld,\"window_height\":%ld,"
            "\"monitor_width\":%ld,\"monitor_height\":%ld}", job->pointer.x, job->pointer.y,
            job->foreground.right - job->foreground.left, job->foreground.bottom - job->foreground.top,
            job->monitor.right - job->monitor.left, job->monitor.bottom - job->monitor.top);
    sprintf_s(payload, sizeof(payload),
        "{\"boot\":\"%s\",\"action\":\"%s\",\"request_id\":\"%s\",\"desktop\":%s}",
        job->boot, job->action, id, context);
    if (!exchange(session, &profiles[job->provider], payload, body, &length))
        return FALSE;
    yyjson_doc *doc = yyjson_read(body, length, 0);
    yyjson_val *root = yyjson_doc_get_root(doc);
    const char *correlation = field(root, "request_id");
    BOOL ok = correlation && !strcmp(id, correlation) && yyjson_is_true(yyjson_obj_get(root, "ok"));
    yyjson_doc_free(doc);
    return ok;
}

static BOOL canceled(void)
{
    AcquireSRWLockShared(&gate);
    BOOL result = stopping;
    ReleaseSRWLockShared(&gate);
    return result;
}

static DWORD WINAPI run_worker(void *unused)
{
    (void)unused;
    HINTERNET session = WinHttpOpen(L"Menu Nook/1", WINHTTP_ACCESS_TYPE_NO_PROXY,
        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (session)
        WinHttpSetTimeouts(session, 1000, 1000, 1000, 1000);

    while (WaitForSingleObject(wake, INFINITE) == WAIT_OBJECT_0 && !canceled()) {
        AcquireSRWLockShared(&gate);
        Request job = request;
        ReleaseSRWLockShared(&gate);

        BOOL success = job.refresh || (session && invoke(session, &job));
        UINT first = job.refresh ? 0 : job.provider;
        UINT end = job.refresh ? profile_count : job.provider + 1;
        for (UINT i = first; i < end && !canceled(); ++i) {
            char body[MAX_BODY + 1];
            size_t length;
            View fetched = {0};
            if (!session || !exchange(session, &profiles[i], NULL, body, &length) ||
                !parse_view(&profiles[i], body, length, &fetched)) {
                ZeroMemory(&fetched, sizeof(fetched));
                StringCchCopyW(fetched.status, ARRAYSIZE(fetched.status), L"Unavailable");
            }
            AcquireSRWLockExclusive(&gate);
            views[i] = fetched;
            ReleaseSRWLockExclusive(&gate);
        }

        if (!job.refresh)
            PostMessageW(surface, PROVIDER_RESULT, (WPARAM)success, 0);
        PostMessageW(surface, PROVIDER_TOOLTIP, 0, 0);
        AcquireSRWLockExclusive(&gate);
        busy = FALSE;
        ReleaseSRWLockExclusive(&gate);
    }
    if (session)
        WinHttpCloseHandle(session);
    return 0;
}

static BOOL enqueue(const Request *job)
{
    AcquireSRWLockExclusive(&gate);
    BOOL accepted = worker && !busy && !stopping;
    if (accepted) {
        request = *job;
        busy = TRUE;
        SetEvent(wake);
    }
    ReleaseSRWLockExclusive(&gate);
    return accepted;
}

static void handle_stream_message(const char *buf, DWORD len)
{
    yyjson_doc *doc = yyjson_read(buf, len, 0);
    if (!doc)
        return;
    yyjson_val *root = yyjson_doc_get_root(doc);
    const char *type = field(root, "type");
    if (type && !strcmp(type, "notify")) {
        const char *title = field(root, "title");
        const char *body = field(root, "body");
        const char *level = field(root, "level");
        BOOL warn = level && !strcmp(level, "warn");
        push_notification(title, body, warn);
    } else if (type && !strcmp(type, "view_updated")) {
        Request refresh = {.refresh = TRUE};
        enqueue(&refresh);
    }
    yyjson_doc_free(doc);
}

/* Dedicated opt-in channel. No raw-input, clipboard, window or path fields.
   A native consent epoch breaks continuity even if a pause and resume happen
   between polls. The worker, not the provider, owns the sampling decision. */
static void disarm_activity_locked(StreamSlot *slot)
{
    if (slot->activity_armed) {
        slot->activity_armed = FALSE;
        SecureZeroMemory(slot->brief_text, sizeof(slot->brief_text));
        slot->activity_epoch = slot->activity_epoch == LONG_MAX ? 0 : slot->activity_epoch + 1;
    }
}

BOOL providers_activity_armed(void)
{
    BOOL armed = FALSE;
    AcquireSRWLockShared(&gate);
    for (UINT i = 0; i < profile_count; ++i)
        if (jarvis_streams[i].activity_armed) armed = TRUE;
    ReleaseSRWLockShared(&gate);
    return armed;
}

void providers_pause_activity(void)
{
    AcquireSRWLockExclusive(&gate);
    for (UINT i = 0; i < profile_count; ++i)
        disarm_activity_locked(&jarvis_streams[i]);
    ReleaseSRWLockExclusive(&gate);
    PostMessageW(surface, PROVIDER_TOOLTIP, 0, 0);
}

void providers_activity_watchdog(void)
{
    BOOL changed = FALSE;
    AcquireSRWLockExclusive(&gate);
    for (UINT i = 0; i < profile_count; ++i) {
        StreamSlot *slot = &jarvis_streams[i];
        if (slot->activity_ready && GetTickCount64() - slot->last_ack >= 10000ULL) {
            slot->activity_ready = FALSE;
            disarm_activity_locked(slot);
            changed = TRUE;
        }
    }
    ReleaseSRWLockExclusive(&gate);
    if (changed) PostMessageW(surface, PROVIDER_TOOLTIP, 0, 0);
}

static BOOL input_desktop_available(void)
{
    HDESK desktop = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
    if (!desktop) return FALSE;
    WCHAR name[64];
    DWORD needed = 0;
    BOOL ok = GetUserObjectInformationW(desktop, UOI_NAME, name, sizeof(name), &needed) &&
        !lstrcmpiW(name, L"Default");
    CloseDesktop(desktop);
    return ok;
}

static BOOL jarvis_message(StreamSlot *slot, HINTERNET ws, const char *buf, DWORD len,
    uint64_t *expected, BOOL *awaiting_ack, LONG *sent_epoch)
{
    JarvisFrame frame;
    if (!jarvis_wire_decode(buf, len, *expected, *awaiting_ack != FALSE, &frame))
        return FALSE;
    BOOL ok = FALSE;
    if (!*awaiting_ack) {
        const char *activity = "paused";
        LONG epoch;
        /* Serialize consent and state sampling; do not hold the gate during I/O. */
        AcquireSRWLockExclusive(&gate);
        if (slot->activity_armed) {
            LASTINPUTINFO input = {.cbSize = sizeof(input)};
            if (!input_desktop_available() || !GetLastInputInfo(&input)) {
                disarm_activity_locked(slot);
                activity = "unknown";
            } else {
                activity = (DWORD)(GetTickCount() - input.dwTime) < 30000U ? "active" : "idle";
            }
        }
        epoch = slot->activity_epoch;
        *sent_epoch = epoch;
        ReleaseSRWLockExclusive(&gate);
        PostMessageW(surface, PROVIDER_TOOLTIP, 0, 0);

        char response[256];
        int written = jarvis_wire_sample(response, sizeof(response), *expected,
            frame.challenge, (uint32_t)epoch, activity);
        if (written > 0 && WinHttpWebSocketSend(ws, WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE,
            response, (DWORD)written) == ERROR_SUCCESS) {
            *awaiting_ack = TRUE;
            ok = TRUE;
        }
    } else {
        const char *activity = frame.state;
        const char *brief = frame.brief;
        const char *job = frame.job;
        const char *commentary = frame.commentary;
        AcquireSRWLockExclusive(&gate);
        BOOL changed = strcmp(slot->activity_status, activity) || strcmp(slot->brief_status, brief);
        strcpy_s(slot->activity_status, sizeof(slot->activity_status), activity);
        strcpy_s(slot->brief_status, sizeof(slot->brief_status), brief);
        slot->activity_ready = TRUE;
        slot->last_ack = GetTickCount64();
        SecureZeroMemory(slot->brief_text, sizeof(slot->brief_text));
        if (slot->activity_armed && *sent_epoch == slot->activity_epoch &&
            !strcmp(brief, "ready") && *job && *commentary)
            text_field(slot->brief_text, ARRAYSIZE(slot->brief_text), commentary);
        ReleaseSRWLockExclusive(&gate);
        if (changed) {
            Request refresh = {.refresh = TRUE};
            enqueue(&refresh);
        }
        *awaiting_ack = FALSE;
        ++*expected;
        ok = TRUE;
    }

    SecureZeroMemory(&frame, sizeof(frame));
    return ok;
}

static DWORD WINAPI run_stream_worker(void *param)
{
    StreamSlot *slot = (StreamSlot *)param;
    const Profile *profile = &profiles[slot->index];

    HINTERNET session = WinHttpOpen(L"Menu Nook/1", WINHTTP_ACCESS_TYPE_NO_PROXY,
        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!session)
        return 0;

    if (slot->jarvis_activity)
        WinHttpSetTimeouts(session, 2000, 2000, 5000, 10000);

    DWORD backoff_ms = 1000;
    while (!canceled()) {
        HINTERNET conn = WinHttpConnect(session, L"127.0.0.1", profile->port, 0);
        HINTERNET req = conn ? WinHttpOpenRequest(conn, L"GET",
            slot->jarvis_activity ? L"/nook/v1/jarvis/stream" : L"/nook/v1/stream", NULL,
            WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0) : NULL;
        HINTERNET ws = NULL;

        if (req) {
            WCHAR headers[160];
            StringCchPrintfW(headers, ARRAYSIZE(headers), L"Authorization: Bearer %s\r\n", profile->token);
            DWORD disabled = WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_AUTHENTICATION;
            if (WinHttpSetOption(req, WINHTTP_OPTION_DISABLE_FEATURE, &disabled, sizeof(disabled)) &&
                WinHttpSetOption(req, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET, NULL, 0) &&
                WinHttpSendRequest(req, headers, (DWORD)-1, NULL, 0, 0, 0) &&
                WinHttpReceiveResponse(req, NULL)) {
                ws = WinHttpWebSocketCompleteUpgrade(req, 0);
            }
            WinHttpCloseHandle(req);
        }

        if (ws) {
            backoff_ms = 1000;
            AcquireSRWLockExclusive(&gate);
            if (stopping) {
                ReleaseSRWLockExclusive(&gate);
                WinHttpCloseHandle(ws);
                if (conn) WinHttpCloseHandle(conn);
                break;
            }
            slot->ws = ws;
            ReleaseSRWLockExclusive(&gate);

            char msg[8192];
            DWORD msg_len = 0;
            uint64_t expected = 1;
            BOOL awaiting_ack = FALSE;
            LONG sent_epoch = 0;
            while (!canceled()) {
                DWORD got = 0;
                WINHTTP_WEB_SOCKET_BUFFER_TYPE btype = WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE;
                DWORD err = WinHttpWebSocketReceive(ws, msg + msg_len,
                    (DWORD)(sizeof(msg) - 1 - msg_len), &got, &btype);
                if (err != ERROR_SUCCESS || btype == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE)
                    break;
                msg_len += got;
                if (btype == WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE) {
                    msg[msg_len] = '\0';
                    if (slot->jarvis_activity) {
                        if (!jarvis_message(slot, ws, msg, msg_len, &expected, &awaiting_ack, &sent_epoch))
                            break;
                    } else {
                        handle_stream_message(msg, msg_len);
                    }
                    msg_len = 0;
                } else if (msg_len >= sizeof(msg) - 1 ||
                    btype != WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE) {
                    break;
                }
            }

            AcquireSRWLockExclusive(&gate);
            BOOL close_ws = slot->ws == ws;
            slot->ws = NULL;
            slot->activity_ready = FALSE;
            slot->last_ack = 0;
            disarm_activity_locked(slot);
            slot->activity_status[0] = '\0';
            slot->brief_status[0] = '\0';
            ReleaseSRWLockExclusive(&gate);
            SecureZeroMemory(msg, sizeof(msg));
            PostMessageW(surface, PROVIDER_TOOLTIP, 0, 0);
            if (close_ws) WinHttpCloseHandle(ws);
        }

        if (conn)
            WinHttpCloseHandle(conn);

        if (WaitForSingleObject(stream_stop_event, backoff_ms) == WAIT_OBJECT_0)
            break;
        if (backoff_ms < 15000)
            backoff_ms *= 2;
        if (backoff_ms > 15000)
            backoff_ms = 15000;
    }

    WinHttpCloseHandle(session);
    return 0;
}

void providers_start(HWND window, const WCHAR *ini, BOOL activity_controls_ready)
{
    surface = window;
    for (UINT i = 1; i <= MAX_PROVIDERS; ++i) {
        WCHAR section[20], instance[64];
        Profile profile = {0};
        StringCchPrintfW(section, ARRAYSIZE(section), L"provider%u", i);
        UINT port = GetPrivateProfileIntW(section, L"port", 0, ini);
        if (!port || port > 65535)
            continue;
        profile.port = (INTERNET_PORT)port;
        GetPrivateProfileStringW(section, L"instance", L"", instance, ARRAYSIZE(instance), ini);
        GetPrivateProfileStringW(section, L"token", L"", profile.token, ARRAYSIZE(profile.token), ini);
        GetPrivateProfileStringW(section, L"name", instance, profile.name, ARRAYSIZE(profile.name), ini);
        GetPrivateProfileStringW(section, L"console_cmd", L"", profile.console_cmd, ARRAYSIZE(profile.console_cmd), ini);
        char token[96];
        if (!WideCharToMultiByte(CP_UTF8, 0, instance, -1, profile.instance, sizeof(profile.instance), NULL, NULL) ||
            !WideCharToMultiByte(CP_UTF8, 0, profile.token, -1, token, sizeof(token), NULL, NULL) ||
            !identifier(profile.instance) || strlen(token) < 32 || !identifier(token))
            continue;
        profile.desktop = GetPrivateProfileIntW(section, L"desktop_context", 0, ini) != 0;
        profile.hotkey = profile.desktop &&
            GetPrivateProfileIntW(section, L"desktop_hotkey", 0, ini) != 0;
        profile.stream = GetPrivateProfileIntW(section, L"stream", 0, ini) != 0;
        profile.jarvis_activity = activity_controls_ready &&
            GetPrivateProfileIntW(section, L"jarvis_activity", 0, ini) != 0;
        profiles[profile_count] = profile;
        StringCchCopyW(views[profile_count].status, ARRAYSIZE(views[profile_count].status), L"Connecting...");
        ++profile_count;
    }
    if (!profile_count)
        return;
    wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (wake)
        worker = CreateThread(NULL, 0, run_worker, NULL, 0, NULL);
    for (UINT i = 0; worker && i < profile_count; ++i) {
        if (profiles[i].hotkey) {
            registered_hotkey = RegisterHotKey(window, PROVIDER_HOTKEY, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, 'N');
            break;
        }
    }
    Request initial = {.refresh = TRUE};
    if (!enqueue(&initial)) {
        for (UINT i = 0; i < profile_count; ++i)
            StringCchCopyW(views[i].status, ARRAYSIZE(views[i].status), L"Unavailable");
    }
    stream_stop_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    for (UINT i = 0; stream_stop_event && i < profile_count; ++i) {
        if (profiles[i].stream) {
            streams[i].index = i;
            streams[i].thread = CreateThread(NULL, 0, run_stream_worker, &streams[i], 0, NULL);
        }
        if (profiles[i].jarvis_activity) {
            jarvis_streams[i].index = i;
            jarvis_streams[i].jarvis_activity = TRUE;
            jarvis_streams[i].thread = CreateThread(NULL, 0, run_stream_worker, &jarvis_streams[i], 0, NULL);
        }
    }
}

void providers_stop(HWND window)
{
    if (registered_hotkey)
        UnregisterHotKey(window, PROVIDER_HOTKEY);
    AcquireSRWLockExclusive(&gate);
    stopping = TRUE;
    if (stream_stop_event)
        SetEvent(stream_stop_event);
    for (UINT i = 0; i < profile_count; ++i) {
        if (streams[i].ws) {
            WinHttpCloseHandle(streams[i].ws);
            streams[i].ws = NULL;
        }
        if (jarvis_streams[i].ws) {
            WinHttpCloseHandle(jarvis_streams[i].ws);
            jarvis_streams[i].ws = NULL;
        }
    }
    if (wake)
        SetEvent(wake);
    ReleaseSRWLockExclusive(&gate);

    for (UINT i = 0; i < profile_count; ++i) {
        if (streams[i].thread) {
            WaitForSingleObject(streams[i].thread, 2500);
            CloseHandle(streams[i].thread);
            streams[i].thread = NULL;
        }
        if (jarvis_streams[i].thread) {
            WaitForSingleObject(jarvis_streams[i].thread, 2500);
            CloseHandle(jarvis_streams[i].thread);
            jarvis_streams[i].thread = NULL;
        }
    }
    if (stream_stop_event) {
        CloseHandle(stream_stop_event);
        stream_stop_event = NULL;
    }
    if (worker) {
        WaitForSingleObject(worker, INFINITE);
        CloseHandle(worker);
    }
    if (wake)
        CloseHandle(wake);
}

static View menu_views[MAX_PROVIDERS];
static Request menu_context;

static void capture_desktop(Request *job)
{
    HWND foreground = GetForegroundWindow();
    GetCursorPos(&job->pointer);
    if (foreground)
        GetWindowRect(foreground, &job->foreground);
    MONITORINFO monitor = {.cbSize = sizeof(monitor)};
    if (GetMonitorInfoW(MonitorFromPoint(job->pointer, MONITOR_DEFAULTTONEAREST), &monitor))
        job->monitor = monitor.rcMonitor;
}

void providers_prepare_menu(void)
{
    ZeroMemory(&menu_context, sizeof(menu_context));
    for (UINT i = 0; i < profile_count; ++i) {
        if (profiles[i].desktop) {
            capture_desktop(&menu_context);
            return;
        }
    }
}

void providers_counts(UINT *live_out, UINT *total_out)
{
    UINT live = 0;
    AcquireSRWLockShared(&gate);
    for (UINT i = 0; i < profile_count; ++i) {
        if (views[i].boot[0] != '\0')
            ++live;
    }
    ReleaseSRWLockShared(&gate);
    if (live_out) *live_out = live;
    if (total_out) *total_out = profile_count;
}

void providers_add_menu(HMENU menu)
{
    if (!profile_count)
        return;
    AcquireSRWLockShared(&gate);
    memcpy(menu_views, views, sizeof(menu_views));
    ReleaseSRWLockShared(&gate);
    UINT live = 0;
    for (UINT i = 0; i < profile_count; ++i) {
        if (menu_views[i].boot[0] != '\0')
            ++live;
    }
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    WCHAR header[64];
    StringCchPrintfW(header, ARRAYSIZE(header), L"Providers: %u of %u live", live, profile_count);
    AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, header);
    for (UINT i = 0; i < profile_count; ++i) {
        HMENU group = CreatePopupMenu();
        if (!group)
            continue;
        View *view = &menu_views[i];
        BOOL is_live = view->boot[0] != '\0';
        AppendMenuW(group, MF_STRING | MF_GRAYED, 0, view->status);
        if (view->runtime[0])
            AppendMenuW(group, MF_STRING | MF_GRAYED, 0, view->runtime);
        for (UINT j = 0; j < view->count; ++j)
            AppendMenuW(group, MF_STRING, PROVIDER_COMMAND + i * MAX_ACTIONS + j, view->actions[j].label);
        if (profiles[i].jarvis_activity) {
            AcquireSRWLockShared(&gate);
            BOOL armed = jarvis_streams[i].activity_armed;
            BOOL ready = jarvis_streams[i].activity_ready;
            BOOL has_brief = jarvis_streams[i].brief_text[0] != 0;
            ReleaseSRWLockShared(&gate);
            AppendMenuW(group, MF_STRING | ((!armed && !ready) ? MF_GRAYED : 0),
                PROVIDER_JARVIS_ACTIVITY + i, armed ? L"Stop Jarvis activity" : L"Start Jarvis activity (pinned project)");
            if (armed && has_brief)
                AppendMenuW(group, MF_STRING, PROVIDER_JARVIS_BRIEF + i, L"Read latest local briefing...");
        }
        if (profiles[i].console_cmd[0]) {
            AppendMenuW(group, MF_SEPARATOR, 0, NULL);
            AppendMenuW(group, MF_STRING, PROVIDER_CONSOLE + i, L"Open Console...");
        }
        if (is_live && view->dashboard_port)
            AppendMenuW(group, MF_STRING, PROVIDER_DASHBOARD + i, L"Open LiveView Dashboard...");
        WCHAR label[140];
        if (is_live)
            StringCchPrintfW(label, ARRAYSIZE(label), L"\x25CF %s (:%u)", profiles[i].name, (unsigned)profiles[i].port);
        else
            StringCchPrintfW(label, ARRAYSIZE(label), L"\x25CB %s (offline)", profiles[i].name);
        if (!AppendMenuW(menu, MF_POPUP, (UINT_PTR)group, label))
            DestroyMenu(group);
    }
    AppendMenuW(menu, MF_STRING, PROVIDER_REFRESH, L"Refresh integrations");
}

BOOL providers_command(HWND window, UINT command)
{
    Request job = {0};
    if (command == PROVIDER_REFRESH) {
        job.refresh = TRUE;
    } else if (command == PROVIDER_HOTKEY) {
        BOOL found = FALSE;
        AcquireSRWLockShared(&gate);
        for (UINT i = 0; i < profile_count && !found; ++i) {
            if (!profiles[i].hotkey)
                continue;
            for (UINT j = 0; j < views[i].count; ++j) {
                const Action *action = &views[i].actions[j];
                if (action->desktop && !strcmp(action->id, "desktop.snapshot")) {
                    job.provider = i;
                    job.desktop = TRUE;
                    strcpy_s(job.boot, sizeof(job.boot), views[i].boot);
                    strcpy_s(job.action, sizeof(job.action), action->id);
                    found = TRUE;
                    break;
                }
            }
        }
        ReleaseSRWLockShared(&gate);
        if (!found) {
            PostMessageW(window, PROVIDER_RESULT, FALSE, 0);
            return TRUE;
        }
    } else if (command >= PROVIDER_COMMAND && command < PROVIDER_COMMAND + profile_count * MAX_ACTIONS) {
        UINT index = command - PROVIDER_COMMAND;
        job.provider = index / MAX_ACTIONS;
        const View *view = &menu_views[job.provider];
        UINT item = index % MAX_ACTIONS;
        if (item >= view->count)
            return TRUE;
        strcpy_s(job.boot, sizeof(job.boot), view->boot);
        strcpy_s(job.action, sizeof(job.action), view->actions[item].id);
        job.desktop = view->actions[item].desktop;
    } else if (command >= PROVIDER_CONSOLE && command < PROVIDER_CONSOLE + profile_count) {
        UINT idx = command - PROVIDER_CONSOLE;
        if (profiles[idx].console_cmd[0]) {
            WCHAR cmdline[512];
            StringCchCopyW(cmdline, ARRAYSIZE(cmdline), profiles[idx].console_cmd);
            STARTUPINFOW si = {.cb = sizeof(si)};
            PROCESS_INFORMATION pi = {0};
            if (CreateProcessW(NULL, cmdline, NULL, NULL, FALSE, CREATE_NEW_CONSOLE, NULL, NULL, &si, &pi)) {
                CloseHandle(pi.hThread);
                CloseHandle(pi.hProcess);
            }
        }
        return TRUE;
    } else if (command >= PROVIDER_JARVIS_BRIEF && command < PROVIDER_JARVIS_BRIEF + profile_count) {
        UINT idx = command - PROVIDER_JARVIS_BRIEF;
        WCHAR text[1100] = {0};
        AcquireSRWLockShared(&gate);
        if (jarvis_streams[idx].activity_armed)
            StringCchCopyW(text, ARRAYSIZE(text), jarvis_streams[idx].brief_text);
        ReleaseSRWLockShared(&gate);
        if (text[0])
            MessageBoxW(window, text, L"Jarvis local commentary (not verified fact)", MB_OK | MB_ICONINFORMATION);
        SecureZeroMemory(text, sizeof(text));
        return TRUE;
    } else if (command >= PROVIDER_JARVIS_ACTIVITY && command < PROVIDER_JARVIS_ACTIVITY + profile_count) {
        UINT idx = command - PROVIDER_JARVIS_ACTIVITY;
        AcquireSRWLockExclusive(&gate);
        StreamSlot *slot = &jarvis_streams[idx];
        if (slot->activity_armed) {
            disarm_activity_locked(slot);
        } else if (profiles[idx].jarvis_activity && slot->activity_ready &&
            GetTickCount64() - slot->last_ack < 10000ULL) {
            slot->activity_epoch = slot->activity_epoch == LONG_MAX ? 0 : slot->activity_epoch + 1;
            slot->activity_armed = TRUE;
        }
        ReleaseSRWLockExclusive(&gate);
        PostMessageW(window, PROVIDER_TOOLTIP, 0, 0);
        return TRUE;
    } else if (command >= PROVIDER_DASHBOARD && command < PROVIDER_DASHBOARD + profile_count) {
        const View *view = &menu_views[command - PROVIDER_DASHBOARD];
        if (view->boot[0] && view->dashboard_port) {
            WCHAR url[32];
            StringCchPrintfW(url, ARRAYSIZE(url), L"http://127.0.0.1:%u/", (unsigned)view->dashboard_port);
            if ((INT_PTR)ShellExecuteW(window, L"open", url, NULL, NULL, SW_SHOWNORMAL) <= 32)
                PostMessageW(window, PROVIDER_RESULT, FALSE, 0);
        }
        return TRUE;
    } else {
        return FALSE;
    }

    if (job.desktop && command == PROVIDER_HOTKEY) {
        capture_desktop(&job);
    } else if (job.desktop) {
        job.pointer = menu_context.pointer;
        job.foreground = menu_context.foreground;
        job.monitor = menu_context.monitor;
    }
    if (!enqueue(&job))
        PostMessageW(window, PROVIDER_RESULT, FALSE, 0);
    return TRUE;
}
