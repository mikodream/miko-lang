/* runtime_gc_stats.c - the collector's byte counters must be self-consistent.
 *
 * Two things are being checked, and they are different in kind:
 *
 *   1. The identity. alloc_bytes - free_bytes == live_bytes is exact, because all three
 *      are sums of the same per-block quantity. It catches a missed allocation, a missed
 *      free, or a double count on either side. It is deterministic, so it is safe to
 *      assert rather than "log and inspect".
 *
 *   2. The formula. A block costs MIKO_GC_BLOCK_BYTES (40) + MIKO_GC_HEADER_BYTES (16) +
 *      length + one NUL. The header documents that number, so pinning it here means a
 *      change to the block layout fails this test instead of quietly shifting every
 *      benchmark baseline that was measured against the old size.
 *
 * Deliberately no timing assertion: pause_* are measured, not judged. Asserting a
 * duration would make this test fail on a loaded machine, which is the kind of
 * environment fact dressed as a code verdict this project keeps removing.
 */

#include "miko_runtime.h"

#include <stdio.h>
#include <string.h>

/* Kept as literals on purpose: they are the documented layout, not a derived quantity.
 * sizeof(struct) is private to the runtime, so if these drift the delta check below
 * fails and says so. */
#define MIKO_GC_BLOCK_BYTES 40
#define MIKO_GC_HEADER_BYTES 16

static int check_identity(const char* where) {
    MikoGcStats stats;
    miko_gc_stats(&stats);
    if (stats.alloc_bytes < stats.free_bytes) {
        printf("gc-stats: FAIL at %s: free_bytes exceeds alloc_bytes\n", where);
        return 1;
    }
    if (stats.alloc_bytes - stats.free_bytes != stats.live_bytes) {
        printf("gc-stats: FAIL at %s: alloc %llu - free %llu != live %llu\n", where,
               stats.alloc_bytes, stats.free_bytes, stats.live_bytes);
        return 1;
    }
    return 0;
}

int main(void) {
    if (miko_gc_thread_register() != 0) {
        puts("gc-stats: FAIL: could not register the thread");
        return 1;
    }

    if (check_identity("start") != 0) return 2;

    /* Every name in the vocabulary must resolve. A name that silently returns 0 would
     * make a benchmark read "0 bytes allocated" and look like a measurement. The list is
     * kept here as well as in the runtime table on purpose: this is the outside view, and a
     * test that read the runtime's own table would agree with it by construction. Adding a
     * field to MikoGcStats without adding it to that table already fails to compile; this
     * catches the other half, a name the table has but the outside world cannot use. */
    static const char* names[] = {
        "alloc_bytes", "free_bytes", "live_bytes", "peak_live_bytes",
        "collections", "pause_total_us", "pause_max_us",
        "degrades", "degrades_no_roots",
        "setbuild_us", "mark_us", "sweep_us",
        "setbuild_max_us", "mark_max_us", "sweep_max_us",
        "set_inserts", "set_rehash_puts",
        "object_inserts", "object_rehash_puts"
    };
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); ++i) {
        long long value = -1;
        if (miko_gc_stat_by_name(names[i], &value) != 1) {
            printf("gc-stats: FAIL: counter '%s' is not recognised\n", names[i]);
            return 3;
        }
        if (value < 0) {
            printf("gc-stats: FAIL: counter '%s' returned %lld\n", names[i], value);
            return 3;
        }
    }
    long long ignored = 0;
    if (miko_gc_stat_by_name("no_such_counter", &ignored) != 0) {
        puts("gc-stats: FAIL: an unknown counter name was accepted");
        return 4;
    }

    /* The formula, measured as a delta so earlier allocations cannot confuse it. */
    MikoGcStats before;
    miko_gc_stats(&before);
    enum { STRINGS = 64, LENGTH = 10 };
    for (int i = 0; i < STRINGS; ++i) {
        char* text = miko_str_alloc(LENGTH);
        if (text == NULL) return 5;
        memset(text, 'a', LENGTH);
    }
    MikoGcStats after;
    miko_gc_stats(&after);

    const unsigned long long per_block =
        (unsigned long long)MIKO_GC_BLOCK_BYTES + MIKO_GC_HEADER_BYTES + LENGTH + 1ULL;
    const unsigned long long expected = per_block * STRINGS;
    const unsigned long long observed = after.alloc_bytes - before.alloc_bytes;
    if (observed != expected) {
        printf("gc-stats: FAIL: %d strings of length %d cost %llu bytes, expected %llu\n",
               STRINGS, LENGTH, observed, expected);
        return 6;
    }

    if (check_identity("after allocating") != 0) return 7;

    /* peak_live_bytes is sampled after a sweep, so it can never be below the live set it
     * was sampled from, nor above everything ever allocated. */
    if (after.peak_live_bytes > after.alloc_bytes) {
        puts("gc-stats: FAIL: peak_live_bytes exceeds alloc_bytes");
        return 8;
    }

    /* A forced collection must advance the counter by exactly one and break the identity
     * nowhere. */
    const unsigned long long runs_before = after.collections;
    miko_gc_collect_now();
    MikoGcStats after_collect;
    miko_gc_stats(&after_collect);
    if (after_collect.collections != runs_before + 1) {
        printf("gc-stats: FAIL: collections went %llu -> %llu, expected exactly one more\n",
               runs_before, after_collect.collections);
        return 9;
    }
    if (after_collect.peak_live_bytes < after_collect.live_bytes) {
        puts("gc-stats: FAIL: peak_live_bytes is below live_bytes after a sweep");
        return 10;
    }
    if (after_collect.pause_max_us > after_collect.pause_total_us) {
        printf("gc-stats: FAIL: pause_max_us %llu exceeds pause_total_us %llu\n",
               after_collect.pause_max_us, after_collect.pause_total_us);
        return 11;
    }
    if (check_identity("after collecting") != 0) return 12;

    miko_gc_thread_unregister();
    puts("gc-stats: pass");
    return 0;
}
