#include "../src/jarvis_observe_wire.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#define HOST "0123456789abcdef0123456789abcdef"
#define BOOT "abcdef0123456789abcdef0123456789"
#define COLLECT "J5 H " HOST " " BOOT " 8 9 collect 0 0 0 0"
#define READ "J5 H " HOST " " BOOT " 8 9 read 0 0 0 0"
#define FOCUS "J5 H " HOST " " BOOT " 8 11 live 42 0 0 0"
#define ACK "J5 H " HOST " " BOOT " 8 10 ack 42 1 512 4294967295"
int main(void)
{
    JarvisObserve f;
    assert(observe_decode(READ, strlen(READ), &f) && f.verb == OBS_READ && f.epoch == 8 && f.sequence == 9);
    assert(observe_decode(COLLECT, strlen(COLLECT), &f) && f.verb == OBS_COLLECT);
    assert(observe_decode(ACK, strlen(ACK), &f) && f.verb == OBS_ACK && f.first == 42 && f.count == 1 && f.length == 512 && f.checksum == UINT32_MAX);
    const char *invalid[] = {"J5 H " HOST " " BOOT " 8 9 collect 1 0 0 0", "J5 H " HOST " " BOOT " 8 11 live 0 0 0 0", "J5 H " HOST " " BOOT " 8 11 live 1 1 0 0", READ " ", READ " 0", "J5 H " HOST " " BOOT " 8 9 read 1 0 0 0", "J5 H " HOST " " BOOT " 08 9 read 0 0 0 0", "J5 H " HOST " " BOOT " 8 9 ack 1 1 65537 1", "J5 H " HOST " " BOOT " 8 9 ack 9223372036854775807 1 1 1"};
    for (size_t i = 0; i < sizeof(invalid)/sizeof(invalid[0]); ++i) assert(!observe_decode(invalid[i], strlen(invalid[i]), &f));
    char page[2048];
    assert(observe_decode(FOCUS, strlen(FOCUS), &f) && f.verb == OBS_LIVE && f.first == 42);
    assert(observe_live(page, sizeof(page), &f, HOST, ACT_FOCUS, NULL, 567));
    assert(strstr(page, "\"window\":\"" HOST "\"") && strstr(page, "\"first_seq\":42") &&
           strstr(page, "\"role\":\"focus\"") && strstr(page, "\"observed_us\":567") &&
           !strstr(page, "relation"));
    assert(!observe_live(page, 10, &f, HOST, ACT_FOCUS, NULL, 567));
    assert(!observe_live(page, sizeof(page), &f, "title", ACT_FOCUS, NULL, 567));
    assert(observe_live(page, sizeof(page), &f, NULL, ACT_GAP, NULL, 567) && strstr(page, "\"role\":\"gap\""));
    assert(observe_live(page, sizeof(page), &f, HOST, ACT_INVOKE, BOOT, 567));
    assert(strstr(page, "\"role\":\"invoke\"") && strstr(page, "\"target\":\"" BOOT "\""));
    assert(!observe_live(page, sizeof(page), &f, NULL, ACT_INVOKE, BOOT, 567));
    assert(!observe_live(page, sizeof(page), &f, HOST, ACT_INVOKE, "text", 567));
    assert(observe_live(page, sizeof(page), &f, HOST, ACT_BLOCKER, BOOT, 567));
    assert(strstr(page, "\"role\":\"blocker\""));
    assert(observe_live(page, sizeof(page), &f, HOST, ACT_QUEUED, BOOT, 567));
    assert(strstr(page, "\"role\":\"queue_ack\""));
    assert(!observe_live(page, sizeof(page), &f, HOST, ACT_QUEUED, NULL, 567));
    assert(!observe_live(page, sizeof(page), &f, HOST, ACT_FOCUS, BOOT, 567));
    assert(observe_action(page, sizeof(page), BOOT, 3, HOST, ACT_QUEUED, BOOT, 567));
    assert(strstr(page, "desktop.accessibility") && strstr(page, "\"role\":\"queue_ack\"") &&
           strstr(page, "\"previous\":\"Mg==\"") && strstr(page, "\"following\":\"Mw==\""));
    assert(!observe_action(page, sizeof(page), BOOT, 3, HOST, ACT_QUEUED, NULL, 567));
    assert(!observe_action(page, sizeof(page), BOOT, 3, "title", ACT_INVOKE, BOOT, 567));
    assert(observe_action(page, sizeof(page), BOOT, 3, NULL, ACT_GAP, NULL, 567));
    assert(strstr(page, "overflow"));
    size_t n = observe_lifecycle(page, sizeof(page), BOOT, 8, 1, 123, false);
    assert(n && strlen(page) == n && strstr(page, "\"previous\":null") && strstr(page, "\"following\":\"Mg==\"") && strstr(page, "desktop.lifecycle") && strstr(page, "unavailable") && strstr(page, "\"last\":2"));
    n = observe_lifecycle(page, sizeof(page), BOOT, 9, 3, 456, true);
    assert(n && strstr(page, "\"previous\":\"Mg==\"") && strstr(page, "\"following\":\"Mw==\"") && strstr(page, "source_restart"));
    assert(!observe_lifecycle(page, 10, BOOT, 9, 3, 456, true));
    puts("J5 observation request and lifecycle envelope fixtures passed");
    return 0;
}
