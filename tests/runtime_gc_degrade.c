/* runtime_gc_degrade.c - the collector must leak rather than free a live block.
 *
 * The collector decides liveness by asking an address set "is this a live block start" and
 * by scanning thread stacks. There are exactly two ways both of those can fail while the
 * program is still correct, and they are the same shape: marking that cannot be trusted.
 *
 *   1. A lookup set cannot grow (calloc returns NULL), so a key it should hold is missing.
 *      A missing key and a genuine non-pointer give the same answer.
 *   2. No thread is registered and none can be, so no stack is scanned and nothing is
 *      marked at all. This is the more total failure of the two: with an empty root set,
 *      every block looks like garbage.
 *
 * Either way a live block can be left unmarked and the sweep would free an object the
 * program still holds. The runtime resolves that in favour of leaking, because its own
 * header comment says "Leaking is recoverable; freeing a live string is not". This test is
 * what makes that resolution real rather than claimed, and it is the only place either
 * degraded path runs at all - on a machine with memory neither is reachable, which is
 * exactly why both have injection knobs:
 *
 *   (unset)                   normal        frees happen, degrades stays 0
 *   MIKO_GC_SET_FAIL_AFTER=1  set-incomplete degrades > 0, nothing freed
 *   MIKO_GC_NO_REGISTER=1     no-roots      degrades > 0, nothing freed
 *
 * In every mode the saved strings must still read back correctly. That is the whole point:
 * they are reachable only through pointers the program kept, and the failure being tested is
 * those pointers turning into dangling ones.
 *
 * The same source runs all three modes, selected by the environment, so the run that proves
 * a knob works and the run that proves the default is sane come from identical code.
 */

#include "miko_runtime.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* miko_str_len is a real exported symbol (runtime/miko_runtime.c, no static) but it is not
 * in the header, because generated code never calls it - the compiler reads the length field
 * directly. Declared locally rather than added to the header: this test is its only outside
 * caller, and widening the public surface for a test is how an API grows things nobody uses.
 * Reading the length matters because it walks the block header, which is the part an
 * allocator overwrites when it hands the memory to someone else. */
extern long long miko_str_len(const char* text);

/* miko_set_args is the first thing a generated main calls, and it is what makes the
 * collector learn stack bounds and register this thread.
 *
 * Skipping it is a trap this test fell into once: with no thread registered, no stack was
 * scanned, nothing was marked, and every string was collected. The first version of this
 * file omitted the call and reported 48 of 64 saved strings as unreadable - a red result
 * that looked like a collector bug and was actually the test not being a program. The
 * survivors were simply freed blocks the allocator had not reused yet, which is why the
 * count drifted with the number of saved strings (bad = n - 15) instead of being
 * all-or-nothing.
 *
 * A runtime test that does not do what a generated main does is testing a different runtime
 * than the one that ships. */
extern void miko_set_args(int argc, char** argv);

static int failures = 0;

static void check(int condition, const char* what) {
    if (!condition) {
        printf("gc-degrade: FAIL: %s\n", what);
        failures++;
    }
}

static int env_on(const char* name) {
    const char* value = getenv(name);
    return value != NULL && value[0] != 0 && value[0] != '0';
}

/* Fills `kept` with distinct strings, then allocates enough garbage to cross several
 * collections. The kept strings are written through the caller's array, which lives on the
 * stack of main - that is the root the scan is supposed to find. */
static int build_strings(char** kept, int keep_count, int garbage_count) {
    for (int i = 0; i < keep_count; i++) {
        char* text = miko_str_alloc(8);
        if (text == NULL) { return 0; }
        for (int c = 0; c < 8; c++) { text[c] = (char)('a' + (i % 26)); }
        text[8] = 0;
        kept[i] = text;
    }
    int sunk = 0;
    for (int i = 0; i < garbage_count; i++) {
        char* junk = miko_str_alloc(32);
        if (junk == NULL) { return 0; }
        junk[0] = 'x';
        junk[31] = 0;
        sunk = sunk + 1;
    }
    return sunk == garbage_count;
}

static int all_kept_are_readable(char** kept, int count) {
    for (int i = 0; i < count; i++) {
        if (kept[i] == NULL) { return 0; }
        if (kept[i][0] != (char)('a' + (i % 26))) { return 0; }
        if (miko_str_len(kept[i]) != 8) { return 0; }
    }
    return 1;
}

int main(int argc, char** argv) {
    /* Exactly what a generated main does before any user code runs. Under
     * MIKO_GC_NO_REGISTER this call refuses to record the thread, which is how the
     * empty-root-set path is reached. */
    miko_set_args(argc, argv);

    const int degraded = env_on("MIKO_GC_SET_FAIL_AFTER") || env_on("MIKO_GC_NO_REGISTER");

    /* A LOCAL array, deliberately, not static: the collector finds roots by scanning the
     * thread stack, and .bss is not part of that range. A static array would hold the
     * pointers somewhere the scan never looks, so the strings would be collected out from
     * under the test and it would report a mis-free that says nothing about the guard. */
    char* kept[64];
    const int keep_count = 64;
    const int garbage_count = 200000;

    MikoGcStats before;
    miko_gc_stats(&before);

    if (!build_strings(kept, keep_count, garbage_count)) {
        printf("gc-degrade: FAIL: could not allocate the test strings\n");
        return 1;
    }

    MikoGcStats after;
    miko_gc_stats(&after);

    check(after.collections > before.collections,
          "no collection happened, so nothing about the sweep was exercised");
    check(all_kept_are_readable(kept, keep_count),
          "a saved string was not readable after collection - that is the mis-free the guards exist to prevent");

    if (!degraded) {
        /* degrades must stay zero in a normal run, and this one assertion guards two
         * opposite failures:
         *
         *   Direction 1 - the alarm. A degraded run is not a normal run. If the collector
         *   starts leaking during ordinary work then collections have stopped freeing, and
         *   without this assertion the only symptom would be memory that grows, noticed
         *   later and blamed on something else.
         *
         *   Direction 2 - the reverse guard. The two degrade conditions are computed from
         *   set completeness and thread registration. An edit that made
         *   marking_is_incomplete true on every collection - an inverted comparison, a flag
         *   never cleared, a registration check that always fails - would turn the collector
         *   off for everyone while looking exactly like safety. degrades climbing here is how
         *   that shows up, which makes this the only test that can catch a guard that became
         *   a shutdown.
         *
         * Same number, two meanings, so the message names both. */
        check(after.degrades == 0,
              "a normal run reported degrades > 0: either the collector is leaking when it "
              "should not be, or a degrade guard is stuck on and has quietly turned "
              "collection off");
        check(after.free_bytes > before.free_bytes,
              "a normal run freed nothing, so the degraded path is not distinguishable from the normal one");
        printf("gc-degrade: normal path ok (collections +%llu, freed %llu bytes, degrades 0)\n",
               after.collections - before.collections,
               after.free_bytes - before.free_bytes);
    } else {
        /* A degraded path. The strings survive, the leak is visible, and the event is
         * counted - a degraded run must never be able to look normal in a report. */
        check(after.degrades > 0, "a degraded run did not count a degrade, so it would look normal");
        check(after.live_bytes >= before.live_bytes,
              "live_bytes fell while degrading, so blocks were freed despite the guard");
        check(after.alloc_bytes - after.free_bytes == after.live_bytes,
              "the alloc - free == live identity broke, so the accounting stopped describing the heap");
        printf("gc-degrade: degraded path ok (%s active, %llu degrade(s), "
               "freed %llu bytes, saved strings readable)\n",
               env_on("MIKO_GC_NO_REGISTER") ? "MIKO_GC_NO_REGISTER" : "MIKO_GC_SET_FAIL_AFTER",
               after.degrades, after.free_bytes - before.free_bytes);
    }

    if (failures > 0) {
        return 12;
    }
    printf("gc-degrade: pass\n");
    return 0;
}
