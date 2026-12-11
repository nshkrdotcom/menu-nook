#include "jarvis_review_wire.h"
#include <string.h>

static bool hex_id(const char *s, size_t n)
{
    return strlen(s) == n && strspn(s, "0123456789abcdef") == n;
}

static bool id(const char *s)
{
    const char *alnum = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    size_t n = strlen(s);
    return n > 0 && n <= 64 && strspn(s, alnum) > 0 &&
        strspn(s, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-") == n;
}

static unsigned nibble(char c)
{
    if (c >= '0' && c <= '9') return (unsigned)(c - '0');
    if (c >= 'a' && c <= 'f') return (unsigned)(c - 'a') + 10u;
    return 16u;
}

static bool decode_hex(const char *s, char *out, size_t cap, bool multiline)
{
    if (!strcmp(s, "-")) { out[0] = 0; return true; }
    size_t n = strlen(s);
    if (!n || n % 2 || n / 2 >= cap) return false;
    for (size_t i = 0; i < n / 2; ++i) {
        unsigned a = nibble(s[2 * i]), b = nibble(s[2 * i + 1]);
        if (a > 15 || b > 15) return false;
        unsigned c = (a << 4) | b;
        if (c == 0 || c == 127 || (c < 32 && !(multiline && (c == 9 || c == 10 || c == 13)))) return false;
        out[i] = (char)c;
    }
    out[n / 2] = 0;
    return true;
}


static bool number(const char *s, uint64_t *out)
{
    if (!*s || *s == '0') return false;
    uint64_t n = 0;
    for (; *s; ++s) {
        if (*s < '0' || *s > '9') return false;
        unsigned d = (unsigned)(*s - '0');
        if (n > ((uint64_t)INT64_MAX - d) / 10u) return false;
        n = n * 10u + d;
    }
    *out = n;
    return true;
}

static bool split(char *body, size_t length, char **t, size_t fields)
{
    if (!body || !length || body[length] || memchr(body, 0, length) ||
        body[0] == ' ' || body[length - 1] == ' ') return false;
    size_t count = 1;
    t[0] = body;
    for (size_t i = 0; i < length; ++i) {
        if (body[i] == ' ') {
            if (count >= fields || body[i + 1] == ' ') return false;
            body[i] = 0;
            t[count++] = body + i + 1;
        }
    }
    return count == fields && !strcmp(t[0], "J4") && !strcmp(t[1], "H") &&
        hex_id(t[2], 32) && hex_id(t[4], 32) && hex_id(t[5], 32);
}

#define ZERO_BOOT "00000000000000000000000000000000"
bool jarvis_control_decode(char *body, size_t length, JarvisControl *out)
{
    char *t[8];
    JarvisControl f = {0};
    if (!out || length > 512u - 66u || !split(body, length, t, 8) ||
        !number(t[3], &f.sequence)) return false;
    if (!strcmp(t[6], "hello")) f.verb = J4_HELLO;
    else if (!strcmp(t[6], "poll")) f.verb = J4_POLL;
    else if (!strcmp(t[6], "confirm_arm")) f.verb = J4_CONFIRM;
    else if (!strcmp(t[6], "disarm")) f.verb = J4_DISARM;
    else return false;
    if ((f.verb == J4_HELLO) != (!strcmp(t[4], ZERO_BOOT))) return false;
    if (f.verb == J4_CONFIRM || f.verb == J4_DISARM) {
        if (!number(t[7], &f.epoch)) return false;
    } else if (strcmp(t[7], "0")) return false;
    memcpy(f.session, t[2], 33);
    memcpy(f.boot, t[4], 33);
    memcpy(f.challenge, t[5], 33);
    *out = f;
    return true;
}

bool jarvis_review_decode(char *body, size_t length, JarvisReviewFrame *out)
{
    char *t[14];
    JarvisReviewFrame f = {0};
    if (!out || length > JARVIS_REVIEW_FRAME - 66u || !split(body, length, t, 14) ||
        !number(t[3], &f.sequence) || !strcmp(t[4], ZERO_BOOT) ||
        strcmp(t[6], "card") || !number(t[7], &f.epoch) || !hex_id(t[9], 64) ||
        (strcmp(t[10], "-") && !id(t[10])) ||
        (strcmp(t[11], "-") && (!hex_id(t[11], 64) || !strcmp(t[10], "-")))) return false;
    if (strcmp(t[8], "ready")) {
        if (strcmp(t[8], "recording") && strcmp(t[8], "pending") &&
            strcmp(t[8], "paused") && strcmp(t[8], "rearm")) return false;
        for (int i = 10; i < 14; ++i) if (strcmp(t[i], "-")) return false;
    }
    if (!decode_hex(t[12], f.label, sizeof(f.label), false) ||
        !decode_hex(t[13], f.text, sizeof(f.text), true)) return false;
    memcpy(f.session, t[2], 33);
    memcpy(f.boot, t[4], 33);
    memcpy(f.challenge, t[5], 33);
    memcpy(f.revision, t[9], 65);
    memcpy(f.state, t[8], strlen(t[8]) + 1);
    if (strcmp(t[10], "-")) memcpy(f.project, t[10], strlen(t[10]) + 1);
    if (strcmp(t[11], "-")) memcpy(f.review_revision, t[11], 65);
    *out = f;
    return true;
}
