#include "../src/jarvis_wire.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

#define CHALLENGE "0123456789abcdef0123456789abcdef"
#define POLL "{\"type\":\"jarvis.poll\",\"version\":1,\"sequence\":1,\"challenge\":\"" CHALLENGE "\"}"
#define ACK "{\"type\":\"jarvis.ack\",\"version\":1,\"sequence\":1,\"state\":\"idle\",\"brief\":\"ready\",\"job\":\"brief-1\",\"commentary\":\"Local draft\"}"
#define CHECK(text, seq, ack) jarvis_wire_decode(text, strlen(text), seq, ack, &frame)

int main(void)
{
    JarvisFrame frame;
    char out[256];
    assert(CHECK(POLL, 1, false));
    assert(!strcmp(frame.challenge, CHALLENGE));
    assert(!CHECK(POLL, 2, false));
    assert(!CHECK(POLL, 1, true));
    assert(!CHECK("{}", 1, false));
    assert(!CHECK("{\"type\":\"jarvis.poll\",\"version\":1,\"sequence\":1,\"challenge\":\"bad\"}", 1, false));
    assert(CHECK(ACK, 1, true));
    assert(!strcmp(frame.commentary, "Local draft"));
    assert(!CHECK(ACK, 1, false));
    assert(!CHECK(ACK, 2, true));
    assert(!CHECK("{\"type\":\"jarvis.ack\",\"version\":1,\"sequence\":1,\"state\":\"paused\",\"brief\":\"ready\",\"job\":\"brief-1\",\"commentary\":\"Private\"}", 1, true));
    assert(!CHECK("{\"type\":\"jarvis.poll\",\"version\":1,\"sequence\":1,\"challenge\":\"" CHALLENGE "\",\"extra\":true}", 1, false));
    assert(jarvis_wire_sample(out, sizeof(out), 1, CHALLENGE, 7, "active") > 0);
    assert(!strcmp(out, "{\"type\":\"jarvis.sample\",\"version\":1,\"sequence\":1,\"challenge\":\"" CHALLENGE "\",\"epoch\":7,\"state\":\"active\"}"));
    assert(jarvis_wire_sample(out, sizeof(out), 1, CHALLENGE, 7, "raw") < 0);
    assert(jarvis_wire_sample(out, sizeof(out), 1, CHALLENGE, UINT32_MAX, "active") < 0);
    assert(jarvis_wire_sample(out, 2, 1, CHALLENGE, 7, "active") < 0);
    puts("jarvis_wire_check: 17 assertions passed");
    return 0;
}
