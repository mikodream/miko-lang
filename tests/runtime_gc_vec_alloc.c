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
