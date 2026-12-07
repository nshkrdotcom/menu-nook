#include "../src/jarvis_review_wire.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#define HOST "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
#define BOOT "cccccccccccccccccccccccccccccccc"
#define REV "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
#define BASE "J2 H " HOST " 1 " BOOT " "
#define READY BASE "ready " REV " work " REV " 576f726b "
static bool parse(const char *source, JarvisReviewFrame *frame)
{
    char body[JARVIS_REVIEW_FRAME];
    size_t length = strlen(source);
    assert(length < sizeof(body));
    memcpy(body, source, length + 1);
    return jarvis_review_decode(body, length, frame);
}
int main(void)
{
    JarvisReviewFrame f;
    assert(parse(READY "68690a7468657265", &f));
    assert(f.sequence == 1 && !f.unchanged && !strcmp(f.project, "work"));
    assert(!strcmp(f.label, "Work") && !strcmp(f.text, "hi\nthere"));
    assert(parse(READY "=", &f) && f.unchanged);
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
