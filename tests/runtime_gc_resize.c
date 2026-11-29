/* miko_str_resize, tested directly because no gate reaches it.
 *
 * Both callers only call it when fread returned fewer bytes than expected, so on any ordinary file
 * read it never runs. That made it the one piece of the slab change with no coverage at all: it was
 * rewritten from realloc() to "allocate, copy, splice, release" and every gate stayed green without
 * ever executing a line of it. Green for the wrong reason, which is the failure mode this round has
 * hit five times.
 *
 * The runtime's own source is included so the static function can be called. This test links alone,
 * without runtime/miko_runtime.c beside it, so there are no duplicate symbols.
 *
 * What has to hold afterwards:
 *
 *   1. the text survives the move, header and terminator included;
 *   2. the string is still reachable - exactly one block in the collector's list carries it, so the
 *      splice replaced the old block rather than adding a second one;
 *   3. the neighbours' links are consistent in both directions, which is what an append-to-head
 *      bug would break;
 *   4. the old chunk is on the pending list, not on the free list. This is the invariant that makes
 *      the move safe: its address is still in the collector's address lookup until the next
 *      collection clears it, so it must not be handed out again yet;
 *   5. the old chunk was poisoned, so a stale pointer reads 0xDB rather than the string it used to
 *      hold.
 */
#include "../runtime/miko_runtime.c"

#include <stdio.h>
#include <string.h>

static int failures = 0;

static void check(int ok, const char* what) {
    if (!ok) {
        printf("gc-resize: FAIL: %s\n", what);
        failures++;
    }
}

/* A plausible-looking block, checked before every dereference.
 *
 * This exists because two of the five injected splice faults crashed here instead of failing an
 * assertion. The reason is the fault itself: leaving the old block linked means miko_slab_release
 * then threads the free list through that block's next/prev, so walking the collector's list steps
 * into a chain of released chunks and dereferences garbage. The corruption was real and the crash
 * was the correct outcome, but a crash is weaker evidence than a failed assertion - it does not say
 * which property broke - so the walk now refuses to follow a pointer that cannot be a block and
 * reports that refusal as a failure.
 *
 * The check is deliberately loose: alignment, and a byte count that could belong to a live block.
 * It has to reject 0xDBDBDBDB... without rejecting anything legitimate. */
static int plausible_block(const MikoGcBlock* block) {
    if (block == NULL) { return 0; }
    if (((size_t)block & 7u) != 0) { return 0; }
    if (block->bytes < sizeof(MikoGcBlock)) { return 0; }
    if (block->bytes > (size_t)1 << 30) { return 0; }
    if (block->cls < -1 || block->cls >= miko_gc_slab_class_count()) { return 0; }
    return 1;
}

/* -1 means the list walked into something that is not a block, which is itself a failure. */
static int list_length(void) {
    int count = 0;
    MikoGcBlock* each = miko_gc_head.next;
    while (each != &miko_gc_head && count < 1000000) {
        if (!plausible_block(each)) { return -1; }
        count++;
        each = each->next;
    }
    return count;
}

static int list_links_consistent(void) {
    MikoGcBlock* each = miko_gc_head.next;
    MikoGcBlock* previous = &miko_gc_head;
    int steps = 0;
    while (each != &miko_gc_head && steps < 1000000) {
        if (!plausible_block(each)) { return 0; }
        if (each->prev != previous) { return 0; }
        previous = each;
        each = each->next;
        steps++;
    }
    return each == &miko_gc_head;
}

__attribute__((noinline)) static char* make_string(size_t n, char seed) {
    char* s = miko_str_alloc(n);
    if (s == NULL) { return NULL; }
    for (size_t i = 0; i < n; i++) { s[i] = (char)(seed + (char)(i % 26)); }
    s[n] = 0;
    return s;
}

int main(void) {
    /* Unbuffered, because a broken list makes this test crash rather than fail and a block-buffered
     * stdout loses everything written before the fault. Without this, injecting a splice bug reported
     * "0 failures" and an access violation - the assertions had fired, but their output died with the
     * process. A test that can crash has to flush as it goes, or its failures are indistinguishable
     * from silence. */
    setvbuf(stdout, NULL, _IONBF, 0);
    miko_set_args(0, NULL);

    /* Small enough to land in the 16-byte band, then grown past 1KB so it moves to the 64-byte band:
     * the move has to change class, which also exercises the class recorded in the block header. */
    const size_t first = 16;
    const size_t grown = 3000;

    char* text = make_string(first, 'a');
    check(text != NULL, "the first allocation must succeed");
    if (text == NULL) { return 1; }

    if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: about to grow 16 -> 600\n");
    MikoGcBlock* old_block = (MikoGcBlock*)(text - MIKO_HEADER_SIZE - sizeof(MikoGcBlock));
    const int old_class = old_block->cls;
    if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: before grow, counting list\n");
    const int blocks_before = list_length();
    check(blocks_before == 1, "there must be exactly one block before the grow");

    char saved[128];
    memcpy(saved, text, first);
    saved[first] = 0;

    if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: calling resize(600)\n");
    char* after = miko_str_resize(text, 600);
    if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: resize returned\n");
    check(after != NULL, "the grow must succeed");
    MikoGcBlock* new_block = (MikoGcBlock*)(after - MIKO_HEADER_SIZE - sizeof(MikoGcBlock));
    /* Read the class now, not at the end: the second grow below moves this block again, and after
     * that its header is poison. Printing it later is how this line first came out as -606348325,
     * which is 0xDBDBDBDB read as a signed int. */
    const int new_class = new_block->cls;

    /* 1: the text came with it. The first `first` bytes and the terminator that was written at
     * index `first` by make_string must both be present. */
    check(memcmp(after, saved, first) == 0, "the first bytes must survive the move");
    check(miko_str_len(after) == 600, "the recorded length must be the requested one");
    check(after[600] == 0, "the terminator must be written at the new length");
    /* There used to be an assertion here that the bytes between the old length and the new one were
     * zero. It passed when this test was run by hand and failed in the gate, and the reason is worth
     * keeping: it was not asserting anything about resize. A chunk carved from a fresh slab page is
     * zero because the operating system zeroes new pages, while a chunk taken off a free list holds
     * whatever the previous owner left. So that assertion was really "this run happened to allocate
     * from a fresh page" - true by accident of allocation history, and indistinguishable from a
     * property of the code until something changed the history.
     *
     * resize does not zero the grown region and never claimed to. The caller writes the bytes it
     * read; anything past that is undefined by design, and with the poison on release it is now
     * sometimes 0xDB rather than zero. Asserting on it was the mistake, not the value found there. */

    /* 2: one block, not two. An append-to-head bug would leave the old block linked and this would
     * read 2. */
    if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: counting list after the move\n");
    {
        const int after_move = list_length();
        check(after_move == blocks_before,
              "the move must replace the block, not add one, and the list must still be walkable");
    }

    /* 3: both directions consistent. */
    if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: checking links after the move\n");
    check(list_links_consistent(), "the collector list must stay consistent after the splice");

    /* The class changed, which is the whole reason the block had to move rather than grow in place. */
    check(new_class != old_class, "a 600-byte string must land in a different class than a 16-byte one");
    check(miko_gc_slab_chunk_of(new_class) >= sizeof(MikoGcBlock) + MIKO_HEADER_SIZE + 601,
          "the new chunk must have room for the header and the text");

    /* 4: the old chunk is pending, not reusable. */
    check(miko_gc_slab_pending_count() > 0,
          "the replaced chunk must be pending until the next collection, not already reusable");

    /* 5: and it was poisoned, so a stale pointer reads 0xDB instead of the old text. */
    if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: inspecting the replaced chunk\n");
    {
        const size_t old_chunk = miko_gc_slab_chunk_of(old_class);
        const unsigned char* raw = (const unsigned char*)old_block;
        int poisoned = 0;
        int still_text = 0;
        for (size_t i = 16; i < old_chunk; i++) {
            if (raw[i] == MIKO_GC_POISON_BYTE) { poisoned++; }
            if (raw[i] == (unsigned char)'a') { still_text++; }
        }
        check(poisoned > 0, "the replaced chunk must carry the poison byte");
        check(still_text == 0, "the replaced chunk must not still read as the old text");
    }

    /* A second grow, past 8KB, to cross into the powers-of-two band and confirm the same path holds
     * when the block moves between the two different granule sizes. */
    {
        const int before = list_length();
        if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: second grow 600 -> 9000\n");
        char* bigger = miko_str_resize(after, 9000);
        if (getenv("GC_RESIZE_TRACE") != NULL) printf("phase: second resize returned\n");
        check(bigger != NULL, "the second grow must succeed");
        check(list_length() == before, "the second move must also replace rather than add");
        check(list_links_consistent(), "the list must stay consistent after the second splice");
        check(miko_str_len(bigger) == 9000, "the second grow must record the new length");
        check(memcmp(bigger, saved, first) == 0, "the original bytes must survive two moves");
    }

    printf("gc-resize: first=%zu grown=%zu old_class=%d new_class=%d pending=%llu blocks=%d failures=%d\n",
           first, (size_t)600, old_class, new_class,
           miko_gc_slab_pending_count(), list_length(), failures);

    if (failures != 0) { return 1; }
    printf("gc-resize: pass\n");
    return 0;
}
