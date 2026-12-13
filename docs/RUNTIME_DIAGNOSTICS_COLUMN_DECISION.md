# Runtime diagnostic location column decision

Status: decision submitted for Team Lead approval. This is a format decision only. It does not modify runtime, self-hosted codegen, tests, or checkers.

## Decision

Choose **A**. Runtime guard diagnostics use a two-part location

```text
 --> <file>:<line>
```

The runtime location carries the source path and source line that the existing compiler pipeline actually knows. It does not emit a fabricated column.

The complete compatibility shell for this batch is therefore

```text
error: division by zero
 --> tests/diff/11_div_zero.miko:3
```

`stdout` remains empty and the runtime failure exit code remains 1. An owning diagnostic caller may add a source line and caret when it has the source text, but it still does not add a column that the runtime did not receive.

## Evidence

- `compiler/codegen_ll.miko::dwarf_finish` tracks only `pending_line` from `;@miko <line>`.
- The existing `!DILocation` construction uses `column: 0` for every instruction.
- The marker has no column field and no current emitter site passes a column to the marker.
- `pending_line:0` would present an unknown value as a real column.
- `pending_line:1` would invent a location and violate the no-fabrication rule.

The current pipeline therefore supports a verified line and no verified column. There is no evidence supporting B. C would require changing marker production at every relevant emit site and becomes a separate compiler instrumentation batch.

## Cost and boundary

This decision keeps R3 within its approved boundary. R3 changes only the `dwarf_finish` placeholder resolver after R2 is accepted. It does not modify `emit_runtime_check`, marker production, `GenState`, or guard call sites.

The cost is a deliberate granularity difference. Static diagnostics retain `file:line:column` because the frontend has token spans. Runtime guard diagnostics retain `file:line` because the generated guard currently has only a statement line. `docs/ERROR_MODEL.md` must record this distinction before the documentation batch is approved.

`tools/runtime-diag.ps1` must match the location line as ` --> file:line` and reject a fabricated third numeric segment. It must still reject a missing path or line. Existing `tools/static15.ps1` remains unchanged because it validates static diagnostics only.

## Future column extension

A future C decision may extend markers to `;@miko <line> <column>` or another stable representation. That work must be independent of R3 and must include

- updates to all marker emit sites
- a new bootstrap hash baseline
- three-generation bootstrap verification
- cross-platform path/hash verification
- runtime and static diagnostic matrix updates

Until that batch is approved, `column: 0` remains an internal DWARF unknown value and is never rendered as `:0`.
