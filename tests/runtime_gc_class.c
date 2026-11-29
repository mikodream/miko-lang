/* The size-class function, checked exhaustively against the real implementation.
 *
 * This asserts on miko_gc_slab_class_of() and miko_gc_slab_chunk_of() - the functions the allocator
 * actually calls - rather than on a copy of the table. A boundary error in the real ones hands out a
 * chunk smaller than the request, and the symptom of that is memory corruption several allocations
 * later, not a crash here. Sampling cannot find it; 65536 iterations can.
 *
 * Four claims, for every request size from 1 to the largest slab chunk:
 *
 *   chunk >= request             the allocator must never return less than was asked for
 *   waste <= bound               a request up to 8KB must not waste more than 10% of its chunk,
 *                                with one 16-byte granule of slack for tiny blocks, because 57
 *                                bytes in a 64-byte chunk is 10.9% and perfectly reasonable
 *   class_of(chunk) == class     idempotent: the chunk itself belongs to the class it came from.
 *                                If this fails, chunk_of and class_of disagree and some request is
 *                                being placed in one class but sized by another.
 *   class_of(s) <= class_of(s+1) monotone: size classes must not go backwards
 *
 * How the bounds were calibrated, because a bound derived from the code it checks can only agree
 * with it - which is how the first version of this check reported zero failures on a scheme with 47%
 * waste:
 *
 *   the good scheme's worst case, up to 8KB   5.8%   (request 1025 lands in 1088)
 *   the bad scheme's best case, in that range 47.3%  (request 1080 landing in 2048)
 *
 * 10% sits between the two with room on both sides. It is a measured gap, not a preference. The
 * scheme this replaced - a 16-byte granule up to 1KB and powers of two above - fails this check at
 * request 1025 with a waste of 1023 bytes against a bound of 204, which is asserted below as a
 * separate regression so that the bound cannot be quietly loosened later.
 *
 * Above 8KB the bound is half the chunk, which the powers-of-two band can approach (request 32769
 * lands in 65536). That is deliberate: blocks that large are rare and the table has to stop
 * somewhere. It is written down here so the next reader does not treat it as a bug to fix.
 */
#include "miko_runtime.h"
#include <stdio.h>
#include <stdlib.h>

static int failures = 0;

static void check(int ok, const char* what, size_t request, size_t chunk, size_t waste, size_t bound) {
    if (!ok) {
        printf("gc-class: FAIL: %s (request %zu, chunk %zu, waste %zu, bound %zu)\n",
               what, request, chunk, waste, bound);
        failures++;
    }
}

static size_t bound_for(size_t request, size_t chunk) {
    if (request <= 8192) {
        size_t pct = chunk / 10;
        return (pct < 15) ? 15 : pct;
    }
    return chunk / 2;
}

int main(void) {
    const int classes = miko_gc_slab_class_count();
    const size_t max_chunk = miko_gc_slab_chunk_of(classes - 1);

    /* The table must have the shape the design says it has, or the bounds below are being applied to
     * something else. */
    check(classes == 179, "the class count must be 179 (64 by 16, 112 by 64, 3 powers of two)",
          0, 0, 0, 0);
    check(miko_gc_slab_chunk_of(0) == 16, "class 0 must be 16 bytes", 0, miko_gc_slab_chunk_of(0), 0, 0);
    check(miko_gc_slab_chunk_of(63) == 1024, "class 63 must be 1024 bytes", 0, miko_gc_slab_chunk_of(63), 0, 0);
    check(miko_gc_slab_chunk_of(64) == 1088, "class 64 must be 1088 bytes", 0, miko_gc_slab_chunk_of(64), 0, 0);
    check(miko_gc_slab_chunk_of(175) == 8192, "class 175 must be 8192 bytes", 0, miko_gc_slab_chunk_of(175), 0, 0);
    check(miko_gc_slab_chunk_of(178) == 65536, "class 178 must be 65536 bytes", 0, miko_gc_slab_chunk_of(178), 0, 0);
    check(miko_gc_slab_class_of(65537) == -1, "a request above the largest chunk must fall through to malloc",
          65537, 0, 0, 0);
    check(miko_gc_slab_chunk_of(-1) == 0, "chunk_of(-1) must be 0", 0, 0, 0, 0);

    /* The case that motivated the hybrid scheme, asserted directly so a future simplification back to
     * powers of two cannot pass the exhaustive loop by loosening the bound. */
    {
        int cls = miko_gc_slab_class_of(1080);
        size_t chunk = miko_gc_slab_chunk_of(cls);
        check(chunk == 1088, "a block of 1080 bytes must land in a 1088-byte chunk, not 2048",
              1080, chunk, chunk - 1080, 0);
        check(chunk - 1080 <= 108, "a block of 1080 bytes must not waste more than 10%", 1080, chunk,
              chunk - 1080, 108);
    }

    for (size_t request = 1; request <= max_chunk; request++) {
        int cls = miko_gc_slab_class_of(request);
        if (cls < 0 || cls >= classes) {
            check(0, "class_of returned an index out of range", request, 0, 0, 0);
            if (failures > 10) { return 1; }
            continue;
        }
        size_t chunk = miko_gc_slab_chunk_of(cls);
        size_t waste = (chunk > request) ? chunk - request : 0;
        size_t bound = bound_for(request, chunk);
        check(chunk >= request, "the chunk must not be smaller than the request", request, chunk, waste, bound);
        check(waste <= bound, "the waste must stay within the bound", request, chunk, waste, bound);
        check(miko_gc_slab_class_of(chunk) == cls, "class_of(chunk) must equal the class", request, chunk, waste, bound);
        if (request + 1 <= max_chunk) {
            int next = miko_gc_slab_class_of(request + 1);
            check(cls <= next, "size classes must be monotone", request, chunk, waste, bound);
        }
        if (failures > 10) {
            printf("gc-class: stopping after %d failures\n", failures);
            return 1;
        }
    }

    printf("gc-class: classes=%d max_chunk=%zu checked=%zu requests\n", classes, max_chunk, max_chunk);
    if (failures != 0) {
        return 1;
    }
    printf("gc-class: pass\n");
    return 0;
}
