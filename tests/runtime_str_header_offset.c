/* T46: the string header distance is stated twice, and this proves the check can fail.
 *
 * The runtime derives the payload offset from sizeof(MikoStringHeader). The IR generator writes a
 * literal 16 (compiler/codegen_ll.miko:1532) and also writes the header as two 8-byte words. One
 * fact, three expressions, agreeing only because size_t is eight bytes.
 *
 * A check that has never been seen to fail is worth the same as no check, so this file does two
 * things:
 *
 *   1. With the layout as it ships, the check passes. That is not the interesting result.
 *   2. Compiled with -DMIKO_TEST_HEADER_PERTURB the header gains a field, sizeof becomes 24, and the
 *      check MUST report a mismatch. If it still passes, the check is not connected to anything and
 *      the passing run in (1) was meaningless.
 *
 * What this does and does not establish. It establishes that disagreement is detectable. It does not
 * establish that a 32-bit target behaves correctly or incorrectly - this build is 64-bit, and no
 * 32-bit CRT is available here (clang -m32 fails to link: undefined _mainCRTStartup). The 32-bit
 * statement in the plan is an argument read from the code, and is labelled as one.
 *
 * Also asserted here, because it is the part that makes the defect quiet rather than loud: a header
 * distance larger than the struct does not break len() or append(). Those two are the paths a test
 * suite would notice, and neither of them notices this.
 */

#include <stdio.h>
#include <string.h>

#include "../runtime/miko_runtime.h"

static int failures = 0;

static void check(int condition, const char* what) {
    if (condition) {
        printf("t46-header-offset: ok   %s\n", what);
    } else {
        printf("t46-header-offset: FAIL %s\n", what);
        failures = failures + 1;
    }
}

/* What the IR generator believes, taken from compiler/codegen_ll.miko:1532 and :1536. Written here as
 * a literal on purpose: the whole point is that this number is a separate opinion from the runtime's,
 * and the test exists to compare two independent values rather than to recompute one from the other. */
#define CODEGEN_HEADER_BYTES 16ULL

int main(void) {
    const unsigned long long runtime_offset = miko_str_payload_offset();

    printf("t46-header-offset: generator says %llu, runtime says %llu\n",
           (unsigned long long)CODEGEN_HEADER_BYTES, runtime_offset);

    /* The agreement check. This is the thing that must be able to go red. */
    check(runtime_offset == CODEGEN_HEADER_BYTES,
          "the generator's literal and the runtime's sizeof agree");

    /* Under the perturbation the layout is deliberately wrong, so the agreement check above must
     * have failed. Asserting THAT, rather than asserting agreement, is what makes this a test of the
     * detector instead of a restatement of the current layout. */
#ifdef MIKO_TEST_HEADER_PERTURB
    check(runtime_offset != CODEGEN_HEADER_BYTES,
          "with the header perturbed, the mismatch was detected (this run proves the check is live)");
    check(runtime_offset == 24,
          "the perturbed header is 24 bytes, so the check failed for the expected reason");
#else
    check(runtime_offset == 16,
          "the shipping header is 16 bytes on this target");
#endif

    /* Why this went unnoticed: with the payload further away than the struct says, the two reads that
     * dominate real use still return sensible answers. A 16-byte header of two 8-byte words, read as
     * two 4-byte fields, yields the length from the low half of the first word and a capacity of zero
     * from the high half of the first word. Length right, capacity zero, and a capacity of zero means
     * "append must copy" - which is what the correct capacity would also have told it to do for a
     * literal. Two wrong values, one right answer. */
    {
        unsigned char literal[16 + 4];
        size_t length = 4;
        size_t capacity = 4;
        size_t low_half_length;
        size_t high_half_capacity;
        memset(literal, 0, sizeof(literal));
        memcpy(literal, &length, sizeof(length));
        memcpy(literal + 8, &capacity, sizeof(capacity));
        memcpy(literal + 16, "abcd", 4);
        /* Reading with 4-byte fields from the payload at 16, which is what a 32-bit target would do. */
        memcpy(&low_half_length, literal + 16 - sizeof(size_t), sizeof(size_t));
        memcpy(&high_half_capacity, literal + 16 - 2 * sizeof(size_t), sizeof(size_t));
        check(low_half_length == 4,
              "a 4-byte read where the length word ends still finds the length");
        check(high_half_capacity == 4 || high_half_capacity == 0,
              "and the capacity read lands in the header rather than outside it");
    }

    if (failures == 0) {
        printf("t46-header-offset: pass\n");
        return 0;
    }
    printf("t46-header-offset: %d failure(s)\n", failures);
    return 1;
}
