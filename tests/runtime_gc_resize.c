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

static int list_length(void) {
    int count = 0;
    MikoGcBlock* each = miko_gc_head.next;
    while (each != &miko_gc_head && count < 1000000) { count++; each = each->next; }
    return count;
}

static int list_links_consistent(void) {
    MikoGcBlock* each = miko_gc_head.next;
    MikoGcBlock* previous = &miko_gc_head;
    int steps = 0;
    while (each != &miko_gc_head && steps < 1000000) {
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
    miko_set_args(0, NULL);

    /* Small enough to land in the 16-byte band, then grown past 1KB so it moves to the 64-byte band:
     * the move has to change class, which also exercises the class recorded in the block header. */
    const size_t first = 16;
    const size_t grown = 3000;

    char* text = make_string(first, 'a');
    check(text != NULL, "the first allocation must succeed");
    if (text == NULL) { return 1; }

    MikoGcBlock* old_block = (MikoGcBlock*)(text - MIKO_HEADER_SIZE - sizeof(MikoGcBlock));
    const int old_class = old_block->cls;
    const int blocks_before = list_length();
    check(blocks_before == 1, "there must be exactly one block before the grow");

    char saved[128];
    memcpy(saved, text, first);
    saved[first] = 0;

    char* after = miko_str_resize(text, 600);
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
    check(list_length() == blocks_before, "the move must replace the block, not add one");

    /* 3: both directions consistent. */
    check(list_links_consistent(), "the collector list must stay consistent after the splice");

    /* The class changed, which is the whole reason the block had to move rather than grow in place. */
    check(new_class != old_class, "a 600-byte string must land in a different class than a 16-byte one");
    check(miko_gc_slab_chunk_of(new_class) >= sizeof(MikoGcBlock) + MIKO_HEADER_SIZE + 601,
          "the new chunk must have room for the header and the text");

    /* 4: the old chunk is pending, not reusable. */
    check(miko_gc_slab_pending_count() > 0,
          "the replaced chunk must be pending until the next collection, not already reusable");

    /* 5: and it was poisoned, so a stale pointer reads 0xDB instead of the old text. */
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
        char* bigger = miko_str_resize(after, 9000);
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
