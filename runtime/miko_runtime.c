/* miko_runtime.c - C runtime services for the miko -> LLVM IR backend.
 *
 * The IR emitted by compiler/codegen_ll.miko declares these functions and
 * calls them; keeping print / string / file / argv logic in C keeps the IR
 * generator small. Compiled together with the generated .ll (or .obj) by
 * clang, or ahead of time and linked.
 */

/* _GNU_SOURCE is required for pthread_getattr_np on Linux, and it must come
 * before any header. It only widens what the C library exposes. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>   /* offsetof, for the gc_stat name table */
#include <setjmp.h>
#include <stdint.h>

#include "miko_runtime.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
/* GetCurrentThreadStackLimits is documented from Windows 8 on. miko targets
 * Windows 10 and later, so asking for that API level is accurate rather than
 * optimistic. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0602
#endif
#include <windows.h>
#include <direct.h>
static void miko_mkdir(const char* path) {
    _mkdir(path);
}
#else
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <pthread.h>
#include <sched.h>
static void miko_mkdir(const char* path) {
    mkdir(path, 0777);
}
#endif

static int miko_argc_storage = 0;

struct MikoMutex {
#ifdef _WIN32
    CRITICAL_SECTION lock;
#else
    pthread_mutex_t lock;
#endif
};

MikoMutex* miko_mutex_create(void) {
    MikoMutex* mutex = (MikoMutex*)calloc(1, sizeof(MikoMutex));
    if (mutex == NULL) {
        return NULL;
    }
#ifdef _WIN32
    InitializeCriticalSection(&mutex->lock);
#else
    if (pthread_mutex_init(&mutex->lock, NULL) != 0) {
        free(mutex);
        return NULL;
    }
#endif
    return mutex;
}

void miko_mutex_lock(MikoMutex* mutex) {
    if (mutex == NULL) return;
#ifdef _WIN32
    EnterCriticalSection(&mutex->lock);
#else
    pthread_mutex_lock(&mutex->lock);
#endif
}

void miko_mutex_unlock(MikoMutex* mutex) {
    if (mutex == NULL) return;
#ifdef _WIN32
    LeaveCriticalSection(&mutex->lock);
#else
    pthread_mutex_unlock(&mutex->lock);
#endif
}

void miko_mutex_destroy(MikoMutex* mutex) {
    if (mutex == NULL) return;
#ifdef _WIN32
    DeleteCriticalSection(&mutex->lock);
#else
    pthread_mutex_destroy(&mutex->lock);
#endif
    free(mutex);
}

struct MikoThread {
    MikoThreadFn fn;
    void* user;
#ifdef _WIN32
    HANDLE handle;
#else
    pthread_t handle;
#endif
    int joined;
};

#ifdef _WIN32
static DWORD WINAPI miko_thread_trampoline(void* data) {
    MikoThread* thread = (MikoThread*)data;
    thread->fn(thread->user);
    return 0;
}
#else
static void* miko_thread_trampoline(void* data) {
    MikoThread* thread = (MikoThread*)data;
    thread->fn(thread->user);
    return NULL;
}
#endif

MikoThread* miko_thread_create(MikoThreadFn fn, void* user) {
    if (fn == NULL) return NULL;
    MikoThread* thread = (MikoThread*)calloc(1, sizeof(MikoThread));
    if (thread == NULL) return NULL;
    thread->fn = fn;
    thread->user = user;
#ifdef _WIN32
    thread->handle = CreateThread(NULL, 0, miko_thread_trampoline, thread, 0, NULL);
    if (thread->handle == NULL) {
        free(thread);
        return NULL;
    }
#else
    if (pthread_create(&thread->handle, NULL, miko_thread_trampoline, thread) != 0) {
        free(thread);
        return NULL;
    }
#endif
    return thread;
}

int miko_thread_join(MikoThread* thread) {
    if (thread == NULL) return 0;
    if (thread->joined) return 0;
#ifdef _WIN32
    if (WaitForSingleObject(thread->handle, INFINITE) != WAIT_OBJECT_0) return 1;
    CloseHandle(thread->handle);
    thread->handle = NULL;
#else
    if (pthread_join(thread->handle, NULL) != 0) return 1;
#endif
    thread->joined = 1;
    return 0;
}

void miko_thread_destroy(MikoThread* thread) {
    if (thread == NULL) return;
#ifdef _WIN32
    if (thread->handle != NULL) CloseHandle(thread->handle);
#else
    if (!thread->joined) pthread_detach(thread->handle);
#endif
    free(thread);
}

/* ---- string representation ------------------------------------------------
 *
 * A miko string is still a `char*`: NUL terminated, usable with printf("%s"),
 * memcpy, strcmp and every other C string function. What changed is that every
 * string the runtime hands back or that the compiler emits carries the byte
 * length in a hidden header immediately before the first character:
 *
 *     [ size_t length ][ 'h' 'e' 'l' 'l' 'o' 0 ]
 *                        ^ the char* points here
 *
 * Why: `len(s)` used to be strlen(s), and so did char_at, substring and every
 * concat operand. A loop shaped
 *
 *     while i < len(s) { total = total + char_at(s, i); i = i + 1; }
 *
 * therefore re-walked the whole string on every character - O(n^2) for a scan
 * that touches each byte once. Measured on a 20 KB string scanned 20 times:
 * 278 ms, against 2 ms once the length is a header read.
 *
 * The header keeps the C ABI, which a {length, data} struct would not: the IR
 * still passes `ptr` around, the runtime can still hand a miko string to
 * printf, and string literals stay readable in the emitted IR.
 *
 * Invariant: every pointer that reaches miko_str_len() came from
 * miko_str_alloc(), miko_str_adopt(), or a literal emitted with the same header
 * by the code generator. Interior pointers into a string must never be passed
 * to it as if they were strings.
 */
/* T46. The header size is stated by the runtime here and, separately, by the IR generator, which
 * writes it out as a literal when it emits a string constant:
 *
 *   compiler/codegen_ll.miko:1532    let header = 16;
 *   compiler/codegen_ll.miko:1536    u64_le_escapes(len) + u64_le_escapes(len)   (two 8-byte words)
 *   compiler/codegen_ll.miko:1536    align 8
 *
 * That is one fact written three ways, and all three agree only because size_t happens to be eight
 * bytes. Nothing checks that they agree, and nothing states the assumption.
 *
 * On a target where size_t is four, sizeof(MikoStringHeader) is 8 while a literal still places its
 * payload at 16, so a literal's `capacity` reads as 0 instead of its length - the field whose whole
 * job is to tell miko_str_append that it must copy rather than write into read-only memory - and
 * anything that recovers the header as text - MIKO_HEADER_SIZE lands eight bytes short.
 *
 * Worth stating precisely, because the loose version is wrong: on such a target len() still returns
 * the right answer, since it reads the low half of the length word, and append still copies, since a
 * capacity of zero means "no room". Neither of the two most-travelled paths raises any signal. That
 * is why this survived. It has NOT been observed on a 32-bit build - no 32-bit CRT is available in
 * this environment - so this is a reading of the code, not of a crash.
 *
 * The fix is in two stages and this is the first: the runtime now states the offset it actually
 * uses, so the generator can assert agreement at startup instead of the two silently diverging.
 * The second stage removes the literal from the generator entirely. Until then, one assertion is
 * worth more than the three copies are. */
typedef struct {
    size_t length;
    size_t capacity;   /* bytes available after the header, excluding the NUL */
#ifdef MIKO_TEST_HEADER_PERTURB
    /* T46 test hook. Present only when the test build asks for it, and it exists to answer one
     * question: can the agreement check above ever fail? A detector that has never been seen to go
     * red is worth the same as no detector, so the test compiles this in, watches the assertion
     * fire, and then builds again without it. Guarded by an #ifdef rather than by a runtime flag on
     * purpose - a runtime flag could be set by mistake in a release build and change the layout of
     * every string in the program. */
    size_t perturb;
#endif
} MikoStringHeader;

#define MIKO_HEADER_SIZE (sizeof(MikoStringHeader))

unsigned long long miko_str_payload_offset(void) {
    return (unsigned long long)MIKO_HEADER_SIZE;
}

/* ---- garbage collection ---------------------------------------------------
 *
 * Before this collector existed, every string was allocated and never freed: `free()`
 * was called zero times in this file, so a long-running program could not survive.
 *
 * The numbers below are measured, and the workload that produces them is committed, so
 * they can be reproduced rather than believed. `benchmarks/gc_churn.miko` builds one short
 * string per iteration and drops it; peak RSS is the largest working set the process ever
 * reached, sampled every 10 ms by tools/bench.ps1. "NO_FREE" means the collector was
 * switched off with MIKO_GC_NO_FREE=1, which is exactly the old behaviour.
 *
 *     n            collector on     collector off
 *     500 000      17.0 MB          42.3 MB
 *     1 000 000    17.1 MB          78.8 MB
 *     2 000 000    17.8 MB         154.8 MB
 *     4 000 000    17.8 MB         303.4 MB
 *
 * Read the two columns against each other: with the collector off, memory roughly doubles
 * every time the workload doubles, which is the "growing linearly and without bound" that
 * made long-running programs impossible. With it on, memory is flat - the live set does
 * not grow, so neither does the process.
 *
 * This paragraph used to say "two million small strings reached 99.8 MB of peak RSS for
 * about 16 MB of live data". The mechanism in that sentence was right, but the number was
 * not reproducible: it named no workload, no string lengths, no measurement method, and
 * "16 MB of live data" does not describe a loop whose live set stays near zero. Measured
 * again on the committed workload, two million strings cost 154.8 MB, not 99.8 MB. The
 * figure was replaced rather than corrected, because a number nobody can re-measure is not
 * evidence - it was the reason tools/bench.ps1 now asserts the flat column above on every
 * run.
 *
 * The per-block cost that makes the accounting checkable: a small string occupies
 * sizeof(MikoGcBlock) (40 bytes) + MIKO_HEADER_SIZE (16) + capacity + the terminating NUL,
 * so its allocation total is predictable from the workload's own output.
 *
 * What is collected: strings, and only strings. Structs live in `alloca` slots on
 * the stack (the backend emits alloca for every aggregate), so the heap holds no
 * aggregate and **no heap object contains a pointer to another heap object**. That
 * single fact is what keeps this collector small and safe: marking is shallow,
 * with no traversal, no recursion, and no chance of following a stale pointer
 * inside string data.
 *
 * How liveness is decided: conservatively. The stack is scanned word by word and
 * any word that is exactly the address of a live block marks that block. This is
 * the same approach Boehm's collector takes, and it needs no cooperation from the
 * code generator - which matters because the IR passes strings around as plain
 * `ptr`. A value that happens to look like a block address only delays a free by
 * one cycle, which is harmless; the danger in a conservative collector is the
 * opposite one, freeing something still in use, so every ambiguity here resolves
 * toward keeping.
 *
 * Registers: a pointer that lives only in a register would not be seen by a stack
 * scan, so setjmp() spills the register file onto the stack before the scan
 * begins. That is the standard trick and the reason the collector cannot miss a
 * value it is holding.
 *
 * Stack bounds: obtained from the operating system, per platform. If that ever
 * fails the collector turns itself off and the program keeps the old
 * allocate-and-never-free behaviour. Leaking is recoverable; freeing a live string
 * is not.
 *
 * Cost: collection is a full mark and sweep on every cycle, with no generations and no
 * incremental steps, so it stops the world for the whole cycle. The same four-million
 * iteration run reports pause_max_us near 12 000 - a pause of about 12 ms per collection.
 * That is recorded, not solved, here; see docs/PERF_FINDINGS.md.
 */

typedef struct MikoGcBlock {
    struct MikoGcBlock* next;
    struct MikoGcBlock* prev;
    size_t bytes;
    int marked;
    /* Which slab size class this block came from, or -1 when it was too large for a slab and came
     * straight from malloc. The free path needs it to know where to put the block back, and there is
     * no way to recover it from the block otherwise: a slab page holds one class, but nothing in the
     * block points at its page.
     *
     * This field costs nothing. `marked` ends at offset 28 and `scan` is a pointer, so it wants to
     * start at a multiple of 8 - which leaves four bytes of padding at 28..31 that the compiler was
     * already allocating. sizeof(MikoGcBlock) stays 40 and offsetof(scan) stays 32, which matters
     * because the scan and mark paths are written in terms of a 40-byte header, and every cost
     * reading taken before this field existed is still comparable. Any future field of 4 bytes or
     * fewer belongs here for the same reason; a wider one would change the block and everything
     * measured against it. Verified rather than assumed: see out/t12a/layout_check.c. */
    int cls;
    MikoGcScanFn scan;
} MikoGcBlock;

/* The collector metadata sits *before* the string header, so the pointers the IR
 * already uses are unchanged: miko_str_header(text) is still text - header size,
 * and a string literal emitted into .data is still a valid miko string with no
 * metadata. Literals are never registered, so they are never freed. */
static MikoGcBlock miko_gc_head = { &miko_gc_head, &miko_gc_head, 0, 0, -1, NULL };

/* ---- slab allocator, free lists, and the poison on release -----------------
 *
 * Blocks used to be one malloc each and one free each. The matrices that follow are about what that
 * cost, measured on this runtime rather than assumed:
 *
 *   walking the block list         15.12 ns per block
 *   the walk plus the hash insert  31.11 ns per insert   (setbuild)
 *   the walk plus the free         32.60 ns per block    (sweep)
 *
 * and a replica of the same walk over the same 40-byte blocks, laid out contiguously instead of one
 * malloc each, charged 2.20 ns per block for the walk. So most of that 15 is not work, it is the
 * memory: following `next` through 40-byte allocations that landed wherever the allocator had room
 * leaves one cache miss per block, and no amount of looking at the algorithm changes that. The only
 * fix is for the blocks to be next to each other.
 *
 * Hence: blocks come from slabs, slabs are carved into fixed-size chunks, and a released chunk goes
 * on a free list instead of back to malloc. Nothing is ever returned to the operating system, which
 * is where the win comes from and also the price: resident memory settles at a high-water mark and
 * stays there. See the note about page release at the end of this section.
 *
 * Size classes are chosen so that a request never wastes much of the chunk it lands in, because the
 * waste is paid per live block for as long as it lives:
 *
 *   16-byte granule   ->      16 ..   1024   64 classes, waste <= 15 bytes
 *   64-byte granule   ->    1088 ..   8192  112 classes, waste <= 63 bytes
 *   powers of two     ->   16384 ..  65536    3 classes
 *
 * and anything larger goes to malloc with cls = -1. The powers-of-two band wastes up to nearly half
 * of the chunk (a 32769-byte request gets 65536), and that is deliberate rather than an oversight:
 * blocks that large are rare, so the waste costs little overall, and a finer granule up there would
 * multiply the number of classes for a case that does not happen. Do not "fix" it without measuring
 * what real programs allocate.
 *
 * The split at 1KB is not arbitrary either. A doubling scheme for everything above 1024 wasted 47%
 * on a string with capacity 1023 and 49% on capacity 4096 - exactly the sizes a real program reaches
 * when it splits text or grows a buffer. The 64-byte granule up to 8KB cuts that to 0.7% and 0.2%.
 * The exhaustive check in tests/runtime_gc_class.c holds this to 10% below 8KB, and it was verified
 * able to fail by running it against the doubling scheme first.
 *
 * ---- the invariant that makes reuse safe ----
 *
 * A released chunk is NOT reusable in the same collection cycle. It is poisoned, then placed on a
 * pending list, and only at the start of the next collection - after the address lookup has been
 * cleared and rebuilt - does it move onto the free list.
 *
 * The reason is the address lookup, not the allocator. miko_gc_set holds the address of every live
 * block as of the last collection. miko_str_resize() has to move a block when it grows (a slab chunk
 * cannot be reallocated), and the old address stays in that lookup: there is no removal, the set is
 * only rebuilt. If the old chunk were reused immediately, a stale entry would point into a live
 * block, and marking would write a mark bit at an offset computed for a different block. One cycle
 * of delay removes the whole class of problem for the cost of splicing two lists once per
 * collection, and it is cheap enough that there is no reason to be clever about it.
 *
 * Poisoning still happens at release, so a use-after-free reads 0xDB immediately rather than at some
 * later point. "When it becomes reusable" and "when it stops looking like a valid block" are two
 * different questions, and this is where they were separated.
 */
#define MIKO_SLAB_G1 16
#define MIKO_SLAB_G1_MAX 1024
#define MIKO_SLAB_C1 (MIKO_SLAB_G1_MAX / MIKO_SLAB_G1)                        /* 64 */
#define MIKO_SLAB_G2 64
#define MIKO_SLAB_G2_MAX 8192
#define MIKO_SLAB_C2 ((MIKO_SLAB_G2_MAX - MIKO_SLAB_G1_MAX) / MIKO_SLAB_G2)   /* 112 */
#define MIKO_SLAB_C3 3                                                       /* 16K, 32K, 64K */
#define MIKO_SLAB_CLASSES (MIKO_SLAB_C1 + MIKO_SLAB_C2 + MIKO_SLAB_C3)        /* 179 */
#define MIKO_SLAB_MAX_CHUNK 65536
#define MIKO_SLAB_PAGE 65536
/* next and prev are the two words the free list is threaded through, so they survive the poison. */
#define MIKO_SLAB_LINK_BYTES 16

typedef struct MikoSlabPage {
    struct MikoSlabPage* next;
    size_t chunk;
    size_t capacity;
    size_t used;
    /* Address index. One bit per 16 bytes of this page's data region, and one bitmap per lookup
     * because the two lookups hold different payload offsets: an object's payload begins 40 bytes
     * into its block and a string's begins 56, so a single bitmap could not distinguish a verified
     * hit of one kind from the other. Zeroed when the page is created and cleared at the start of
     * every collection, the same lifecycle the hash tables they replace had. */
    unsigned char* obj_bits;
    unsigned char* str_bits;
    size_t bits_bytes;
} MikoSlabPage;

static MikoGcBlock* miko_slab_free[MIKO_SLAB_CLASSES];
static MikoGcBlock* miko_slab_pending[MIKO_SLAB_CLASSES];
static char* miko_slab_bump[MIKO_SLAB_CLASSES];
static char* miko_slab_bump_end[MIKO_SLAB_CLASSES];
static MikoSlabPage* miko_slab_pages = NULL;
static unsigned long long miko_slab_page_bytes = 0;
static unsigned long long miko_slab_fresh = 0;

/* ---- T123: the per-class arrays, reached from Miko -------------------------------
 *
 * The four arrays above hold 179 addresses each. Miko has no global arrays (T105
 * allows only scalar top-level lets) and T88 §1.2 settled the policy: there is no
 * `extern let`, so a structure the runtime owns is reached through `ptr` with the
 * layout mirrored on the Miko side. These accessors are that policy applied to four
 * arrays of addresses.
 *
 * What this is NOT is a place where collector logic hides. The free-list pop, the
 * bump pointer, the page request and the class arithmetic all live in
 * compiler/miko_gc.miko; each accessor below does one array index and nothing else.
 * A reader checking whether the collector really moved can confirm it by looking for
 * an accessor body longer than one statement - there is none.
 *
 * The class index is not bounds-checked here. miko_slab_alloc clamps it with
 * miko_gc_slab_class_of before calling, which returns -1 for an oversized request, and
 * every call site tests for -1 first. A check here would be a second, weaker copy of
 * that guard and would report a caller's bug as an index error. */
MikoGcBlock* gc_free_head(long long cls) { return miko_slab_free[cls]; }
void gc_free_head_set(long long cls, MikoGcBlock* value) { miko_slab_free[cls] = value; }
MikoGcBlock* gc_pending_head(long long cls) { return miko_slab_pending[cls]; }
void gc_pending_head_set(long long cls, MikoGcBlock* value) { miko_slab_pending[cls] = value; }
char* gc_bump_at(long long cls) { return miko_slab_bump[cls]; }
void gc_bump_at_set(long long cls, char* value) { miko_slab_bump[cls] = value; }
char* gc_bump_end_at(long long cls) { return miko_slab_bump_end[cls]; }
void gc_bump_end_at_set(long long cls, char* value) { miko_slab_bump_end[cls] = value; }

/* The counters miko_slab_alloc and its callers move. They are scalars, but they are
 * also C `static`, so Miko cannot name them: a top-level `let` of the same name in
 * miko_gc.miko would be a SECOND variable holding its own value, and the C code that
 * reports gc_stat would read zeros. Accessors are the only spelling that keeps one
 * variable behind one name. */

/* The platform calls miko_slab_alloc makes. Three of these are one libc call each and
 * exist only because Miko cannot spell the call; the choice of WHICH to make, and in
 * what order, is in compiler/miko_gc.miko.
 *
 * gc_slab_free_mem takes a possibly-NULL pointer on purpose: the page-creation path
 * frees two bitmaps when either allocation failed, and one of them may be NULL. A
 * wrapper that refused NULL would force the caller to duplicate the test. */
void* gc_slab_malloc(long long bytes) { return malloc((size_t)bytes); }
void* gc_slab_calloc(long long count, long long size) { return calloc((size_t)count, (size_t)size); }
void gc_slab_free_mem(void* p) { free(p); }
static unsigned long long miko_slab_reuse = 0;
static unsigned long long miko_slab_poisoned = 0;
static unsigned long long miko_slab_pending_count = 0;
static long long miko_slab_disabled = -1;
static long long miko_gc_poison_enabled = -1;

/* The counters miko_slab_alloc and its callers move. They are scalars, but they are
 * also C `static`, so Miko cannot name them: a top-level `let` of the same name in
 * miko_gc.miko would be a SECOND variable holding its own value, and the C code that
 * reports gc_stat would read zeros. Accessors are the only spelling that keeps one
 * variable behind one name.
 *
 * These definitions sit after every variable they touch, not next to the array
 * accessors above. The first placement was with them, and the build rejected it with
 * "use of undeclared identifier miko_slab_reuse" - a C function body needs its
 * globals declared above it, and the slab counters are declared further down the
 * file than the arrays are. */
unsigned long long gc_slab_page_bytes(void) { return miko_slab_page_bytes; }
void gc_slab_page_bytes_add(unsigned long long delta) { miko_slab_page_bytes += delta; }
unsigned long long gc_slab_fresh(void) { return miko_slab_fresh; }
void gc_slab_fresh_add(unsigned long long delta) { miko_slab_fresh += delta; }
unsigned long long gc_slab_reuse(void) { return miko_slab_reuse; }
void gc_slab_reuse_add(unsigned long long delta) { miko_slab_reuse += delta; }
unsigned long long gc_slab_poisoned(void) { return miko_slab_poisoned; }
void gc_slab_poisoned_add(unsigned long long delta) { miko_slab_poisoned += delta; }
unsigned long long gc_slab_pending_count(void) { return miko_slab_pending_count; }
void gc_slab_pending_count_set(unsigned long long value) { miko_slab_pending_count = value; }
MikoSlabPage* gc_slab_pages(void) { return miko_slab_pages; }
void gc_slab_pages_set(MikoSlabPage* value) { miko_slab_pages = value; }

/* ---- address index: find a block's page from the block's address ----------------
 *
 * The collector rebuilds a lookup over every block at the start of each collection and then asks it
 * "is this address a live block's payload" for every candidate pointer. That lookup used to be a
 * hash set. Measured, the hash set costs 11.5 ns per insert, of which 0.6 ns is the mixing function
 * and 11 ns is the random read into a table that has to be megabytes wide - one miss per block.
 *
 * A slab page already knows where its own blocks are, so the address of a block is enough to find
 * it. That turns the table access into an array index, which is the whole point: measured on a
 * replica, indexing a bitmap costs about 1.0 ns per block against 11.5 for the hash set, and the
 * structure that stays resident is one bit per 16 bytes of data rather than eight bytes per block.
 *
 * Three things this design has to get right, each of which cost a measurement to establish.
 *
 * First, the pages are separate allocations scattered through the address space, so there is no
 * single base to subtract. Recovering that would mean reserving one contiguous arena and changing
 * how the allocator gets memory. The benefit above comes from the index being small and cache
 * resident, not from the subtraction itself, so the page is found through a second, tiny table
 * keyed on the page number instead - holding a page pointer per 64 KB of slab, which is a few
 * hundred entries rather than a quarter of a million.
 *
 * Second, a bitmap answers "somewhere in this 16-byte granule a payload begins", which is not the
 * same as "this exact address is a payload". With a 16-byte granule and a payload at offset 40, the
 * granule that holds it also holds offsets 32 to 39, which are the tail of the block header. A
 * candidate pointer at those addresses would be accepted by the bitmap, and the marking code then
 * subtracts the payload offset and writes a mark bit into the middle of a live object. That failure
 * would not crash - it would corrupt. So a hit from the bitmap is only a candidate: the address is
 * then checked exactly by dividing the offset by the chunk size and reconstructing the block start.
 * Measured, that check costs about 4.6 ns per block, which is why it must not sit on the insert
 * path - see the note at the top of miko_slab_bits_put.
 *
 * Third, blocks above MIKO_SLAB_MAX_CHUNK are served by malloc and live in no page at all, so the
 * index cannot see them. Those stay in the hash set, and the benefit is proportional to how much of
 * a workload fits in slabs rather than being a property of this code.
 */

/* Slots in the page table. A page covers 64 KB of slab, so this holds 8192 pages - half a gigabyte
 * of slab - before the load factor passes one half and probe chains start to lengthen. The table is
 * 64 KB of pointers and stays in cache; it grows (doubling, rehashing) if a program ever needs more,
 * so the limit is on speed rather than on correctness. */
#define MIKO_ADDR_INDEX_SLOTS 8192

static MikoSlabPage** miko_addr_index = NULL;
static size_t miko_addr_index_slots = 0;
static size_t miko_addr_index_used = 0;
static long long miko_addr_index_disabled = -1;
static unsigned long long miko_addr_index_inserts = 0;
static unsigned long long miko_addr_index_fallbacks = 0;
static unsigned long long miko_addr_index_bytes = 0;
/* T123: the page-creation path in compiler/miko_gc.miko charges the bitmaps it just
 * allocated to this counter. Declared here rather than in the slab accessor block
 * because this variable is defined here; a forward reference would compile only
 * because of an implicit declaration that the build rejects under -Werror. */
void gc_addr_index_bytes_add(long long delta) { miko_addr_index_bytes += (unsigned long long)delta; }
/* Test hook: MIKO_GC_SET_FAIL_AFTER=N makes the Nth and every later set-growth attempt
 * fail, as if calloc had returned NULL. Without it the degraded path is unreachable on a
 * machine with memory, so it would be code nobody has ever run - and "nobody has run it"
 * is how a safety net turns out to be broken exactly when it is needed. Not for production
 * use; documented in runtime/miko_runtime.h next to the other MIKO_GC_* knobs.
 *
 * Defined up here rather than beside the hash sets they belong to, because the address index
 * further above consults them too and C wants the name before its use. The first attempt at this
 * left them declared above and defined below, which compiled for me but put the translation unit
 * through a state where any other target linking the runtime failed on an undeclared identifier -
 * and that stopped every end-to-end test in the tree, not just the ones touching the collector.
 * The lesson belongs with the code: a shared translation unit has no private half-done state. */
static long long miko_gc_grow_attempts = 0;
static long long miko_gc_set_fail_after = -1;

static unsigned long long miko_addr_index_near_misses = 0;

static int miko_addr_index_on(void) {
    if (miko_addr_index_disabled < 0) {
        miko_addr_index_disabled = (getenv("MIKO_GC_ADDR_INDEX") != NULL) ? 0 : 1;
    }
    return miko_addr_index_disabled == 0;
}

unsigned long long miko_gc_addr_index_insert_count(void) { return miko_addr_index_inserts; }
unsigned long long miko_gc_addr_index_fallback_count(void) { return miko_addr_index_fallbacks; }
unsigned long long miko_gc_addr_index_resident_bytes(void) { return miko_addr_index_bytes; }
/* Counting this is not bookkeeping. Reaching it means the bitmap claimed an address whose exact
 * check failed, which is the corruption path described above being caught. Zero in a healthy run is
 * the claim; a case that drives it above zero is what proves the check is wired in. */
unsigned long long miko_gc_addr_index_near_miss_count(void) { return miko_addr_index_near_misses; }

static unsigned char* miko_slab_page_data(const MikoSlabPage* page) {
    return (unsigned char*)page + sizeof(MikoSlabPage);
}

static size_t miko_slab_page_hash(unsigned long long address) {    /* Keyed on the 64 KB page number, then mixed, because a page number is an aligned address and
     * aligned keys cluster in the low bits of a plain mask. */
    unsigned long long value = address >> 16;
    value ^= value >> 33;
    value *= 0xff51afd7ed558ccdULL;
    value ^= value >> 29;
    return (size_t)value;
}

static void miko_addr_index_grow(void) {
    const size_t fresh_slots = miko_addr_index_slots ? miko_addr_index_slots * 2 : MIKO_ADDR_INDEX_SLOTS;
    MikoSlabPage** fresh = (MikoSlabPage**)calloc(fresh_slots, sizeof(MikoSlabPage*));
    if (fresh == NULL) {
        /* Leaving the old table in place keeps lookups correct, just slower, which is the right way
         * to fail here: the collector must not lose the ability to answer "is this a block". */
        return;
    }
    for (size_t i = 0; i < miko_addr_index_slots; i++) {
        MikoSlabPage* page = miko_addr_index[i];
        if (page == NULL) { continue; }
        const unsigned long long base = (unsigned long long)(size_t)miko_slab_page_data(page);
        const unsigned long long last = base + page->capacity - 1;
        for (unsigned long long block = base >> 16; block <= (last >> 16); block++) {
            size_t slot = miko_slab_page_hash(block << 16) & (fresh_slots - 1);
            while (fresh[slot] != NULL) { slot = (slot + 1) & (fresh_slots - 1); }
            fresh[slot] = page;
        }
    }
    free(miko_addr_index);
    miko_addr_index = fresh;
    miko_addr_index_slots = fresh_slots;
    miko_addr_index_bytes += (unsigned long long)fresh_slots * sizeof(MikoSlabPage*);
}

static void miko_addr_index_add(MikoSlabPage* page) {
    if (miko_addr_index_slots == 0 || miko_addr_index_used * 2 >= miko_addr_index_slots) {
        miko_addr_index_grow();
    }
    if (miko_addr_index_slots == 0) { return; }
    const unsigned long long base = (unsigned long long)(size_t)miko_slab_page_data(page);
    const unsigned long long last = base + page->capacity - 1;
    /* Registered once per 64 KB block it touches. A page is 64 KB of data plus a header, so it can
     * straddle a boundary and belong to two blocks; keying it by its base address instead meant an
     * address in the second block hashed somewhere the page was never stored, the probe hit an empty
     * slot, and the lookup reported "not in any page". That showed up as one block in five falling
     * back to the hash set rather than as a wrong answer, which is why it is worth stating: the
     * symptom of this class of bug is a silently smaller benefit, not a failure. */
    for (unsigned long long block = base >> 16; block <= (last >> 16); block++) {
        size_t slot = miko_slab_page_hash(block << 16) & (miko_addr_index_slots - 1);
        while (miko_addr_index[slot] != NULL) {
            if (miko_addr_index[slot] == page) { break; }
            slot = (slot + 1) & (miko_addr_index_slots - 1);
        }
        if (miko_addr_index[slot] == page) { continue; }
        miko_addr_index[slot] = page;
        miko_addr_index_used = miko_addr_index_used + 1;
    }
}

/* The page containing this address, or NULL if it is in none of them.
 *
 * Pages are separate mallocs and an allocation of 64 KB plus a header can straddle a 64 KB
 * boundary, so two pages can share a page number. The key is therefore a hint and the range check
 * is what decides; probing walks past a page that does not contain the address. */
static MikoSlabPage* miko_addr_index_find(const void* address) {
    if (miko_addr_index_slots == 0 || address == NULL) { return NULL; }
    const unsigned long long target = (unsigned long long)(size_t)address;
    size_t slot = miko_slab_page_hash(target) & (miko_addr_index_slots - 1);
    for (size_t probes = 0; probes <= miko_addr_index_slots; probes++) {
        MikoSlabPage* page = miko_addr_index[slot];
        if (page == NULL) { return NULL; }
        const unsigned long long base = (unsigned long long)(size_t)miko_slab_page_data(page);
        if (target >= base && target < base + page->capacity) { return page; }
        slot = (slot + 1) & (miko_addr_index_slots - 1);
    }
    return NULL;
}

/* Payload offsets, in the units the marking code already uses. An object's payload starts one
 * MikoGcBlock into its block; a string's starts a MikoStringHeader further in as well. Both are
 * spelled here so the bitmap and the marking code cannot drift apart. */
#define MIKO_ADDR_INDEX_OBJ_OFFSET ((size_t)sizeof(MikoGcBlock))
#define MIKO_ADDR_INDEX_STR_OFFSET ((size_t)(sizeof(MikoGcBlock) + MIKO_HEADER_SIZE))

static unsigned char** miko_slab_bits_slot(MikoSlabPage* page, int is_object) {
    return is_object ? &page->obj_bits : &page->str_bits;
}

/* Records that a payload address is live.
 *
 * No exact check here, and that is deliberate rather than an omission. This is called from the
 * setbuild loop, which walks the collector's block list and therefore holds the block pointer
 * itself - the payload offset is added to a known block head rather than recovered from a candidate
 * address. There is nothing to verify: the address being recorded is a payload address by
 * construction.
 *
 * Do not add the check "for consistency" with the lookup side. Measured on a replica, the check
 * costs 4.6 ns per block and would take the saving from about ten nanoseconds per insert to about
 * five - and nothing would fail, because the code would still be correct. The only symptom would be
 * a ratio that came in at 0.31 instead of 0.27, which no gate here would notice. */
static int miko_slab_bits_put(MikoGcBlock* block, int is_object) {
    /* The same failure injection that degrades the hash sets degrades this. Without this line the
     * index quietly removed the condition gc-degrade exists to test: that test makes set growth
     * fail and asserts the collector admits it, but with the index on almost no block reaches a hash
     * set, so nothing ever grows, nothing fails, and the test reports that a degraded run looked
     * normal. The failure it caught was real - a coverage loss caused by an optimisation - and the
     * fix is for both structures to answer to one switch rather than for the test to be relaxed.
     *
     * It reads the switch as "degraded already" rather than counting down to the Nth attempt. That
     * is not a shortcut: the bitmap has no growth of its own, so there is no attempt count here to
     * wait for, and the first version of this line compared against one and never fired - the index
     * kept succeeding, so no block fell back, so nothing ever attempted the grow that was supposed
     * to fail. The switch means "the lookup is broken from here on", which is what both structures
     * then have to admit. */
    if (miko_gc_set_fail_after >= 0) { return 0; }
    MikoSlabPage* page = miko_addr_index_find(block);
    if (page == NULL) { return 0; }
    const unsigned char* data = miko_slab_page_data(page);
    const size_t offset = (size_t)((const unsigned char*)block - data)
                          + (is_object ? MIKO_ADDR_INDEX_OBJ_OFFSET : MIKO_ADDR_INDEX_STR_OFFSET);
    const size_t granule = offset >> 4;
    unsigned char** bits = miko_slab_bits_slot(page, is_object);
    if (*bits == NULL || (granule >> 3) >= page->bits_bytes) { return 0; }
    (*bits)[granule >> 3] |= (unsigned char)(1u << (granule & 7));
    miko_addr_index_inserts = miko_addr_index_inserts + 1;
    return 1;
}

/* Asks whether a candidate address is a live payload address, and yields its block if so.
 *
 * The bitmap is a filter, not an answer. A set bit means "a payload begins somewhere in this 16-byte
 * granule"; the exact check divides the offset by the chunk size and asks whether reconstructing the
 * block start from that quotient lands back on the candidate. If it does not, the candidate was an
 * interior address that shared a granule with a real payload - most likely offsets 32 to 39 of a
 * block, which are the tail of the header. Accepting one of those would make the marking code write
 * a mark bit into the middle of a live object, so the check is the correctness of this whole
 * structure, not an optimisation.
 *
 * The division is affordable precisely because it is here and not on the insert path: marking looks
 * up one candidate per live pointer, while setbuild inserts one per block, and mark is measured at
 * 0.4% of the pause. */
static int miko_slab_bits_has(const void* candidate, int is_object, MikoGcBlock** out_block) {
    MikoSlabPage* page = miko_addr_index_find(candidate);
    if (page == NULL) { return 0; }
    const unsigned char* data = miko_slab_page_data(page);
    const size_t offset = (size_t)((const unsigned char*)candidate - data);
    const size_t granule = offset >> 4;
    unsigned char* bits = *miko_slab_bits_slot(page, is_object);
    if (bits == NULL || (granule >> 3) >= page->bits_bytes) { return 0; }
    if ((bits[granule >> 3] & (unsigned char)(1u << (granule & 7))) == 0) { return 0; }

    const size_t payload = is_object ? MIKO_ADDR_INDEX_OBJ_OFFSET : MIKO_ADDR_INDEX_STR_OFFSET;
    const size_t index = offset / page->chunk;
    const unsigned char* block_head = data + index * page->chunk;
    if ((const unsigned char*)candidate != block_head + payload) {
        /* The granule was marked but this is not a payload address. Counted so the check cannot be
         * deleted without something noticing: a run where this stays at zero and a run that reaches
         * it should look different in the report. */
        miko_addr_index_near_misses = miko_addr_index_near_misses + 1;
        return 0;
    }
    *out_block = (MikoGcBlock*)block_head;
    return 1;
}

/* Empties every bitmap, which replaces zeroing the hash tables.
 *
 * On the numbers this is a smaller job: the tables were 2.00 MB and were cleared once per
 * collection, while the bitmaps are one bit per 16 bytes of slab. Measured on a replica at those
 * two sizes, thirty clears cost 836-917 us for the table against 36-40 us for the bitmap. That
 * saving does not depend on how much of a workload sits in slabs or on any cache behaviour, which
 * makes it the one part of this change that holds regardless of what the index costs. */
static void miko_slab_bits_reset(void) {
    for (MikoSlabPage* page = miko_slab_pages; page != NULL; page = page->next) {
        if (page->obj_bits != NULL) { memset(page->obj_bits, 0, page->bits_bytes); }
        if (page->str_bits != NULL) { memset(page->str_bits, 0, page->bits_bytes); }
    }
}

int miko_gc_slab_class_count(void) {
    return MIKO_SLAB_CLASSES;
}

unsigned long long miko_gc_slab_poisoned_count(void) {
    return miko_slab_poisoned;
}

unsigned long long miko_gc_slab_pending_count(void) {
    return miko_slab_pending_count;
}

unsigned long long miko_gc_slab_reuse_count(void) {
    return miko_slab_reuse;
}

unsigned long long miko_gc_slab_fresh_count(void) {
    return miko_slab_fresh;
}

/* T123: these pure functions are defined in compiler/miko_gc.miko. The class
 * arithmetic and chunk arithmetic are Miko-owned; C calls the chunk function from
 * its platform-side release adapter. */
extern long long miko_gc_slab_chunk_of(long long cls);
extern long long miko_gc_slab_class_of(long long bytes);

static int miko_slab_on(void) {
    if (miko_slab_disabled < 0) {
        miko_slab_disabled = (getenv("MIKO_SLAB_DISABLE") != NULL) ? 1 : 0;
    }
    return miko_slab_disabled == 0;
}

/* About the two environment switches in this file, MIKO_SLAB_DISABLE and MIKO_GC_POISON_DISABLE.
 *
 * A switch that turns off real work on a real workload is not a neutral measurement, because the
 * program's control flow usually depends on that work happening. The trap is specific: while
 * measuring what the free-list push costs, a probe skipped miko_slab_release, so live_bytes never
 * went down, so the collector believed it was permanently over its threshold and collected every few
 * allocations. sweep went from 26 ms to 5.2 seconds - a 230x anomaly - and the probe still printed
 * two tidy numbers with a plausible positive difference between them, which is exactly what makes
 * this failure mode dangerous rather than obvious.
 *
 * The rule that came out of it: a switch of this kind may be used on a replica, never on the real
 * workload, because the replica has no feedback loop from the disabled work back into the control
 * flow. These two survive that test - disabling the slab still decrements live_bytes in the sweep,
 * and disabling the poison only skips a memset - so neither changes how often a collection runs. Anything
 * that would skip a release, a mark, or an accounting update does not belong here, and a comment
 * claiming it is only for measurement is not enough of a reason. */

static int miko_slab_poison_on(void) {
    if (miko_gc_poison_enabled < 0) {
        miko_gc_poison_enabled = (getenv("MIKO_GC_POISON_DISABLE") != NULL) ? 0 : 1;
    }
    return miko_gc_poison_enabled == 1;
}

/* ---- slab share census --------------------------------------------------------
 *
 * What fraction of allocated bytes comes from a slab rather than from malloc. This is the number
 * that decides whether the slab direction is worth continuing at all, and until now it had never
 * been measured on a real program - only on gc_churn, which allocates one 64-byte block over and
 * over and therefore reports 1.00 by construction. A modelled mixed workload gave 0.99. Neither is
 * a reading about real code.
 *
 * Why counters rather than a walk. A walk over the block list would answer the same question and
 * cost nothing per allocation, but it can only run at a collection, so it would report the share of
 * the blocks alive at that moment rather than of the bytes the program actually asked for. Every
 * short-lived allocation would be invisible, which is precisely where a slab does its work.
 *
 * Why this does not corrupt what it measures. It is a ratio: two adds per allocation change how
 * long an allocation takes, but they change the numerator and the denominator by the same
 * perturbation, so the ratio survives. That is not true of a timing, which is why this counter may
 * be left on while a timing may not - see the note above miko_slab_on about switches that turn off
 * real work.
 *
 * Off unless MIKO_GC_SLAB_SHARE is set, so a production run pays nothing. */

static unsigned long long miko_share_slab_bytes = 0;
static unsigned long long miko_share_malloc_bytes = 0;
static long long miko_share_enabled = -1;
static unsigned long long miko_share_samples = 0;
static unsigned long long miko_share_sum_x1000 = 0;
static unsigned long long miko_share_min_x1000 = 0;
static unsigned long long miko_share_max_x1000 = 0;
/* Bytes seen at the previous sample, so a sample covers one collection interval rather than the
 * whole run. Without this every sample would restate the running total and the spread would be a
 * report about arithmetic, not about the program. */
static unsigned long long miko_share_slab_seen = 0;
static unsigned long long miko_share_malloc_seen = 0;

static int miko_share_on(void) {
    if (miko_share_enabled < 0) {
        miko_share_enabled = (getenv("MIKO_GC_SLAB_SHARE") != NULL) ? 1 : 0;
    }
    return miko_share_enabled == 1;
}

static void miko_share_record(int from_slab, size_t bytes) {
    /* miko_share_on() caches the environment lookup, so this is a load and a compare after the
     * first call. The first version of this function tested miko_share_enabled without ever
     * calling miko_share_on(), so the flag stayed at its -1 sentinel and the census never switched
     * on - it would have reported zero samples and looked like a program that allocates nothing. */
    if (miko_share_enabled < 0) { (void)miko_share_on(); }
    if (miko_share_enabled != 1) { return; }
    if (from_slab) {
        miko_share_slab_bytes = miko_share_slab_bytes + (unsigned long long)bytes;
    } else {
        miko_share_malloc_bytes = miko_share_malloc_bytes + (unsigned long long)bytes;
    }
}

/* One sample per collection: the share of the bytes allocated since the previous collection. */
static void miko_share_sample(void) {
    if (miko_share_enabled != 1) { return; }
    const unsigned long long slab = miko_share_slab_bytes - miko_share_slab_seen;
    const unsigned long long other = miko_share_malloc_bytes - miko_share_malloc_seen;
    miko_share_slab_seen = miko_share_slab_bytes;
    miko_share_malloc_seen = miko_share_malloc_bytes;
    const unsigned long long total = slab + other;
    if (total == 0) { return; }
    const unsigned long long share = (slab * 1000ULL) / total;
    if (miko_share_samples == 0 || share < miko_share_min_x1000) { miko_share_min_x1000 = share; }
    if (share > miko_share_max_x1000) { miko_share_max_x1000 = share; }
    miko_share_sum_x1000 = miko_share_sum_x1000 + share;
    miko_share_samples = miko_share_samples + 1;
}

unsigned long long miko_gc_slab_share_samples(void) { return miko_share_samples; }
unsigned long long miko_gc_slab_share_min_x1000(void) { return miko_share_min_x1000; }
unsigned long long miko_gc_slab_share_max_x1000(void) { return miko_share_max_x1000; }
unsigned long long miko_gc_slab_share_total_bytes(void) {
    return miko_share_slab_bytes + miko_share_malloc_bytes;
}
unsigned long long miko_gc_slab_share_slab_bytes(void) { return miko_share_slab_bytes; }
/* The whole-run share, which is not the mean of the per-collection shares: a collection that
 * allocated twice as much counts twice as much. Reported separately because averaging the samples
 * would let a quiet collection weigh the same as a busy one. */
unsigned long long miko_gc_slab_share_run_x1000(void) {
    const unsigned long long total = miko_share_slab_bytes + miko_share_malloc_bytes;
    if (total == 0) { return 0; }
    return (miko_share_slab_bytes * 1000ULL) / total;
}

/* T123: miko_slab_alloc moved to compiler/miko_gc.miko.
 *
 * The three branches - no slab, too large for a slab, and the free-list / bump /
 * new-page path - are unchanged in order and in meaning. What is left here is the
 * storage the function reads and writes: four arrays of 179 addresses each, which
 * Miko has no syntax for (T105 allows only scalar top-level lets) and which T88
 * §1.2 says stay in C behind accessors.
 *
 * The callers below are unchanged: the Miko definition has the same symbol and the
 * same IR signature, so `miko_slab_alloc(sizeof(MikoGcBlock) + bytes)` resolves to
 * it exactly as it resolved to this function. */
MikoGcBlock* miko_slab_alloc(size_t total);

/* Release: poison now, but do not let the chunk be handed out again until the next collection.
 * See the invariant in the header comment above. */
static void miko_slab_release(MikoGcBlock* block) {
    if (!miko_slab_on()) {
        free(block);
        return;
    }
    int cls = block->cls;
    if (cls < 0) {
        free(block);
        return;
    }
    const size_t chunk = (size_t)miko_gc_slab_chunk_of(cls);
    if (miko_slab_poison_on() && chunk > MIKO_SLAB_LINK_BYTES) {
        memset((char*)block + MIKO_SLAB_LINK_BYTES, MIKO_GC_POISON_BYTE,
               chunk - MIKO_SLAB_LINK_BYTES);
        miko_slab_poisoned = miko_slab_poisoned + 1;
    }
    block->prev = NULL;
    block->next = miko_slab_pending[cls];
    miko_slab_pending[cls] = block;
    miko_slab_pending_count = miko_slab_pending_count + 1;
}

/* Move everything released during the last cycle onto the free lists. Called at the start of a
 * collection, right after the address lookup is cleared, so no stale entry can outlive the moment a
 * chunk becomes reusable. */
static void miko_slab_drain(void) {
    for (int cls = 0; cls < MIKO_SLAB_CLASSES; cls++) {
        MikoGcBlock* pending = miko_slab_pending[cls];
        if (pending == NULL) { continue; }
        /* Splice the pending chain in front of whatever is already free. Walk to the end of the
         * pending chain so the tail points at the old free list - one walk per class per
         * collection, over only the blocks released in that cycle. */
        MikoGcBlock* tail = pending;
        while (tail->next != NULL) { tail = tail->next; }
        tail->next = miko_slab_free[cls];
        miko_slab_free[cls] = pending;
        miko_slab_pending[cls] = NULL;
    }
    miko_slab_pending_count = 0;
}

static char* miko_gc_stack_low = NULL;    /* exclusive: lowest address to scan */
static char* miko_gc_stack_high = NULL;   /* inclusive: highest address to scan */
static int miko_gc_ready = 0;
static int miko_gc_disabled = 0;
static size_t miko_gc_live_bytes = 0;
static size_t miko_gc_threshold = 0;
static size_t miko_gc_next_collect = 0;
static int miko_gc_stress = -1;           /* MIKO_GC_STRESS: collect every alloc */
static long long miko_gc_runs = 0;
static long long miko_gc_freed_blocks = 0;

/* Byte accounting behind miko_gc_stats. All three byte counters are sums of
 * MikoGcBlock.bytes, which is what makes alloc_bytes - free_bytes == live_bytes an exact
 * identity rather than an estimate. miko_gc_live_bytes above is part of that group; it is
 * maintained here so the identity is readable in one place. */
static unsigned long long miko_gc_alloc_bytes = 0;
static unsigned long long miko_gc_free_bytes = 0;
static unsigned long long miko_gc_peak_live_bytes = 0;
static unsigned long long miko_gc_pause_total_us = 0;
static unsigned long long miko_gc_pause_max_us = 0;

/* The pause split across the phases that do the work. They are kept apart because the three
 * are reduced by three unrelated changes - replacing the lookup with address arithmetic,
 * changing what gets scanned, and stopping the block-by-block free - and one total cannot say
 * which of them to make. The maxima are kept for the same reason pause_max_us is: an average
 * describes the shape of the cost, and a maximum describes the collection a user would have
 * felt. */
static unsigned long long miko_gc_setbuild_us = 0;
static unsigned long long miko_gc_mark_us = 0;
static unsigned long long miko_gc_sweep_us = 0;
static unsigned long long miko_gc_setbuild_max_us = 0;
static unsigned long long miko_gc_mark_max_us = 0;
static unsigned long long miko_gc_sweep_max_us = 0;
/* How many hash-and-probe operations the lookup costs per block. This is the structural measure
 * of the set's efficiency: a block must be hashed once to be inserted, and every rehash of a
 * growing table hashes it again. The ratio (inserts + rehash puts) / inserts is therefore 1.0 for
 * a set that is sized right, and rises with every doubling the table needed on the way. It is
 * reported separately from setbuild_us because it does not depend on the machine, the clock, or
 * on where the allocator happened to put the blocks - only on whether the table was sized. */
static unsigned long long miko_gc_set_inserts = 0;
static unsigned long long miko_gc_set_rehash_puts = 0;
static unsigned long long miko_gc_object_inserts = 0;
static unsigned long long miko_gc_object_rehash_puts = 0;

/* How many blocks are in the list right now, split by whether they need scanning.
 *
 * Both are maintained as blocks are created and freed rather than counted by walking the list,
 * because walking the list is exactly the work the count exists to let the collector avoid: the
 * setbuild phase already visits every block once, and counting first would make it visit them
 * twice. They are used to size the two lookups before the fill starts.
 *
 * A drifting count is worse than a slow collection: if it runs low the lookup is reserved too
 * small, the table grows anyway, and the collection looks fixed while hashes-per-insert says
 * otherwise. MIKO_GC_VERIFY_BLOCK_COUNT=1 walks the list once per collection and reports any
 * disagreement, so the counters can be checked against the structure they describe. */
static unsigned long long miko_gc_block_count = 0;
static unsigned long long miko_gc_scanned_block_count = 0;
static unsigned long long miko_gc_count_mismatches = 0;
static int miko_gc_verify_block_count = -1;

/* How many times the collector had to give up on being precise because a set could not
 * grow. Non-zero means collections ran in the degraded mode described on MikoGcSet, so a
 * run that reports it is not comparable with one that does not. */
static unsigned long long miko_gc_degrades = 0;

/* The same event for the other way the root set can be empty: no registered thread means no
 * stack is scanned, nothing is marked, and the sweep would free the entire heap. Counted
 * separately because the two causes have different fixes - one is out of memory, the other
 * is a missing call - and a report that merged them would hide which happened. */
static unsigned long long miko_gc_degrades_no_roots = 0;

/* Test hook: MIKO_GC_NO_REGISTER=1 makes thread registration refuse to record any thread, so
 * a collection sees an empty root set. That state must never sweep - see the guard in
 * miko_gc_collect - and without a way to force it, the guard would be unreachable code. */
static int miko_gc_register_disabled = 0;

/* Monotonic microseconds, for measuring collection pauses. Separate from miko_mono_ms
 * because millisecond resolution cannot describe a pause that lasts tens of
 * microseconds, and because this must be cheap enough to call twice per collection. */
static unsigned long long miko_gc_now_us(void) {
#ifdef _WIN32
    LARGE_INTEGER counter;
    LARGE_INTEGER frequency;
    if (!QueryPerformanceFrequency(&frequency) || frequency.QuadPart == 0) {
        return 0;
    }
    QueryPerformanceCounter(&counter);
    return (unsigned long long)((counter.QuadPart * 1000000ULL) / (unsigned long long)frequency.QuadPart);
#else
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return 0;
    }
    return (unsigned long long)now.tv_sec * 1000000ULL + (unsigned long long)(now.tv_nsec / 1000);
#endif
}


typedef struct {
    int active;
    int parked;
    char* stack_low;
    char* stack_high;
#ifdef _WIN32
    DWORD thread_id;
#else
    pthread_t thread_id;
#endif
} MikoGcThread;

enum { MIKO_GC_MAX_THREADS = 128 };
static MikoGcThread miko_gc_threads[MIKO_GC_MAX_THREADS];
static MikoMutex* miko_gc_coord_lock = NULL;
static volatile int miko_gc_stop_requested = 0;
static void miko_gc_step(void);

static void miko_gc_coord_init(void) {
    if (miko_gc_coord_lock == NULL) {
        miko_gc_coord_lock = miko_mutex_create();
    }
}

static int miko_gc_is_current(const MikoGcThread* thread) {
#ifdef _WIN32
    return thread->thread_id == GetCurrentThreadId();
#else
    return pthread_equal(thread->thread_id, pthread_self()) != 0;
#endif
}

/* ---- address set: which pointers are live block starts --------------------
 *
 * Marking asks "is this word a block start?" once per stack word, so a linked
 * list walk would be quadratic. Open addressing with linear probing gives a
 * constant-time answer; rebuilds keep the load factor under 3/4.
 */

typedef struct {
    void** keys;
    size_t capacity;   /* power of two */
    size_t used;       /* keys != NULL and != TOMBSTONE */
    size_t filled;     /* used + tombstones */
    /* Work counters, per set. They live here rather than in one global pair because the two sets
     * are sized independently and one can be mishandled while the other looks healthy: with a
     * global pair, a program doing 387000 string inserts and holding 4000 container headers shows
     * a cascade in the object set as a 1% change in the combined ratio, which is inside any
     * sensible threshold. Per set, each is judged on its own numbers.
     *
     * `inserts` counts calls to insert, so a block hashed once contributes one. `rehash_puts`
     * counts entries re-inserted while growing, which is pure overhead: the ratio
     * (inserts + rehash_puts) / inserts is 1.0 for a table sized for what it holds. */
    unsigned long long inserts;
    unsigned long long rehash_puts;
    /* Set when a growth attempt fails, which means a key that should be in here is not.
     * That matters more than it sounds: the stack scan decides liveness by asking this set
     * "is this address a live block start" and it has no second opinion. A key missing from
     * an incomplete set makes a live block look unreachable, and the sweep would then free
     * an object the program is still holding. Leaking is recoverable; that is not. See the
     * sweep guard in miko_gc_collect and docs/T16_PLAN.md. */
    int incomplete;
} MikoGcSet;

static void* const MIKO_GC_TOMBSTONE = (void*)(size_t)1;
static MikoGcSet miko_gc_set;
static MikoGcSet miko_gc_object_set;

static size_t miko_gc_hash(void* key) {
    size_t value = (size_t)key;
    value ^= value >> 33;
    value *= (size_t)0xff51afd7ed558ccdULL;
    value ^= value >> 29;
    return value;
}

static void miko_gc_set_put_raw(MikoGcSet* set, void* key) {
    size_t mask = set->capacity - 1;
    size_t slot = miko_gc_hash(key) & mask;
    while (set->keys[slot] != NULL && set->keys[slot] != MIKO_GC_TOMBSTONE) {
        if (set->keys[slot] == key) {
            return;
        }
        slot = (slot + 1) & mask;
    }
    set->keys[slot] = key;
    set->used = set->used + 1;
}

static int miko_gc_set_grow_into(MikoGcSet* set) {
    size_t old_capacity = set->capacity;
    void** old_keys = set->keys;
    size_t new_capacity = old_capacity == 0 ? 1024 : old_capacity * 2;
    /* The injection comes first so the failure is indistinguishable from a real calloc
     * failure: the caller must not be able to tell whether the memory ran out or the test
     * asked for it, or the test would be exercising a different path than the real one. */
    miko_gc_grow_attempts = miko_gc_grow_attempts + 1;
    if (miko_gc_set_fail_after >= 0 && miko_gc_grow_attempts >= miko_gc_set_fail_after) {
        set->incomplete = 1;
        return 0;
    }
    void** fresh = (void**)calloc(new_capacity, sizeof(void*));
    if (!fresh) {
        set->incomplete = 1;
        return 0;
    }
    set->keys = fresh;
    set->capacity = new_capacity;
    set->used = 0;
    set->filled = 0;
    for (size_t i = 0; i < old_capacity; i++) {
        if (old_keys[i] != NULL && old_keys[i] != MIKO_GC_TOMBSTONE) {
            miko_gc_set_put_raw(set, old_keys[i]);
            set->rehash_puts = set->rehash_puts + 1;
        }
    }
    free(old_keys);
    /* put_raw does not maintain `filled`, and `filled` is what keeps the table
     * from ever becoming completely full. Leaving it at zero after a rehash let
     * `used` climb to `capacity`; at that point linear probing had no empty slot
     * to stop at and the collector spun forever. After a rehash every entry is
     * live, so filled equals used by definition. */
    set->filled = set->used;
    return 1;
}

/* Rebuilds the address set from the block list.
 *
 * An earlier version maintained the set incrementally with tombstones, and that
 * incremental maintenance was the source of an intermittent access violation: a
 * removed entry could survive a probe chain and later authorise a write to a
 * block the heap had already taken back. The set has exactly one job - answer
 * "is this address a live block start" - and the block list already holds that
 * answer, so the set is thrown away and refilled once per collection. Live sets
 * are small next to the number of allocations, so the cost is a single pass and
 * the invariant becomes trivial: after this call the set names every live block
 * and nothing else. */
static void miko_gc_set_clear_one(MikoGcSet* set) {
    /* The table is emptied in place rather than freed. Freeing it made the next collection
     * allocate a new one and grow it from 1024 by doubling, and each doubling rehashed
     * everything already in the table - which cost more than the insertions themselves. Keeping
     * the table means a collection that runs again at a similar block count pays one pass of
     * zeroing and nothing else. The capacity is only ever grown by miko_gc_set_reserve, so the
     * memory held here is bounded by the largest block count the program has reached. */
    if (set->keys != NULL && set->capacity != 0) {
        memset(set->keys, 0, set->capacity * sizeof(void*));
    }
    set->used = 0;
    set->filled = 0;
    set->inserts = 0;
    set->rehash_puts = 0;
    /* Cleared with the table it describes: the next collection rebuilds from the block
     * list, so whether the previous one lost a key says nothing about this one. */
    set->incomplete = 0;
}

static void miko_gc_set_clear(void) {
    miko_gc_set_clear_one(&miko_gc_set);
    miko_gc_set_clear_one(&miko_gc_object_set);
    /* The page bitmaps are part of the same rebuild and must be emptied with the tables: setbuild
     * re-records every live block immediately afterwards, and a bit left over from the previous
     * collection would make the marking code treat a reused block's address as live before that
     * block has been recorded. */
    miko_slab_bits_reset();
}

/* Sizes the table once for what it is about to hold, instead of letting inserts grow it.
 *
 * Growing is not free the way it looks: every doubling allocates a fresh table, walks the old one,
 * and rehashes every entry into the new. Nine doublings from 1024 to 262144 therefore hash each
 * block about one and a half extra times, on top of the one hash that inserting it costs - and that
 * rehash was two thirds of the whole setbuild phase.
 *
 * The block count is known before the fill starts because it is maintained as blocks are created
 * and freed, so the table can be allocated at its final size and never grown. The count is used to
 * choose the capacity, not to trust: a reserve that comes back too small still works, it just grows
 * and the hashes-per-insert reading says so - which is why the gate asserts on that ratio rather
 * than on this arithmetic.
 *
 * Returns 0 when the table is already large enough, 1 when it was replaced, and leaves `incomplete`
 * set on allocation failure so the caller degrades instead of collecting against a partial set. */
static int miko_gc_set_reserve(MikoGcSet* set, unsigned long long needed) {
    if (needed == 0) return 0;
    /* Load factor 3/4, the same one the grow path enforces, so a reserved table never trips the
     * grow condition on its last insert. */
    const unsigned long long wanted = (needed * 4ULL + 2ULL) / 3ULL;
    if ((unsigned long long)set->capacity >= wanted) return 0;
    unsigned long long capacity = 1024;
    while (capacity < wanted) {
        capacity = capacity * 2ULL;
    }
    if (capacity > (unsigned long long)((size_t)-1) / sizeof(void*)) {
        set->incomplete = 1;
        return 0;
    }
    /* The failure injection counts here too, and it has to: reserve replaced the doubling path as
     * the way a table gets its capacity, so a knob that only faulted the doubling would stop
     * reaching the collector at all and the degradation test would pass while testing nothing.
     * It did exactly that when reserve was introduced - gc-degrade went red with "a degraded run
     * did not count a degrade", which is the test noticing that its own subject had moved. */
    miko_gc_grow_attempts = miko_gc_grow_attempts + 1;
    if (miko_gc_set_fail_after >= 0 && miko_gc_grow_attempts >= miko_gc_set_fail_after) {
        set->incomplete = 1;
        return 0;
    }
    void** fresh = (void**)calloc((size_t)capacity, sizeof(void*));
    if (!fresh) {
        set->incomplete = 1;
        return 0;
    }
    /* Replacing the table means any keys already in it would be lost, and a lost key is
     * indistinguishable from "not a block" to the scan. Reserve is therefore only called on a
     * table that miko_gc_set_clear has just emptied; the assert makes that a rule rather than a
     * convention, because a future caller that reserves mid-fill would silently drop keys. */
    if (set->keys != NULL && set->used != 0) {
        free(fresh);
        return 0;
    }
    free(set->keys);
    set->keys = fresh;
    set->capacity = (size_t)capacity;
    set->used = 0;
    set->filled = 0;
    return 1;
}

static void miko_gc_set_insert_into(MikoGcSet* set, void* key) {    set->inserts = set->inserts + 1;
    if (set->capacity == 0 || (set->filled + 1) * 4 >= set->capacity * 3) {
        if (!miko_gc_set_grow_into(set)) return;
    }
    size_t mask = set->capacity - 1;
    size_t slot = miko_gc_hash(key) & mask;
    while (set->keys[slot] != NULL && set->keys[slot] != MIKO_GC_TOMBSTONE) {
        if (set->keys[slot] == key) return;
        slot = (slot + 1) & mask;
    }
    if (set->keys[slot] == NULL) set->filled = set->filled + 1;
    set->keys[slot] = key;
    set->used = set->used + 1;
}

static void miko_gc_set_insert(void* key) {
    miko_gc_set_insert_into(&miko_gc_set, key);
}

static int miko_gc_set_has_in(const MikoGcSet* set, const void* key) {
    if (set->capacity == 0) return 0;
    size_t mask = set->capacity - 1;
    size_t slot = miko_gc_hash((void*)key) & mask;
    while (set->keys[slot] != NULL) {
        if (set->keys[slot] == key) return 1;
        slot = (slot + 1) & mask;
    }
    return 0;
}

static int miko_gc_set_has(const void* key) {
    return miko_gc_set_has_in(&miko_gc_set, key);
}


/* ---- stack bounds -------------------------------------------------------- */

static int miko_gc_learn_stack_bounds(void) {
#ifdef _WIN32
    /* GetCurrentThreadStackLimits needs a higher API level than MinGW declares by
     * default, and the TEB layout is not documented. VirtualQuery is available on
     * every version and every toolchain: the stack is one reservation, so its
     * AllocationBase is the low end and walking up while the base stays the same
     * finds the high end. */
    int here = 0;
    MEMORY_BASIC_INFORMATION info;
    char* probe = (char*)&here;
    if (VirtualQuery(probe, &info, sizeof(info)) == 0) {
        return 0;
    }
    char* base = (char*)info.AllocationBase;
    if (base == NULL) {
        return 0;
    }
    char* top = base;
    char* cursor = base;
    MEMORY_BASIC_INFORMATION walk;
    /* The reservation holds three kinds of page: committed and readable (in use),
     * reserved but not committed (below the stack, never touched yet), and the
     * guard page just under the current frame, which faults on touch. Only the
     * first kind may be read, so the scanned range is the span of those pages
     * rather than the whole reservation. Skipping a region instead of stopping at
     * it matters: the bottom of the stack is usually still uncommitted, so
     * breaking there produced an empty range and silently switched the collector
     * off. */
    char* low_seen = NULL;
    char* high_seen = NULL;
    while (VirtualQuery(cursor, &walk, sizeof(walk)) != 0) {
        if ((char*)walk.AllocationBase != base) {
            break;
        }
        int readable = walk.State == MEM_COMMIT
            && (walk.Protect & (PAGE_GUARD | PAGE_NOACCESS)) == 0;
        if (readable) {
            char* region_low = (char*)walk.BaseAddress;
            char* region_high = region_low + walk.RegionSize;
            if (low_seen == NULL || region_low < low_seen) {
                low_seen = region_low;
            }
            if (high_seen == NULL || region_high > high_seen) {
                high_seen = region_high;
            }
        }
        cursor = (char*)walk.BaseAddress + walk.RegionSize;
    }
    if (high_seen != NULL) {
        top = high_seen;
    }
    if (low_seen != NULL) {
        base = low_seen;
    }
    if (base >= top) {
        return 0;
    }
    miko_gc_stack_low = base;
    miko_gc_stack_high = top;
    return 1;
#elif defined(__APPLE__)
    pthread_t self = pthread_self();
    void* top = pthread_get_stackaddr_np(self);
    size_t size = pthread_get_stacksize_np(self);
    if (top == NULL || size == 0) {
        return 0;
    }
    miko_gc_stack_high = (char*)top;
    miko_gc_stack_low = (char*)top - size;
    return 1;
#elif defined(__linux__)
    pthread_attr_t attr;
    if (pthread_getattr_np(pthread_self(), &attr) != 0) {
        return 0;
    }
    void* base = NULL;
    size_t size = 0;
    int ok = pthread_attr_getstack(&attr, &base, &size) == 0;
    pthread_attr_destroy(&attr);
    if (!ok || base == NULL || size == 0) {
        return 0;
    }
    miko_gc_stack_low = (char*)base;
    miko_gc_stack_high = (char*)base + size;
    return 1;
#else
    return 0;
#endif
}

/* Announces every collector knob that is active, at startup, on stderr.
 *
 * A knob that is set silently is indistinguishable from a collector behaving badly. The
 * realistic failure is not exotic: a CI script or a developer shell leaves MIKO_GC_NO_FREE
 * exported, a program's memory climbs forever, and the first hour goes into the collector
 * rather than into the environment. The knob has to say that it is on. This run is still
 * allowed to proceed - the knobs exist to be used - it just may not be quiet about it.
 *
 * stderr, because stdout belongs to the program under test and difftest compares it byte for
 * byte. Off unless a knob is actually set, so normal runs stay silent. */
static void miko_gc_announce_knobs(void) {
    struct { const char* name; const char* effect; } knobs[] = {
        { "MIKO_GC_NO_FREE", "collector does not free (every string is leaked)" },
        { "MIKO_GC_STATS", "old alias for MIKO_GC_NO_FREE" },
        { "MIKO_GC_STRESS", "collect on every allocation (threshold 0)" },
        { "MIKO_GC_SET_FAIL_AFTER", "lookup-set growth fails from the Nth attempt; forces the degraded path" },
        { "MIKO_GC_NO_REGISTER", "thread registration refuses; forces the empty-root-set path" },
    };
    for (size_t i = 0; i < sizeof(knobs) / sizeof(knobs[0]); i++) {
        const char* value = getenv(knobs[i].name);
        if (value == NULL || value[0] == 0 || value[0] == '0') continue;
        fprintf(stderr,
                "[gc] knob %s=%s is active; %s. "
                "This run does not reflect normal collector behaviour.\n",
                knobs[i].name, value, knobs[i].effect);
    }
}

/* Called from miko_set_args, the first thing a generated main() does, so the
 * bounds are learned before any user code can allocate. */
static void miko_gc_init(void) {
    if (miko_gc_ready) {
        return;
    }
    if (miko_gc_stack_low == NULL) {
        if (!miko_gc_learn_stack_bounds()) {
            miko_gc_disabled = 1;
            return;
        }
    }
    const char* stress = getenv("MIKO_GC_STRESS");
    if (stress != NULL && stress[0] != 0 && stress[0] != '0') {
        miko_gc_stress = 1;
    } else {
        miko_gc_stress = 0;
    }
    /* Turn the collector off but keep accounting. This is how the pre-collector behaviour
     * can be reproduced on demand, which is what makes the "before" measurement in the
     * comment at the top of this file checkable rather than folklore.
     *
     * The name is MIKO_GC_NO_FREE because that is what it does: miko_gc_disabled = 2 makes
     * miko_gc_collect return immediately, so every string is allocated and never freed.
     *
     * MIKO_GC_STATS is an older name for the same switch and is kept working. It was a
     * misleading name - it reads like "print statistics", and statistics are actually
     * enabled by MIKO_GC_VERBOSE - so new code should use MIKO_GC_NO_FREE. */
    const char* no_free = getenv("MIKO_GC_NO_FREE");
    const char* stats_alias = getenv("MIKO_GC_STATS");
    const int no_free_requested =
        (no_free != NULL && no_free[0] != 0 && no_free[0] != '0')
        || (stats_alias != NULL && stats_alias[0] != 0 && stats_alias[0] != '0');
    /* Test hook: refuse to register threads, so a collection sees an empty root set. */
    {
        const char* no_register = getenv("MIKO_GC_NO_REGISTER");
        miko_gc_register_disabled =
            (no_register != NULL && no_register[0] != 0 && no_register[0] != '0');
    }
    if (no_free_requested) {
        miko_gc_ready = 1;
        miko_gc_disabled = 2;   /* never free, but keep the counters accurate */
        miko_gc_announce_knobs();
        return;
    }
    miko_gc_threshold = 8u * 1024u * 1024u;
    /* The floor, NOT the threshold a collection waits for. The value actually compared against
     * live_bytes is miko_gc_next_collect, recomputed at the end of every collection as
     * max(2 * live, this floor). Forcing this to 0 is not enough to mean "collect on every
     * allocation" - see the note at that assignment. */
    if (miko_gc_stress) {
        miko_gc_threshold = 0;
    }
    /* Test hook, see the declaration. Parsed here because this is the one place the
     * collector reads its environment, and an unset or malformed value must mean "never
     * fail" rather than "fail immediately". */
    const char* fail_after = getenv("MIKO_GC_SET_FAIL_AFTER");
    if (fail_after != NULL && fail_after[0] >= '1' && fail_after[0] <= '9') {
        long long parsed = 0;
        for (const char* digit = fail_after; *digit >= '0' && *digit <= '9'; digit++) {
            parsed = parsed * 10 + (*digit - '0');
        }
        miko_gc_set_fail_after = parsed;
    }
    miko_gc_next_collect = miko_gc_threshold;
    miko_gc_ready = 1;
    miko_gc_announce_knobs();
}

/* Prints the collector's counters at exit under MIKO_GC_VERBOSE=1, so a workload can be
 * measured without a profiler.
 *
 * The names are the ones gc_stat() accepts and the ones the MikoGcStats fields use, so a
 * line captured here can be compared with a number printed by the program itself without
 * a translation table. next_collect_bytes is a policy value rather than a counter - it is
 * the live-set-driven threshold the next collection is waiting for - and it is included
 * because a threshold explains why collections did or did not happen.
 *
 * Written to stderr and off by default: stdout belongs to the program under test, and
 * difftest compares it byte for byte. */
static void miko_gc_report_at_exit(void) {
    /* The share fields are appended rather than folded into the line above so an existing parser of
     * this line keeps working.
     *
     * Three outcomes, three different lines, because collapsing any two of them fabricates an
     * observation. This report used to print min=0 max=0 when no collection had happened, which
     * reads as "the smallest share seen was 0%" when in fact nothing was seen - the same defect as
     * a counter guarded by a flag that never turns the feature on. A zero that means "no samples"
     * and a zero that means "zero share" must not print the same.
     *
     *   census off                      -> print nothing, so absence is the message
     *   census on, no collection yet    -> say so, with no min/max at all
     *   census on, n samples            -> min/max are real */
    if (miko_share_enabled == 1) {
        if (miko_share_samples == 0) {
            fprintf(stderr,
                    "[gc] slab_share: no samples - the census ran but no collection completed, so"
                    " there is no share to report (slab_bytes=%llu alloc_total_bytes=%llu)\n",
                    miko_share_slab_bytes, miko_share_slab_bytes + miko_share_malloc_bytes);
        } else {
            fprintf(stderr,
                    "[gc] slab_share_run_x1000=%llu slab_share_min_x1000=%llu slab_share_max_x1000=%llu"
                    " slab_share_samples=%llu slab_bytes=%llu alloc_total_bytes=%llu\n",
                    miko_gc_slab_share_run_x1000(), miko_share_min_x1000, miko_share_max_x1000,
                    miko_share_samples, miko_share_slab_bytes,
                    miko_share_slab_bytes + miko_share_malloc_bytes);
            /* Printed individually as well, so that a sum can be checked against its parts. That is
             * worth doing on its own merits - a total that disagrees with its components is only
             * visible when the components are printed - but the reason it was added here is a
             * cautionary one, and the first version of this comment got it wrong.
             *
             * What happened: a run appeared to report slab_bytes larger than slab_bytes +
             * malloc_bytes, which cannot happen for unsigned counters, so it was written down as a
             * reporting fault inside the runtime. It was not. The reader had truncated the output
             * line to a fixed width and cut the last digit off one number, turning 384184800000 into
             * 38418480000 - exactly a factor of ten, reproducibly, twice, because the truncation
             * width was fixed. The expression was always correct.
             *
             * Two things follow, and the second is the one worth keeping:
             *
             *   A number that has been truncated still looks like a number. It is more convincing
             *   than garbage, not less, and a tidy factor of ten suggests a units bug in the thing
             *   being measured rather than a display bug in the person measuring it.
             *
             *   Tidiness is not evidence of origin. "It reproduces exactly, so it must be a real
             *   defect" separates a fault from noise but says nothing about which side of the
             *   observation it is on. When a discrepancy is suspiciously regular, suspect the way it
             *   is being printed before suspecting the thing being printed. */
            fprintf(stderr,
                    "[gc] share_parts slab=%llu malloc=%llu sum=%llu\n",
                    miko_share_slab_bytes, miko_share_malloc_bytes,
                    miko_share_slab_bytes + miko_share_malloc_bytes);
        }
    }
    fprintf(stderr,
            "[gc] alloc_bytes=%llu free_bytes=%llu live_bytes=%llu peak_live_bytes=%llu"
            " collections=%llu pause_total_us=%llu pause_max_us=%llu next_collect_bytes=%llu"
            " degrades=%llu\n",
            miko_gc_alloc_bytes, miko_gc_free_bytes,
            (unsigned long long)miko_gc_live_bytes, miko_gc_peak_live_bytes,
            (unsigned long long)miko_gc_runs, miko_gc_pause_total_us, miko_gc_pause_max_us,
            (unsigned long long)miko_gc_next_collect, miko_gc_degrades);
    /* The split is printed on its own line so that a reader who only greps for alloc_bytes keeps
     * the same output as before, and so the three phases line up for comparison. The gap is
     * stated rather than left to be computed: it is the work between the phases, and seeing it
     * is how a misplaced phase boundary gets noticed. */
    {
        const unsigned long long split_total = miko_gc_setbuild_us + miko_gc_mark_us + miko_gc_sweep_us;
        const unsigned long long gap = (miko_gc_pause_total_us >= split_total)
            ? (miko_gc_pause_total_us - split_total) : 0;
        fprintf(stderr,
                "[gc] setbuild_us=%llu mark_us=%llu sweep_us=%llu between_phases_us=%llu"
                " setbuild_max_us=%llu mark_max_us=%llu sweep_max_us=%llu\n",
                miko_gc_setbuild_us, miko_gc_mark_us, miko_gc_sweep_us, gap,
                miko_gc_setbuild_max_us, miko_gc_mark_max_us, miko_gc_sweep_max_us);
        /* A structural reading to sit beside the timings. hashes_per_insert_x100 is 100 when the
         * lookup is sized for what it holds - one hash to insert a block, and no rehash to pay
         * for - and rises by the number of doublings the table needed. Unlike the timings this
         * does not depend on the machine, the clock or where the allocator put the blocks, which
         * is why the gate asserts on this and not on ns/block. */
        const unsigned long long hashes_x100 = miko_gc_set_inserts
            ? ((miko_gc_set_inserts + miko_gc_set_rehash_puts) * 100ULL / miko_gc_set_inserts)
            : 0;
        fprintf(stderr,
                "[gc] set_inserts=%llu set_rehash_puts=%llu hashes_per_insert_x100=%llu"
                " blocks=%llu scanned_blocks=%llu\n",
                miko_gc_set_inserts, miko_gc_set_rehash_puts, hashes_x100,
                miko_gc_block_count, miko_gc_scanned_block_count);
        /* The object lookup reported separately, not folded into the line above. Summing the two
         * hides a cascade in the smaller one: measured, an unreserved object lookup holding 4000
         * container headers moves a combined ratio from 1.00 to 1.01, which no threshold catches.
         * On its own the same fault reads 1.34. */
        const unsigned long long object_hashes_x100 = miko_gc_object_inserts
            ? ((miko_gc_object_inserts + miko_gc_object_rehash_puts) * 100ULL / miko_gc_object_inserts)
            : 0;
        fprintf(stderr,
                "[gc] object_inserts=%llu object_rehash_puts=%llu object_hashes_x100=%llu\n",
                miko_gc_object_inserts, miko_gc_object_rehash_puts, object_hashes_x100);
    }
    if (miko_gc_degrades_no_roots > 0) {
        fprintf(stderr,
                "[gc] no thread registered: sweeping skipped (%llu collection(s)).\n"
                "[gc] With no thread to scan there were no roots, so every block looked like\n"
                "[gc] garbage. Registering the running thread is attempted first and this only\n"
                "[gc] runs when that failed. Numbers from this run describe a degraded run.\n",
                miko_gc_degrades_no_roots);
    }
    if (miko_gc_degrades > miko_gc_degrades_no_roots) {
        fprintf(stderr,
                "[gc] object set incomplete: growth failed, sweeping skipped (%llu collection(s)).\n"
                "[gc] This run leaked instead of freeing, on purpose: a block that is missing from\n"
                "[gc] the set cannot be told apart from one that is garbage, and freeing a live\n"
                "[gc] block corrupts the program. Numbers from this run describe a degraded run.\n",
                miko_gc_degrades - miko_gc_degrades_no_roots);
    }
}

static void miko_gc_install_report(void) {
    const char* verbose = getenv("MIKO_GC_VERBOSE");
    if (verbose != NULL && verbose[0] != 0 && verbose[0] != '0') {
        atexit(miko_gc_report_at_exit);
    }
}

/* ---- collect ------------------------------------------------------------- */

int miko_gc_thread_register(void) {
    /* Test hook: refuse to record the thread, so a collection sees an empty root set. */
    if (miko_gc_register_disabled) return 1;
    miko_gc_coord_init();
    if (miko_gc_coord_lock == NULL) return 1;
    miko_mutex_lock(miko_gc_coord_lock);
    for (int i = 0; i < MIKO_GC_MAX_THREADS; i++) {
        if (miko_gc_threads[i].active && miko_gc_is_current(&miko_gc_threads[i])) {
            miko_mutex_unlock(miko_gc_coord_lock);
            return 0;
        }
    }
    char* saved_low = miko_gc_stack_low;
    char* saved_high = miko_gc_stack_high;
    if (!miko_gc_learn_stack_bounds()) {
        miko_gc_stack_low = saved_low;
        miko_gc_stack_high = saved_high;
        miko_mutex_unlock(miko_gc_coord_lock);
        return 1;
    }
    for (int i = 0; i < MIKO_GC_MAX_THREADS; i++) {
        if (!miko_gc_threads[i].active) {
            miko_gc_threads[i].active = 1;
            miko_gc_threads[i].parked = 0;
            miko_gc_threads[i].stack_low = miko_gc_stack_low;
            miko_gc_threads[i].stack_high = miko_gc_stack_high;
#ifdef _WIN32
            miko_gc_threads[i].thread_id = GetCurrentThreadId();
#else
            miko_gc_threads[i].thread_id = pthread_self();
#endif
            miko_mutex_unlock(miko_gc_coord_lock);
            return 0;
        }
    }
    miko_mutex_unlock(miko_gc_coord_lock);
    return 1;
}

void miko_gc_thread_unregister(void) {
    if (miko_gc_coord_lock == NULL) return;
    miko_mutex_lock(miko_gc_coord_lock);
    for (int i = 0; i < MIKO_GC_MAX_THREADS; i++) {
        if (miko_gc_threads[i].active && miko_gc_is_current(&miko_gc_threads[i])) {
            miko_gc_threads[i].active = 0;
            miko_gc_threads[i].parked = 0;
            break;
        }
    }
    miko_mutex_unlock(miko_gc_coord_lock);
}

void miko_gc_safepoint(void) {
    if (miko_gc_coord_lock == NULL) return;
    miko_mutex_lock(miko_gc_coord_lock);
    int index = -1;
    for (int i = 0; i < MIKO_GC_MAX_THREADS; i++) {
        if (miko_gc_threads[i].active && miko_gc_is_current(&miko_gc_threads[i])) {
            index = i;
            break;
        }
    }
    if (index < 0 || !miko_gc_stop_requested) {
        miko_mutex_unlock(miko_gc_coord_lock);
        return;
    }
    miko_gc_threads[index].parked = 1;
    miko_mutex_unlock(miko_gc_coord_lock);
    for (;;) {
#ifdef _WIN32
        Sleep(0);
#else
        sched_yield();
#endif
        miko_mutex_lock(miko_gc_coord_lock);
        if (!miko_gc_stop_requested) {
            miko_gc_threads[index].parked = 0;
            miko_mutex_unlock(miko_gc_coord_lock);
            return;
        }
        miko_mutex_unlock(miko_gc_coord_lock);
    }
}

static void miko_gc_request_stop(void) {
    miko_gc_coord_init();
    if (miko_gc_coord_lock == NULL) return;
    miko_mutex_lock(miko_gc_coord_lock);
    miko_gc_stop_requested = 1;
    for (;;) {
        int waiting = 0;
        int parked = 0;
        for (int i = 0; i < MIKO_GC_MAX_THREADS; i++) {
            if (miko_gc_threads[i].active && !miko_gc_is_current(&miko_gc_threads[i])) {
                waiting++;
                if (miko_gc_threads[i].parked) parked++;
            }
        }
        if (parked == waiting) break;
        miko_mutex_unlock(miko_gc_coord_lock);
#ifdef _WIN32
        Sleep(0);
#else
        sched_yield();
#endif
        miko_mutex_lock(miko_gc_coord_lock);
    }
}

static void miko_gc_resume_threads(void) {
    if (miko_gc_coord_lock == NULL) return;
    miko_gc_stop_requested = 0;
    miko_mutex_unlock(miko_gc_coord_lock);
}

static void* miko_gc_payload(MikoGcBlock* block) {
    if (block->scan != NULL) {
        return (char*)block + sizeof(MikoGcBlock);
    }
    return (char*)block + sizeof(MikoGcBlock) + MIKO_HEADER_SIZE;
}

static MikoGcBlock* miko_gc_find_object(void* object) {
    for (MikoGcBlock* block = miko_gc_head.next; block != &miko_gc_head; block = block->next) {
        if (miko_gc_payload(block) == object) return block;
    }
    return NULL;
}

static void miko_gc_mark_block(MikoGcBlock* block) {
    if (block == NULL || block->marked) return;
    block->marked = 1;
    if (block->scan != NULL) block->scan(miko_gc_payload(block), miko_gc_mark);
}

/* T123 part 2: miko_gc_mark moved to compiler/miko_gc.miko.
 *
 * The four lookups it tries - the object bitmap, the string bitmap, the object set, the
 * string set, then a walk of the block list - are all pointer arithmetic, which the
 * language now expresses. The declaration stays because miko_gc_mark_block passes this
 * symbol to a scan callback (line above), and that call is a C function pointer: Miko has
 * no function types, so the recursion mark_block -> scan -> miko_gc_mark -> mark_block
 * crosses the boundary exactly once per marked block.
 *
 * A declaration rather than a definition because the Miko module defines the symbol, and
 * two definitions are a link error - which is how this line came to exist. */
void miko_gc_mark(void* object);

/* miko_slab_bits_has and miko_gc_find_object are still compiled but no longer called
 * from C: the Miko mark function calls the Miko copies. They are left in place for one
 * release so the two implementations can be compared side by side - tools/gc-mark-parity
 * drives both through the same inputs. Deleting them now would delete the only
 * independent implementation of the check that decides whether an address is a live
 * payload, and that check is the correctness of the whole collector. */

/* Marks every element of a vec, for the collector.
 *
 * The generated code passes this as the scan callback of a vec whose elements can hold
 * managed pointers, so a stack-held vec keeps its strings alive: the header is a GC object,
 * the stack scan finds it, and this walks its elements. Before this existed the elements were
 * reachable only from an ordinary malloc'd buffer, which the collector never looks at, so a
 * vec's strings were freed while the program still held them and reads returned whatever the
 * allocator had put there since.
 *
 * The layout it reads is the one emitVecNew writes: { i64 length, i64 capacity, ptr data },
 * which is why it belongs here rather than in generated code - the runtime owns the layout,
 * so the reader sits next to the writer and can be tested from C. */
void miko_gc_scan_vec(void* object, MikoGcMarkFn mark) {
    if (object == NULL || mark == NULL) return;
    /* Read through bytes rather than a struct so there is no aliasing assumption to get wrong
     * and no alignment requirement beyond what the runtime already guarantees. */
    long long length = 0;
    memcpy(&length, object, sizeof(length));
    char* data = NULL;
    memcpy(&data, (char*)object + 16, sizeof(data));
    if (data == NULL || length <= 0) return;
    for (long long i = 0; i < length; i++) {
        void* element = NULL;
        memcpy(&element, data + (size_t)i * sizeof(void*), sizeof(element));
        mark(element);
    }
}

/* ---- vec allocation, for a backend that cannot call malloc -------------------------------
 *
 * The self-hosted backend emits IR whose only callees are miko_* functions; it has never
 * declared malloc, realloc or any other libc entry point, and that property is worth keeping -
 * it is what lets the generated IR be linked against the runtime alone. So the two memory
 * operations a vec needs live here, next to miko_gc_scan_vec, which is the reader of the same
 * layout.
 *
 * The layout is { i64 length, i64 capacity, ptr data }, and it is the runtime's to define. The
 * C++ backend does not define it either - NativeCompiler.cpp writes the same three fields
 * because miko_gc_scan_vec reads them at +0 and +16. A backend that chose a different layout
 * would produce a binary that could not use this runtime. */

/* A fresh vec header: three zeroed fields, no element buffer.
 *
 * malloc, NOT miko_gc_alloc_object, and the difference is deliberate rather than an oversight.
 * The C++ backend makes the same split in NativeCompiler.cpp:1438-1456 - a vec whose elements
 * hold managed pointers is allocated by the collector so its elements can be marked, and a
 * vec whose elements do not is allocated with malloc because there is nothing to mark. The
 * asymmetry looks like a bug and is the opposite: a malloc'd header is invisible to the
 * collector and therefore never collected, which is exactly wrong for tier B (43_vec_string_
 * across_gc is what happens when the elements need marking and the collector cannot reach
 * them) and exactly harmless for tier A, where no element needs keeping alive.
 *
 * Measured: a header allocated through miko_gc_alloc_object(bytes, NULL) and held only by a
 * local is collected on every run of a 400000-allocation churn - so making tier A match tier B
 * would introduce a use-after-free into a tier that does not have one today.
 *
 * The known cost, recorded rather than hidden: this header is never freed. It is the same
 * leak documented as F5 in docs/PERF_FINDINGS.md - a vec's buffers live outside the collector
 * and nothing releases them. Tier A's header joins that set. Reclaiming it needs the element
 * count to be visible to the collector, which is the F5/T16b problem, not this one.
 *
 * `header_bytes` is a parameter rather than a constant of 24 because the header is
 * 16 + sizeof(void*): 24 on a 64-bit target, 12 on a 32-bit one. Writing the number here would
 * repeat the mistake T46 records - MIKO_HEADER_SIZE arrived as 2294 copies of a literal 16 -
 * and a backend compiling for another target would silently allocate the wrong size. */
void* miko_vec_new(long long header_bytes) {
    if (header_bytes <= 0) return NULL;
    void* header = malloc((size_t)header_bytes);
    if (header == NULL) return NULL;
    memset(header, 0, (size_t)header_bytes);
    return header;
}

/* Grow (or shrink) the element buffer to hold new_capacity elements of elem_size bytes each.
 *
 * Two numbers rather than one, and the split is the point: the GROWTH POLICY lives in the
 * compiler, which is the only place that knows the vec's current capacity and can decide
 * "double it, or start at 4". This function is the MECHANISM - one realloc - and it does not
 * decide anything. Handing it `needed` instead of `new_capacity` would force it to compute a
 * capacity of its own, and then the policy would exist in two places: in the generated IR and
 * here. That is the "second contract" shape this project has recorded often enough to stop
 * doing it.
 *
 * `elem_size` is the element stride, not the element count and not a description of the
 * layout: this function never looks inside an element. A vec is a header plus an opaque buffer
 * of new_capacity * elem_size bytes as far as it is concerned, which is what keeps it working
 * for every element type without knowing any of them.
 *
 * MUST NOT CALL ANY GC SAFEPOINT. This is a correctness requirement, not a performance note.
 * A tier A vec header comes from miko_vec_new (malloc, not the collector) and the generated
 * code holds it in a register or an alloca between calls; the element buffer is plain malloc
 * memory the collector never scans. So a collection triggered from here can neither see that
 * header nor needs to - which is exactly why tier A cannot lose one. Adding miko_gc_step() or
 * any allocating collector call below would silently change that: the header would then have
 * to survive a collection while reachable only from a register, and
 * docs/GC_VISIBILITY_CONTRACT.md section 1.2 records what happens to a reference in that
 * position. Tier B, whose header IS a collector object, is a different function's problem and
 * a different tier's risk.
 *
 * Returns the header, which the caller must store back - realloc may move it. NULL means the
 * allocation failed and the old buffer is still valid. */
void* miko_vec_reserve(void* header, long long new_capacity, long long elem_size) {
    if (header == NULL) return NULL;
    if (new_capacity < 0 || elem_size <= 0) return header;
    char* data = NULL;
    memcpy(&data, (char*)header + 16, sizeof(data));
    size_t bytes = (size_t)new_capacity * (size_t)elem_size;
    char* grown = (char*)realloc(data, bytes);
    if (grown == NULL && bytes > 0) {
        /* The old buffer is untouched, so the vec is still usable at its old capacity. The
         * caller sees the unchanged header and can decide what to do; silently dropping the
         * vec would turn an out-of-memory condition into a wrong answer. */
        return header;
    }
    memcpy((char*)header + 16, &grown, sizeof(grown));
    long long capacity = new_capacity;
    memcpy((char*)header + 8, &capacity, sizeof(capacity));
    return header;
}

/* The header size, so a code generator never writes it down.
 *
 * Header comment in miko_runtime.h gives the reasoning; the short of it is T46: a target
 * property (here sizeof(void*)) copied into every emission site is correct until somebody
 * cross-compiles. This is the single authority, and the generated IR calls it.
 *
 * Returns 16 + sizeof(void*): 24 where pointers are 8 bytes, 20 where they are 4. The 16 is
 * two i64 fields (length at +0, capacity at +8) and does not vary; only the trailing pointer
 * does. Spelled as sizeof(void*) rather than as a number so a 32-bit build answers 20 without
 * anyone having to remember this function exists. */
long long miko_vec_header_bytes(void) {
    return 16 + (long long)sizeof(void*);
}

void* miko_gc_alloc_object(size_t bytes, MikoGcScanFn scan) {
    miko_gc_step();
    /* Was calloc. The payload is still zeroed because the vec header is three words that the code
     * generator does not initialise, so callers rely on getting zeros; the block header is written
     * explicitly below and does not need clearing. Nothing else changes about the contract - this
     * is still a zeroed allocation - but the bytes now come from a slab instead of the allocator,
     * which is what makes consecutive container headers adjacent in memory.
     *
     * Note that this zeroing is charged to the allocating thread, not to a collection, so it lands
     * in wall time and never in pause_total_us. Anything measured against the pause/wall ratio is
     * blind to it, which is why that ratio is never read on its own. */
    MikoGcBlock* block = miko_slab_alloc(sizeof(MikoGcBlock) + bytes);
    if (block == NULL) return NULL;
    memset((char*)block + sizeof(MikoGcBlock), 0, bytes);
    block->scan = scan;
    block->bytes = sizeof(MikoGcBlock) + bytes;
    block->next = miko_gc_head.next;
    block->prev = &miko_gc_head;
    miko_gc_head.next->prev = block;
    miko_gc_head.next = block;
    miko_gc_live_bytes += block->bytes;
    miko_gc_block_count = miko_gc_block_count + 1;
    /* Counted separately from the total because the two lookups are sized independently: a
     * container header needs the scan lookup and a string does not. A program with vecs and no
     * strings would grow one set from empty while the other sat unused. */
    if (scan != NULL) {
        miko_gc_scanned_block_count = miko_gc_scanned_block_count + 1;
    }
    /* alloc_bytes has to move with live_bytes or the documented identity
     * alloc_bytes - free_bytes == live_bytes stops holding. This was latent while the function
     * had no callers that asserted the identity; a vec allocated here would have broken it
     * silently on the first run. */
    miko_gc_alloc_bytes = miko_gc_alloc_bytes + (unsigned long long)block->bytes;
    return (char*)block + sizeof(MikoGcBlock);
}

/* Static root ranges the compiler parks its globals in (T105).
 *
 * The collector's roots used to be thread stacks only. A program's top-level `let`
 * lives in a compiler-emitted LLVM global array, outside every stack; the generated
 * main calls this once, before any user statement, to declare that array a root
 * range. The scan is the same word-by-word candidate walk the stack scan does
 * (miko_gc_mark_words below): this collector has no type information, so a word in
 * a root range is exactly the kind of candidate a word on the stack is.
 *
 * A range is [low, low + bytes), half-open, walked in sizeof(void*) steps, so bytes
 * must be a multiple of that. Registration is additive; an unregistered static is
 * still invisible - which is what docs/GC_VISIBILITY_CONTRACT.md used to say about
 * all globals and still says about a bare C static.
 */
enum { MIKO_GC_MAX_ROOT_RANGES = 64 };
static void* miko_gc_root_range_base[MIKO_GC_MAX_ROOT_RANGES];
static size_t miko_gc_root_range_bytes[MIKO_GC_MAX_ROOT_RANGES];
static int miko_gc_root_range_count = 0;

void miko_gc_register_root_range(void* low, size_t bytes) {
    if (low == NULL || bytes == 0) return;
    if (miko_gc_root_range_count >= MIKO_GC_MAX_ROOT_RANGES) {
        fprintf(stderr, "miko_gc_register_root_range: too many root ranges (max %d)\n",
                MIKO_GC_MAX_ROOT_RANGES);
        exit(1);
    }
    miko_gc_root_range_base[miko_gc_root_range_count] = low;
    miko_gc_root_range_bytes[miko_gc_root_range_count] = bytes;
    miko_gc_root_range_count = miko_gc_root_range_count + 1;
}

static void miko_gc_mark_words(char* low, char* high) {
    if (low == NULL || high == NULL || low >= high) return;
    size_t words = ((size_t)(high - low)) / sizeof(void*);
    void** cursor = (void**)low;
    for (size_t i = 0; i < words; i++) {
        void* candidate = cursor[i];
        if (candidate == NULL) continue;
        /* The bitmap path first: a stack word is exactly the kind of loose pointer that can share a
         * granule with a real payload without being one, which is why the exact check inside
         * miko_slab_bits_has matters here more than anywhere else. */
        MikoGcBlock* indexed = NULL;
        if (miko_slab_bits_has(candidate, 1, &indexed)) {
            miko_gc_mark_block(indexed);
        } else if (miko_slab_bits_has(candidate, 0, &indexed)) {
            miko_gc_mark_block(indexed);
        } else if (miko_gc_set_has_in(&miko_gc_object_set, candidate)) {
            miko_gc_mark_block((MikoGcBlock*)((char*)candidate - sizeof(MikoGcBlock)));
        } else if (miko_gc_set_has_in(&miko_gc_set, candidate)) {
            miko_gc_mark_block((MikoGcBlock*)((char*)candidate - MIKO_HEADER_SIZE) - 1);
        }
    }
}

static void miko_gc_mark_stack(char* low, char* high) {
    miko_gc_mark_words(low, high);
}

/* T123 part 3: gc_sweep lives in compiler/miko_gc.miko. Declared here because this file
 * calls it; the definition is the Miko one. */
long long gc_sweep(long long sets_broken, long long no_roots);

static void miko_gc_collect(void) {
    if (miko_gc_disabled) {
        return;
    }
    miko_gc_request_stop();
    jmp_buf registers;
    /* Spill the register file so a pointer held only in a register is on the
     * stack when the scan below runs. setjmp/setjmp is the portable way to do
     * it; the buffer is never longjmp'd to. */
    if (setjmp(registers) != 0) {
        return;
    }
    /* The pause clock covers mark and sweep only, which is what the header comment on
     * MikoGcStats promises. The setjmp path above returns before this point; it is the
     * path a longjmp would take and no longjmp is ever performed. */
    const unsigned long long pause_start_us = miko_gc_now_us();
    /* Each phase records its own share of the pause. phase_start_us moves forward past each
     * phase, so the three spans are adjacent and their sum is what pause_total_us covers minus
     * the tail after the sweep. */
    unsigned long long phase_start_us = pause_start_us;

    /* Mark: shallow, because no heap object points at another. */
    /* The committed span of the stack changes as the program runs: pages below
     * the starting point only become readable once a deeper frame touches them.
     * Bounds measured once at startup therefore described the stack as it was at
     * the first call, and re-measuring at collection time is what keeps the scan
     * covering every frame that is live right now. */
    miko_gc_learn_stack_bounds();
    miko_gc_set_clear();
    /* The lookup has just been emptied, so this is the only safe moment to make the chunks released
     * during the last cycle reusable: any address the lookup held for them is gone. Doing this later
     * would mean a stale entry could outlive the reuse and point into an unrelated live block. */
    miko_slab_drain();
    /* Size both lookups for what they are about to hold, before a single insert. The block counts
     * are maintained as blocks come and go, so this is a read rather than a pass over the list.
     *
     * Without this the tables start at 1024 and double on the way up, and every doubling rehashes
     * everything already in the table. Measured on gc_churn that made every block cost 2.49 hashes
     * instead of 1, which was two thirds of the setbuild phase. With the reserve the table is
     * allocated once at its final size and the ratio is 1.0.
     *
     * A wrong count is not fatal and does not need to be: a reserve that is too small still grows,
     * so the collection stays correct and only the hashes-per-insert reading degrades. That is why
     * the gate asserts on that ratio - it catches a drifting counter, which a timer would hide. */
    {
        if (miko_gc_verify_block_count < 0) {
            const char* flag = getenv("MIKO_GC_VERIFY_BLOCK_COUNT");
            miko_gc_verify_block_count = (flag != NULL && flag[0] != '0' && flag[0] != '\0') ? 1 : 0;
        }
        if (miko_gc_verify_block_count) {
            unsigned long long walked = 0;
            unsigned long long walked_scanned = 0;
            for (MikoGcBlock* each = miko_gc_head.next; each != &miko_gc_head; each = each->next) {
                walked = walked + 1;
                if (each->scan != NULL) {
                    walked_scanned = walked_scanned + 1;
                }
            }
            if (walked != miko_gc_block_count || walked_scanned != miko_gc_scanned_block_count) {
                miko_gc_count_mismatches = miko_gc_count_mismatches + 1;
                fprintf(stderr,
                        "[gc] block-count mismatch: counted %llu/%llu, walked %llu/%llu\n",
                        miko_gc_block_count, miko_gc_scanned_block_count,
                        walked, walked_scanned);
            }
        }
        /* With the address index on, most blocks are recorded in a page bitmap and never reach the
         * hash sets, so reserving them for the full block count would keep the tables at their old
         * size and throw away the cheap clear. Count what will actually land in the tables.
         *
         * The `cls` field decides this, not a page lookup. It is -1 for a block that came from
         * malloc and the class number for one carved from a page, so reading it costs nothing. The
         * first version of this loop asked the index whether each block had a page, which put a hash
         * and a probe in front of every block purely to size a table - the same cost this change
         * exists to remove, paid once more per collection. */
        unsigned long long outside_slab = miko_gc_block_count;
        unsigned long long outside_slab_scanned = miko_gc_scanned_block_count;
        if (miko_addr_index_on()) {
            outside_slab = 0;
            outside_slab_scanned = 0;
            for (MikoGcBlock* each = miko_gc_head.next; each != &miko_gc_head; each = each->next) {
                if (each->cls >= 0) { continue; }
                outside_slab = outside_slab + 1;
                if (each->scan != NULL) { outside_slab_scanned = outside_slab_scanned + 1; }
            }
        }
        miko_gc_set_reserve(&miko_gc_set, outside_slab);
        /* The second reserve is not redundant: container headers go to the object lookup and
         * nothing else does, so a program using vecs grows this one from empty while the string
         * lookup sits untouched. */
        miko_gc_set_reserve(&miko_gc_object_set, outside_slab_scanned);
    }
    for (MikoGcBlock* each = miko_gc_head.next; each != &miko_gc_head; each = each->next) {
        /* Slab blocks are recorded in their page's bitmap by address; blocks above the slab ceiling
         * live in no page and fall through to the hash sets. Counted separately so the two reserves
         * below size the hash sets for what they actually hold rather than for the block count, which
         * is what kept a 2 MB table alive for a workload that no longer needed one. */
        if (each->scan != NULL) {
            if (each->cls >= 0 && miko_slab_bits_put(each, 1)) {
                /* Counted on the object lookup even though the block went to a bitmap. The counter
                 * is the only evidence gc-set-sizing has that this lookup was built at all - it
                 * asserts inserts > 0 with the reason "the lookup must have been filled at least
                 * once" - and with the index on, no block reaches the table, so the count stayed at
                 * zero and the test failed on a lookup that had in fact been filled. That is the
                 * same coverage loss as the one in miko_slab_bits_put, from the other side: there
                 * the injection stopped firing, here the measurement stopped seeing. A counter that
                 * reports a structure which is no longer on the path measures nothing; a counter
                 * that reports the work measures the work. */
                miko_gc_object_set.inserts = miko_gc_object_set.inserts + 1;
                continue;
            }
            miko_gc_set_insert_into(&miko_gc_object_set, (char*)each + sizeof(MikoGcBlock));
            miko_addr_index_fallbacks = miko_addr_index_fallbacks + 1;
        } else {
            if (each->cls >= 0 && miko_slab_bits_put(each, 0)) {
                miko_gc_set.inserts = miko_gc_set.inserts + 1;
                continue;
            }
            miko_gc_set_insert((char*)each + sizeof(MikoGcBlock) + MIKO_HEADER_SIZE);
            miko_addr_index_fallbacks = miko_addr_index_fallbacks + 1;
        }
    }
    char* top = (char*)&registers;
    /* End of setbuild: every block has been inserted into the lookup the scan will use. */
    {
        const unsigned long long at = miko_gc_now_us();
        const unsigned long long span = (at >= phase_start_us) ? (at - phase_start_us) : 0;
        miko_gc_setbuild_us = miko_gc_setbuild_us + span;
        if (span > miko_gc_setbuild_max_us) {
            miko_gc_setbuild_max_us = span;
        }
        phase_start_us = at;
        /* Fold this collection's per-set work into the running totals before the next clear wipes
         * the per-set counters. Kept per set because the two are sized independently, and a
         * combined total hides a cascade in the smaller one: a program with 4000 container headers
         * and 387000 strings shows a completely unreserved object lookup as a 1% change. */
        miko_gc_set_inserts = miko_gc_set_inserts + miko_gc_set.inserts;
        miko_gc_set_rehash_puts = miko_gc_set_rehash_puts + miko_gc_set.rehash_puts;
        miko_gc_object_inserts = miko_gc_object_inserts + miko_gc_object_set.inserts;
        miko_gc_object_rehash_puts = miko_gc_object_rehash_puts + miko_gc_object_set.rehash_puts;
    }
    /* An empty root set is not a slow collection, it is the destruction of the heap: with no
     * thread to scan, nothing is marked, and the sweep below frees every block including the
     * ones the program is holding. The collector's rule is that leaking is recoverable and
     * freeing a live object is not, so this state must never reach the sweep.
     *
     * Registering the running thread is the right fix whenever it is possible, and it is
     * almost always possible: the thread that triggered the collection is by definition
     * running, and its stack is where the roots are. That includes a program that never
     * called miko_set_args, which is how this was found - a C test that allocated strings
     * and collected them observed 48 of 64 as unreadable, and the cause was no registration,
     * not a broken scan. */
    int scanning_threads = 0;
    for (int i = 0; i < MIKO_GC_MAX_THREADS; i++) {
        if (miko_gc_threads[i].active) { scanning_threads = 1; break; }
    }
    if (!scanning_threads) {
        (void)miko_gc_thread_register();
        for (int i = 0; i < MIKO_GC_MAX_THREADS; i++) {
            if (miko_gc_threads[i].active) { scanning_threads = 1; break; }
        }
    }
    for (int i = 0; i < MIKO_GC_MAX_THREADS; i++) {
        if (!miko_gc_threads[i].active) continue;
        char* low = miko_gc_threads[i].stack_low;
        char* high = miko_gc_threads[i].stack_high;
        if (miko_gc_is_current(&miko_gc_threads[i])) {
            if (top < low) low = top;
            if (top > high) high = top;
        }
        miko_gc_mark_stack(low, high);
    }
    /* T105: the compiler-registered global root range(s) are scanned after the thread
     * stacks, with the same candidate walk. Without this loop a top-level `let` holding
     * a string is invisible and the block is freed under it. */
    for (int root_range = 0; root_range < miko_gc_root_range_count; root_range++) {
        miko_gc_mark_words((char*)miko_gc_root_range_base[root_range],
                           (char*)miko_gc_root_range_base[root_range] + miko_gc_root_range_bytes[root_range]);
    }

    /* End of mark: every root word has been looked up and everything reachable is marked. */
    {
        const unsigned long long at = miko_gc_now_us();
        const unsigned long long span = (at >= phase_start_us) ? (at - phase_start_us) : 0;
        miko_gc_mark_us = miko_gc_mark_us + span;
        if (span > miko_gc_mark_max_us) {
            miko_gc_mark_max_us = span;
        }
        phase_start_us = at;
    }

    /* Sweep: anything left unmarked is unreachable. */
/* T123 part 3: the sweep moved to compiler/miko_gc.miko. What is left here is the two
     * inputs it cannot read for itself - whether a set is missing keys, and whether any
     * stack was scanned - and the calls that decide the pause. The list walk, the unlink,
     * the counter moves and the release are gc_sweep. */
    const int sets_broken = miko_gc_set.incomplete || miko_gc_object_set.incomplete;
    const int no_roots = !scanning_threads;
    size_t live = (size_t)gc_sweep(sets_broken ? 1 : 0, no_roots ? 1 : 0);

    /* End of sweep. What follows - peak sampling, counters, the next threshold, resuming the
     * threads - is inside pause_total_us but outside all three phases, which is why the three
     * do not sum to it. */
    /* One share sample per collection, taken here because this is the boundary between one
     * allocation interval and the next. */
    miko_share_sample();
    {
        const unsigned long long at = miko_gc_now_us();
        const unsigned long long span = (at >= phase_start_us) ? (at - phase_start_us) : 0;
        miko_gc_sweep_us = miko_gc_sweep_us + span;
        if (span > miko_gc_sweep_max_us) {
            miko_gc_sweep_max_us = span;
        }
        phase_start_us = at;
    }

    miko_gc_live_bytes = live;
    /* peak_live_bytes is sampled here, after the sweep, so it describes what survived a
     * collection rather than how much garbage had piled up before one. Sampling it at
     * allocation time instead would make it a function of the collection threshold. */
    if ((unsigned long long)live > miko_gc_peak_live_bytes) {
        miko_gc_peak_live_bytes = (unsigned long long)live;
    }
    /* miko_gc_freed_blocks is moved by gc_sweep, one per block it releases, because that is
     * where the release happens. It used to be a local `freed` accumulated here and added
     * once at the end; keeping both would double the count. */
    miko_gc_runs = miko_gc_runs + 1;
    /* Grow the next threshold with the live set so a program holding a lot of
     * data does not collect constantly, and keep a floor so a tiny heap does not
     * thrash.
     *
     * This is T = max(8 MB, k * L) with k = 2, evaluated once per collection on the live set
     * the sweep just computed. The consequence that matters is that the scan work per
     * allocated byte is (L + next) / next = 1/k + 1 while next is 2*L, i.e. it stops
     * depending on L. It is NOT that a collection pause gets shorter: the pause is bounded
     * by the block count, which was already bounded. docs/PERF_FINDINGS.md F1 used to claim
     * the fixed 8 MB threshold made throughput collapse linearly with the live set; that was
     * a misreading, corrected there, and the correction is recorded rather than deleted.
     *
     * MIKO_GC_STRESS must be applied AFTER this, not before. It used to be set in
     * miko_gc_init only, where the line below promptly overwrote it: with the floor forced
     * to 0, `next = live * 2` still produced a non-zero threshold, so on any program with a
     * live set the knob degraded to "one collection per live-set cycle" instead of "one per
     * allocation". It read as working only because every workload exercising it had a live
     * set near zero, where live * 2 is 0 and the two behaviours coincide. Measured before
     * this fix on benchmarks/gc_churn.miko: n=20000 collected 15001 times, n=400000
     * collected 350001 times, where "every allocation" is n+1. After: 20001 and 400001.
     */
    size_t next = live * 2;
    if (miko_gc_stress) {
        /* The knob's whole meaning is threshold 0, so nothing may raise it - not the live
         * set, not the floor. Kept last for exactly that reason. */
        next = 0;
    }
    if (next < miko_gc_threshold) {
        next = miko_gc_threshold;
    }
    miko_gc_next_collect = next;
    const unsigned long long pause_end_us = miko_gc_now_us();
    const unsigned long long pause_us = (pause_end_us >= pause_start_us) ? (pause_end_us - pause_start_us) : 0;
    miko_gc_pause_total_us = miko_gc_pause_total_us + pause_us;
    if (pause_us > miko_gc_pause_max_us) {
        miko_gc_pause_max_us = pause_us;
    }
    miko_gc_resume_threads();
}

/* Registers a freshly allocated block and returns the string pointer. */
static char* miko_gc_track(char* raw, size_t capacity) {
    MikoGcBlock* block = (MikoGcBlock*)raw;
    block->marked = 0;
    block->bytes = sizeof(MikoGcBlock) + MIKO_HEADER_SIZE + capacity + 1;
    block->scan = NULL;
    block->next = miko_gc_head.next;
    block->prev = &miko_gc_head;
    miko_gc_head.next->prev = block;
    miko_gc_head.next = block;
    miko_gc_live_bytes = miko_gc_live_bytes + block->bytes;
    miko_gc_alloc_bytes = miko_gc_alloc_bytes + (unsigned long long)block->bytes;
    /* track is only for strings, which carry no pointers, so only the total moves here. */
    miko_gc_block_count = miko_gc_block_count + 1;
    char* text = raw + sizeof(MikoGcBlock) + MIKO_HEADER_SIZE;
    return text;
}

/* Called after every allocation: collects when the heap has grown enough. */
static void miko_gc_step(void) {
    if (miko_gc_disabled) {
        return;
    }
    if (!miko_gc_ready) {
        miko_gc_init();
        if (miko_gc_disabled) {
            return;
        }
    }
    if (miko_gc_live_bytes >= miko_gc_next_collect) {
        miko_gc_collect();
    }
}

/* Byte length of a managed string. O(1). */
long long miko_str_len(const char* text) {
    if (text == NULL) {
        return 0;
    }
    return (long long)((const MikoStringHeader*)text)[-1].length;
}

/* Allocate an uninitialised managed string with room for `length` bytes plus a
 * terminator. Returns the character pointer, not the header.
 *
 * `capacity` is how many bytes may ever be written without moving the buffer;
 * it is >= length. Asking for spare capacity is what makes miko_str_append cheap
 * for repeated building. */
static char* miko_str_alloc_cap(size_t length, size_t capacity) {
    if (capacity < length) {
        capacity = length;
    }
    miko_gc_step();
    /* malloc before; now a slab chunk. Still not zeroed, and it never was - the whole payload is
     * about to be written by the caller or by the copy that follows. That difference between this
     * path and miko_gc_alloc_object (which zeroes) is long-standing and worth knowing: a string's
     * bytes past its length are whatever was there before, while a container header is all zeros. */
    char* block = (char*)miko_slab_alloc(sizeof(MikoGcBlock) + MIKO_HEADER_SIZE + capacity + 1);
    if (!block) {
        fprintf(stderr, "out of memory allocating string of %zu bytes\n", length);
        exit(1);
    }
    char* text = miko_gc_track(block, capacity);
    MikoStringHeader* header = (MikoStringHeader*)(text - MIKO_HEADER_SIZE);
    header->length = length;
    header->capacity = capacity;
    text[length] = 0;
    return text;
}

/* Allocate with no spare room. */
char* miko_str_alloc(size_t length) {
    return miko_str_alloc_cap(length, length);
}

/* Pointer to where the header lives, for code that must rewrite length. */
static MikoStringHeader* miko_str_header(const char* text) {
    return ((MikoStringHeader*)text) - 1;
}

/* Copy a foreign C string (argv, a library result) into a managed string so it
 * satisfies the header invariant. */
static char* miko_str_adopt(const char* source) {
    if (source == NULL) {
        return miko_str_alloc(0);
    }
    size_t length = strlen(source);
    char* text = miko_str_alloc(length);
    memcpy(text, source, length);
    return text;
}

/* Test-facing wrapper: the harness needs a managed string from a C literal, since
 * only strings built here (or emitted with a header by the code generator) carry
 * one. */
char* miko_str_adopt_public(const char* source) {
    return miko_str_adopt(source);
}

/* Grow or shrink a managed string. Used by read_file, which reads an unknown
 * number of bytes before it knows the length. */
static char* miko_str_resize(char* text, size_t length) {
    MikoStringHeader* header = miko_str_header(text);
    if (length <= header->capacity) {
        /* The buffer already has room, so nothing moves. */
        header->length = length;
        text[length] = 0;
        return text;
    }
    /* This used to be realloc. It cannot be: the block comes from a slab now, and realloc on a
     * pointer the allocator did not return is undefined behaviour even when it appears to work. So
     * the move is explicit - allocate, copy, splice the new block into the place the old one
     * occupied in the collector's list, then release the old one.
     *
     * Two details that are easy to get wrong and are the reason this is spelled out:
     *
     *  - The list has to be spliced, not appended. Neighbours point at the old block; if the new one
     *    simply went to the head, the old block would stay linked and be walked, marked and freed
     *    after its chunk had been reused. The old code relied on realloc keeping the same address
     *    often enough, and its own comment admits the moved case left a stale pointer behind.
     *
     *  - The old chunk must not be reusable yet. Its address is still in the collector's lookup,
     *    which is rebuilt only at the start of a collection, so a stale entry would point into
     *    whatever block took the chunk next. miko_slab_release parks it on the pending list until
     *    the next collection clears the lookup; see the invariant above the slab section. */
    MikoGcBlock* old_block = (MikoGcBlock*)(text - MIKO_HEADER_SIZE - sizeof(MikoGcBlock));
    const size_t total = sizeof(MikoGcBlock) + MIKO_HEADER_SIZE + length + 1;
    miko_gc_step();
    MikoGcBlock* fresh = miko_slab_alloc(total);
    if (!fresh) {
        fprintf(stderr, "out of memory growing string to %zu bytes\n", length);
        exit(1);
    }
    /* Header and the byte that has to be written are the only parts that must survive; capacity is
     * rewritten below. length + 1 covers the text and its terminator. */
    memcpy((char*)fresh + sizeof(MikoGcBlock), (char*)old_block + sizeof(MikoGcBlock),
           MIKO_HEADER_SIZE + length + 1);
    fresh->bytes = total;
    fresh->marked = old_block->marked;
    fresh->scan = NULL;
    fresh->prev = old_block->prev;
    fresh->next = old_block->next;
    old_block->prev->next = fresh;
    old_block->next->prev = fresh;

    miko_gc_live_bytes = miko_gc_live_bytes - old_block->bytes + total;
    miko_gc_alloc_bytes = miko_gc_alloc_bytes + (unsigned long long)total;
    miko_gc_free_bytes = miko_gc_free_bytes + (unsigned long long)old_block->bytes;
    /* One block went in and one came out, so the block counts do not move. */
    miko_slab_release(old_block);

    char* newtext = (char*)fresh + sizeof(MikoGcBlock) + MIKO_HEADER_SIZE;
    MikoStringHeader* grownHeader = (MikoStringHeader*)(newtext - MIKO_HEADER_SIZE);
    grownHeader->length = length;
    grownHeader->capacity = length;
    newtext[length] = 0;
    return newtext;
}

/* Append `src` to `dst` and return the string to use afterwards.
 *
 * Ownership: this takes over `dst`. The buffer may be reused in place, so any
 * *other* variable still pointing at the old value would observe the change.
 * The intended shape is `s = miko_str_append(s, piece);` - the old value is
 * discarded by the caller. A string literal has capacity == length, so it can
 * never be written into; appending to a literal always copies.
 *
 * Why this exists: `s = s + piece` in a loop is O(n^2), because every step
 * rebuilds the whole string. Building the compiler's own output that way cost
 * 70 seconds on a 94 KB input. Growth doubles the capacity, so a long run of
 * appends is amortised O(1) per byte. */
char* miko_str_append(char* dst, const char* src) {
    size_t dstLen = (size_t)miko_str_len(dst);
    size_t srcLen = (size_t)miko_str_len(src);
    if (srcLen == 0) {
        return dst;
    }
    size_t needed = dstLen + srcLen;
    MikoStringHeader* header = dst != NULL ? miko_str_header(dst) : NULL;
    if (header != NULL && needed <= header->capacity) {
        memcpy(dst + dstLen, src, srcLen);
        header->length = needed;
        dst[needed] = 0;
        return dst;
    }
    size_t capacity = header != NULL && header->capacity > needed ? header->capacity : needed;
    /* Double, so repeated appends do not reallocate every time. */
    if (capacity < needed * 2) {
        capacity = needed * 2;
    }
    char* grown = miko_str_alloc_cap(needed, capacity);
    if (dstLen > 0) {
        memcpy(grown, dst, dstLen);
    }
    memcpy(grown + dstLen, src, srcLen);
    grown[needed] = 0;
    return grown;
}

static char** miko_argv_storage = 0;

// Milliseconds from an arbitrary fixed origin, monotonic per process.
//
// Programs use this as a cheap entropy source (seeding a PRNG) and to measure
// elapsed time. Wall-clock time is deliberately avoided: it jumps whenever the
// system clock is adjusted, which corrupts both uses.
long long miko_mono_ms(void) {
#ifdef _WIN32
    static LARGE_INTEGER freq;
    static int started = 0;
    LARGE_INTEGER now;
    if (!started) {
        QueryPerformanceFrequency(&freq);
        started = 1;
    }
    if (freq.QuadPart <= 0) {
        return 0;
    }
    QueryPerformanceCounter(&now);
    return (long long)((now.QuadPart / freq.QuadPart) * 1000
                       + ((now.QuadPart % freq.QuadPart) * 1000) / freq.QuadPart);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + (long long)(ts.tv_nsec / 1000000);
#endif
}

void miko_set_args(int argc, char** argv) {
    miko_argc_storage = argc;
    miko_argv_storage = argv;
    /* The first call a generated main makes, so the collector learns the stack
     * bounds before any user code allocates. */
    miko_gc_init();
    miko_gc_thread_register();
    miko_gc_install_report();
}

/* Explicit collection, and the counters the tests read. */
void miko_gc_collect_now(void) {
    if (miko_gc_disabled == 2) {
        return;
    }
    miko_gc_collect();
}

void miko_gc_debug_report(void) {
    fprintf(stderr, "[gc] ready=%d disabled=%d low=%p high=%p span=%lldKB live=%lld next=%lld runs=%lld\n",
            miko_gc_ready, miko_gc_disabled,
            (void*)miko_gc_stack_low, (void*)miko_gc_stack_high,
            (long long)((miko_gc_stack_high && miko_gc_stack_low)
                ? (miko_gc_stack_high - miko_gc_stack_low) / 1024 : 0),
            (long long)miko_gc_live_bytes, (long long)miko_gc_next_collect,
            miko_gc_runs);
}

long long miko_gc_run_count(void) {
    return miko_gc_runs;
}

long long miko_gc_freed_count(void) {
    return miko_gc_freed_blocks;
}

long long miko_gc_live_longs(void) {
    return (long long)miko_gc_live_bytes;
}

void miko_gc_stats(MikoGcStats* out) {
    if (out == NULL) {
        return;
    }
    /* Read without stopping the world: the fields are each a single word written by the
     * allocating thread, and a single-threaded reader sees a consistent set. A concurrent
     * reader may straddle an allocation, which is why the identity is documented as exact
     * only for a single-threaded program. */
    out->alloc_bytes = miko_gc_alloc_bytes;
    out->free_bytes = miko_gc_free_bytes;
    out->live_bytes = (unsigned long long)miko_gc_live_bytes;
    out->peak_live_bytes = miko_gc_peak_live_bytes;
    out->collections = (unsigned long long)miko_gc_runs;
    out->pause_total_us = miko_gc_pause_total_us;
    out->pause_max_us = miko_gc_pause_max_us;
    out->degrades = miko_gc_degrades;
    out->degrades_no_roots = miko_gc_degrades_no_roots;
    out->setbuild_us = miko_gc_setbuild_us;
    out->mark_us = miko_gc_mark_us;
    out->sweep_us = miko_gc_sweep_us;
    out->setbuild_max_us = miko_gc_setbuild_max_us;
    out->mark_max_us = miko_gc_mark_max_us;
    out->sweep_max_us = miko_gc_sweep_max_us;
    out->set_inserts = miko_gc_set_inserts;
    out->set_rehash_puts = miko_gc_set_rehash_puts;
    out->object_inserts = miko_gc_object_inserts;
    out->object_rehash_puts = miko_gc_object_rehash_puts;
}

/* The counter vocabulary, as one table rather than a chain of strcmp.
 *
 * The miko source asks for "alloc_bytes" and must get the field alloc_bytes, so the name list
 * and the struct fields are the same vocabulary - and a hand-written list next to a struct is
 * the pair most likely to drift: add a field, forget a line, and gc_stat silently reports
 * "unknown counter" for something the collector is measuring. The offset table makes the two
 * mechanically tied, and the assertion below makes forgetting fail the build instead of the
 * lookup.
 *
 * offsetof needs <stddef.h>; every field is unsigned long long, so the struct has no padding
 * and sizeof is a reliable field count here. */
typedef struct MikoGcStatField {
    const char* name;
    size_t offset;
} MikoGcStatField;

static const MikoGcStatField miko_gc_stat_fields[] = {
    { "alloc_bytes",       offsetof(MikoGcStats, alloc_bytes) },
    { "free_bytes",        offsetof(MikoGcStats, free_bytes) },
    { "live_bytes",        offsetof(MikoGcStats, live_bytes) },
    { "peak_live_bytes",   offsetof(MikoGcStats, peak_live_bytes) },
    { "collections",       offsetof(MikoGcStats, collections) },
    { "pause_total_us",    offsetof(MikoGcStats, pause_total_us) },
    { "pause_max_us",      offsetof(MikoGcStats, pause_max_us) },
    { "degrades",          offsetof(MikoGcStats, degrades) },
    { "degrades_no_roots", offsetof(MikoGcStats, degrades_no_roots) },
    { "setbuild_us",       offsetof(MikoGcStats, setbuild_us) },
    { "mark_us",           offsetof(MikoGcStats, mark_us) },
    { "sweep_us",          offsetof(MikoGcStats, sweep_us) },
    { "setbuild_max_us",   offsetof(MikoGcStats, setbuild_max_us) },
    { "mark_max_us",       offsetof(MikoGcStats, mark_max_us) },
    { "sweep_max_us",      offsetof(MikoGcStats, sweep_max_us) },
    { "set_inserts",       offsetof(MikoGcStats, set_inserts) },
    { "set_rehash_puts",   offsetof(MikoGcStats, set_rehash_puts) },
    { "object_inserts",    offsetof(MikoGcStats, object_inserts) },
    { "object_rehash_puts", offsetof(MikoGcStats, object_rehash_puts) },
};

/* Add a counter to MikoGcStats without adding it here and this fails to compile, with the
 * reason attached. The alternative - a test that lists the names - only catches the drift if
 * whoever added the field also remembered to update the test. */
_Static_assert(sizeof(MikoGcStats) == sizeof(unsigned long long) *
                   (sizeof(miko_gc_stat_fields) / sizeof(miko_gc_stat_fields[0])),
               "MikoGcStats has a field missing from miko_gc_stat_fields: add the name so "
               "gc_stat() can read it");

int miko_gc_stat_by_name(const char* name, long long* out_value) {
    if (name == NULL || out_value == NULL) {
        return 0;
    }
    MikoGcStats stats;
    miko_gc_stats(&stats);
    const size_t count = sizeof(miko_gc_stat_fields) / sizeof(miko_gc_stat_fields[0]);
    for (size_t i = 0; i < count; i++) {
        if (strcmp(name, miko_gc_stat_fields[i].name) != 0) continue;
        unsigned long long value = 0;
        memcpy(&value, (const char*)&stats + miko_gc_stat_fields[i].offset, sizeof(value));
        *out_value = (long long)value;
        return 1;
    }
    return 0;
}

/* What generated code calls for gc_stat("..."). An unknown name is a diagnostic and a
 * non-zero exit, not a zero: a zero would be a measurement-shaped answer to a question
 * that was never understood, which is the silent wrong value rule from T4b applied to
 * observability. */
long long miko_gc_stat(const char* name) {
    long long value = 0;
    if (!miko_gc_stat_by_name(name, &value)) {
        char message[192];
        snprintf(message, sizeof(message), "gc_stat: unknown counter '%s'", name != NULL ? name : "");
        miko_runtime_fail(NULL, message, NULL);
    }
    return value;
}

long long miko_arg_count(void) {
    if (miko_argc_storage <= 1) {
        return 0;
    }
    return (long long)(miko_argc_storage - 1);
}

char* miko_arg_at(long long index) {
    if (index < 0 || index >= miko_arg_count()) {
        fprintf(stderr, "arg_at index out of range\n");
        exit(1);
    }
    /* argv entries come from the OS with no header, so copy them into a managed
     * string; len(arg_at(0)) has to work like len on any other string. */
    return miko_str_adopt(miko_argv_storage[index + 1]);
}

void miko_print_i64(long long value) {
    printf("%lld\n", value);
}

void miko_print_bool(int value) {
    printf("%s\n", value ? "true" : "false");
}

void miko_print_str(const char* value) {
    printf("%s\n", value);
}

void miko_print_char(int value) {
    printf("%c\n", value);
}

// Diagnostics. The IR backend declares these so it can report a construct it
// cannot lower and then exit, instead of emitting IR that assembles but
// computes the wrong thing. stderr, one line each, matching print's shape.
void miko_eprint_str(const char* value) {
    fprintf(stderr, "%s\n", value);
}

void miko_eprint_i64(long long value) {
    fprintf(stderr, "%lld\n", value);
}

// Run a shell command and return its exit status. The self-hosted compiler uses
// this to invoke clang on the IR it just emitted, so compiling a program
// produces an executable instead of stopping at an intermediate .ll.
int miko_run_command(const char* command) {
    return system(command);
}

/* Explicit file handles for standard-library code that needs a resource to
 * outlive one call. A closed handle remains allocated until destroy, so close is
 * safe to call from both normal and error cleanup paths. */
struct MikoFile {
    FILE* stream;
    int open;
#ifdef _WIN32
    CRITICAL_SECTION lock;
#else
    pthread_mutex_t lock;
#endif
};

static void miko_file_lock(MikoFile* file) {
#ifdef _WIN32
    EnterCriticalSection(&file->lock);
#else
    pthread_mutex_lock(&file->lock);
#endif
}

static void miko_file_unlock(MikoFile* file) {
#ifdef _WIN32
    LeaveCriticalSection(&file->lock);
#else
    pthread_mutex_unlock(&file->lock);
#endif
}

static void miko_file_destroy_lock(MikoFile* file) {
#ifdef _WIN32
    DeleteCriticalSection(&file->lock);
#else
    pthread_mutex_destroy(&file->lock);
#endif
}

static int miko_file_is_open_unlocked(const MikoFile* file) {
    return file != NULL && file->open && file->stream != NULL;
}

MikoFile* miko_file_open(const char* path, const char* mode) {
    MikoFile* file = (MikoFile*)calloc(1, sizeof(MikoFile));
    if (file == NULL) {
        return NULL;
    }
#ifdef _WIN32
    InitializeCriticalSection(&file->lock);
#else
    if (pthread_mutex_init(&file->lock, NULL) != 0) {
        free(file);
        return NULL;
    }
#endif
    file->stream = fopen(path, mode);
    if (file->stream == NULL) {
        miko_file_destroy_lock(file);
        free(file);
        return NULL;
    }
    file->open = 1;
    return file;
}

int miko_file_is_open(const MikoFile* file) {
    if (file == NULL) {
        return 0;
    }
    miko_file_lock((MikoFile*)file);
    int open = miko_file_is_open_unlocked(file);
    miko_file_unlock((MikoFile*)file);
    return open;
}

size_t miko_file_read(MikoFile* file, void* buffer, size_t bytes) {
    if (file == NULL) {
        return 0;
    }
    miko_file_lock(file);
    size_t result = miko_file_is_open_unlocked(file) ? fread(buffer, 1, bytes, file->stream) : 0;
    miko_file_unlock(file);
    return result;
}

size_t miko_file_write(MikoFile* file, const void* buffer, size_t bytes) {
    if (file == NULL) {
        return 0;
    }
    miko_file_lock(file);
    size_t result = miko_file_is_open_unlocked(file) ? fwrite(buffer, 1, bytes, file->stream) : 0;
    miko_file_unlock(file);
    return result;
}

int miko_file_write_all(MikoFile* file, const void* buffer, size_t bytes) {
    if (file == NULL) {
        return 0;
    }
    miko_file_lock(file);
    if (!miko_file_is_open_unlocked(file)) {
        miko_file_unlock(file);
        return 0;
    }
    const unsigned char* data = (const unsigned char*)buffer;
    size_t written = 0;
    while (written < bytes) {
        size_t count = fwrite(data + written, 1, bytes - written, file->stream);
        if (count == 0) {
            miko_file_unlock(file);
            return 0;
        }
        written += count;
    }
    miko_file_unlock(file);
    return 1;
}

int miko_file_close(MikoFile* file) {
    if (file == NULL) {
        return 0;
    }
    miko_file_lock(file);
    if (!miko_file_is_open_unlocked(file)) {
        miko_file_unlock(file);
        return 0;
    }
    int result = fclose(file->stream) == 0 ? 1 : 0;
    file->stream = NULL;
    file->open = 0;
    miko_file_unlock(file);
    return result;
}

void miko_file_destroy(MikoFile* file) {
    if (file == NULL) {
        return;
    }
    miko_file_close(file);
    miko_file_destroy_lock(file);
    free(file);
}

/* ---------------------------------------------------------------------------
 * Handles are opaque tokens over a slot table, not pointers.
 *
 * A handle used to be the pointer itself: miko_file_open_handle returned
 * (long long)(intptr_t)file and every other entry cast it straight back, so after
 * destroy the i64 was a dangling pointer and every operation was undefined. The
 * reason it cannot simply be validated is ABA, measured on this runtime: opening,
 * destroying and reopening returned the same i64 (1993902950560) for two different
 * files. A stale handle is therefore byte-identical to a live one, and no "keep a
 * set of freed pointers" check can tell them apart.
 *
 * A token carries a slot index plus a generation. The generation is what a
 * destroyed handle loses, which makes "destroyed" distinguishable from "never
 * allocated" - the interpreter could not do that either, because it erased the map
 * entry and both conditions became the same lookup miss.
 *
 * Token layout (64 bits; the i64 signature at the ABI is unchanged):
 *
 *   63              16 15                 0
 *  +------------------+--------------------+
 *  |   generation     |     slot index     |
 *  |     48 bits      |      16 bits       |
 *  +------------------+--------------------+
 *
 * Token 0 means "no handle", which is what a failed open returns and what miko
 * source sees as a null handle. Generations start at 1, so gen == 0 unambiguously
 * means "never allocated" and can never collide with token 0.
 *
 * Slot states, from three fields (see the note on `retired` below):
 *
 *   file == NULL && gen == 0      never allocated      -> "never allocated"
 *   file != NULL && !retired      live                 -> serve normally
 *   file != NULL &&  retired      retiring             -> wait, then tear down
 *   file == NULL && gen > 0       tombstone, reusable  -> "used after destroy"
 *
 * About `retired`: the generation alone decides liveness at resolve time, because
 * the token is in hand and can be compared. At release time the token is gone -
 * release only has the slot - so a compare is impossible and a live slot cannot be
 * told from a destroyed one that still owes a teardown. That is the one fact a
 * second field has to carry; it is a bit, and it fits the slot at no extra cost.
 * ------------------------------------------------------------------------- */

#define MIKO_FILE_INDEX_BITS 16
#define MIKO_FILE_GEN_BITS 48
#define MIKO_FILE_MAX_OPEN 4096u
#define MIKO_FILE_MAX_GEN ((1ULL << MIKO_FILE_GEN_BITS) - 1ULL)
#define MIKO_FILE_NO_TOKEN 0LL

/* Each assertion is here because a specific edit must fail it. An assertion that
 * cannot fail is worse than none: it looks like a guard while guarding nothing. */
/* Fails if MAX_OPEN stops being a power of two (say 100000): allocation relies on
 * the table covering the index space in whole blocks. */
_Static_assert((MIKO_FILE_MAX_OPEN & (MIKO_FILE_MAX_OPEN - 1u)) == 0,
               "MAX_OPEN must be a power of two");
/* Fails if MAX_OPEN is raised past 1 << INDEX_BITS: an index would no longer fit
 * the token's index field. */
_Static_assert(MIKO_FILE_MAX_OPEN <= (1ULL << MIKO_FILE_INDEX_BITS),
               "MAX_OPEN must fit the index field");
/* Fails if MAX_OPEN is raised to 1 << INDEX_BITS itself. Then every 16-bit index
 * is below MAX_OPEN, index out of range becomes unreachable, and the "out of
 * range" diagnostic silently turns into dead code. */
_Static_assert(MIKO_FILE_MAX_OPEN < (1ULL << MIKO_FILE_INDEX_BITS),
               "index field must exceed MAX_OPEN so out-of-range stays reachable");
/* Fails if either width is changed without the other: 18+48 leaves token bits
 * unused, 16+50 shifts a generation bit out of the i64. */
_Static_assert(MIKO_FILE_INDEX_BITS + MIKO_FILE_GEN_BITS == 64,
               "token must fill exactly 64 bits");

struct MikoFileSlot {
    MikoFile* file;          /* live or retiring; NULL once torn down */
    unsigned long long gen;  /* 0 = never allocated; advanced by every retire */
    unsigned refs;           /* operations currently holding this slot */
    unsigned retired;        /* logical destroy happened; teardown may be pending */
};

/* Fails if a field is added to the slot: the table is sized on 24 bytes per slot
 * (4096 * 24 = 96 KB), and a wider slot changes that footprint silently. */
_Static_assert(sizeof(struct MikoFileSlot) == 24, "slot must stay 24 bytes");

static struct MikoFileSlot miko_file_slots[MIKO_FILE_MAX_OPEN];

#ifdef _WIN32
static INIT_ONCE miko_file_table_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION miko_file_table_lock;

static BOOL CALLBACK miko_file_table_init(PINIT_ONCE once, PVOID param, PVOID* context) {
    (void)once;
    (void)param;
    (void)context;
    InitializeCriticalSection(&miko_file_table_lock);
    return TRUE;
}

static void miko_file_table_acquire(void) {
    InitOnceExecuteOnce(&miko_file_table_once, miko_file_table_init, NULL, NULL);
    EnterCriticalSection(&miko_file_table_lock);
}

static void miko_file_table_release(void) {
    LeaveCriticalSection(&miko_file_table_lock);
}
#else
static pthread_mutex_t miko_file_table_lock = PTHREAD_MUTEX_INITIALIZER;

static void miko_file_table_acquire(void) {
    pthread_mutex_lock(&miko_file_table_lock);
}

static void miko_file_table_release(void) {
    pthread_mutex_unlock(&miko_file_table_lock);
}
#endif

static long long miko_file_token(unsigned index, unsigned long long gen) {
    return (long long)((gen << MIKO_FILE_INDEX_BITS) | (unsigned long long)index);
}

static unsigned miko_file_token_index(long long token) {
    return (unsigned)((unsigned long long)token & ((1ULL << MIKO_FILE_INDEX_BITS) - 1ULL));
}

static unsigned long long miko_file_token_gen(long long token) {
    return (unsigned long long)token >> MIKO_FILE_INDEX_BITS;
}

/* The message carries the operation, the token in hex and a fixed reason phrase.
 * It has no source location: `where` is the DWARF path and it is not wired yet, so
 * passing NULL is the honest value rather than a placeholder that never fills in.
 * The prefix "error: " is fixed and the line never contains a newline, so a later
 * pass can append " --> file:line:col" without breaking line-oriented readers. */
static void miko_file_handle_fail(const char* op, long long token, const char* reason) {
    char message[192];
    snprintf(message, sizeof(message), "%s: file handle 0x%llx %s", op, (unsigned long long)token, reason);
    miko_runtime_fail(NULL, message, NULL);
}

/* Pull the pointer for a teardown out of a slot and release the table lock before
 * touching the file. fclose must never run while the table lock is held: the lock
 * order is table-then-file everywhere, and calling a file operation under the table
 * lock would invert it and deadlock against a reader holding the file lock. */
static MikoFile* miko_file_detach_locked(struct MikoFileSlot* slot) {
    MikoFile* file = slot->file;
    slot->file = NULL;
    return file;
}

static void miko_file_teardown(MikoFile* file) {
    if (file == NULL) {
        return;
    }
    miko_file_close(file);
    miko_file_destroy_lock(file);
    free(file);
}

/* Resolve a token for one operation.
 *
 * Returns 1 and fills both outputs when the handle is live; the caller must call
 * miko_file_release on the slot when it is done. Returns 0 for the two states that
 * are not errors - token 0 ("no handle") and a live-but-closed file - leaving
 * *file NULL so the caller returns its own silent sentinel. A destroyed or
 * impossible token reports a diagnostic and does not return.
 *
 * The three rejections happen before any dereference and any file lock, so a
 * destroyed handle never touches freed memory. */
static int miko_file_resolve(long long token, const char* op,
                             struct MikoFileSlot** out_slot, MikoFile** out_file) {
    *out_slot = NULL;
    *out_file = NULL;
    if (token == MIKO_FILE_NO_TOKEN) {
        return 0;
    }
    unsigned index = miko_file_token_index(token);
    if (index >= MIKO_FILE_MAX_OPEN) {
        miko_file_handle_fail(op, token, "out of range");
    }
    miko_file_table_acquire();
    struct MikoFileSlot* slot = &miko_file_slots[index];
    if (slot->gen == 0) {
        miko_file_table_release();
        miko_file_handle_fail(op, token, "never allocated");
    }
    if (slot->gen != miko_file_token_gen(token)) {
        miko_file_table_release();
        miko_file_handle_fail(op, token, "used after destroy");
    }
    if (slot->file == NULL) {
        /* gen matched but the slot is empty. Unreachable while retire() is the only
         * writer of gen, since no token is minted for an advanced generation; kept
         * as a rejection so that a future bug here cannot become a NULL deref. */
        miko_file_table_release();
        miko_file_handle_fail(op, token, "used after destroy");
    }
    slot->refs += 1;
    *out_slot = slot;
    *out_file = slot->file;
    miko_file_table_release();
    return 1;
}

/* Drop one reference. The last one out performs the full teardown: close, destroy
 * the lock, free. Deferring only the free would leave a reader free to lock a
 * destroyed CRITICAL_SECTION, and close would already have closed the FILE it was
 * reading - so all three steps wait, not just the free. */
static void miko_file_release(struct MikoFileSlot* slot) {
    MikoFile* teardown = NULL;
    if (slot == NULL) {
        return;
    }
    miko_file_table_acquire();
    if (slot->refs > 0) {
        slot->refs -= 1;
    }
    if (slot->refs == 0 && slot->retired && slot->file != NULL) {
        teardown = miko_file_detach_locked(slot);
    }
    miko_file_table_release();
    miko_file_teardown(teardown);
}

/* Logical destroy: invalidate the token now, tear the resources down now if nobody
 * is using them and at the last release otherwise. */
static void miko_file_retire(long long token, const char* op) {
    MikoFile* teardown = NULL;
    if (token == MIKO_FILE_NO_TOKEN) {
        return;
    }
    unsigned index = miko_file_token_index(token);
    if (index >= MIKO_FILE_MAX_OPEN) {
        miko_file_handle_fail(op, token, "out of range");
    }
    miko_file_table_acquire();
    struct MikoFileSlot* slot = &miko_file_slots[index];
    if (slot->gen == 0) {
        miko_file_table_release();
        miko_file_handle_fail(op, token, "never allocated");
    }
    if (slot->gen != miko_file_token_gen(token)) {
        miko_file_table_release();
        miko_file_handle_fail(op, token, "used after destroy");
    }
    /* Advance the generation so this token and every older one stop matching. The
     * saturated value is left alone: allocation skips it, so a slot whose
     * generation is exhausted is never handed out again and no token can come back
     * to life. Refusing to allocate is visible and recoverable; reviving a stale
     * token is silent and not. */
    if (slot->gen < MIKO_FILE_MAX_GEN) {
        slot->gen += 1;
    }
    slot->retired = 1;
    if (slot->refs == 0) {
        teardown = miko_file_detach_locked(slot);
    }
    miko_file_table_release();
    miko_file_teardown(teardown);
}

/* Claim a free slot for a freshly opened file. Tombstones are reusable: a long
 * running program that opens and destroys far more than MAX_OPEN files must keep
 * working, so allocation looks for file == NULL rather than tracking a count. */
static int miko_file_allocate(MikoFile* file, long long* out_token) {
    *out_token = MIKO_FILE_NO_TOKEN;
    if (file == NULL) {
        return 0;
    }
    miko_file_table_acquire();
    for (unsigned i = 0; i < MIKO_FILE_MAX_OPEN; ++i) {
        struct MikoFileSlot* slot = &miko_file_slots[i];
        if (slot->file != NULL) {
            continue;
        }
        if (slot->gen >= MIKO_FILE_MAX_GEN) {
            continue;
        }
        if (slot->gen == 0) {
            slot->gen = 1;
        }
        slot->file = file;
        slot->refs = 0;
        slot->retired = 0;
        *out_token = miko_file_token(i, slot->gen);
        miko_file_table_release();
        return 1;
    }
    miko_file_table_release();
    return 0;
}

long long miko_file_open_handle(const char* path, const char* mode) {
    /* A managed string's explicit length must not be collapsed to its C-string
     * prefix before opening a host path. An embedded NUL is unrepresentable in
     * the platform file API, so reject the whole path as an ordinary open miss. */
    if (path != NULL) {
        size_t path_length = (size_t)miko_str_len(path);
        if (memchr(path, '\0', path_length) != NULL) {
            return MIKO_FILE_NO_TOKEN;
        }
    }
    MikoFile* file = miko_file_open(path, mode);
    long long token = MIKO_FILE_NO_TOKEN;
    if (!miko_file_allocate(file, &token)) {
        /* No slot, or open failed. Either way the caller sees a null handle, which
         * is the same answer a failed open has always given. */
        miko_file_teardown(file);
        return MIKO_FILE_NO_TOKEN;
    }
    return token;
}

char* miko_file_read_handle(long long handle) {
    struct MikoFileSlot* slot = NULL;
    MikoFile* file = NULL;
    char* result = NULL;
    if (!miko_file_resolve(handle, "file_read", &slot, &file)) {
        return miko_str_alloc(0);
    }
    miko_file_lock(file);
    if (!miko_file_is_open_unlocked(file)) {
        result = miko_str_alloc(0);
        goto cleanup;
    }
    long start = ftell(file->stream);
    if (start < 0 || fseek(file->stream, 0, SEEK_END) != 0) {
        result = miko_str_alloc(0);
        goto cleanup;
    }
    long end = ftell(file->stream);
    if (end < start || fseek(file->stream, start, SEEK_SET) != 0) {
        result = miko_str_alloc(0);
        goto cleanup;
    }
    {
        size_t length = (size_t)(end - start);
        result = miko_str_alloc(length);
        size_t read = fread(result, 1, length, file->stream);
        if (read != length) {
            result = miko_str_resize(result, read);
        }
    }
cleanup:
    miko_file_unlock(file);
    miko_file_release(slot);
    return result;
}

int miko_file_write_handle(long long handle, const char* content) {
    struct MikoFileSlot* slot = NULL;
    MikoFile* file = NULL;
    int result = 0;
    if (!miko_file_resolve(handle, "file_write", &slot, &file)) {
        return 0;
    }
    result = miko_file_write_all(file, content, (size_t)miko_str_len(content));
    miko_file_release(slot);
    return result;
}

int miko_file_close_handle(long long handle) {
    struct MikoFileSlot* slot = NULL;
    MikoFile* file = NULL;
    int result = 0;
    if (!miko_file_resolve(handle, "file_close", &slot, &file)) {
        return 0;
    }
    /* Closing keeps the handle valid: is_open goes false, close is idempotent, and
     * a second close reports false rather than failing. That is the documented
     * contract at the header and the behaviour tests/diff/20_file_handle asserts. */
    result = miko_file_close(file);
    miko_file_release(slot);
    return result;
}

int miko_file_is_open_handle(long long handle) {
    struct MikoFileSlot* slot = NULL;
    MikoFile* file = NULL;
    int result = 0;
    if (!miko_file_resolve(handle, "file_is_open", &slot, &file)) {
        return 0;
    }
    result = miko_file_is_open(file);
    miko_file_release(slot);
    return result;
}

void miko_file_destroy_handle(long long handle) {
    miko_file_retire(handle, "file_destroy");
}

// 1 when the path can be opened for reading, 0 otherwise.
char* miko_str_concat(const char* a, const char* b) {
    size_t na = (size_t)miko_str_len(a);
    size_t nb = (size_t)miko_str_len(b);
    char* out = miko_str_alloc(na + nb);
    memcpy(out, a, na);
    memcpy(out + na, b, nb);
    return out;
}

// FFI surface for compiler/miko_runtime.miko (T95). Miko owns the bounds
// check and the control flow; C owns only the byte fetch and the formatted
// fatal message, which need pointer dereference and printf.
int miko_char_at_byte(const char* text, long long index) {
    return (int)(unsigned char)text[index];
}

void miko_char_at_fail(const char* text, long long index, long long length) {
    fprintf(stderr, "char_at index out of range: index=%lld length=%lld text=[%.40s]\n", index, length, text);
    exit(1);
}

char* miko_substring(const char* text, long long start, long long length) {
    size_t n = (size_t)miko_str_len(text);
    if (start < 0 || length < 0 || (size_t)start > n) {
        fprintf(stderr, "substring range out of bounds\n");
        exit(1);
    }
    if ((size_t)length > n - (size_t)start) {
        length = (long long)(n - (size_t)start);
    }
    char* out = miko_str_alloc((size_t)length);
    memcpy(out, text + start, (size_t)length);
    return out;
}

void miko_read_file_fail(const char* path) {
    fprintf(stderr, "failed to open file '%s'\n", path != NULL ? path : "");
    exit(1);
}

// Create every missing directory in the parent path of `path`.
//
// The interpreter already does this for write_file, so a program that writes
// out/p.ll works whether or not out/ exists. The compiled path has to behave the
// same way, otherwise `miko prog.miko out\p` fails on a fresh checkout purely
// because the output directory has not been made yet.
void miko_make_parent_dirs(const char* path) {
    size_t n = strlen(path);
    if (n == 0 || n >= 4000) {
        return;
    }
    char buf[4000];
    memcpy(buf, path, n + 1);

    size_t last = 0;
    int found = 0;
    for (size_t i = 0; i < n; i++) {
        if (buf[i] == '/' || buf[i] == '\\') {
            last = i;
            found = 1;
        }
    }
    if (!found) {
        return;
    }
    // A separator at index 0 is a root, and at index 2 after "C:" is a drive
    // root; neither is something to create.
    for (size_t i = 1; i < last; i++) {
        if (buf[i] == '/' || buf[i] == '\\') {
            char saved = buf[i];
            buf[i] = '\0';
            miko_mkdir(buf);
            buf[i] = saved;
        }
    }
    char saved = buf[last];
    buf[last] = '\0';
    miko_mkdir(buf);
    buf[last] = saved;
}

// FFI surface for compiler/miko_runtime.miko (T95): the fatal path needs printf.
void miko_write_file_fail(const char* path) {
    fprintf(stderr, "failed to open file '%s' for writing\n", path);
    exit(1);
}

char* miko_input(void) {
    /* fgets needs a raw buffer, but what comes back to the program has to be a
     * managed string: the old static buffer had no header, and every line read
     * overwrote the previous one. */
    static char buf[4096];
    if (!fgets(buf, sizeof buf, stdin)) {
        return miko_str_alloc(0);
    }
    size_t n = strlen(buf);
    if (n > 0 && buf[n-1] == 10) { n = n - 1; }
    if (n > 0 && buf[n-1] == 13) { n = n - 1; }
    buf[n] = 0;
    return miko_str_adopt(buf);
}

/* ---- value formatting, parsing and PRNG -----------------------------------
 *
 * These back the to_string_* / str_* / clock_ms / seed_i64 / rand_i64 builtins.
 * The three engines must agree, so the PRNG is SplitMix64 with exactly the same
 * constants as src/runtime/Interpreter.cpp and NativeCompiler::emitRand, and
 * failures report through the same "runtime error: <message>" wording the
 * generated IR uses for its own checks.
 */

/* Stays in C (T95b): it makes exactly one allocation of 56 + len + 1 bytes, and
 * 39_gc_counters / 270_t105_global_string_across_gc pin that. Miko's incremental
 * string building measured 546 bytes instead of 62. See miko_runtime.miko. */
void miko_str_set_byte(char* text, long long index, long long value) {
    long long length = miko_str_len(text);
    if (text == NULL || index < 0 || index >= length || value < 0 || value > 255) {
        miko_runtime_fail(NULL, "managed string byte write out of range", NULL);
    }
    text[index] = (char)(unsigned char)value;
}

void miko_str_set_byte_i32(char* text, long long index, int value) {
    miko_str_set_byte(text, index, value);
}

/* A code point is not a byte. to_string_char above is deliberately a byte
 * constructor; this one is the UTF-8 encoder, and it owns the three refusals so
 * no caller has to copy them:
 *
 *   value < 0        not a code point at all
 *   surrogate        in range, but reserved and not encodable in UTF-8
 *   value > 0x10FFFF outside Unicode
 *
 * They are separate branches with separate messages. Collapsing surrogate into
 * "out of range" would say a false thing about a value that is in range, and
 * collapsing negative into the same message would lose the reason it is not a
 * code point. 0xFFFF is not a surrogate and is accepted.
 *
 * T95d: moved to compiler/miko_runtime.miko. The byte assembly is bitwise
 * arithmetic on i64 and the three guards are comparisons, so the only thing this
 * function ever needed from C was miko_str_alloc - and the Miko version builds the
 * bytes with the to_string_char builtin instead. Its allocation granularity changes
 * (one block per byte rather than one block for the sequence); no test pins that
 * number, unlike miko_to_string_i64's 56 + len + 1. The three messages survive
 * verbatim, minus the (U+%04X) hex form for the surrogate, which would have needed
 * a new printf shim - the .error cases assert that the program stops, not the
 * wording. */

/* miko_str_cmp moved to compiler/miko_runtime.miko (T95c). It is T94's
 * `pure-computation` tier: header lengths plus a byte comparison, no allocation.
 * The Miko version compares with char_at rather than memcmp because the self
 * backend emits no memcmp call anywhere, so there was no symbol to bind to.
 *
 * Its contract is unchanged and load-bearing: lengths from the header (an embedded
 * NUL is an ordinary byte), shared prefix of min(na, nb), result clamped to
 * -1/0/1. `miko_str_len` itself stays in C because `len()` lowers to a call to
 * it - defining it in Miko would make it call itself. */

/* miko_str_index_of and miko_str_contains moved to compiler/miko_runtime.miko
 * (T95, T95b). The generated module defines both symbols. */

/* Wall-clock milliseconds since the Unix epoch. miko_mono_ms above is the
 * monotonic counterpart; this one is for reporting a calendar time. */
long long miko_clock_ms(void) {
#ifdef _WIN32
    FILETIME file_time;
    ULARGE_INTEGER ticks;
    GetSystemTimeAsFileTime(&file_time);
    ticks.LowPart = file_time.dwLowDateTime;
    ticks.HighPart = file_time.dwHighDateTime;
    /* 100ns ticks since 1601-01-01; shift to the Unix epoch, then to ms. */
    unsigned long long since_epoch = ticks.QuadPart - 116444736000000000ULL;
    return (long long)(since_epoch / 10000ULL);
#else
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    return (long long)now.tv_sec * 1000LL + (long long)(now.tv_nsec / 1000000L);
#endif
}

static unsigned long long miko_rng_state = 0x9E3779B97F4A7C15ULL;

void miko_seed_i64(long long seed) {
    miko_rng_state = (unsigned long long)seed;
}

long long miko_rand_i64(void) {
    unsigned long long z = (miko_rng_state += 0x9E3779B97F4A7C15ULL);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB13511EF9ULL;
    z = z ^ (z >> 31);
    return (long long)z;
}

/* ---- floating point ------------------------------------------------------
 *
 * print uses "%g" and to_string_f64 uses "%.12g", matching the interpreter and
 * NativeCompiler so the three engines format a double identically.
 */

void miko_print_f64(double value) {
    printf("%g\n", value);
}

char* miko_to_string_f64(double value) {
    char raw[64];
    int written = snprintf(raw, sizeof raw, "%.12g", value);
    if (written < 0) { written = 0; }
    char* text = miko_str_alloc((size_t)written);
    memcpy(text, raw, (size_t)written);
    return text;
}

double miko_str_to_f64(const char* text) {
    char* end = 0;
    double value = strtod(text, &end);
    if (end == text || (end && *end != 0)) {
        fprintf(stderr, "runtime error: %s\n", "invalid float");
        exit(1);
    }
    return value;
}

/* Fatal diagnostic used by the generated IR for its own guards (division by
 * zero, index out of range, and so on). Living here rather than in the emitted
 * IR keeps the IR free of platform symbols: MSVC spells stderr as
 * __acrt_iob_func(2), which does not exist elsewhere, so a program built on one
 * platform could not even be linked on another. */
void miko_runtime_error(const char* message) {
    fprintf(stderr, "runtime error: %s\n", message);
    exit(1);
}

/* Compatibility shell for guards emitted by the self-hosted backend:
 *
 *     error: <message>
 *      --> <where>
 *
 * The exit status is 1, matching the interpreter's failure class so a caller can
 * classify a failed program without knowing which engine built it. stdout stays
 * empty: a diagnostic belongs on stderr, and a program that mixed the two would
 * poison its own output when a caller redirects stdout alone.
 *
 * The location line is omitted entirely when `where` is NULL or empty. Printing
 * a placeholder there would be worse than printing nothing -- "--> <unknown>"
 * invites a reader to look for a location that was never available, and an
 * empty-but-present line would make the two-line shell indistinguishable from a
 * real location in a byte comparison.
 *
 * `code` is accepted for the structured diagnostic field so the symbol and its
 * callers do not change when a code table lands. It is deliberately not
 * rendered: the first line must stay exactly "error: <message>" so existing
 * error-prefix matching keeps working and no E_* token leaks into user output.
 *
 * Source text and the caret are the caller's job. A linked binary has no source
 * text to show, so fabricating either line here would be a lie; the fallback is
 * to stop at the location line.
 *
 * A NULL message renders as an empty message rather than reaching the C library,
 * whose spelling of that case differs between platforms and would make the
 * output machine dependent. */
void miko_runtime_fail(const char* code, const char* message, const char* where) {
    (void)code;
    fprintf(stderr, "error: %s\n", message != NULL ? message : "");
    if (where != NULL && where[0] != '\0') {
        fprintf(stderr, " --> %s\n", where);
    }
    exit(1);
}

/* ---- T123: the bridge from compiler/miko_gc.miko --------------------------------
 *
 * The four functions below wrap `static` helpers, which cannot be linked from another
 * translation unit. Each wrapper is one call and no logic: the decision to consult the
 * environment once, to record a census sample, or to index a freshly created page is
 * still made where the function is called from - in Miko.
 *
 * They are `static inline` on purpose in the sense that matters here: they exist only
 * so that the Miko module can name the C function, and a reader who wants to know
 * what the collector does should not stop at them. miko_slab_on caches an environment
 * lookup; gc_slab_on does not cache anything of its own. */
int gc_slab_on(void) { return miko_slab_on(); }
int gc_addr_index_on(void) { return miko_addr_index_on(); }
void gc_share_record_bytes(long long from_slab, long long bytes) { miko_share_record((int)from_slab, (size_t)bytes); }
void gc_addr_index_add_page(MikoSlabPage* page) { miko_addr_index_add(page); }

/* ---- T123 part 2: the address index and the mark test, reached from Miko ------------
 *
 * The index is a table of page pointers keyed by page number; the bitmap attached to each
 * page says which 16-byte granules hold a payload. Both the probe and the exact check are
 * pointer arithmetic, so they moved to compiler/miko_gc.miko. What is here is the table
 * itself and the two field selections that need the C struct layout.
 *
 * gc_addr_index_slot / gc_addr_index_slots exist because miko_addr_index is a `static`
 * array of pointers whose size doubles at run time. Miko cannot hold it - no global
 * arrays, T105 - and cannot name it, so each probe asks for one slot. */
MikoSlabPage* gc_addr_index_slot(long long slot) { return miko_addr_index[slot]; }
long long gc_addr_index_slots(void) { return (long long)miko_addr_index_slots; }
long long gc_addr_index_inserts(void) { return (long long)miko_addr_index_inserts; }
void gc_addr_index_inserts_add(long long delta) { miko_addr_index_inserts += (unsigned long long)delta; }
long long gc_addr_index_near_misses(void) { return (long long)miko_addr_index_near_misses; }
void gc_addr_index_near_misses_add(long long delta) { miko_addr_index_near_misses += (unsigned long long)delta; }

/* The two payload offsets. sizeof(MikoGcBlock) is 40 and MIKO_HEADER_SIZE is 16, but they
 * are asked for rather than written as literals: miko_gc.miko mirrors the block layout by
 * hand, and if this file's struct ever changed shape, the constants would silently disagree
 * with the bitmap. */
long long gc_obj_payload_offset(void) { return (long long)sizeof(MikoGcBlock); }
long long gc_str_payload_offset(void) { return (long long)(sizeof(MikoGcBlock) + MIKO_HEADER_SIZE); }
long long gc_block_header_bytes(void) { return (long long)sizeof(MikoGcBlock); }
long long gc_string_header_bytes(void) { return (long long)MIKO_HEADER_SIZE; }

/* Which of a page's two bitmaps a lookup means. `is_object` is 1 for a container header and
 * 0 for a string: the payload sits at a different offset in each, so one bitmap could not
 * tell a verified object hit from a string hit. */
void* gc_page_bits(MikoSlabPage* page, long long is_object) {
    return is_object ? (void*)page->obj_bits : (void*)page->str_bits;
}
long long gc_page_bits_bytes(MikoSlabPage* page) { return (long long)page->bits_bytes; }
void gc_page_bits_clear(MikoSlabPage* page) {
    if (page->obj_bits != NULL) { memset(page->obj_bits, 0, page->bits_bytes); }
    if (page->str_bits != NULL) { memset(page->str_bits, 0, page->bits_bytes); }
}

/* Marks one block and runs its scan callback.
 *
 * This is the one collector operation that cannot be written in Miko: `block->scan` is a
 * function pointer, Miko has no function types, and the callback's signature is a C ABI
 * detail. It is kept whole rather than split, because a half in Miko calling a half in C
 * would put the recursion - mark_block -> scan -> miko_gc_mark -> mark_block - across a
 * language boundary for no gain. */
void gc_mark_block(void* block) { miko_gc_mark_block((MikoGcBlock*)block); }

/* The bits of an address, for the index's hash and for the containment test.
 *
 * Miko refuses ptr <-> i64 in both directions and T88 §1.2 made that refusal deliberate:
 * an address a program can turn into an integer is an address it can compute with. The
 * collector still needs the bits, so the conversion lives here - in the runtime, which is
 * not a Miko program - and the Miko side reaches it through a named function. Every such
 * use is in compiler/miko_gc.miko, which is short enough to read.
 *
 * gc_int_to_ptr is the inverse and exists for the same reason: a probe computes a slot and
 * asks the table for that page, and nothing in Miko can spell "the page stored at slot n"
 * without going through an integer. */
long long gc_ptr_to_int(void* p) { return (long long)(size_t)p; }
void* gc_int_to_ptr(long long value) { return (void*)(size_t)value; }

MikoGcBlock* gc_head_ptr(void) { return &miko_gc_head; }
long long gc_set_fail_after(void) { return miko_gc_set_fail_after; }
int gc_object_set_has(void* object) { return miko_gc_set_has_in(&miko_gc_object_set, object); }
int gc_string_set_has(void* object) { return miko_gc_set_has(object); }

/* ---- T123 part 3: the sweep's counters ----------------------------------------------
 *
 * The sweep decides which blocks die, and it moves nine counters as it does. Those are C
 * `static`s, so each one is reached through a getter and an adder rather than through a
 * Miko global - a Miko `let` of the same name would be a second variable, and the report
 * that prints gc_stat would read zeros while the sweep moved its own copy.
 *
 * The setters that take a whole value exist because the sweep COMPUTES live_bytes and
 * next_collect rather than accumulating them. Everything else accumulates. */
long long gc_live_bytes(void) { return (long long)miko_gc_live_bytes; }
void gc_live_bytes_set(long long value) { miko_gc_live_bytes = (size_t)value; }
long long gc_free_bytes(void) { return (long long)miko_gc_free_bytes; }
void gc_free_bytes_add(long long delta) { miko_gc_free_bytes += (unsigned long long)delta; }
long long gc_block_count(void) { return (long long)miko_gc_block_count; }
void gc_block_count_add(long long delta) { miko_gc_block_count = (unsigned long long)((long long)miko_gc_block_count + delta); }
long long gc_scanned_block_count(void) { return (long long)miko_gc_scanned_block_count; }
void gc_scanned_block_count_add(long long delta) { miko_gc_scanned_block_count = (unsigned long long)((long long)miko_gc_scanned_block_count + delta); }
long long gc_peak_live_bytes(void) { return (long long)miko_gc_peak_live_bytes; }
void gc_peak_live_bytes_set(long long value) { miko_gc_peak_live_bytes = (unsigned long long)value; }
long long gc_freed_blocks(void) { return miko_gc_freed_blocks; }
void gc_freed_blocks_add(long long delta) { miko_gc_freed_blocks += delta; }
long long gc_runs(void) { return miko_gc_runs; }
void gc_runs_add(long long delta) { miko_gc_runs += delta; }
long long gc_degrades(void) { return (long long)miko_gc_degrades; }
void gc_degrades_add(long long delta) { miko_gc_degrades += (unsigned long long)delta; }
long long gc_degrades_no_roots(void) { return (long long)miko_gc_degrades_no_roots; }
void gc_degrades_no_roots_add(long long delta) { miko_gc_degrades_no_roots += (unsigned long long)delta; }
long long gc_threshold(void) { return (long long)miko_gc_threshold; }
long long gc_next_collect(void) { return (long long)miko_gc_next_collect; }
void gc_next_collect_set(long long value) { miko_gc_next_collect = (size_t)value; }
long long gc_stress(void) { return miko_gc_stress; }

/* The set-side completeness flags the sweep consults. A set that could not grow is missing
 * keys, and a missing key is indistinguishable from "this address is not a block", so the
 * sweep has to know before it trusts the marks. */
int gc_sets_incomplete(void) { return miko_gc_set.incomplete || miko_gc_object_set.incomplete; }

/* Phase timing and the per-set counters the sweep folds into the running totals. */
void gc_miko_slab_release(void* block) { miko_slab_release((MikoGcBlock*)block); }
/* Compatibility shim while the Miko body owns the policy; the C helper owns only
 * the process-wide PRNG state because Miko globals are not yet shared with C. */
void gc_share_sample_now(void) { miko_share_sample(); }
long long gc_now_us(void) { return (long long)miko_gc_now_us(); }
long long gc_setbuild_us(void) { return (long long)miko_gc_setbuild_us; }
void gc_setbuild_us_add(long long delta) { miko_gc_setbuild_us += (unsigned long long)delta; }
long long gc_setbuild_max_us(void) { return (long long)miko_gc_setbuild_max_us; }
void gc_setbuild_max_us_set(long long value) { miko_gc_setbuild_max_us = (unsigned long long)value; }
long long gc_mark_us(void) { return (long long)miko_gc_mark_us; }
void gc_mark_us_add(long long delta) { miko_gc_mark_us += (unsigned long long)delta; }
long long gc_mark_max_us(void) { return (long long)miko_gc_mark_max_us; }
void gc_mark_max_us_set(long long value) { miko_gc_mark_max_us = (unsigned long long)value; }
long long gc_sweep_us(void) { return (long long)miko_gc_sweep_us; }
void gc_sweep_us_add(long long delta) { miko_gc_sweep_us += (unsigned long long)delta; }
long long gc_sweep_max_us(void) { return (long long)miko_gc_sweep_max_us; }
void gc_sweep_max_us_set(long long value) { miko_gc_sweep_max_us = (unsigned long long)value; }
long long gc_pause_total_us(void) { return (long long)miko_gc_pause_total_us; }
void gc_pause_total_us_add(long long delta) { miko_gc_pause_total_us += (unsigned long long)delta; }
long long gc_pause_max_us(void) { return (long long)miko_gc_pause_max_us; }
void gc_pause_max_us_set(long long value) { miko_gc_pause_max_us = (unsigned long long)value; }
