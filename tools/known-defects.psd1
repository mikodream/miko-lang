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
    # Entries are keyed by case name. Backend is an array of interp, cpp, self: one entry
    # can name several engines, because "one source defect that every engine reproduces
    # faithfully" is the most common defect shape here and the single-valued form could
    # not express it. The stale check loops over the array and reports one note per
    # backend, so a multi-backend entry is not silently exempt from expiry.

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

    # 56_struct_copy_size is gone, and this time a measurement removed it. The authorization is
    # the binary, not an opinion that the code looks fixed:
    #
    #   binary   build-vs-llvm/Release/miko.exe
    #   sha256   e75b4e9e52c01d5da0e3263ec518d75c9ac578af5043a4e482707fae99f3c959
    #   bytes    36385792   mtime 2026-11-30 07:08:20
    #   build    HEAD = BUILDINFO = --version = 0e24134cfc75
    #   reading  56 ok ok ok pass, cpp included
    #   signal   STALE-LEDGER printed "ledgered as known DIFF on cpp but it now passes"
    #
    # The previous removal was on a claim: the fix was in the source but the binary this gate runs
    # was 46 minutes older, so nothing had measured it and the case had to stay red. That is the
    # distinction worth keeping: an entry leaves this ledger when a current binary says the case
    # passes, and not when someone reads the diff and concludes it should. The instrument said so
    # this time, which is the whole difference.
    #
    # T37's fix, for the record: the module carried a target triple and no data layout, so layout
    # queries went through an empty layout where i64 is four-byte aligned; a { bool, i64 } struct
    # is 16 bytes and was copied with 12, and the same empty layout is why the IR said
    # "store i64 ..., align 4". One defect reported twice. The layout now comes from the target's
    # TargetMachine.
    #
    # Cross-platform note kept because it outlives the fix that hid it: { bool, string } was the
    # same shape and passed only because Windows heap addresses fit in 32 bits. That did not prove
    # anything about 64-bit Linux, and it never would have.

    # 53_reverse_utf8_chars was here and has been FIXED, not moved elsewhere. It was the first
    # entry in this ledger to carry more than one backend, and it is worth keeping the record of
    # what its removal measured, because "the case passes now" is the weakest possible reason to
    # delete an entry:
    #
    #   before the fix  interp/cpp/self all DIFF, all printing true|false|false|false
    #   after  the fix  interp/cpp/self all pass
    #   removal signal  the harness printed STALE-LEDGER three times - once per backend - which
    #                   is the check that could never fire before miko-toolchain changed the stale
    #                   path from indexing a hashtable by Backend to looping over it. With an array
    #                   Backend the old code indexed $verdicts[$array], got nothing, and reported
    #                   nothing. Measured: 0 notes on the old script, 3 on the new one.
    #
    # The fix is in stdlib/core/string.miko: reverse now steps back over continuation bytes to find
    # each character's start and emits its bytes in order, and reverse_bytes keeps the old
    # byte-wise behaviour under a name that says so. The case stays - it asserts code point
    # semantics, which is exactly what was missing from the gate while this was broken.

    # 58 and 59 were created on 2026-11-30 as the first cases to write down a shape that the gate
    # had never asked about: an array whose element is a struct. Both are red today by design. They
    # exist to turn a silent wrong answer into a visible red cell, and until they existed neither
    # column was red for this shape - which is why the defect survived.
    #
    # Removal rule, same as 56: a reading on a current binary authorizes deletion. Not a diff that
    # looks fixed, not a claim from the seat doing the work. T47a and T47b are done when the cases
    # pass on all engines they name, and not before.

    '58_struct_array_no_pointer' = @{
        Backend = 'cpp'
        Kind    = 'DIFF'
        Owner   = 'miko-runtime'
        Task    = 'T47a'
        Note    = 'An array of pointer-free structs is supposed to work: docs/T16_PLAN.md puts [T; N] with a pointer-free T on the original malloc path with no overhead, so this is the case that shape is entitled to. Measured 2026-11-30 on interp=ok, cpp=DIFF, self=REJECT. cpp compiles it and reads back garbage: writing {11,22}{33,44}{55,66} into [Wide{i64,i64}; 3] and reading back by index gave 4297063168 / 0 / 4297063184 / 140718370100033 / 4297063200 / 0 - the first field of each element looks like an address and the second is zero, with no diagnostic. Two element widths are covered on purpose: {i64,i64} is aligned and a stride bug can survive it by accident, while {i64,i32} is 16 bytes with 4 bytes of tail padding and an element size summed from declared field widths (12) walks through it wrongly from the second element on. Values are distinct and non-zero in every field because all zeros cannot distinguish "never written" from "written correctly", and that ambiguity is exactly what cpp returns today. NOT LEDGERED BUT ALSO FAILING: self rejects this same case with "error: array of length 3 initialised with 6 element(s)" - it counts struct FIELDS as array ELEMENTS. That is a second, different defect, and this entry cannot record it: Kind is a single value and self fails as REJECT while cpp fails as DIFF, so naming self here makes the entry match neither backend (measured: "58 [self: ledger expects , got REJECT]"). Reported rather than papered over; either Kind becomes per-backend, or the field-count defect gets its own case name.'
    }

    '59_struct_array_with_pointer_rejected' = @{
        Backend = 'cpp'
        Kind    = 'ACCEPTED'
        Owner   = 'miko-runtime'
        Task    = 'T47b'
        Note    = 'An array whose element type holds a managed pointer must be refused at compile time in Miko terms. Measured 2026-11-30: cpp accepts the program with no diagnostic and the resulting binary dies with exit -1073741819 (0xC0000005, access violation) - so the compiler hands the user a crash instead of a rejection. self rejects, but the rejection is the field-count bug described in 58 ("array of length 2 initialised with 4 element(s)") and therefore is not evidence about pointer safety; the case does not count that as the boundary being honoured. interp is excluded deliberately and that exclusion is the content of the case: the interpreter has no collector, so nothing can be freed, so it runs this correctly - an engine boundary, not a type boundary, the same stance 44_vec_struct_element_rejected takes and the same wording it uses, "declines rather than corrupts". The rejection must arrive as a Miko compile error; a clang message about LLVM struct types is the error being outsourced, not reported.'
    }
}
