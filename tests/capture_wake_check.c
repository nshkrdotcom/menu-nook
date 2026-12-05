#include "../src/capture.c"
#define CAPTURE_PIPE_NAME L"\\\\.\\pipe\\menu-nook-capture-wake-test"
#include "../src/capture_pipe.c"
#include "../vendor/yyjson/yyjson.h"
#include <stdio.h>
#include <stdlib.h>

static void require_test(BOOL condition, const char *message)
{
    if (!condition) {
        fprintf(stderr, "%s\n", message);
        ExitProcess(1);
    }
}

typedef struct {
    HANDLE pipe;
    char buffer[65536];
    DWORD used;
} Reader;

static void connect_test(Reader *reader)
{
    for (int i = 0; i < 200; i++) {
        reader->pipe = CreateFileW(CAPTURE_PIPE_NAME, GENERIC_READ, 0, NULL, OPEN_EXISTING, 0, NULL);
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

int main(void)
{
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
    connect_test(client);
    yyjson_doc *hello = read_batch(client, 1000);
    yyjson_val *first_root = check_hello(hello, 0);
    const char *source = yyjson_get_str(yyjson_obj_get(first_root, "source"));
    require_test(source && *source, "missing source ID");
    for (UINT slot = 1; slot < ARRAYSIZE(readers); ++slot) {
        connect_test(&readers[slot]);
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
    connect_test(client);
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
    /* Leave the client connected and stop with pending output, proving cancellation also terminates. */
    capture_pipe_stop();
    CloseHandle(client->pipe);
    printf("Four readers drained 250 events each in %llu ms; modifiers, fifth-client limit, reconnect, UTC, Clear and overflow passed.\n",
        elapsed);
    return 0;
}
