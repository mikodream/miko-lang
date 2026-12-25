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

    # REMOVED 2026-12-12: '58_struct_array_no_pointer' and '63_struct_array_pointer_literal_init'.
    #
    # Both were ledgered on cpp because an array of structs read back the ADDRESS of the element
    # instead of its contents. The mechanism was one missing branch, not two: a struct value in
    # this backend is an address (ValueInfo::isAddress), convertValue passes a same-typed value
    # straight through, and the two assignment forms did `CreateStore(address, elementPtr)` -
    #
    #     IndexAssignStmt   w[0] = Wide { ... }            store ptr %struct.literal, ptr %array.index
    #     ArrayExpr         let w = [Wide { ... }, ...]    same, once per element
    #
    # The statement-level path (`p = Point { ... }`) already had the aggregate branch, which is
    # why the defect looked like "some initialisation forms work and some do not" - it was never
    # about the form, it was about which of the three code paths had been given the branch.
    #
    # The reading that authorises removal is on the current artifact and it is the pair that
    # matters: pre-fix cpp printed 724785167296 / 0 / 724785167312 / 0 for case 96 (addresses,
    # 16 bytes apart) and post-fix prints 11 / 22 / 33 / 44, with the IR changing from
    # `store ptr` to `call void @llvm.memcpy.p0.p0.i64(..., i64 16, ...)`. difftest itself raised
    # STALE-LEDGER for both entries, which is the instrument saying the same thing.
    #
    # 60 also gained cpp-llvm in its backends= declaration in the same change, and for the same
    # reason: it had omitted cpp because this defect made cpp fail, and once cpp passes the
    # omission is a stale claim. difftest raised UNEXPECTED-PASS on it, which is the same
    # announcement from the other direction. Three declarations moved because one branch was
    # added - discipline 95: a capability boundary moves on readings, not on a diff.
    #
    # What is NOT covered here and remains open: `[T; N]` where T holds managed pointers, and
    # arrays of arrays. Those are asserted in 61 and in their own cases; this entry is gone
    # because the pointer-free shape it named now works, not because the general question closed.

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

    # REMOVED 2026-12-07 by T55 S6: '64_i32_arithmetic_wraps'.
    #
    # It was known DIFF on interp. The reading that authorises removal, on the current
    # binary: interp prints add=-2147483648 / sub=2147483647 / mul=-2 / neg=-2147483648,
    # all four lines matching .expected, and difftest printed STALE-LEDGER saying it was
    # ledgered as known DIFF on interp but now passes.
    #
    # S6 is what removed it: the interpreter now reads the result type Sema writes on the
    # expression node and wraps a 32-bit result at 32 bits. The unary-minus line is why the
    # annotation sits on Expr rather than on BinaryExpr - `-min` is a UnaryExpr, and an
    # annotation only on binary nodes left that line at 2147483648 after the first attempt.
    #
    # The case stays and must keep passing. What its green still does not say: it compares
    # values, so a backend storing 64 bits and masking on every read would also pass. The
    # width itself is 89 for arithmetic and 93 for division.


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

     # 67 and 87 are gone, and that is the point of both of them. They were written to
     # describe a defect that all three engines had in different ways; T55 S1 fixed the
     # cpp half, S2 the interp half, S3 the self half, so there is no shorter entry to
     # leave behind. The cases stay in tests/diff and must keep passing on all three
     # engines: a literal that does not fit its declared type is now refused by the type
     # checker in both front ends, with the same wording.
     #
     # What the entries recorded, kept because it is the reason the cases exist: cpp used
     # to refuse them from codegen ("cannot convert 'i64' to 'i32' in native codegen"),
     # which reports an internal conversion rather than "this value does not fit" and
     # arrives after type checking has already said the program is fine; interp and self
     # accepted them outright, and the variable then held a number outside its own type.
     # 87 covered the return position precisely so that a fix touching only declarations
     # would leave a red cell - it did its job in S2, when `return 2147483648;` was the
     # last thing interp still took.

    # REMOVED 2026-12-07 by T55 S6: '78_i32_min_div_neg_one_direct'.
    #
    # It was known DIFF on interp (the self half had already been narrowed away in S0).
    # Reading on the current binary: interp prints -2147483648 and difftest raised
    # STALE-LEDGER for this entry.
    #
    # Worth recording why the interp half needed the toI32 guard to be SCOPE-limited
    # rather than extended: applyBinary already threw "integer overflow in /" for the
    # 64-bit pair INT64_MIN / -1, and the tempting move was to reuse that guard for i32.
    # That would have made this line a diagnosed error instead of a wrapped value, and
    # would have turned 78 green only by refusing to answer. The guard is now conditioned
    # on !toI32, so the i32 boundary wraps and the 64-bit boundary still reports.


    # ------------------------------------------------------------------------
    # 92 is the one entry here that was ADDED by T55 rather than found already red.
    # It is not a regression: no earlier case ever covered this shape, so known
    # going 8 -> 9 on the day it is added records a newly identified pre-existing
    # defect, not a case that got worse. The distinction matters at acceptance
    # time, so it is written down instead of left to be inferred.
    #
    # Why the shape needed a case at all: 64 pins wrapped values and 83 pins the
    # shortest wrap, but both end at print, so a backend can produce every one of
    # those values correctly while its intermediate steps are 64 bits wide - the
    # final truncation hides the width. Here the overflowing sum is never stored:
    # it feeds a comparison directly, so the width cannot hide behind a trunc.
    # self went from 1 to 0 in S5a for exactly that reason, and nothing was
    # watching the transition. interp is still 1.
    #
    # S6 acceptance cell: when interp's i32 arithmetic, division and comparison
    # all hold in 32 bits, the interp column here turns 0 and this entry leaves.
    # REMOVED 2026-12-07 by T55 S6: '92_i32_overflow_comparison_after_wrap'.
    #
    # Added by S5b and removed one step later, which is the shortest life any entry here
    # has had, so the accounting is stated plainly: known went 8 -> 9 when it arrived and
    # 9 -> 4 when it left. The rise recorded a newly identified pre-existing defect; the
    # fall records that S6 fixed it along with the four that predated it. Neither movement
    # was a regression.
    #
    # Reading on the current binary: interp prints 0, matching .expected on all three
    # engines, and difftest raised STALE-LEDGER for this entry.
    #
    # The case stays. It remains the only one where an overflowing i32 is consumed by a
    # comparison rather than stored or printed, so it is still the cell that catches a fix
    # which masks at assignment and leaves intermediates wide.


    # REMOVED 2026-12-07 by T55 S6: '83_i32_wrap_interp_witness'.
    #
    # It was known DIFF on interp. Reading on the current binary: interp prints
    # -2147483648 and difftest raised STALE-LEDGER for this entry.
    #
    # The case stays, and its role changes exactly as designed: it was written to be the
    # frozen four-line witness that no later fix could quietly rewrite, so it is now the
    # frozen four-line regression guard. It says nothing about storage width - that was
    # always stated in its own header and is 89's subject.


    # REMOVED 2026-12-07 by T55 S6: '84_i32_div_min_by_neg_one_interp'.
    #
    # It was known DIFF on interp. Reading on the current binary: interp prints
    # -2147483648 and difftest raised STALE-LEDGER for this entry.
    #
    # Its original justification is worth keeping because it was about the INSTRUMENT:
    # 65 could not cover interp by construction (it declared backends=cpp-llvm,self-llvm),
    # and a legitimate n/a is invisible - it never goes red, never goes stale, and the gate
    # never mentions it. 84 existed so the interp half of the INT_MIN/-1 boundary had a
    # case at all.
    #
    # That premise has now moved: 65 itself declares interp as of this same step, because
    # difftest reported interp on 65 as UNEXPECTED-PASS. So the boundary is now covered
    # twice, once by a case that names all three engines (65) and once by the case that
    # was written because it could not.


    # 87 is gone as of T55 S3, for the same reason as 67: self now refuses the return
    # position too, so the case passes on all three engines and there is no shorter
    # entry to leave. Both cases stay in tests/diff and must keep passing.
    #
    # The pairing above is what made that possible to check and is kept as the record:
    # 68 requires -2147483648 to be accepted, 87 requires 2147483648 to be refused. A
    # later change that widens the rule until it accepts everything turns 87 red; one
    # that narrows it until INT32_MIN is refused turns 68 red. Neither can be satisfied
    # alone, which is the whole reason they were written as a pair.

    # ------------------------------------------------------------------------
    # Added 2026-12-24 (T124). 47_stringmap_across_gc and its minimal witness
    # 299_vec_string_created_in_callee_survives_gc both lose their elements on cpp.
    #
    # What was measured, in this order, because the order is what identified it:
    #
    #   47   interp 32|79|49|217, cpp 32|6||217 (and 32|3||217 on a different build),
    #        self n/a. The map keeps its keys but the stored values read back empty,
    #        and map_get returns "" for keys that are still present.
    #   298  a vec<string> created in main and held in a struct field SURVIVES the
    #        same 150k-allocation pressure: 79 / 49 / 217 on interp and cpp. So the
    #        struct field and the vec header are not the problem by themselves.
    #   299  the same vec<string>, same struct, created inside a callee and returned:
    #        cpp prints a garbage length sum and a corrupt element. This is the
    #        minimal shape, which is why the entry names a callee-returned aggregate
    #        rather than "StringMap is broken".
    #
    # Ruled out by measurement, not by inspection:
    #
    #   - Not introduced by the 2026-12-24 lexer/codegen work: with src/, runtime/,
    #     compiler/ and include/ stashed back to HEAD and the binary rebuilt, 47 still
    #     failed (32|3||217). The failure predates the working tree.
    #   - Not an optimization level: 299 compiled directly at --opt 0 and --opt 2 both
    #     print 79 / 49 / 217 correctly.
    #   - Not a missing scan callback: the IR calls
    #     miko_gc_alloc_object(i64 24, ptr @miko_gc_scan_vec) for these headers, so the
    #     vec header is a collector object and does carry a scan hook.
    #
    # CORRECTED 2026-12-25. The paragraph above used to end with a guess - that the
    # root is an aggregate kept in registers where a conservative stack scan cannot
    # see it. That guess was wrong, and the way it was falsified is worth keeping
    # because two earlier "measurements" in this same investigation were also wrong.
    #
    # The trigger is the ENVIRONMENT, not the toolchain. Same binary, two shells:
    #
    #   plain PowerShell       0 of 20 runs bad
    #   after vcvars64.bat    20 of 20 runs bad
    #
    # and the corrupted value is 0x9F9F9F9F9F9F9F88 - eight bytes of 0x9F, which is
    # MIKO_GC_POISON_BYTE, written by miko_slab_release when a chunk is freed. So the
    # program reads a string that the collector already released: a use-after-free,
    # not a lost root. Two knobs settle it:
    #
    #   MIKO_GC_NO_FREE=1   -> 0 of 10 bad (nothing is freed, nothing can be stale)
    #   static CRT link     -> 0 of 10 bad (the different heap layout stops hiding it)
    #
    # Two traps in getting here, both mine, both recorded so the next reader does not
    # repeat them:
    #
    #   1. A first pass at MIKO_GC_STRESS reported 10/10 failures. That was wrong:
    #      `2>&1 | Select-Object -First 1` captured the runtime's own knob warning
    #      from stderr and compared it against "79". Measuring stdout only showed
    #      0/10 under the same knob.
    #   2. A pass at adding a 20 KB environment filler reported 10/10, which looked
    #      like an environment-size effect. That was `cmd /c "set FILLER=...&& ..."`
    #      hitting the command-line length limit and failing to launch at all.
    #      Re-run with PowerShell env, the same filler gave 1/10.
    #
    # What the defect actually is, stated as what is known and what is not: a string
    # reachable from a vec that crosses a call boundary is released while still live.
    # The poison byte proves the release happened; it does not yet prove WHERE the
    # root was dropped. 299 is the reduction that narrows it to "created in a callee,
    # returned in a struct" - 298, identical but created in main, is green - so the
    # scan callback on the header is not the missing piece (the IR does pass
    # miko_gc_scan_vec) and the caller-side root for a returned aggregate is the
    # prime suspect.
    #
    # FURTHER 2026-12-25: a first fix attempt did not work, and the reason is worth
    # recording because it rules out the obvious repair. Marking the
    # `aggregate.rvalue` store volatile DOES survive optimisation - verified in the
    # emitted IR as `store volatile %miko.Holder %0, ptr %aggregate.rvalue` - and the
    # case still fails. So the alloca was not the only place the root vanishes.
    #
    # The environment is not a red herring after all, and it is a *layout* effect.
    # Applying the vcvars variables inside one PowerShell process reproduces the
    # failure without any cmd involvement, and padding the environment block decides
    # it outright on one fixed binary:
    #
    #   pad  0 KB -> 1 of 8 bad      pad  8 KB -> 8 of 8 bad
    #   pad  4 KB -> 0 of 8 bad      pad 16 KB -> 8 of 8 bad
    #   pad  32 KB -> 0 of 8 bad
    #
    # A non-monotonic curve like that is what a scan-range or alignment threshold
    # looks like, not what a missing allocation looks like. Combined with NO_FREE
    # turning a known-failing layout (pad 8 KB) from 8/8 bad to 0/8 bad, the two
    # facts together say: the object IS freed while live, and whether the stack scan
    # finds the root depends on where the root lands.
    #
    # FURTHER AGAIN 2026-12-25: the volatile-on-aggregate fix IS in the tree and it
    # helps, but it is not sufficient, and the entry stays for that reason.
    #
    # What it does: at pad 8 KB, the failure rate went from 8/8 bad to 0/20 bad for a
    # binary produced by `miko --compile` directly. That is a real improvement caused
    # by the change - the volatile store survives into the IR
    # (`store volatile %miko.Holder %0, ptr %aggregate.rvalue`) and its absence
    # reproduced at 8/8.
    #
    # Why the entry stays: the binary difftest produces from the SAME IR fails at
    # 20/20 under the same pad 8 KB, while a binary I link from that IR myself passes
    # at 0/15. Both are linked with gcc, both import the same api-ms-win-crt-* set,
    # and the .ll files hash identically (58DB80A804928C7C). Copying difftest's
    # binary elsewhere does not change its behaviour (9/10 bad), so it is not the
    # path either. Something about how that binary is produced differs from my
    # reproduction, and that difference is not yet identified.
    #
    # That unresolved gap is the honest state of T124. Do not delete this entry
    # because the direct-compile path looks fixed: the harness still says DIFF, and
    # the harness is the customer here.
    #
    # 2026-12-25, closing report on this attempt. Everything below was measured, and
    # the conclusion is about the *shape* of the defect rather than a fix:
    #
    #   - The two binaries difftest and I produce from the same IR differ in exactly
    #     four bytes, all in the PE header: TimeDateStamp at 0x88 and CheckSum at 0xD8.
    #     `dumpbin /disasm` output for the two is identical line for line (22761 lines,
    #     2 differing lines, both the file-name header). The code is the same code.
    #   - difftest's binary fails 20/20 at pad 8 KB; mine passes 0/15 from difftest's
    #     own .o. Linking their .o with `gcc` and clarifying inside or outside vcvars
    #     makes no difference (0/15 either way).
    #   - I reproduced difftest's launch path exactly - Invoke-MikoCaptured with the
    #     same injected environment, the same WorkingDirectory, the same TMP/TEMP - and
    #     got 0/10. Replaying the full injected env in-process: 0/10. A separate pwsh
    #     host: 6/6 ok.
    #   - The failure rate moves with things that are not program inputs at all: from
    #     WorkDir it is 1/10, from RepoRoot 0/10, and the harness's own host hits it
    #     reliably.
    #
    # So T124 is not "a root is missing in one place". It is a use-after-free whose
    # *probability* depends on the host process's heap and stack layout, and the
    # harness happens to be a layout that exposes it while my reproducers are layouts
    # that hide it. Two consequences worth carrying forward:
    #
    #   1. Judging a fix by "does difftest pass" is the only honest test, because the
    #      harness is the layout that reproduces. Local reproducers are not evidence.
    #   2. The search should move to the collector itself - specifically whether a
    #      stack slot that holds a live root can fall outside the scanned range for
    #      some layouts - rather than to more codegen volatiles.
    #
    # The volatile-on-aggregate change stays: it is a real root that was genuinely
    # missing, it is visible in the IR, and it demonstrably changed the rate. But the
    # entry stays open.
    #
    # 299 is kept as the witness inside the suite for the same reason 58/59/60 were:
    # the red cell is the instrument telling the truth about a shape nothing else
    # covers. When the root stops depending on register allocation, both entries go
    # and both cases must stay green.

    '47_stringmap_across_gc' = @{
        Backend = 'cpp'
        Kind    = 'DIFF'
        Owner   = 'miko-codegen'
        Task    = 'T124'
        Note    = 'StringMap keys survive the collection but every stored value reads back empty; the vec<string> headers are GC objects with a scan hook, so the loss is at the root, not at the scan. Minimal witness is 299.'
    }

    '299_vec_string_created_in_callee_survives_gc' = @{
        Backend = 'cpp'
        Kind    = 'DIFF'
        Owner   = 'miko-codegen'
        Task    = 'T124'
        Note    = 'Minimal shape for T124: the same vec<string> in the same struct survives when created in main (298) and is collected when returned from a callee (299).'
    }
}
