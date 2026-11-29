@{
    # Known defects that the differential harness is expected to report.
    #
    # This ledger is not a list of things we ignore. It is the difference between
    # "the instrument is lying" and "the instrument is telling the truth about a
    # defect we already know". Three rules keep it honest:
    #
    #   1. Every entry names a seat that actually exists and the task that removes it.
    #      An owner that cannot be pointed at is decoration, not accountability.
    #   2. An entry matches only when the failure *kind* matches. If a case starts
    #      failing a different way, that is new information and it fails.
    #   3. When a ledgered case starts passing, the harness raises STALE-LEDGER and
    #      counts it as a failure. Otherwise the ledger silently becomes permanent.
    #
    # Entries are keyed by case name. Backend is one of interp, cpp, self.

    'module_private_error' = @{
        Backend = 'self'
        Kind    = 'ACCEPTED'
        Owner   = 'miko-frontend'
        Task    = 'T3/T5'
        Note    = 'compiler/main_ll.miko accepts access to a private module and writes IR. The failure then surfaces from clang, which rejects the IR because of an unrelated f64 unary-minus defect (sub i64 0, %t50). The reportable fact is that the front end accepted it, not that the link failed.'
    }

    'module_alias_error' = @{
        Backend = 'self'
        Kind    = 'ACCEPTED'
        Owner   = 'miko-frontend'
        Task    = 'T3/T5'
        Note    = 'Same mechanism as module_private_error: compiler/main_ll.miko accepts the case, IR is written, and the emitted IR carries the same f64 defect. This is the import-visibility/alias judgement in the self-hosted front end.'
    }

    # vec_index_error was here and has been moved out, not fixed. The self-hosted
    # backend has no vec<T> lowering by decision (route c), so it was never on a path
    # to being repaired, and an entry that can never be cleared is a permanent
    # exemption - the exact thing this ledger exists to prevent. It is now stated as a
    # capability boundary in examples/vec_index_error.expected ([backends=interp,cpp]),
    # and if the self-hosted backend ever does satisfy that case the harness raises
    # UNEXPECTED-PASS and fails, so the declaration cannot outlive its reason either.

    # 56_struct_copy_size was removed from this ledger on the claim that T37 was fixed, and it is
    # back because that claim has never been measured by this gate. The fix is real - it is in
    # src/codegen/NativeCompiler.cpp - but the compiler difftest runs is a binary dated 06:02:18
    # while the fix is dated 06:48:10, so the case cannot do anything except fail until that tree
    # is rebuilt. A comment saying "fixed" is not the mechanism that keeps a red cell out of the
    # count; the ledger is. Restored in its original form at the lead's direction: Kind stays DIFF,
    # and the fix status goes in Note where a reader can see what it rests on. Delete this entry
    # again only when a rebuilt binary produces the green, and record that binary's sha256 and
    # timestamp in the commit that deletes it.
    '56_struct_copy_size' = @{
        Backend = 'cpp'
        Kind    = 'DIFF'
        Owner   = 'miko-runtime'
        Task    = 'T37'
        Note    = 'cpp-llvm copies a returned struct with a byte count summed from declared field widths rather than from the type size, so { bool, i64 } is 16 bytes and only 12 are copied: the i64 keeps an uninitialised upper half, 4294967298 arrives as 2, and -5 arrived as 4294967291. Root cause per miko-runtime: the module carried a target triple and no data layout, so every layout query went through an empty layout in which i64 is four-byte aligned - which is also why the IR carried store i64 ..., align 4, making the copy length and the alignment one defect reported twice. Interp and self-llvm both return the right values, which localises it to the C++ backend; self-llvm does not go through NativeCompiler.cpp, so a green there was never evidence about this code path. Cross-platform risk: { bool, string } has the same shape and passes only because Windows heap addresses fit in 32 bits, and would hand back a bad pointer on a 64-bit Linux host. stdlib/core/collections.miko declares value before found to avoid the layout, which is why tests/diff/56 builds the struct itself instead of asserting through those types. TREAT AS FIX CANDIDATE ONLY: the fix source is dated 06:48:10 and the binary under test is dated 06:02:18, 46 minutes older, so this gate has not measured the fix once. If 56 turns green after a rebuild, delete this entry and record the new binary sha256; if it is still red after a rebuild, this stays as a live defect.'
    }

    # One entry, three backends. This is the shape the ledger could not express until now: it was
    # keyed by case name with a single-valued Backend, so "one source defect that all three engines
    # reproduce faithfully" - the most common defect shape in this project - had no representation,
    # while "backend X is broken" did. Backend now takes an array.
    #
    # Three cells say the same thing here, and the Note has to say so before a reader draws the
    # wrong conclusion: three reds does not mean three backends are wrong. It means one stdlib
    # function is wrong and every engine executes it correctly. A fix turns all three green at once,
    # which is why this is one entry and not three.
    '53_reverse_utf8_chars' = @{
        Backend = @('interp','cpp','self')
        Kind    = 'DIFF'
        Owner   = 'miko-stdlib'
        Task    = 'T20'
        Note    = 'core.string.reverse reverses bytes instead of characters, so reverse("中文") returns the six bytes 87 96 E6 AD B8 E4 - which is not valid UTF-8 at all. SINGLE ROOT CAUSE IN stdlib/core/string.miko, NOT IN ANY BACKEND: the function walks byte indices through char_at, so every engine runs the same wrong loop and reports the same wrong answer. All three engines print exactly true|false|false|false - identical to the character - and the ASCII control reverse("abc") == "cba" passes on all three, which is the evidence that this is one source-level defect faithfully executed three times rather than three backend defects: a backend that had lost the ability to reverse correctly would also fail the ASCII case. Nothing in the gate asked about code point semantics before this case existed, which is why the suite was green while the function was wrong.'
    }
}
