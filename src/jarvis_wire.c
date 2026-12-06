#include "jarvis_wire.h"
#include "../vendor/yyjson/yyjson.h"
#include <stdio.h>
#include <string.h>

static const char *field(yyjson_val *object, const char *name)
{
    yyjson_val *value = yyjson_obj_get(object, name);
    const char *text = yyjson_get_str(value);
    return text && strlen(text) == yyjson_get_len(value) ? text : NULL;
}

static bool one_of(const char *text, const char *const *values, size_t count)
{
    if (!text) return false;
    for (size_t i = 0; i < count; ++i)
        if (!strcmp(text, values[i])) return true;
    return false;
}

static bool valid_state(const char *text)
{
    const char *const values[] = {"active", "idle", "paused", "unknown"};
    return one_of(text, values, sizeof(values) / sizeof(values[0]));
}

static bool valid_brief(const char *text)
{
    const char *const values[] = {"none", "pending", "ready", "failed", "stale",
        "uncertain", "cancelled", "canceled", "deleted"};
    return one_of(text, values, sizeof(values) / sizeof(values[0]));
}

static bool valid_challenge(const char *text)
{
    return text && strlen(text) == 32 && strspn(text, "0123456789abcdef") == 32;
}

static bool valid_job(const char *text)
{
    return text && strlen(text) < 64 && strspn(text,
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.") == strlen(text);
}

static bool copy_field(char *out, size_t cap, const char *text)
{
    if (!text || strlen(text) >= cap) return false;
    memcpy(out, text, strlen(text) + 1);
    return true;
}

bool jarvis_wire_decode(const char *json, size_t len, uint64_t sequence,
    bool awaiting_ack, JarvisFrame *frame)
{
    if (!json || !frame || !sequence || len == 0 || len > 8191) return false;
    memset(frame, 0, sizeof(*frame));
    yyjson_doc *doc = yyjson_read(json, len, 0);
    if (!doc) return false;
    yyjson_val *root = yyjson_doc_get_root(doc);
    const char *type = field(root, "type");
    yyjson_val *seq = yyjson_obj_get(root, "sequence");
    yyjson_val *version = yyjson_obj_get(root, "version");
    bool ok = false;
    if (!type || !yyjson_is_uint(version) || yyjson_get_uint(version) != 1 ||
        !yyjson_is_uint(seq) || yyjson_get_uint(seq) != sequence) goto done;

    if (!awaiting_ack && !strcmp(type, "jarvis.poll") && yyjson_obj_size(root) == 4) {
        const char *challenge = field(root, "challenge");
        ok = valid_challenge(challenge) && copy_field(frame->challenge, sizeof(frame->challenge), challenge);
    } else if (awaiting_ack && !strcmp(type, "jarvis.ack") && yyjson_obj_size(root) == 7) {
        const char *state = field(root, "state");
        const char *brief = field(root, "brief");
        const char *job = field(root, "job");
        const char *commentary = field(root, "commentary");
        ok = valid_state(state) && valid_brief(brief) && valid_job(job) &&
            copy_field(frame->state, sizeof(frame->state), state) &&
            copy_field(frame->brief, sizeof(frame->brief), brief) &&
            copy_field(frame->job, sizeof(frame->job), job) &&
            copy_field(frame->commentary, sizeof(frame->commentary), commentary);
        if (ok && *commentary && (strcmp(brief, "ready") || !*job ||
            (strcmp(state, "active") && strcmp(state, "idle")))) ok = false;
    }
done:
    yyjson_doc_free(doc);
    if (!ok) memset(frame, 0, sizeof(*frame));
    return ok;
}

int jarvis_wire_sample(char *out, size_t cap, uint64_t sequence,
    const char *challenge, uint32_t epoch, const char *state)
{
    if (!out || !cap || !sequence || epoch > INT32_MAX ||
        !valid_challenge(challenge) || !valid_state(state)) return -1;
    int written = snprintf(out, cap,
        "{\"type\":\"jarvis.sample\",\"version\":1,\"sequence\":%llu,"
        "\"challenge\":\"%s\",\"epoch\":%lu,\"state\":\"%s\"}",
        (unsigned long long)sequence, challenge, (unsigned long)epoch, state);
    return written > 0 && (size_t)written < cap ? written : -1;
}
