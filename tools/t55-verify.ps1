# t55-verify.ps1 — the acceptance definition for T55 (i32 means exactly 32 bits).
#
# This is not a scratch script. A change's acceptance definition outlives the change: after T55
# lands, this keeps the five cases green and keeps the three witness cases unchanged, which is
# what "the width stays enforced" looks like as an executable assertion.
#
# Why it exists: after each of the four implementation steps someone has to check nine cells
# across three engines and confirm that the cells the step was NOT supposed to touch did not
# move. Done by eye, that check degrades into "the ones I expected to turn green did".
# Written as an assertion with exit 1, it cannot degrade that way.
#
#   discipline 160  verification must be expressed as "if (observed != expected) { exit 1 }",
#                   never as "write the observation to the screen"
#   discipline 184  a table listing only the cells that should turn green cannot detect an
#                   out-of-scope change; every cell needs an expected value, including the ones
#                   that must stay exactly as they are
#   discipline 206  the verifier's own reading and the instrument's reading are separate
#                   reports, and the instrument's unrelated red must be reported alongside
#
# Usage:
#   pwsh -NoProfile -File tools/t55-verify.ps1 -Step 0     # before any change
#   pwsh -NoProfile -File tools/t55-verify.ps1 -Step 1     # after cpp INT_MIN/-1
#   pwsh -NoProfile -File tools/t55-verify.ps1 -Step 2     # after self width + zext->sext
#   pwsh -NoProfile -File tools/t55-verify.ps1 -Step 3     # after sema literal typing
#   pwsh -NoProfile -File tools/t55-verify.ps1 -Step 4     # after interp truncation (final)
#
# Exit code: 0 when every cell matches its expected value; 1 otherwise, listing each deviation.
#
# ABOUT REDS THAT ARE NOT T55's. The script reports other tasks' failures separately, and that
# matters more than it looks. Measured 2026-11-30: cases 70-75 (i8/i16/u8/u16/u32/u64 are not
# miko types) fail on self with ACCEPTED, because dist/miko.exe is d7039194, built before the
# fix in 109f124 reached it. Those six are NOT defects, and they must NOT be entered in
# known-defects.psd1 - a ledger entry means "we know it is broken and accept it", and their
# correct ending is to vanish on rebuild. They are a liveness indicator that the shared artifact
# is behind the source: after the rebuild they must read reject and the gate must return to zero
# failures. If they are still ACCEPTED after a rebuild, the rebuild is what is wrong.
#
# A reader who finds six reds here and assumes six defects will go looking for six fixes.

param(
    [Parameter(Mandatory = $true)][ValidateRange(0, 4)][int]$Step
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- 期望表
# 键 = 用例名；值 = @(interp, cpp, self) 的期望格。
# 'n/a' 表示该用例未声明该引擎 —— 它本身也是一个期望值，不许自由漂移。
$table = @{
    0 = @{
        '64_i32_arithmetic_wraps'     = @('DIFF', 'ok', 'DIFF')
        '65_i32_division_at_min'      = @('n/a', 'RUN', 'n/a')
        '66_i32_division_width'       = @('DIFF', 'n/a', 'DIFF')
        '67_i32_literal_out_of_range' = @('ACCEPTED', 'reject', 'ACCEPTED')
        '68_int32_min_literal'        = @('ok', 'REJECT', 'ok')
    }
    1 = @{
        '64_i32_arithmetic_wraps'     = @('DIFF', 'ok', 'DIFF')
        '65_i32_division_at_min'      = @('n/a', 'ok', 'n/a')      # <- 唯一该变的一格
        '66_i32_division_width'       = @('DIFF', 'n/a', 'DIFF')
        '67_i32_literal_out_of_range' = @('ACCEPTED', 'reject', 'ACCEPTED')
        '68_int32_min_literal'        = @('ok', 'REJECT', 'ok')
    }
    2 = @{
        '64_i32_arithmetic_wraps'     = @('DIFF', 'ok', 'ok')      # <- self 转绿
        '65_i32_division_at_min'      = @('n/a', 'ok', 'n/a')
        '66_i32_division_width'       = @('DIFF', 'n/a', 'ok')     # <- self 转绿
        '67_i32_literal_out_of_range' = @('ACCEPTED', 'reject', 'ACCEPTED')
        '68_int32_min_literal'        = @('ok', 'REJECT', 'ok')
    }
    3 = @{
        '64_i32_arithmetic_wraps'     = @('DIFF', 'ok', 'ok')
        '65_i32_division_at_min'      = @('n/a', 'ok', 'n/a')
        '66_i32_division_width'       = @('DIFF', 'n/a', 'ok')
        '67_i32_literal_out_of_range' = @('ACCEPTED', 'reject', 'ACCEPTED')  # cpp 措辞变了，但格不变
        '68_int32_min_literal'        = @('ok', 'ok', 'ok')        # <- cpp 转绿
    }
    4 = @{
        '64_i32_arithmetic_wraps'     = @('ok', 'ok', 'ok')        # <- interp 转绿
        '65_i32_division_at_min'      = @('n/a', 'ok', 'n/a')
        '66_i32_division_width'       = @('ok', 'n/a', 'ok')       # <- interp 转绿
        '67_i32_literal_out_of_range' = @('reject', 'reject', 'ACCEPTED')   # <- interp 转红
        '68_int32_min_literal'        = @('ok', 'ok', 'ok')
    }
}

# 含 i32 的既有用例：实测都不做 i32 溢出运算，任何一步之后都不许变。
#
# 但这三行的期望值是与"产物 + 别的任务"耦合的，不是 T55 单独决定的。写清楚，
# 否则它们会在无关的修复落地时误报成 T55 越界：
#
#   12_structs  三引擎全 ok。它的 i32 是结构体字段的 1+2，远离值域边界，
#               只有 T55 把宽度做错才可能变。这一行是纯粹的 T55 见证。
#   36          .reject 用例，三引擎都拒绝 ⇒ 三列都是 fails（difftest 对 .reject 的
#               约定：拒绝即通过）。与 T55 无关，放在这里只是防止误改 backends=。
#   58          cpp 那格的 DIFF 属 T47a，不属 T55。自 2026-11-30 重建起 self 那格是 ok
#               而不是 n/a —— 因为 60 的前端计数被 4112f50 修好，self 现在能编能跑这条
#               用例，58 的 backends= 因此加上了 self-llvm。这个变化与 T55 无关，记在这里
#               是因为它已经发生过一次（验收器当时正确地报了 exit 1）：声明移动时，期望
#               必须同步移动，否则下一次真正的越界会混在噪声里。
#               若 T47a 在验收期间落地，这行的 cpp 格会合法地变成 ok，而本脚本会报成偏离。
#               遇到时先归因，再决定是改期望还是查 T55 —— 不要直接改期望了事，那会把
#               "别的任务修好了"记成"T55 越界了"。
$witnessCases = @('12_structs', '36_to_string_char_range', '58_struct_array_no_pointer')
$witnessExpected = @{
    '12_structs'                 = @('ok', 'ok', 'ok')
    '36_to_string_char_range'    = @('fails', 'fails', 'fails')
    '58_struct_array_no_pointer' = @('ok', 'DIFF', 'ok')
}

# ---------------------------------------------------------------- 取读数
Write-Host "T55 验收 step=$Step —— 跑门禁取读数..." -ForegroundColor Cyan
$raw = & pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/difftest.ps1 2>&1
$lines = @($raw | ForEach-Object { "$_" })

$rows = @{}
foreach ($line in $lines) {
    if ($line -match '^\s*([0-9][A-Za-z0-9_]*)\s+(\S+)\s+(\S+)\s+(\S+)\s+(pass|known|FAIL)\s*$') {
        $name = $Matches[1]
        $rows[$name] = @(
            ($Matches[2] -replace '\*$', ''),
            ($Matches[3] -replace '\*$', ''),
            ($Matches[4] -replace '\*$', '')
        )
    }
}

$summary = ($lines | Select-String -Pattern 'pass,\s+\d+\s+known').Line
if (-not $summary) { Write-Host "无法读到门禁汇总行 —— 仪器本身没跑起来，不是用例失败。" -ForegroundColor Red; exit 1 }

# ---------------------------------------------------------------- 比对
$deviations = New-Object System.Collections.ArrayList
$engines = @('interp', 'cpp', 'self')

function Compare-Row([string]$name, [string[]]$want) {
    if (-not $rows.ContainsKey($name)) {
        [void]$deviations.Add("$name : 门禁输出里找不到这一行")
        return
    }
    $got = $rows[$name]
    for ($i = 0; $i -lt 3; $i++) {
        if ($got[$i] -ne $want[$i]) {
            [void]$deviations.Add("$name [$($engines[$i])] : 期望 $($want[$i])，实际 $($got[$i])")
        }
    }
}

foreach ($name in $table[$Step].Keys) { Compare-Row $name $table[$Step][$name] }
foreach ($name in $witnessCases)      { Compare-Row $name $witnessExpected[$name] }

# ---------------------------------------------------------------- 台账候选
# 某格转绿之后，台账里那条 known 就该删。门禁会以 UNEXPECTED-PASS 或 stale-ledger 提示。
# 只认 "difftest: FAILED ... UNEXPECTED-PASS" 这种结果行 —— 上面那行 n/a 解释文字里
# 也含 UNEXPECTED-PASS，把它算进来是假阳性（实测踩过）。
$stale = @($lines |
        Select-String -Pattern '^difftest: FAILED .*UNEXPECTED-PASS|^\s*\S+ .*stale-ledger\s*$' |
        ForEach-Object { $_.Line.Trim() })

# 门禁里别人的失败：我的 9 格全绿不代表门禁是绿的。必须单独顶出来，
# 否则"我这格绿了"会把"隔壁红着"盖掉。
$otherFails = @($lines |
        Select-String -Pattern '^difftest: FAILED ' |
        Where-Object { $_.Line -notmatch 'UNEXPECTED-PASS' } |
        ForEach-Object { $_.Line.Trim() } |
        Where-Object { $_ -notmatch '^difftest: FAILED (64|65|66|67|68)_' })

# ---------------------------------------------------------------- 报告
Write-Host ""
Write-Host ("{0,-32} {1,-12} {2,-12} {3,-12} {4}" -f '用例', 'interp', 'cpp', 'self', '符合?') -ForegroundColor Cyan
foreach ($name in ($table[$Step].Keys | Sort-Object)) {
    $want = $table[$Step][$name]
    $got = if ($rows.ContainsKey($name)) { $rows[$name] } else { @('?', '?', '?') }
    $cells = for ($i = 0; $i -lt 3; $i++) {
        if ($got[$i] -eq $want[$i]) { $got[$i] } else { "$($got[$i])→需$($want[$i])" }
    }
    $ok = -not ($deviations | Where-Object { $_ -like "$name *" })
    $mark = if ($ok) { 'ok' } else { 'DEVIATION' }
    $color = if ($ok) { 'Gray' } else { 'Red' }
    Write-Host ("{0,-32} {1,-12} {2,-12} {3,-12} {4}" -f $name, $cells[0], $cells[1], $cells[2], $mark) -ForegroundColor $color
}
Write-Host ""
Write-Host "既有 i32 用例（任何一步都不许变）：" -ForegroundColor Cyan
foreach ($name in $witnessCases) {
    $want = $witnessExpected[$name]
    $got = if ($rows.ContainsKey($name)) { $rows[$name] } else { @('?', '?', '?') }
    $ok = "$($got -join ',')" -eq "$($want -join ',')"
    Write-Host ("  {0,-32} {1}" -f $name, $(if ($ok) { 'unchanged' } else { "CHANGED: $(($got -join ',')) 期望 $(($want -join ','))" })) -ForegroundColor $(if ($ok) { 'Gray' } else { 'Red' })
}

Write-Host ""
Write-Host "门禁汇总：$($summary.Trim())"
if ($stale.Count -gt 0) {
    Write-Host "台账候选（这些 known 已不再复现，该删条目）：" -ForegroundColor Yellow
    $stale | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
}
if ($otherFails.Count -gt 0) {
    Write-Host ""
    Write-Host "门禁里不属于 T55 的失败（$($otherFails.Count) 条）—— 我的 9 格干净，不代表仪器干净：" -ForegroundColor Magenta
    $otherFails | ForEach-Object { Write-Host "  $_" -ForegroundColor Magenta }
}

if ($deviations.Count -gt 0) {
    Write-Host ""
    Write-Host "偏离 $($deviations.Count) 处：" -ForegroundColor Red
    $deviations | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    exit 1
}

Write-Host ""
Write-Host "全表相符：step=$Step 的每一格都在期望上，包括必须一动不动的那几格。" -ForegroundColor Green
exit 0
