/* runtime_gc_set_sizing.c - the lookup must be sized for what it holds, not grown into.
 *
 * Once per collection the collector throws its address lookup away and rebuilds it from the block
 * list, so every block is hashed at least once. If the table starts empty and doubles as blocks
 * arrive, each block is hashed again at every doubling behind it - and the doubling that matters
 * rehashes everything already inserted. The cost of that is not obvious from a timer, because a
 * timer reports nanoseconds and those depend on the machine, the clock and where the allocator
 * happened to put each block.
 *
 * This file asserts on the structural quantity instead:
 *
 *     (inserts + rehash puts) / inserts
 *
 * A block must be hashed once to be inserted, so this is 1.0 for a lookup sized for its contents.
 * Every doubling the table needed on the way adds rehash work, and the ratio rises with the number
 * of doublings - not with the size of the heap, not with the speed of the machine, and not with
 * anything else that varies between runs. It is the closest thing this collector has to a
 * deterministic statement about its own efficiency: the same code path produces the same ratio at
 * any heap size.
 *
 * The threshold is 1.05, which leaves room for a table that is reserved once and never grows. It
 * is deliberately not expressed as "at most two doublings" or similar: the point is that a sized
 * table needs no rehash at all, and a number that permits some is a number that hides a regression
 * in the sizing arithmetic.
 *
 * Why the ratio is measured from counters rather than timed
 *
 * An earlier version of this work used pause_total/alloc_bytes as the measure of the same thing,
 * and it works, but it moves with the machine. Two runs of one binary on one input gave average
 * probe lengths of 2.09 and 2.58 steps - a 23% swing from address layout alone - which is what
 * happens when a metric is a function of where malloc put things. Counting hashes removes that
 * class of variation entirely: the counts are integers and they only change when the code does.
 *
 * Both the block-derived paths are covered by running the same assertion twice: strings go through
 * the tracked-block lookup, and vec headers go through the object lookup, which is a second set
 * sized by a second reserve. A program with vecs that only sized the first one would pass a
 * strings-only test and still rehash.
 */

#include "miko_runtime.h"

#include <stdio.h>
#include <stdlib.h>

extern void miko_set_args(int argc, char** argv);
extern long long miko_str_len(const char* text);

static int failures = 0;

static void check(int condition, const char* what) {
    if (!condition) {
        printf("gc-set-sizing: FAIL: %s\n", what);
        failures++;
    }
}

/* Allocates and discards enough strings to force several collections, which is what makes the
 * lookup get rebuilt several times. Discarded on purpose: a small live set is the case where an
 * unsized table wastes the most work per block, and it is also the common case. */
static int churn_strings(long count) {
    for (long i = 0; i < count; i++) {
        char* text = miko_str_alloc(8);
        if (text == NULL) { return 0; }
        text[0] = 'x';
        text[7] = 0;
        if (miko_str_len(text) != 8) { return 0; }
    }
    return 1;
}

/* A container header allocated the way codegen allocates one, so the object lookup is exercised.
 * The scan callback is the real one, because a NULL scan routes the block into the other set and
 * the point here is to size the object set.
 *
 * The headers are written into the caller's stack array rather than dropped. The scan is
 * conservative and walks the stack, so a pointer visible in a live frame keeps its block alive;
 * a header allocated and forgotten is collected before the next cycle and the object lookup ends
 * up nearly empty. An earlier version of this workload did exactly that and reported 294 live
 * headers out of the 20000 it had allocated, which would have made the assertion below pass
 * without testing anything. */
static int build_vec_headers(void** keep, long count) {
    for (long i = 0; i < count; i++) {
        void* header = miko_gc_alloc_object(24, miko_gc_scan_vec);
        if (header == NULL) { return 0; }
        long long* words = (long long*)header;
        words[0] = 0;   /* length */
        words[1] = 0;   /* capacity */
        words[2] = 0;   /* data */
        keep[i] = header;
    }
    return 1;
}

int main(int argc, char** argv) {
    miko_set_args(argc, argv);

    MikoGcStats before;
    miko_gc_stats(&before);

    /* 4000 is chosen to exceed the object lookup's initial capacity of 1024. Below that, an
     * unreserved table never grows and the assertion on the object ratio cannot fail - the test
     * would pass for the wrong reason. */
    void* live_headers[4000];

    if (!build_vec_headers(live_headers, 4000)) {
        printf("gc-set-sizing: FAIL: object allocation failed\n");
        return 2;
    }
    if (!churn_strings(400000)) {
        printf("gc-set-sizing: FAIL: string allocation failed\n");
        return 2;
    }

    /* One more churn past the collections the vecs caused, so both lookups are rebuilt with both
     * kinds of block present. */
    if (!churn_strings(200000)) {
        printf("gc-set-sizing: FAIL: second string allocation failed\n");
        return 2;
    }

    /* Reading the headers keeps the array live to the end of the function, which is what stops the
     * collector from reclaiming them before the assertions run. */
    long long checksum = 0;
    for (long i = 0; i < 4000; i++) {
        checksum += ((long long*)live_headers[i])[0];
    }
    if (checksum != 0) {
        printf("gc-set-sizing: FAIL: container headers were damaged (checksum %lld)\n", checksum);
        return 1;
    }

    MikoGcStats after;
    miko_gc_stats(&after);

    const unsigned long long inserts = after.set_inserts - before.set_inserts;
    const unsigned long long rehash = after.set_rehash_puts - before.set_rehash_puts;
    const unsigned long long obj_inserts = after.object_inserts - before.object_inserts;
    const unsigned long long obj_rehash = after.object_rehash_puts - before.object_rehash_puts;
    const unsigned long long collections = after.collections - before.collections;

    printf("gc-set-sizing: collections=%llu inserts=%llu rehash_puts=%llu\n",
           collections, inserts, rehash);
    printf("gc-set-sizing: object_inserts=%llu object_rehash_puts=%llu\n",
           obj_inserts, obj_rehash);

    /* Without collections there is no rebuild, and a ratio computed from a handful of inserts
     * says nothing. This has to come first or everything below passes vacuously. */
    check(collections >= 2, "the workload must trigger at least two collections");
    check(inserts > 0, "the lookup must have been filled at least once");
    /* The workload holds 4000 container headers on purpose: that is more than the object lookup's
     * initial capacity of 1024, so a lookup that is not reserved has to grow and the second
     * assertion below can fail. A test that held fewer would pass without exercising that path. */
    check(obj_inserts > 0, "the object lookup must have been filled - the workload holds "
                           "container headers so that this is not vacuous");

    const unsigned long long hashes = inserts + rehash;
    const unsigned long long obj_hashes = obj_inserts + obj_rehash;
    printf("gc-set-sizing: hashes=%llu per_insert_x100=%llu\n",
           hashes, inserts ? (hashes * 100ULL / inserts) : 0);
    printf("gc-set-sizing: object_hashes=%llu per_insert_x100=%llu\n",
           obj_hashes, obj_inserts ? (obj_hashes * 100ULL / obj_inserts) : 0);

    /* The assertions, one per lookup. They are separate on purpose: a single combined ratio is
     * dominated by whichever lookup saw more inserts, so a cascade in the smaller one disappears.
     * Measured when this was written - holding 4000 headers and churning 387000 strings, a
     * completely unreserved object lookup moved the combined ratio from 1.00 to 1.01, while on its
     * own it read 1.34. The combined form would have passed the fault. */
    check(hashes * 100ULL <= inserts * 105ULL,
          "the string lookup must be sized for its contents: hashes per insert must be <= 1.05, "
          "and every rehash above that is a table grown into rather than reserved");
    check(obj_hashes * 100ULL <= obj_inserts * 105ULL,
          "the object lookup must be sized for its contents: hashes per insert must be <= 1.05, "
          "reported separately because the combined ratio hides it behind the string lookup");

    if (failures != 0) {
        return 1;
    }
    printf("gc-set-sizing: pass\n");
    return 0;
}
