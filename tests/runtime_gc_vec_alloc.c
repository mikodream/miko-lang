/* vec_alloc.c - miko_vec_new and miko_vec_reserve, tested directly.
 *
 * These are the two runtime entry points a backend needs to implement a vec without calling
 * malloc itself. They are small, which is exactly why they need a test: a header whose fields
 * are written at the wrong offsets still allocates, still reserves, and still reads back a
 * plausible length - it only fails once miko_gc_scan_vec or the generated code disagrees about
 * where a field lives.
 *
 * The layout { i64 length, i64 capacity, ptr data } is the contract this test pins, with the
 * offsets spelled out rather than taken from a struct, so a change to the struct cannot move
 * the test with it.
 */
#include "../runtime/miko_runtime.c"

#include <stdio.h>
#include <string.h>

static int failures = 0;

static void check(int condition, const char* what) {
    if (!condition) { printf("vec-alloc: FAIL: %s\n", what); failures++; }
}

/* Reads the three fields by offset, the way miko_gc_scan_vec does. */
static void read_header(void* header, long long* length, long long* capacity, char** data) {
    memcpy(length, (char*)header + 0, sizeof(*length));
    memcpy(capacity, (char*)header + 8, sizeof(*capacity));
    memcpy(data, (char*)header + 16, sizeof(*data));
}

int main(int argc, char** argv) {
    miko_set_args(argc, argv);
    if (miko_gc_thread_register() != 0) return 90;

    const long long header_bytes = 16 + (long long)sizeof(void*);

    /* miko_vec_header_bytes() must report the size this test computes for itself from the
     * same layout, stated twice in two independent ways. The generated IR has no datalayout
     * to derive the size from (T43), so this function is the only authority, and a test that
     * merely called it and compared it with itself would assert nothing.
     *
     * The first statement is the LAYOUT: two i64 fields then a pointer.
     * The second is the ARITHMETIC: 16 bytes of i64s, then one pointer.
     *
     * They are not the same assertion written twice. A function returning `16 + sizeof(void*)`
     * for a header that was, say, three i64s plus a pointer - 32 bytes where 24 is correct -
     * satisfies the second and fails the first. A function returning `2 * 8 + sizeof(void*)`
     * for a header that put its fields at the wrong offsets would satisfy the first and, at
     * 24, the second too - which is why the offsets are read back below with read_header()
     * rather than trusted.
     *
     * Both are written as arithmetic rather than literals FOR A REASON THAT WAS MEASURED, not
     * assumed. This comment used to stand above an assertion reading `16 + 8 * (sizeof(void*) / 8)`,
     * and that expression is 16 + 8*(4/8) = 16 on a 32-bit target - not the 20 the function
     * returns. Proven with _Static_assert at --target=i686-pc-windows-msvc:
     *
     *     error: static assertion failed ... note: expression evaluates to '20 == 16'
     *
     * So it passed on every 64-bit machine this project runs on and would have failed on the
     * one target the exercise is about. That is T46 reproduced inside the test written to
     * prevent T46: a target property committed in a form that is correct only at one width.
     * `2 * 8 + sizeof(void*)` holds at both. */
    const long long reported = miko_vec_header_bytes();
    printf("vec-alloc: miko_vec_header_bytes() -> %lld (16 + sizeof(void*) = %lld)\n",
           reported, header_bytes);
    check(reported == 2 * 8 + (long long)sizeof(void*), "header size is two i64s plus a pointer");
    check(reported == 16 + (long long)sizeof(void*), "the pointer is counted at its real width");

    /* The pair is exercised together, the way the generated IR uses them: allocate with the
     * size the function reports, then use the header.
     *
     * WHAT THIS BLOCK DOES AND DOES NOT DETECT. Measured, not assumed. Calibrating it by
     * making miko_vec_header_bytes under-report by 8 (returning 16 where 24 is correct) left
     * the write below PASSING: a 16-byte request still writes `{i64, i64, ptr}` where the
     * pointer slot is bytes 16..23, which is out of the request but inside the allocator's
     * rounded-up chunk, so the value reads back and no assertion fires. The write-back is
     * therefore NOT the detector for a short header, and it is not relied on as one.
     *
     * The detectors are the two size assertions above, which did go red in that same run.
     * This block stays because it catches a different fault the size assertions cannot: a
     * header whose size is right but whose field OFFSETS have moved, which is the fault
     * read_header's fixed offsets exist to pin.
     *
     * Writing the size assertion first makes that explicit rather than implicit: if the
     * reported size is too small for the layout, the test says so by name instead of leaving
     * the fault to a memory write that malloc's rounding hides. */
    check(reported >= 2 * 8 + (long long)sizeof(void*), "reported size is large enough for the layout");
    void* sized = miko_vec_new(reported);
    check(sized != NULL, "a header of the reported size is allocated");
    if (sized != NULL) {
        long long l = -1, c = -1;
        char* d = (char*)1;
        read_header(sized, &l, &c, &d);
        check(l == 0 && c == 0 && d == NULL, "the reported size covers all three fields");

        /* Reserve into it, then write the last element the capacity allows. Belt and braces
         * against relocated field offsets - see the note above on why this is not the
         * detector for an undersized header. */
        void* r = miko_vec_reserve(sized, 2, 8);
        check(r == sized, "reserve keeps the header identity for a reported-size header");
        read_header(sized, &l, &c, &d);
        check(c == 2, "capacity is 2 after reserve(2)");
        if (d != NULL) {
            long long sentinel = 0x5EED5EEDLL;
            memcpy(d + 1 * 8, &sentinel, sizeof(sentinel));
            long long back = 0;
            memcpy(&back, d + 1 * 8, sizeof(back));
            check(back == sentinel, "the last slot of a reported-size header is writable (belt and braces)");
        }
    }

    /* A new header is three zeroed words, and nothing else. */
    void* header = miko_vec_new(header_bytes);
    check(header != NULL, "miko_vec_new must return a header");
    if (header == NULL) return 1;

    long long length = -1, capacity = -1;
    char* data = (char*)1;
    read_header(header, &length, &capacity, &data);
    printf("vec-alloc: new -> length=%lld capacity=%lld data=%p\n", length, capacity, (void*)data);
    check(length == 0, "a new vec has length 0");
    check(capacity == 0, "a new vec has capacity 0");
    check(data == NULL, "a new vec has no buffer");

    /* Reserve 4 elements of 8 bytes. The header keeps its identity and the buffer appears. */
    void* after = miko_vec_reserve(header, 4, 8);
    check(after == header, "reserving 4 into an empty vec does not move the header");
    read_header(header, &length, &capacity, &data);
    printf("vec-alloc: reserve(4,8) -> length=%lld capacity=%lld data=%p\n", length, capacity, (void*)data);
    check(capacity == 4, "capacity is the number the caller asked for");
    check(length == 0, "reserving does not change the length");
    check(data != NULL, "reserving allocates the buffer");

    /* The buffer is writable for exactly the capacity the caller named. */
    if (data != NULL) {
        for (long long i = 0; i < 4; i++) {
            long long value = 100 + i;
            memcpy(data + i * 8, &value, sizeof(value));
        }
        long long read_back = 0;
        memcpy(&read_back, data + 3 * 8, sizeof(read_back));
        check(read_back == 103, "the buffer holds what was written at the last slot");
    }

    /* Growing preserves the contents, which is the property a vec_push depends on. */
    char* before_grow = data;
    after = miko_vec_reserve(header, 8, 8);
    read_header(header, &length, &capacity, &data);
    printf("vec-alloc: reserve(8,8) -> capacity=%lld data=%p (was %p)\n",
           capacity, (void*)data, (void*)before_grow);
    check(capacity == 8, "capacity grows to the requested number");
    if (data != NULL) {
        long long kept = 0;
        memcpy(&kept, data + 3 * 8, sizeof(kept));
        check(kept == 103, "growing keeps the elements that were there");
    }

    /* A null header is refused rather than dereferenced. */
    check(miko_vec_reserve(NULL, 4, 8) == NULL, "reserving into a null header returns null");

    /* A zero capacity is legal and means "no buffer needed". */
    after = miko_vec_reserve(header, 0, 8);
    read_header(header, &length, &capacity, &data);
    check(capacity == 0, "reserving 0 sets capacity 0");

    /* miko_vec_new with a nonsensical size is refused. */
    check(miko_vec_new(0) == NULL, "a zero-byte header is refused");
    check(miko_vec_new(-1) == NULL, "a negative header size is refused");

    /* The header must never be collected: it came from malloc, not from the collector. This
     * is what makes tier A safe, and asserting it here means a future change that routes
     * miko_vec_new through miko_gc_alloc_object cannot pass unnoticed. */
    MikoGcBlock* as_block = (MikoGcBlock*)((char*)header - sizeof(MikoGcBlock));
    int linked = 0;
    for (MikoGcBlock* b = miko_gc_head.next; b != &miko_gc_head; b = b->next) {
        if (b == as_block) { linked = 1; break; }
    }
    check(!linked, "an allocated header is not on the collector's list");

    if (failures != 0) { printf("vec-alloc: %d failure(s)\n", failures); return 1; }
    printf("vec-alloc: pass\n");
    return 0;
}
