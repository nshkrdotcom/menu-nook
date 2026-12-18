/* Pull bounded batches from libsystemd. No collector, state file, or queue.
 * stdin/stdout use the provider's existing 4-byte port framing. A request is
 * the last committed (or filtered-through) cursor, "-" for the journal head.
 */
#include <systemd/sd-journal.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CURSOR_MAX 2048
#define MESSAGE_MAX 16384
#define RESPONSE_MAX 262144
#define ROWS_MAX 16

static int token(const char *s, size_t n) {
    if (!n || n > CURSOR_MAX) return 0;
    for (size_t i = 0; i < n; ++i)
        if ((unsigned char)s[i] < 33 || (unsigned char)s[i] > 126) return 0;
    return 1;
}
static int reply(const char *buf, size_t n) {
    unsigned char hdr[4] = { (unsigned char)(n >> 24), (unsigned char)(n >> 16),
        (unsigned char)(n >> 8), (unsigned char)n };
    return fwrite(hdr, 1, 4, stdout) == 4 && fwrite(buf, 1, n, stdout) == n && fflush(stdout) == 0;
}
static int read_batch(sd_journal *j, const char *cursor, size_t n) {
    static char out[RESPONSE_MAX];
    size_t used = 2;
    int r = sd_journal_process(j);
    if (r < 0) return reply("E\n", 2);
    r = n ? sd_journal_seek_cursor(j, cursor) : sd_journal_seek_head(j);
    if (r < 0) return reply("E\n", 2);
    r = sd_journal_next(j);
    out[0] = 'O'; out[1] = '\n';
    if (n && r == 0) out[0] = 'G'; /* no exact entry survives */
    if (n && r > 0) {
        int same = sd_journal_test_cursor(j, cursor);
        if (same < 0) return reply("E\n", 2);
        if (same) r = sd_journal_next(j);
        else out[0] = 'G'; /* retention/recovery boundary, not an exact loss count */
    }
    for (int i = 0; r > 0 && i < ROWS_MAX; ++i) {
        char *position = NULL;
        uint64_t time, sequence;
        sd_id128_t sequence_id;
        char sequence_text[SD_ID128_STRING_MAX], invocation[33] = "-";
        const void *data = NULL;
        size_t size = 0;
        if (sd_journal_get_cursor(j, &position) < 0 || !position ||
            !token(position, strlen(position)) || sd_journal_get_realtime_usec(j, &time) < 0 ||
            sd_journal_get_seqnum(j, &sequence, &sequence_id) < 0) {
            free(position); return reply("E\n", 2);
        }
        sd_id128_to_string(sequence_id, sequence_text);
        if (sd_journal_get_data(j, "_SYSTEMD_INVOCATION_ID", &data, &size) >= 0 &&
            size == sizeof("_SYSTEMD_INVOCATION_ID=") - 1 + 32) {
            const char *id = (const char *)data + sizeof("_SYSTEMD_INVOCATION_ID=") - 1;
            char value[33]; memcpy(value, id, 32); value[32] = '\0';
            if (strspn(value, "0123456789abcdef") == 32) memcpy(invocation, value, 33);
        }
        const char *message = "-";
        size_t length = 1;
        /* A malformed or truncated record remains an explicit gap in Jarvis.
         * Never copy arbitrary journal fields or non-MESSAGE data. */
        if (sd_journal_get_data(j, "MESSAGE", &data, &size) >= 0 && size > 8 && size <= MESSAGE_MAX + 8) {
            const char *candidate = (const char *)data + 8;
            size_t bytes = size - 8;
            if (!memchr(candidate, '\n', bytes) && !memchr(candidate, '\r', bytes) && !memchr(candidate, '\0', bytes)) {
                message = candidate; length = bytes;
            }
        }
        if (used + strlen(position) + length + 128 >= sizeof(out)) { free(position); break; }
        int prefix = snprintf(out + used, sizeof(out) - used, "%s\t%" PRIu64 "\t%s\t%" PRIu64 "\t%s\t", position, time, sequence_text, sequence, invocation);
        free(position);
        if (prefix < 0 || (size_t)prefix >= sizeof(out) - used) return reply("E\n", 2);
        used += (size_t)prefix;
        memcpy(out + used, message, length); used += length; out[used++] = '\n';
        r = sd_journal_next(j);
    }
    if (r < 0) return reply("E\n", 2);
    return reply(out, used);
}
int main(int argc, char **argv) {
    sd_journal *j = NULL;
    char unit[96], uid[48];
    if (argc != 2 || strlen(argv[1]) != 32 || strspn(argv[1], "0123456789abcdef") != 32 || getuid() == 0) return 2;
    snprintf(unit, sizeof(unit), "_SYSTEMD_UNIT=jarvis-files-%s.service", argv[1]);
    snprintf(uid, sizeof(uid), "_UID=%ju", (uintmax_t)getuid());
    if (sd_journal_open_namespace(&j, "jarvis-files", SD_JOURNAL_LOCAL_ONLY) < 0 ||
        sd_journal_add_match(j, unit, 0) < 0 || sd_journal_add_match(j, uid, 0) < 0 ||
        sd_journal_add_match(j, "_TRANSPORT=stdout", 0) < 0 ||
        sd_journal_set_data_threshold(j, MESSAGE_MAX + 9) < 0 || sd_journal_get_fd(j) < 0) {
        sd_journal_close(j); return 3;
    }
    for (;;) {
        unsigned char hdr[4]; char cursor[CURSOR_MAX + 1];
        if (fread(hdr, 1, 4, stdin) != 4) break;
        size_t n = ((size_t)hdr[0] << 24) | ((size_t)hdr[1] << 16) | ((size_t)hdr[2] << 8) | hdr[3];
        if (n > CURSOR_MAX || fread(cursor, 1, n, stdin) != n || (n && !token(cursor, n))) break;
        cursor[n] = '\0';
        if (!read_batch(j, cursor, n == 1 && cursor[0] == '-' ? 0 : n)) break;
    }
    sd_journal_close(j);
    return 0;
}
