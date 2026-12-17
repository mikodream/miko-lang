# t93-dbgcount.ps1 - structural count for T93: functions whose `define` advertises a
# location but whose body carries none.
#
# The defect is not "a call is missing !dbg". It is "a function advertises debug
# information it does not have": dwarf_finish gives every `define` a !dbg, but only
# attaches a DILocation to an instruction once a marker has set pending_line. A body
# with a single statement never sees a marker that arrives before its own
# instructions, so the whole body lands with zero !dbg while the header claims one.
# clang reads the header's !dbg as "this body is under debug information", requires a
# location on every inlinable call, and discards the compile unit when it finds none.
#
# This counts the structural property, not clang's warning. The warning count depends
# on whether the callee has a `define` in this unit (inlinability), so it moves with
# unrelated edits; the zero-location count is a property of the emitter alone.
param([Parameter(Mandatory = $true)][string]$IR)

$ErrorActionPreference = "Stop"
$text = Get-Content $IR -Raw
$lines = $text -split "`r?`n"

$total = 0
$withDbg = 0
$zeroLoc = 0
$zeroLocNames = [System.Collections.Generic.List[string]]::new()
$curName = ""
$curHasDbg = $false
$curBodyDbg = 0
$curLines = 0

function Close-Function {
    if ($script:curName -ne "") {
        if ($script:curHasDbg) {
            $script:withDbg++
            if ($script:curBodyDbg -eq 0) {
                $script:zeroLoc++
                $script:zeroLocNames.Add(("{0} ({1} IR lines)" -f $script:curName, $script:curLines))
            }
        }
    }
    $script:curName = ""
}

foreach ($line in $lines) {
    $t = $line.Trim()
    if ($t -match '^define\b') {
        Close-Function
        $total++
        $m = [regex]::Match($t, '^define\b[^@]*@([A-Za-z0-9_.$]+)')
        $curName = if ($m.Success) { $m.Groups[1].Value } else { "<unnamed>" }
        $curHasDbg = ($t -match '!dbg !\d+')
        $curBodyDbg = 0
        $curLines = 0
        continue
    }
    if ($curName -ne "") {
        if ($t -eq '}') { Close-Function; continue }
        $curLines++
        if ($t -match '!dbg !\d+') { $curBodyDbg++ }
    }
}
Close-Function

Write-Host ("ir:                              " + $IR)
Write-Host ("functions (define):              " + $total)
Write-Host ("define carrying !dbg:            " + $withDbg)
Write-Host ("ZERO-LOCATION FUNCTIONS:         " + $zeroLoc)
if ($zeroLoc -gt 0) {
    Write-Host "  named:"
    foreach ($n in $zeroLocNames) { Write-Host ("    " + $n) }
}
exit 0
