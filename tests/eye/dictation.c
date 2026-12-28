#include "../../corp-voice/macos/VoiceBridge/phud_dictation.h"
#include <assert.h>

static bool focused = true, available = true;
static int down, up, inserts;
static bool focus(void) { return focused; }
static bool start_fn(void) { if (available) down++; return available; }
static bool insert(const char *s) { assert(strcmp(s, "你好:OK") == 0); inserts++; return true; }
static void release(void) { if (down > up) up++; }
static const dict_actions_t actions = {focus,focus,start_fn,insert,release};
static dict_press_t press;
static void test(unsigned long owner, bool allowed, uint64_t ms, const char *cmd, const char *want) {
    char reply[40];
    dict_command(&press, &actions, owner, allowed, ms, cmd, reply);
    assert(strcmp(want, reply) == 0);
}
int main(void) {
    test(7, true, 0, "DICT_BEGIN:bad", "");
    test(7, true, 0, "DICT_BEGIN:01234567:other", "");
    test(7, false, 0, "DICT_BEGIN:01234567", "DICT:01234567:BLOCKED");
    focused = false;
    test(7, true, 1, "DICT_BEGIN:abcd1234", "DICT:abcd1234:BLOCKED");
    assert(!down && !up);
    focused = true;
    test(7, true, 2, "DICT_BEGIN:abcd1234", "DICT:abcd1234:FN");
    test(7, true, 3, "DICT_BEGIN:abcd1234", "DICT:abcd1234:FN");
    test(8, true, 4, "DICT_END:abcd1234", "");
    test(7, true, 5, "DICT_END:00000000", "");
    assert(down == 1 && !up);
    test(7, true, 999, "DICT_KEEP:abcd1234", "");
    assert(!dict_expired(&press,3998) && dict_expired(&press,3999));
    test(7, true, 3999, "DICT_KEEP:abcd1234", "DICT:abcd1234:BLOCKED");
    assert(up == 1 && press.route == DICT_IDLE);
    test(7, true, 4020, "DICT_BEGIN:abcd1235", "DICT:abcd1235:FN");
    test(7, false, 4021, "DICT_END:abcd1235", "");
    test(7, false, 4022, "DICT_END:abcd1235", "");
    assert(up == 2 && down == 2);
    available = false;
    test(9, true, 5000, "DICT_BEGIN:deadbeef", "DICT:deadbeef:PHONE");
    focused = false;
    test(9, true, 5100, "DICT_TEXT:deadbeef:你好:OK", "DICT:deadbeef:BLOCKED");
    assert(!inserts && press.route == DICT_IDLE);
    focused = available = true;
    test(9, true, 5200, "DICT_DRAFT:deadcafe", "DICT:deadcafe:PHONE");
    test(9, true, 5300, "DICT_TEXT:deadcafe:你好:OK", "DICT:deadcafe:INSERTED");
    test(9, true, 5400, "DICT_TEXT:deadcafe:你好:OK", "DICT:deadcafe:BLOCKED");
    test(9, true, 5500, "DICT_DRAFT:dead0000", "DICT:dead0000:PHONE");
    test(9, true, 5600, "DICT_TEXT:dead0000:send\n", "DICT:dead0000:BLOCKED");
    assert(down == 2 && inserts == 1 && up == down);
    test(9, true, 5700, "DICT_BEGIN:DEADBEEF", "DICT:DEADBEEF:FN");
    dict_reset(&press,&actions);
    assert(down == 3 && up == down);
    test(9, true, 6000, "DICT_DRAFT:feed0001", "DICT:feed0001:PHONE");
    test(9, true, 6010, "DICT_SIZE:feed0001:9", "");
    test(9, true, 6020, "DICT_TEXT:feed0001:你好", "");
    assert(inserts == 1);
    test(9, true, 6030, "DICT_TEXT:feed0001::OK", "DICT:feed0001:INSERTED");
    assert(inserts == 2 && press.received == 0 && !press.text[0]);
    test(9, true, 6100, "DICT_DRAFT:feed0002", "DICT:feed0002:PHONE");
    test(9, true, 6110, "DICT_SIZE:feed0002:9", "");
    test(9, true, 6120, "DICT_TEXT:feed0002:你好", "");
    focused = false;
    test(9, true, 6130, "DICT_TEXT:feed0002::OK", "DICT:feed0002:BLOCKED");
    assert(inserts == 2 && !press.text[0]);
    puts("PASS: Fn, phone, session isolation, renew, expired press, focus and draft.");
}
