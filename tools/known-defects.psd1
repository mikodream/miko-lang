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
}
