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

bool jarvis_review_decode(char *body, size_t length, JarvisReviewFrame *out)
{
    char *t[11];
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    if (!body || length == 0 || length >= JARVIS_REVIEW_FRAME || body[length] != 0 ||
        memchr(body, 0, length) || body[0] == ' ' || body[length - 1] == ' ') return false;
    size_t count = 1;
    t[0] = body;
    for (size_t i = 0; i < length; ++i) {
        if (body[i] == ' ') {
            if (count >= 11 || body[i + 1] == ' ') return false;
            body[i] = 0;
            t[count++] = body + i + 1;
        }
    }
    if (count != 11 || strcmp(t[0], "J2") || strcmp(t[1], "H") ||
        !hex_id(t[2], 32) || !hex_id(t[4], 32) || !hex_id(t[6], 64) ||
        (strcmp(t[7], "-") && !id(t[7])) || (strcmp(t[8], "-") && !hex_id(t[8], 64))) return false;
    if (strcmp(t[5], "recording") && strcmp(t[5], "pending") && strcmp(t[5], "ready") &&
        strcmp(t[5], "paused") && strcmp(t[5], "rearm")) return false;
    size_t digits = strlen(t[3]);
    if (!digits || digits > 18 || t[3][0] == '0' || strspn(t[3], "0123456789") != digits) return false;
    uint64_t seq = 0;
    for (size_t i = 0; i < digits; ++i) seq = seq * 10u + (unsigned)(t[3][i] - '0');
    bool unchanged = !strcmp(t[10], "=");
    bool clear = !strcmp(t[5], "paused") || !strcmp(t[5], "rearm");
    if ((clear && (strcmp(t[8], "-") || (!unchanged && strcmp(t[10], "-")))) ||
        (!strcmp(t[5], "rearm") && (strcmp(t[7], "-") || strcmp(t[9], "-") || unchanged)) ||
        (!strcmp(t[7], "-") && strcmp(t[8], "-"))) return false;
    if (!decode_hex(t[9], out->label, sizeof(out->label), false) ||
        (!unchanged && !decode_hex(t[10], out->text, sizeof(out->text), true))) {
        memset(out, 0, sizeof(*out));
        return false;
    }
    memcpy(out->session, t[2], 33);
    memcpy(out->boot, t[4], 33);
    memcpy(out->revision, t[6], 65);
    memcpy(out->state, t[5], strlen(t[5]) + 1);
    if (strcmp(t[7], "-")) memcpy(out->project, t[7], strlen(t[7]) + 1);
    if (strcmp(t[8], "-")) memcpy(out->review_revision, t[8], 65);
    out->sequence = seq;
    out->unchanged = unchanged;
    return true;
}
