#ifndef MIKO_RUNTIME_H
#define MIKO_RUNTIME_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MikoFile MikoFile;
typedef struct MikoMutex MikoMutex;
typedef struct MikoThread MikoThread;

typedef void (*MikoThreadFn)(void* user);

MikoMutex* miko_mutex_create(void);
void miko_mutex_lock(MikoMutex* mutex);
void miko_mutex_unlock(MikoMutex* mutex);
void miko_mutex_destroy(MikoMutex* mutex);

/* create returns NULL when the thread cannot be started. join waits for the
 * worker to finish and returns 0 only on success, so a caller can tell a real
 * join from a failed one. destroy releases the handle after join; destroying a
 * handle that is still running is not defined. */
MikoThread* miko_thread_create(MikoThreadFn fn, void* user);
int miko_thread_join(MikoThread* thread);
void miko_thread_destroy(MikoThread* thread);

int miko_gc_thread_register(void);
void miko_gc_thread_unregister(void);

/* ---- what a collection can see, and what it therefore cannot keep alive ------------
 *
 * This collector is CONSERVATIVE. It decides what is live by scanning the thread stacks for
 * anything that looks like a pointer to a block, and it follows scan callbacks on the objects
 * it reaches. It has no type information about a stack slot, so it cannot ask "is this really
 * a pointer" - it assumes any word that resembles one is, and keeps that block alive.
 *
 * Being conservative in that direction is safe: a word that is not a pointer may keep a block
 * alive longer than necessary (a leak), which is recoverable. The other direction is not:
 *
 *   Anything reachable ONLY from a machine register, or from memory the collector does not
 *   scan, is indistinguishable from garbage and will be freed.
 *
 * miko_gc_safepoint() and miko_gc_collect_now() may collect. A reference that must survive
 * across either of them has to be reachable from SOMETHING the scan can see:
 *
 *   - a local whose address is taken, or that the compiler chose to keep in a stack slot;
 *   - a field of an object that is itself reachable (the scan callback marks it);
 *   - a global, if the scan covered it: only inside a range registered with
 *     miko_gc_register_root_range() (the compiler registers its top-level `let` array
 *     there). A bare C static is not covered - see below;
 *   - the register spill slots written by the setjmp() at the top of miko_gc_collect.
 *
 * and must NOT be only in a register or in dead storage at the moment of the call. That is a
 * real constraint on C code that holds managed pointers across a collection, and it is not
 * enforced: the scan cannot tell a violation from an empty root set.
 *
 * What is scanned: the committed stack pages of each registered thread, plus whatever
 * miko_gc_collect's setjmp() spilled, plus every static root range registered with
 * miko_gc_register_root_range() (the compiler registers the array that holds its top-level
 * `let` variables there). What is NOT scanned: globals outside such a range (a bare C static
 * is one), heap buffers the collector did not allocate (a vec's element buffer is one), and
 * registers that the compiler did not spill.
 *
 * Why this note is here rather than only in the .c file
 * ----------------------------------------------------
 * A caller reads this header. The rule above is the caller's obligation, and it used to be
 * written nowhere, so the only way to learn it was to be the person debugging a test that
 * failed intermittently. tests/runtime_gc_objects.c was exactly that: it holds two Node
 * pointers in locals across an explicit collect and asserts they survived. The same binary
 * passes or fails depending on the LENGTH OF ITS OWN FILE NAME, because that changes stack
 * alignment and therefore whether the compiler kept those pointers in slots. Which lengths
 * fail moves between builds and machines - measured three ways in one session, three different
 * boundary points - which is itself the evidence that the variable is alignment, not length.
 * Within one build a given length is 100% reproducible, so it is not noise either.
 *
 * See docs/GC_VISIBILITY_CONTRACT.md for the full statement, the measured evidence, and how to
 * rerun it. That document records the numbers rather than this comment, because a comment
 * quoting a table that moves would be the same mistake it is describing: a reading taken once
 * and then quoted as a rule. */
void miko_gc_safepoint(void);
void miko_gc_collect_now(void);
long long miko_gc_run_count(void);
long long miko_gc_freed_count(void);

/* T105: declare a static root range the collector must treat exactly like a slice of a
 * thread stack. [low, low + bytes) is walked in sizeof(void*) steps, so bytes must be a
 * multiple of that. The generated code calls this at the top of main for the array that
 * holds the program's top-level `let` variables. Additive: registered ranges never replace
 * the stack scan, and an unregistered global stays as invisible as it always was. */
void miko_gc_register_root_range(void* low, size_t bytes);

/* Environment knobs. Each one changes collector behaviour, so each one is announced on
 * stderr at startup when set: "this run does not reflect normal collector behaviour". A
 * silent knob and a broken collector look identical from the outside, and the usual cause of
 * a mysterious "memory keeps growing" report is a leftover export in a shell or CI script.
 *
 *   Name                      Values    Effect                                          Danger
 *   ------------------------- --------- ----------------------------------------------- -------
 *   MIKO_GC_NO_FREE           1         never free; keep counters. Reproduces the       high
 *                                       pre-collector behaviour for before/after
 *                                       measurements.
 *   MIKO_GC_STATS             1         older name for MIKO_GC_NO_FREE. Kept working    high
 *                                       because a misleading name ("print stats"?) is
 *                                       how it was first documented.
 *   MIKO_GC_STRESS            1         collect on every allocation (threshold 0).      medium
 *                                       Exercises the collector's paths; unrepresentative
 *                                       timings.
 *   MIKO_GC_VERBOSE           1         print the [gc] counter line at exit.            none
 *   MIKO_GC_SET_FAIL_AFTER    N >= 1    lookup-set growth fails from the Nth attempt;   test
 *                                       forces the degraded path that leaks instead of
 *                                       freeing.
 *   MIKO_GC_NO_REGISTER       1         makes registration refuse, which reproduces the    test
 *                                       state an embedder reaches by never registering a
 *                                       thread at all. It is not "registration turned off" -
 *                                       it is the mistake a real caller makes, and the one a
 *                                       C test made here: allocate strings, collect, and
 *                                       find them overwritten. Hence test, not high.
 *
 * The two "test" knobs exist because a safety net that cannot be triggered is a safety net
 * nobody has ever run: both degraded paths are unreachable on a machine with memory. */

/* The collector's own accounting, as a readable snapshot.
 *
 * Every byte field counts the same quantity - MikoGcBlock.bytes, which is the 40 byte
 * block header plus the 16 byte string header plus capacity plus the NUL - so the three
 * of them satisfy an exact identity, not an approximation:
 *
 *     alloc_bytes - free_bytes == live_bytes
 *
 * That identity is the reason these counters are worth asserting on: it is deterministic
 * (the same workload produces the same numbers on any machine) and it catches a miscount
 * on either side. Anything that misses an allocation, misses a free, or double counts
 * one breaks it.
 *
 * live_bytes is the collector's belief about the block list, maintained incrementally and
 * recomputed during sweep, so it includes garbage that has not been collected yet. It is
 * not "reachable bytes"; use peak_live_bytes and collections to see when it is reduced.
 *
 * peak_live_bytes is the maximum of live_bytes observed immediately after a sweep. It is
 * deliberately NOT the allocator's historical peak: that depends on malloc's internals and
 * would not be reproducible, while this is a sum over the block list and is.
 *
 * pause_* measure the mark and sweep only, in microseconds, so a program can report what
 * collection cost without a profiler. collections counts completed cycles.
 *
 * degrades counts collections that ran without freeing anything because marking could not be
 * trusted. There are two causes and both are counted: degrades includes them all, and
 * degrades_no_roots counts the subset where no thread could be registered, so a report can
 * say which happened. Marking done against an incomplete lookup table, or against no roots
 * at all, can leave a live block unmarked, and the sweep would then free an object the
 * program still holds, so the collector stops collecting rather than risk that: it leaks
 * instead. A non-zero degrades therefore means the program survived a memory shortage - or a
 * missing thread registration - by leaking, and that its numbers describe a degraded run.
 * It is reported rather than logged and forgotten for the same reason the collector refuses
 * to substitute zero for an unknown counter name - silence would make a degraded run look
 * like a normal one.
 *
 * The snapshot is read without stopping the world. In a single-threaded program the
 * identity above holds exactly; if another thread allocates during the read the fields may
 * describe very slightly different moments. miko's own tests read them single-threaded.
 *
 * setbuild_us / mark_us / sweep_us split pause_total_us across the three phases that do the
 * work, because they are reduced by three unrelated changes and a single number cannot say
 * which one to make. setbuild_us is the per-cycle walk of every block to build the lookup
 * tables the conservative scan needs; mark_us is finding the stack span and looking every
 * machine word on it up; sweep_us is walking the block list again to keep or free each block.
 * Reducing them means, respectively: replace the lookup with address arithmetic, change what
 * is scanned, and stop freeing block by block.
 *
 * The three do not add up to pause_total_us, and the difference is not an error: it is the
 * work between the phases - sampling the peak, updating the counters and the next threshold,
 * resuming the threads - plus the clock reads themselves. Subtract for that number rather
 * than assuming it is zero; a large difference means a phase boundary is in the wrong place.
 *
 * Each phase also records its own maximum, because an average hides the pause a user actually
 * feels. Aggregates say what the shape of the cost is; the maxima say whether any single
 * collection was long. In a stress run each pause is microseconds and the aggregate is the only
 * stable reading, but the maxima are still the ones a user would notice. */
typedef struct MikoGcStats {
    unsigned long long alloc_bytes;
    unsigned long long free_bytes;
    unsigned long long live_bytes;
    unsigned long long peak_live_bytes;
    unsigned long long collections;
    unsigned long long pause_total_us;
    unsigned long long pause_max_us;
    unsigned long long degrades;
    unsigned long long degrades_no_roots;
    unsigned long long setbuild_us;
    unsigned long long mark_us;
    unsigned long long sweep_us;
    unsigned long long setbuild_max_us;
    unsigned long long mark_max_us;
    unsigned long long sweep_max_us;
    unsigned long long set_inserts;
    unsigned long long set_rehash_puts;
    unsigned long long object_inserts;
    unsigned long long object_rehash_puts;
} MikoGcStats;

void miko_gc_stats(MikoGcStats* out);
/* Counter lookup by name, for the gc_stat() builtin. The accepted names are exactly the
 * MikoGcStats field names above. Returns 1 and writes the value, or 0 when the name is
 * not one of them - the caller reports that as an error rather than substituting a zero,
 * because a zero is indistinguishable from a measurement. */
int miko_gc_stat_by_name(const char* name, long long* out_value);
/* The entry point generated code calls for gc_stat("..."): the same lookup, with an
 * unknown name reported through miko_runtime_fail and a non-zero exit. */
long long miko_gc_stat(const char* name);

typedef void (*MikoGcMarkFn)(void* object);
typedef void (*MikoGcScanFn)(void* object, MikoGcMarkFn mark);
void* miko_gc_alloc_object(size_t bytes, MikoGcScanFn scan);
/* The scan callback for a vec whose elements hold managed pointers. Reads the vec header
 * layout that codegen writes ({ i64 length, i64 capacity, ptr data }) and marks each element,
 * so a stack-held vec keeps its strings alive. One callback serves every pointer-element vec
 * type, which is why it lives here instead of being generated per type. */
void miko_gc_scan_vec(void* object, MikoGcMarkFn mark);
void miko_gc_mark(void* object);

/* Vec allocation for a backend whose IR calls nothing but miko_* functions.
 *
 * The layout is the same one miko_gc_scan_vec reads: { i64 length, i64 capacity, ptr data },
 * 16 + sizeof(void*) bytes. These two are the only memory operations a backend needs to
 * implement vec without declaring malloc or realloc itself.
 *
 * miko_vec_new returns a zeroed header from malloc, NOT from the collector. Tier A (elements
 * that hold no managed pointers) has nothing to mark, and a malloc'd header is invisible to
 * the collector and therefore never wrongly collected; putting tier A's header in the
 * collector instead makes it collectible, which is a use-after-free waiting for a stack scan
 * to miss it. The C++ backend makes the same split, at NativeCompiler.cpp:1438-1456. The cost
 * is that this header is never freed - the F5 leak in docs/PERF_FINDINGS.md.
 *
 * miko_vec_reserve applies the growth the CALLER decided. new_capacity is the target capacity,
 * not a minimum, so the doubling rule stays in the code generator where the current capacity
 * is known; elem_size is the element stride and is only ever multiplied, never inspected. */
void* miko_vec_new(long long header_bytes);
void* miko_vec_reserve(void* header, long long new_capacity, long long elem_size);

/* The header size, as a call instead of a number.
 *
 * miko_vec_new takes header_bytes because the header is 16 + sizeof(void*) - 24 on a 64-bit
 * target, 20 on a 32-bit one - and a code generator cannot compute that. The self-hosted
 * backend in particular emits no target triple and no datalayout (T43), so it has no
 * ptrtoint/sizeof expression it could fold, and the only number it could write down is the
 * one for the machine that built it. Writing 24 into the IR is exactly T46 again: a target
 * property copied into every emission site, where it is correct until somebody cross-compiles
 * and then silently wrong. MIKO_HEADER_SIZE reached 2294 copies of a literal 16 the same way.
 *
 * So the one place that knows the size answers, and the generated IR calls it. The call is
 * one per vec construction and the value never changes for a given process; a codegen that
 * wants to cache it in a local does not need anyone's permission.
 *
 * Deliberately NOT a macro or a constant folded at codegen time. A constant would move the
 * decision back to the compiler that emits it, which is the arrangement this function exists
 * to end. */
long long miko_vec_header_bytes(void);

/* The collector follows pointers held inside heap objects, not only those it finds on thread
 * stacks: a container header allocated through miko_gc_alloc_object() carries a scan callback,
 * and marking consults it. Reachability therefore has more than one source, and a tool that wants
 * to report this can read the macro instead of inferring it from the implementation.
 *
 * This is a capability declaration, not a version marker. A build that does not route container
 * headers through miko_gc_alloc_object() must not define it, because the claim would then be
 * false - and a false capability is worse than a missing one, since a tool that reads it has no
 * second opinion. Announcing the fact here also keeps it owned by the runtime: an outside reader
 * describing how marking works is how a stale description turns into a wrong assertion in
 * another repository. */
#define MIKO_GC_HAS_OBJECT_GRAPH 1

/* The byte a block is filled with when it is released, and the reason it exists.
 *
 * A freed block is not returned to the operating system: its chunk goes back on a free list and
 * will be handed to the next allocation. Without writing something over it, a use-after-free reads
 * whatever the previous owner left there - a length field that looks sane, a pointer to a string
 * that still contains text - and the program carries on with wrong data instead of failing. That is
 * the expensive kind of memory bug: it does not crash where the mistake was made, it corrupts an
 * answer several steps later.
 *
 * So the payload and the string header are filled with 0xDB on release. If you are looking at a
 * string whose length is 0xDBDBDBDBDBDBDBDB, or at memory full of db db db, you are reading a block
 * that has already been freed. It is not a character-encoding problem and it is not uninitialised
 * memory - the runtime put those bytes there on purpose. The collector's two link words are left
 * intact because the free list is threaded through them.
 *
 * Set MIKO_GC_POISON_DISABLE=1 to turn it off. That exists to measure what the poisoning costs, not
 * because turning it off is ever a good idea. */
#define MIKO_GC_POISON_BYTE 0xDB

char* miko_str_alloc(size_t length);
void miko_read_file_fail(const char* path);

/* Encodes one Unicode code point as a managed UTF-8 string. The three refusals
 * are separate conditions with separate messages: negative, surrogate
 * (0xD800..0xDFFF), and above 0x10FFFF. 0xFFFF is a valid code point. */
char* miko_to_string_code_point(long long value);

/* The block size classes, exposed so the table can be printed and, more importantly, so the
 * exhaustive check in tests/runtime_gc_class.c can assert against the functions that actually
 * allocate rather than against a copy of them. A boundary error here hands out a chunk smaller than
 * the request, which corrupts memory instead of crashing, and no amount of sampling finds it.
 *
 * class_of returns -1 for a request too large for a slab, which the allocator satisfies with malloc.
 * chunk_of(-1) returns 0. */
int miko_gc_slab_class_count(void);
long long miko_gc_slab_class_of(long long bytes);
long long miko_gc_slab_chunk_of(long long cls);

/* Observables for the two properties the slab has to keep, so a test can see them instead of
 * inferring them:
 *
 *   poisoned_count  how many blocks have had their bytes overwritten on release. A test that only
 *                   checks "the new block looks clean" passes when nothing is reused at all, so it
 *                   has to observe the poison separately. This is the same rule as a fault
 *                   injection: prove the thing happened, not just that the observable outcome looks
 *                   right.
 *
 *   pending_count   how many released chunks are waiting for the next collection before they may be
 *                   handed out again. It is non-zero right after a collection that released blocks,
 *                   and that is the point: draining at the end of a collection instead of at the
 *                   start of the next one would break miko_str_resize's move, and this counter makes
 *                   the difference visible to a test rather than a comment nobody reads. */
unsigned long long miko_gc_slab_poisoned_count(void);
unsigned long long miko_gc_slab_pending_count(void);

/* How many blocks came off a free list versus were carved from a slab page. Their ratio is the
 * structural gate for this allocator: it says whether the mechanism is still there, and it does not
 * move with machine load the way a timing does.
 *
 * The reason a timing cannot do this job any more: after the free lists, pause/wall measures about
 * 0.364 against 0.429 for the allocator it replaced, and 15% run-to-run jitter spans both numbers.
 * A threshold that cannot separate the two states is not a threshold. This ratio separates them
 * completely - it is 0 when every allocation goes to malloc. */
unsigned long long miko_gc_slab_reuse_count(void);
unsigned long long miko_gc_slab_fresh_count(void);

/* Address index counters, for experiments and for the gate.
 *
 * The index records a slab block's payload address in its page's bitmap instead of hashing it into
 * a table, so that the collector's per-block lookup becomes an array index. It is off unless
 * MIKO_GC_ADDR_INDEX is set; with it off the collector behaves exactly as before, which is what lets
 * the two states be compared inside one round rather than across rounds.
 *
 * `fallback_count` is the number of blocks that could not be indexed because they live above the
 * slab ceiling and therefore in no page. The benefit of the index is proportional to the share that
 * is *not* counted here, so a workload with large blocks gets less of it - that is a property of the
 * design and is reported rather than assumed away.
 *
 * `near_miss_count` is the one that matters for correctness. A bitmap records one bit per 16 bytes,
 * so a set bit only means "a payload begins in this granule"; the lookup then checks the address
 * exactly. This counts the cases where the bit was set and the exact check refused, which are
 * interior addresses - typically the eight bytes just before a payload, which belong to the block
 * header. Accepting one of those would make the marker write a mark bit into the middle of a live
 * object, so this figure staying at zero is the correctness claim, and a test that drives it above
 * zero is what shows the check is actually reachable. */
unsigned long long miko_gc_addr_index_insert_count(void);
unsigned long long miko_gc_addr_index_fallback_count(void);
unsigned long long miko_gc_addr_index_resident_bytes(void);
unsigned long long miko_gc_addr_index_near_miss_count(void);

/* Slab share census: the fraction of allocated bytes that came from a slab rather than from malloc.
 *
 * This is the number that decides whether the slab direction is worth more investment, and it is
 * reported separately from the count-based counters because a workload can hand most of its blocks
 * to slabs and still hand most of its bytes to malloc - or the reverse. Only gc_churn and one
 * modelled mix had ever been measured, and gc_churn allocates a single size repeatedly, so it says
 * 1.00 by construction rather than by property.
 *
 * Collected only when MIKO_GC_SLAB_SHARE is set. The counters are two adds per allocation, which
 * changes how long an allocation takes but not the ratio of slab bytes to total bytes, so unlike a
 * timing this may be left on while a program is timed - the ratio is what is being read.
 *
 * run_x1000 is the share over the whole run. min/max are over per-collection samples, because the
 * mean of those samples is a different quantity: it weights a quiet collection the same as a busy
 * one. Where the two disagree, the distribution is the more useful reading. */
unsigned long long miko_gc_slab_share_samples(void);
unsigned long long miko_gc_slab_share_min_x1000(void);
unsigned long long miko_gc_slab_share_max_x1000(void);
unsigned long long miko_gc_slab_share_run_x1000(void);
unsigned long long miko_gc_slab_share_total_bytes(void);
unsigned long long miko_gc_slab_share_slab_bytes(void);

/* The number of bytes between the start of a miko string's header and its first payload byte.
 *
 * This exists so that the IR generator can stop asserting a literal and start asserting agreement.
 * The generator lays out string constants itself and writes the header inline, hard-coding that
 * distance as 16 (compiler/codegen_ll.miko:1532), while this file derives it from
 * sizeof(MikoStringHeader). The two agree today because size_t is eight bytes; nothing checked that,
 * and on a target where size_t is four they do not agree. A generated program can now compare this
 * return value against the constant its compiler used, and fail at startup rather than carry strings
 * whose capacity field reads zero.
 *
 * Returns MIKO_HEADER_SIZE, so the comparison is against the authority rather than against a second
 * opinion. */
unsigned long long miko_str_payload_offset(void);

/* Fatal runtime diagnostics. Both write to stderr, leave stdout untouched, and
 * terminate the process with exit status 1.
 *
 * miko_runtime_error prints "runtime error: <message>". Old generated IR and
 * already released binaries call it by this name and signature, so its wording
 * and behavior stay frozen.
 *
 * miko_runtime_fail prints the compiler's compatibility shell:
 *
 *     error: <message>
 *      --> <where>
 *
 * The location line is printed only when `where` is non-NULL and non-empty. A
 * NULL or empty location prints the error line alone: no location line, no
 * placeholder. `code` is carried as a structured diagnostic field and is not
 * rendered yet, so no E_* token reaches the output. Source text and the caret
 * are never printed here -- a linked binary does not embed source text, so a
 * caller that still owns it appends those two lines itself. */
void miko_runtime_error(const char* message);
void miko_runtime_fail(const char* code, const char* message, const char* where);

/* A file remains a valid handle after close so close is idempotent. Operations on
 * one handle are serialized, and miko_file_write_all holds that serialization for
 * the complete buffer.
 *
 * The two families differ in who owns correctness, and the difference is the point:
 *
 *   MikoFile* ...          the caller owns the pointer. Using it after
 *                          miko_file_destroy is undefined behaviour, because a freed
 *                          pointer cannot be validated - the allocator is free to
 *                          hand the same address to the next file. This API is for
 *                          C tests and the compiler's own use, where the lifetime is
 *                          visible in one function.
 *
 *   long long ... _handle  the runtime owns the slot. A handle is an opaque token,
 *                          not a pointer and not an index: (generation << 16) | slot,
 *                          and the low bits are an implementation detail that may
 *                          change. Using a destroyed, never-allocated or corrupt
 *                          handle is detected and reported through
 *                          miko_runtime_fail rather than acted on:
 *
 *                            error: <op>: file handle 0x<token> <reason>
 *
 *                          with <reason> one of "used after destroy",
 *                          "never allocated", "out of range". The line carries no
 *                          source location yet (the `where` field is NULL), and it
 *                          is a single line with no trailing newline in `message`
 *                          itself, so a location line can be added later without
 *                          breaking anything that reads it. After the diagnostic the
 *                          process exits non-zero: there is no recovery, and no
 *                          silent "" or false to mistake for data.
 *
 *                          miko generated code uses this family always. The handle
 *                          layout is a contract shared with the interpreter
 *                          (src/runtime/Interpreter.cpp), which mints the same tokens
 *                          so that the diagnostic text does not depend on the engine. */
MikoFile* miko_file_open(const char* path, const char* mode);
int miko_file_is_open(const MikoFile* file);
size_t miko_file_read(MikoFile* file, void* buffer, size_t bytes);
size_t miko_file_write(MikoFile* file, const void* buffer, size_t bytes);
int miko_file_write_all(MikoFile* file, const void* buffer, size_t bytes);
int miko_file_close(MikoFile* file);
void miko_file_destroy(MikoFile* file);
long long miko_file_open_handle(const char* path, const char* mode);
char* miko_file_read_handle(long long handle);
/* `content` must be a MANAGED miko string - one with a MikoStringHeader in front of
 * the text - because the length comes from miko_str_len, which reads text-16. Passing
 * a plain C literal is undefined behaviour: the header read lands in whatever precedes
 * the literal. Measured with AddressSanitizer, passing "x" reports
 * global-buffer-overflow in miko_str_len from miko_file_write_handle. This is the same
 * family as the to_string_char defect: a bare buffer standing in for a string looks
 * harmless wherever only the bytes are used, and only breaks where a header is read. */
int miko_file_write_handle(long long handle, const char* content);
int miko_file_close_handle(long long handle);
int miko_file_is_open_handle(long long handle);
void miko_file_destroy_handle(long long handle);

#ifdef __cplusplus
}
#endif

#endif
