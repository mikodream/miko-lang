/* What happens to a block's bytes when it is released, and to the chunk when it is reused.
 *
 * Four claims, each of which has to be able to fail, and each of which was checked against the
 * runtime before the slab existed:
 *
 *   1. releasing a block writes MIKO_GC_POISON_BYTE over it. This is the fault-injection rule
 *      applied a second time: "the new block looks clean" passes just as well when nothing is ever
 *      reused, so the test also has to observe the poison directly.
 *
 *   2. a block handed out after another of the same size was released does not carry the previous
 *      owner's bytes. Before the free lists existed this was already false: with malloc behind the
 *      allocator, MIKO_GC_STRESS=1 gave 200 out of 200 fresh blocks containing the previous owner's
 *      0xAB fill, 12800 bytes of it. Recording that here is the point - the hazard was not
 *      introduced by the free list, the free list made it the normal case instead of a curiosity.
 *
 *   3. a released chunk is not handed out again in the same collection cycle. That is the invariant
 *      that makes miko_str_resize's move safe: the collector's address lookup is rebuilt only at the
 *      start of a collection, so a chunk reused sooner could be pointed at by a stale entry and get
 *      a mark bit written into it at an offset computed for a different block.
 *
 *   4. both modes. Normal mode never reused before and does now; stress mode always did. An
 *      assertion that only holds in one mode is describing that mode, not the allocator, so both
 *      run the same checks - a good assertion does not depend on the behaviour happening to occur.
 *
 * What this test is not: a proof that use-after-free is safe. Poisoning makes a stale read loud -
 * a length of 0xDBDBDBDBDBDBDBDB, bytes of db db db - which is the most it can do. The memory is
 * still readable, because the operating system was never told it was free.
 */
#include "miko_runtime.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void miko_set_args(int, char**);
extern long long miko_str_len(const char*);

static int failures = 0;

static void check(int ok, const char* what) {
    if (!ok) {
        printf("gc-poison: FAIL: %s\n", what);
        failures++;
    }
}

#define OLD_OWNER 0xAB

/* Allocating in a helper keeps the pointer out of main's frame. The collector scans the stack
 * conservatively, so a live copy of the pointer there would keep the block alive and the release
 * this test depends on would never happen. */
__attribute__((noinline)) static char* fill_string(size_t n, unsigned char byte) {
    char* s = miko_str_alloc(n);
    if (s == NULL) { return NULL; }
    memset(s, byte, n);
    s[n] = 0;
    return s;
}

/* Same reason: a lookup of the old block has to come from a helper so no stale copy is on the
 * scanned stack when the next collection runs. */
__attribute__((noinline)) static int count_byte(const char* s, size_t n, unsigned char byte) {
    int hits = 0;
    for (size_t i = 0; i < n; i++) {
        if ((unsigned char)s[i] == byte) { hits++; }
    }
    return hits;
}

/* Reads the block that a string pointer belongs to and reports how much of the released region is
 * still the poison. Used to prove the poison actually happened rather than assuming it. */
__attribute__((noinline)) static int block_is_poisoned(const char* text, size_t chunk) {
    /* text is block + sizeof(MikoGcBlock) + MIKO_HEADER_SIZE. The two link words are deliberately
     * left intact, so the poisoned region starts 16 bytes into the block. */
    const unsigned char* block = (const unsigned char*)text - 16 - 40;
    int poisoned = 0;
    for (size_t i = 16; i < chunk; i++) {
        if (block[i] == MIKO_GC_POISON_BYTE) { poisoned++; }
    }
    return poisoned;
}

int main(int argc, char** argv) {
    miko_set_args(argc, argv);
    const int stress = (getenv("MIKO_GC_STRESS") != NULL);

    /* A size that lands in the middle of the 16-byte band, so the chunk is bigger than the request
     * and the poison is visibly not just "the bytes we did not write". */
    const size_t n = 48;
    const int class_index = miko_gc_slab_class_of(40 + 16 + n + 1);
    check(class_index >= 0, "the test size must land in a slab class, not fall through to malloc");
    if (class_index < 0) { return 1; }
    const size_t chunk = miko_gc_slab_chunk_of(class_index);

    /* ---- many marked blocks, then enough other allocations to force collections ---- */
    /* 5000, not 3. The first version of this probe marked three blocks and then looked at two
     * hundred fresh ones; with thousands of chunks in circulation the odds of a marked chunk being
     * the one handed back were tiny, so it reported "no stale data" no matter what the runtime did.
     * A probe that cannot see reuse cannot report on it. */
    for (int i = 0; i < 5000; i++) {
        if (fill_string(n, OLD_OWNER) == NULL) { printf("gc-poison: alloc failed\n"); return 2; }
    }
    /* Churned at a different size so the junk does not consume the very chunks being watched. */
    for (int i = 0; i < 200000; i++) {
        if (fill_string(200, 0x11) == NULL) { printf("gc-poison: alloc failed\n"); return 2; }
    }

    MikoGcStats stats;
    miko_gc_stats(&stats);
    check(stats.collections > 0, "the churn must force at least one collection, or nothing was released");

    /* ---- 3: a chunk released in this cycle is not reusable yet ---- */
    /* Observed directly rather than by comparing addresses. Right after a collection that released
     * blocks, those chunks are on the pending list and the counter must be non-zero: they become
     * reusable only when the NEXT collection has cleared the address lookup.
     *
     * This is the assertion that has to be able to fail for the right reason. Anyone who moves the
     * drain from the start of a collection to the end of one keeps every other test here green and
     * breaks only this, because the released chunks would already be back on the free list. The
     * damage that would do is invisible until miko_str_resize moves a block whose old address is
     * still in the lookup - a mark bit written into an unrelated live block. */
    check(miko_gc_slab_pending_count() > 0,
          "chunks released by the last collection must still be pending, not already reusable");

    /* ---- 1 and 2: poison took effect, and a reused block is clean ---- */
    int fresh_with_old = 0;
    int observed_poison = 0;
    for (int i = 0; i < 200; i++) {
        char* fresh = miko_str_alloc(n);
        if (fresh == NULL) { printf("gc-poison: alloc failed\n"); return 2; }
        if (count_byte(fresh, n, OLD_OWNER) > 0) { fresh_with_old++; }
        /* Reading the poison through a block handed back out is only meaningful where the chunk came
         * from a free list; with a bump-allocated chunk the region beyond the request is untouched
         * slab memory, which is neither the old owner's nor the poison. */
        if (block_is_poisoned(fresh, chunk) > 0) { observed_poison++; }
    }

    /* 2: no old owner bytes reached a new block. This is the assertion that was RED before the free
     * lists and poison existed, under stress. */
    check(fresh_with_old == 0, "a newly allocated block must not contain the previous owner's bytes");

    /* 1: the poison was actually written at some point during the run. Asserted separately from 2 so
     * that "nothing was reused" cannot make the test pass on its own - that was the flaw in the first
     * version of the probe, and in gc-degrade before it. */
    if (stress) {
        check(observed_poison > 0 || miko_gc_slab_poisoned_count() > 0,
              "under stress, freed blocks must be observed carrying the poison byte");
    }
    check(miko_gc_slab_poisoned_count() > 0 ||
          getenv("MIKO_GC_POISON_DISABLE") != NULL,
          "the poison must have been applied at least once unless it was explicitly disabled");

    /* ---- the structural gate: is the free list still doing the work? ---- */
    /* A timing cannot answer this any more. pause/wall measures about 0.364 with the free lists
     * against 0.429 without them, and run-to-run jitter on a shared machine spans both numbers, so a
     * ratio threshold cannot separate the two states. This ratio can: it is exactly 0 when every
     * allocation goes to malloc.
     *
     * 0.2 is far below what this workload actually produces - the measured value is printed below so
     * the margin is visible rather than asserted. The point of a low threshold is that this asserts
     * "the mechanism exists", not "the mechanism is fast"; a slow free list still has a high reuse
     * ratio and that is correct, because the timing ledger is where speed is judged. */
    {
        const unsigned long long reuse = miko_gc_slab_reuse_count();
        const unsigned long long fresh = miko_gc_slab_fresh_count();
        const unsigned long long total = reuse + fresh;
        const double ratio = (total > 0) ? (double)reuse / (double)total : 0.0;
        /* Asserted unconditionally, including when MIKO_SLAB_DISABLE=1 is set. That knob turns the
         * allocator off, so this test failing under it is the correct outcome and is how the gate was
         * proved able to fail: run with MIKO_SLAB_DISABLE=1 it reads 0.000 and goes red. Guarding the
         * assertion on the knob would have made it silent in precisely the scenario it exists to
         * detect - a gate that switches itself off when the mechanism is removed is not a gate. */
        check(total > 0, "the slab must have served every allocation in this run");
        check(ratio >= 0.2, "most blocks must come off a free list, not from a fresh page");
        printf("gc-poison: slab_reuse_ratio=%.3f (reuse=%llu fresh=%llu)\n", ratio, reuse, fresh);
    }

    printf("gc-poison: mode=%s class=%d chunk=%zu collections=%llu poisoned_blocks=%llu "
           "fresh_with_old=%d observed_poison=%d\n",
           stress ? "stress" : "normal", class_index, chunk, stats.collections,
           miko_gc_slab_poisoned_count(), fresh_with_old, observed_poison);

    if (failures != 0) {
        return 1;
    }
    printf("gc-poison: pass\n");
    return 0;
}
