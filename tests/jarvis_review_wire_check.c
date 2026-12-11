#include "../src/jarvis_review_wire.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#define HOST "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
#define BOOT "cccccccccccccccccccccccccccccccc"
#define REV "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
#define BASE "J4 H " HOST " 1 " BOOT " " HOST " card 7 "
#define READY BASE "ready " REV " work " REV " 576f726b "
static bool parse(const char *source, JarvisReviewFrame *frame)
{
    char body[JARVIS_REVIEW_FRAME];
    size_t length = strlen(source);
    assert(length < sizeof(body));
    memcpy(body, source, length + 1);
    return jarvis_review_decode(body, length, frame);
}
#define CONTROL "J4 H " HOST " 1 " BOOT " " HOST " "
static bool control(const char *s)
{
    JarvisControl f;
    char b[512];
    memcpy(b, s, strlen(s) + 1);
    return jarvis_control_decode(b, strlen(b), &f);
}
int main(void)
{
    assert(control(CONTROL "confirm_arm 9223372036854775807"));
    assert(control(CONTROL "poll 0"));
    assert(control(CONTROL "disarm 9"));
    assert(control("J4 H " HOST " 1 00000000000000000000000000000000 " HOST " hello 0"));
    assert(!control(CONTROL "hello 0"));
    assert(!control(CONTROL "poll 1"));
    assert(!control(CONTROL "confirm_arm 9223372036854775808"));
    assert(!control(CONTROL "confirm_arm 01"));
    assert(!control(CONTROL "confirm_arm 0"));
    assert(!control(CONTROL "disarm 1 extra"));
    assert(!control(CONTROL " poll 0"));
    JarvisReviewFrame f;
    assert(!parse(BASE "pending " REV " - - - 6162", &f));
    assert(parse(READY "68690a7468657265", &f));
    assert(f.sequence == 1 && f.epoch == 7 && !strcmp(f.project, "work"));
    assert(!strcmp(f.label, "Work") && !strcmp(f.text, "hi\nthere"));
    assert(!parse(READY "=", &f));
    assert(parse(BASE "paused " REV " - - - -", &f));
    assert(parse(BASE "rearm " REV " - - - -", &f));
    assert(!parse(READY "00", &f));
    assert(!parse(READY "1b", &f));
    assert(!parse(READY "6", &f));
    assert(!parse(READY "GG", &f));
    assert(!parse(READY "68 extra", &f));
    assert(!parse(READY " 68", &f));
    assert(!parse(BASE "paused " REV " work " REV " - 68", &f));
    assert(!parse(BASE "rearm " REV " - - - =", &f));
    assert(!parse("J2 H " HOST " 01 " BOOT " ready " REV " work " REV " - -", &f));
    puts("Jarvis review wire checks passed");
    return 0;
}
