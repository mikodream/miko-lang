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

    # REMOVED 2026-11-30: '60_struct_array_literal_field_count'.
    #
    # It was known REJECT on self: a front-end count that flattened struct fields into
    # elements before comparing against the declared length, then reported the flattened count
    # as element(s) - a diagnostic naming its own measurement wrongly, 4 fields reported as 4
    # elements of an array of length 2.
    #
    # Gone because 4112f50 (check every struct literal on a line, not only the first one) fixed
    # the count, and the reading that authorises removal is on the current artifact: after the
    # rebuild to self 161e12cc, case 60 reads ok on interp and self, and difftest itself raised
    # STALE-LEDGER saying it was ledgered as known REJECT but now passes.
    #
    # The shape of the removal is kept rather than the whole block being deleted, because the
    # same commit is why 58 and 63 gained self-llvm in their backends= declarations: 60 was the
    # reason self was omitted from both, and once 60 stopped rejecting, each omission was a
    # stale claim. One fix, three declarations moving, and the ledger had to move with them.
    # That is discipline 95 in one place - a capability boundary moving is announced by
    # readings on the current artifact, not by the diff.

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
        Backend = @('cpp', 'cpp')
        Kind    = @('RUN', 'DIFF')
        Owner   = 'miko-runtime'
        Task    = 'T47a'
        Note    = 'Deleting 59 would have deleted a real defect with it, so this case keeps it. An array of pointer-bearing structs initialised with a LITERAL reads back wrong on cpp, while the same declaration initialised by function calls is correct - so the initialisation form decides the answer, on one element type, in one backend. The mechanism is the one 58 records: element values are read out of storage that was never written. It belongs to T47a rather than to a task of its own, and the display kind is RUN rather than REJECT because nothing is refused at compile time - the program compiles, runs, and answers wrong. Measured 2026-11-30, and the symptom is not even stable, which is itself part of the finding. Direct runs of a locally built binary, five times identically: "lit=/" with "lit_flag=false,true" where true,false was written - empty strings AND the two elements fields crossed over. Under difftest, which builds the same source its own way: "out of memory allocating string of 140696503931004 bytes", exit 1. Two symptoms, one cause: what appears depends on what garbage happened to be there and on how the build laid the stack out. The number 140696503931004 has the shape of an address, the same family as the 140718370033 that 58 reports, which is consistent with a pointer being read where a length belongs. Empty strings are worse than garbage for diagnosis: garbage announces itself, while an empty string looks like a normal value and sends the reader to inspect their input. The case carries the function-call form in the same program as a control, so a failure of the literal line cannot be blamed on the element type or on pointer handling in arrays generally. self is not named here: it rejects the program with the field-count bug from 60, which fires before any of this applies.'
    }

    # T55 entries, added 2026-11-30. The ruling: i32 means exactly 32-bit two's complement.
    # Five cases were written FIRST and are red today, on purpose - they are the witnesses for a
    # change that no existing case can judge. Measured: 63 cases existed, 3 mention i32 at all,
    # and none of the three does i32 arithmetic that could overflow, so nothing in the suite
    # would notice this change in either direction.
    #
    # Split by failure kind rather than by subject, because the ledger carries one Kind per case.
    # 64 and 66 are the two engines whose values escape the width, and they fail alike. 65 is cpp
    # dying at the division boundary, a different kind. 67 and 68 are the two sides of one
    # literal boundary: a value that must be refused, and a type minimum that must be accepted.
    # Measured while splitting: putting cpp and the interpreters in one case produced DIFF and
    # RUN in the same cell, which no single entry can record.
    #
    # Removal rule, unchanged: a reading on a current binary authorizes deletion.

    '64_i32_arithmetic_wraps' = @{
        Backend = @('interp', 'self')
        Kind    = 'DIFF'
        Owner   = 'miko-runtime'
        Task    = 'T55'
        Note    = 'i32 must mean exactly 32 bits, so overflow wraps. Four shapes are pinned: max+1, min-1, max*2 and unary minus at the minimum. cpp already produces all four correct values and passes; interp and self both escape the declared width and fail identically, because they share one implementation choice - i32 is stored as 64 bits and arithmetic runs at 64 bits, so the result simply leaves the type. Measured today: interp and self give 2147483648 for max+1, -2147483649 for min-1, 4294967294 for max*2 and 2147483648 for -min. Every one of those is outside the range of the type the variable is declared to be, and no diagnostic says so. Two engines agreeing here is not evidence: they agree because they made the same choice, not because the choice is right. The unary minus line is the one that matters for T52, whose abs_i32 body is exactly that operation. interp half is src/runtime/Interpreter.cpp applyBinary plus the missing static type on BinaryExpr in include/miko/ast/Ast.h; self half is compiler/codegen_ll.miko, where coerce_i64 is applied to both operands before every arithmetic operation - that call is the mechanism behind its at-least-32-bit behaviour. What this case cannot see: it compares results, so a backend that kept 64-bit storage and masked on every read would pass while every intermediate step is still the wrong width. That needs the IR side, not stdout.'
    }

    # REMOVED 2026-11-30: '65_i32_division_at_min'.
    #
    # It was known RUN on cpp: INT_MIN / -1 died with exit -1073741675 (0xC0000095
    # STATUS_INTEGER_OVERFLOW) and no output, because LLVM sdiv i32 of exactly that pair is a
    # poison value rather than a defined wrap.
    #
    # Gone because C1 (5ed8fcd) branched around the pair before the division executes, and the
    # reading authorising removal is on the current driver, f49a5658 built 09:25:13: case 65
    # reads ok on cpp with rem=0 and div=-2147483648, and difftest raised STALE-LEDGER saying it
    # was ledgered as known RUN but now passes.
    #
    # This is the first T55 entry to leave. The case itself stays: 65 is green now and remains
    # the only witness for the division boundary, because any quotient other than INT_MIN / -1
    # lands inside i32 anyway - the boundary is the single place where division could overflow,
    # which is exactly why it needed a name of its own.

    # REMOVED 2026-11-30: '66_i32_division_width'.
    #
    # It was known DIFF on interp and self: min / -1 returned 2147483648 from an i32. That is
    # now 78's subject, in a form with no widen() helper to argue about.
    #
    # The entry goes because the case was rewritten, not because the defect was fixed - the
    # defect is still there and 78 still catches it. 66 now tests something that is green on
    # all three engines: the sign convention of integer division, quotient truncated toward
    # zero and remainder carrying the dividend sign, with the four sign combinations where
    # truncation and flooring genuinely disagree. Green today means it is a regression guard,
    # and a ledger entry saying known-broken would be a false statement about a passing case.
    #
    # Its old reason to exist had already been cancelled: it was split from 65 because cpp died
    # there (a RUN) while the interpreters printed a wrong number (a DIFF), and one ledger entry
    # cannot hold two Kinds. C1 removed that premise - see discipline 228, which this pair is
    # the example for.

    '67_i32_literal_out_of_range' = @{
        Backend = @('interp', 'self')
        Kind    = 'ACCEPTED'
        Owner   = 'miko-frontend'
        Task    = 'T55'
        Note    = 'A value that does not fit its declared type must be refused at compile time. let x: i32 = 2147483648; is accepted by interp and self today, and the variable then holds a number outside its own declared type - measured, it prints 2147483648 from an i32. cpp refuses it, so cpp passes this case, but for the wrong reason and in the wrong place, which is recorded here because a case cannot see either. Wording: cpp says "cannot convert i64 to i32 in native codegen", which reports an internal conversion rather than "this value does not fit in i32" - same family as 60, where a diagnostic named the wrong quantity. Position: the refusal arrives in codegen, after type checking has passed, so the type system did not catch an ill-typed program, the backend did; the fix is specifically that sema must catch it. difftest compares program output and cannot assert a message or a refusal site, so both requirements live in docs/T55_IMPLEMENTATION_PLAN.md and are checked by reading. Fix sites: the C++ Sema range check for the interp and cpp paths, and the self-hosted front end separately, since it carries its own type checking in compiler/.'
    }

    '68_int32_min_literal' = @{
        Backend = 'cpp'
        Kind    = 'REJECT'
        Owner   = 'miko-runtime'
        Task    = 'T55'
        Note    = 'A type minimum must be writable, and today on cpp it is not. -2147483648 parses as unary minus applied to 2147483648, that literal does not fit in an i32 so it becomes i64, and cpp refuses to narrow it back: "cannot convert i64 to i32 in native codegen". Measured on all three: let x = -2147483648 works everywhere because x is inferred i64; let x: i32 = -2147483648 is refused by cpp; fn f(): i32 { return -2147483648; } is refused by cpp with the same message. So a program that needs INT32_MIN as data cannot compile at all on cpp, and the only workaround is to write -2147483647 - 1 and let arithmetic land on it. Every probe written while investigating T55 used that workaround, and it took until now to notice the workaround was evidence rather than style. This case is why the fix has to decide whether the sign participates in typing a literal: if it does not, the documented advice becomes "write arithmetic to reach your own type minimum". It is also the other side of 67 - 2147483648 must be refused as i32 while -2147483648 must be accepted as i32, and both follow from one boundary. Both the initialiser form and the return-value form are in the program because cpp refuses them through different code paths, and a fix covering one would leave half a type minimum expressible, which is worse than none because it would look like it worked.'
    }

    '78_i32_min_div_neg_one_direct' = @{
        Backend = @('interp', 'self')
        Kind    = 'DIFF'
        Owner   = 'miko-runtime'
        Task    = 'T55'
        Note    = 'The smallest program for this defect: INT_MIN / -1 computed in i32 and printed from that same i32, with no widening helper and no arithmetic after the division. interp and self print 2147483648, which is outside the type that produced it - a contradiction needing no comparison across engines and no knowledge of what widening should do. cpp prints -2147483648 and passes, since C1 (5ed8fcd) branched around the boundary pair. It exists alongside 65 and 66 because both of those reach to_string_i64 through a widen() helper, which leaves a reader room to argue that the helper is what made the value large; here there is no middle. Measured 2026-11-30 on driver f49a5658: interp 2147483648, cpp -2147483648, self 2147483648. The strongest available statement would fail on the STORAGE width rather than on the value - a program correct in result while the type is still 64 bits - and that cannot be written in this language: a wrong width surfaces either as a wrong value, which is this case, or in the emitted IR, which is not a diff case. INT_MIN is spelled -2147483647 - 1 because a literal cannot reach it on cpp, which is 68.'
    }
}
