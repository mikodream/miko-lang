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

    # 58, 59 and 60 were created on 2026-11-30 as the first cases to write down a shape that the
    # gate had never asked about: an array whose element is a struct. All three are red today by
    # design. They exist to turn a silent wrong answer into a visible red cell, and until they
    # existed no column was red for this shape - which is why the defect survived.
    #
    # Three cases, three mechanisms, three fix sites. That is why 58 cpp and 60 self are separate
    # entries instead of one entry naming both: cpp fails 58 as DIFF (wrong offsets on readback),
    # self fails the same shape as REJECT (an element count computed at the front end, before any
    # code exists). Kind is a single-valued field, so one entry could not carry both - measured,
    # not assumed: naming self in 58 produced "ledger expects , got REJECT" and matched neither.
    # One name per mechanism is cheaper than changing the instrument, and it is also what makes
    # the red say which of the three the reader is being woken for.
    #
    # Removal rule, same as 56: a reading on a current binary authorizes deletion. Not a diff that
    # looks fixed, not a claim from the seat doing the work. T47a, T47b and T50 are done when the
    # cases pass on all engines they name, and not before.

    '58_struct_array_no_pointer' = @{
        Backend = 'cpp'
        Kind    = 'DIFF'
        Owner   = 'miko-runtime'
        Task    = 'T47a'
        Note    = 'An array of pointer-free structs is supposed to work: docs/T16_PLAN.md puts [T; N] with a pointer-free T on the original malloc path with no overhead, so this is the case that shape is entitled to. cpp compiles it and reads back garbage: writing {11,22}{33,44}{55,66} into [Wide{i64,i64}; 3] and reading back by index gave 4297063168 / 0 / 4297063184 / 140718370100033 / 4297063200 / 0 - the first field of each element looks like an address and the second is zero, with no diagnostic. Two element widths are covered on purpose: {i64,i64} is aligned and a stride bug can survive it by accident, while {i64,i32} is 16 bytes with 4 bytes of tail padding and an element size summed from declared field widths (12) walks through it wrongly from the second element on. Values are distinct and non-zero in every field because all zeros cannot distinguish "never written" from "written correctly", and that ambiguity is exactly what cpp returns today. This case asserts results only and says so in its own header: miko-runtime measured `let a: [Cell; 3];` producing `alloca i64`, one scalar rather than three elements, and a backend writing and reading through the same wrong offsets would print the right numbers. The allocation shape is verified on the -emit-ir side (T47a criterion 6: alloca [3 x %struct.Wide]), not here. self also fails this case, as REJECT, for a different reason - see 60, which exists so that each mechanism has its own name.'
    }

    '60_struct_array_literal_field_count' = @{
        Backend = 'self'
        Kind    = 'REJECT'
        Owner   = 'miko-frontend'
        Task    = 'T50'
        Note    = 'The self-hosted front end rejects a legitimate program, and the message it rejects it with is wrong about what it counted: "error: array of length 2 initialised with 4 element(s)". The array has length 2 and the literal has 2 elements; 4 is the number of FIELDS. So struct fields are flattened into elements before the comparison against the declared length, and the flattened count is then reported as element(s) - a diagnostic that misnames its own measurement. Both lengths 2 and 3 are in the case because a count bug that divides evenly for one length would pass with only one. This is a front-end counting defect that fires on the literal alone, before any IR exists, which is why it is not the same entry as 58 even though both involve arrays of structs: 58 is cpp reading through wrong offsets, this is an element count in the front end. cpp is not named in the case, deliberately: it fails the same program for 58 reason, and 58 is where that is written down. The omission is scoping, not a claim that cpp is fine - run this file through cpp and it returns garbage.'
    }

    # 61_struct_array_with_pointer_on_stack is NOT here, and its absence is a finding rather than an
    # oversight: it is green. It replaced 59_struct_array_with_pointer_rejected, which required a
    # rejection for a hazard that measurement could not find. The argument had been inherited from
    # 44_vec_struct_element_rejected, where it is correct - vec's backing store is malloc'd and
    # unscanned - and it was transferred because the two shapes are spelled almost the same. What it
    # actually depends on is where the elements live: vec is heap and unscanned, [T; N] is alloca and
    # conservatively scanned. Same element type, opposite verdicts, and no reading of the declarations
    # distinguishes them. That dependency is written into 61 as its third paragraph (T56), because a
    # safety that holds only while [T; N] cannot be heap-allocated expires the moment it can, and the
    # expiry will arrive looking like a feature rather than a defect.

    '63_struct_array_pointer_literal_init' = @{
        Backend = 'cpp'
        Kind    = 'RUN'
        Owner   = 'miko-runtime'
        Task    = 'T47a'
        Note    = 'Deleting 59 would have deleted a real defect with it, so this case keeps it. An array of pointer-bearing structs initialised with a LITERAL reads back wrong on cpp, while the same declaration initialised by function calls is correct - so the initialisation form decides the answer, on one element type, in one backend. The mechanism is the one 58 records: element values are read out of storage that was never written. It belongs to T47a rather than to a task of its own, and the display kind is RUN rather than REJECT because nothing is refused at compile time - the program compiles, runs, and answers wrong. Measured 2026-11-30, and the symptom is not even stable, which is itself part of the finding. Direct runs of a locally built binary, five times identically: "lit=/" with "lit_flag=false,true" where true,false was written - empty strings AND the two elements fields crossed over. Under difftest, which builds the same source its own way: "out of memory allocating string of 140696503931004 bytes", exit 1. Two symptoms, one cause: what appears depends on what garbage happened to be there and on how the build laid the stack out. The number 140696503931004 has the shape of an address, the same family as the 140718370033 that 58 reports, which is consistent with a pointer being read where a length belongs. Empty strings are worse than garbage for diagnosis: garbage announces itself, while an empty string looks like a normal value and sends the reader to inspect their input. The case carries the function-call form in the same program as a control, so a failure of the literal line cannot be blamed on the element type or on pointer handling in arrays generally. self is not named here: it rejects the program with the field-count bug from 60, which fires before any of this applies.'
    }
}
