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
}
