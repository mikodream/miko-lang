# T56 验证器：字面量参与时 i32 运算是否保持在 32 位。
#
# 与 t55-verify.ps1 的分工：那个管 T55 的七项语义，这个管 T56 的字面量宽度，
# 两者用不同的 fixture、不同的判据表，互不覆盖。
#
# 为什么这些判据必须放在 IR 上而不是 tests/diff：
#   加法、乘法、比较的"宽度"在值上常常不可见。`a + 1`（a=7）无论 32 位还是 64 位
#   都打印 8；`a < 5` 无论哪种宽度都给出同样的真假（有符号比较下把 i32 拓宽到 i64
#   不改变大小关系）。给这些形态写 stdout 用例会得到永远绿的假用例。值上真正能
#   分辨的只有"溢出发生在运算内部"的那几个形态，那些在 tests/diff/t56_* 里。
#
# 参数：
#   -SelfCompiler  指定被验的 self 编译器（默认 dist/miko.exe）。
#                  必须可指定：验证脚本只能对着唯一一个产物跑，就没法做改前/改后
#                  比对，而 T56 每一步的验收都依赖这个。
#   -WorkDir       产物目录（默认 out/t56-verify）。绝不写工作区。
#   -SkipProbe     跳过边界除数探针（只跑 IR 格）。
param(
    [string]$SelfCompiler = '',
    [string]$WorkDir = '',
    [switch]$SkipProbe,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    Write-Host 't56-verify.ps1 [-SelfCompiler <miko.exe>] [-WorkDir <dir>] [-SkipProbe]'
    exit 0
}

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
if (-not $SelfCompiler) { $SelfCompiler = Join-Path $script:RepoRoot 'dist\miko.exe' }
if (-not (Test-Path $SelfCompiler)) {
    Write-Host "t56-verify: self compiler not found: $SelfCompiler" -ForegroundColor Red
    exit 2
}
$script:SelfExe = (Resolve-Path $SelfCompiler).Path
if (-not $WorkDir) { $WorkDir = Join-Path $script:RepoRoot 'out\t56-verify' }
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$script:WorkFull = (Resolve-Path $WorkDir).Path

Write-Host ""
Write-Host "t56-verify: self = $script:SelfExe"
Write-Host "t56-verify: work = $script:WorkFull"

# ---------------------------------------------------------------- IR 格
#
# 每一项两套期望：
#   Before = T56 落地之前的形态。它必须能命中旧产物——命中不了说明基线漂了，
#            这时判据已经不在测它以为在测的东西，脚本必须报"基线已漂"而不是通过。
#   After  = T56 落地之后的形态。
#
# Must 与 MustNot 同时写，缺一不可：只写 MustNot（"不该有 add i64"）会被"这个程序
# 干脆被拒绝了、没有 IR"满足，那是假绿；只写 Must（"该有 add i32"）会被"add i32
# 恰好出现在别处"这种巧合满足。两个方向都写，才钉住"宽度"这件事。
$irChecks = @(
    @{
        Name   = 't56_literal_add_ir'
        Source = 'tools\t56-ir\t56_literal_add_ir.miko'
        What   = '加法：i32 + 字面量'
        Before = @{ Must = @('\badd i64\b'); MustNot = @('\badd i32\b') }
        After  = @{ Must = @('\badd i32\b'); MustNot = @('\badd i64\b') }
    },
    @{
        Name   = 't56_literal_mul_ir'
        Source = 'tools\t56-ir\t56_literal_mul_ir.miko'
        What   = '乘法：i32 * 字面量'
        Before = @{ Must = @('\bmul i64\b'); MustNot = @('\bmul i32\b') }
        After  = @{ Must = @('\bmul i32\b'); MustNot = @('\bmul i64\b') }
    },
    @{
        Name   = 't56_literal_div_ir'
        Source = 'tools\t56-ir\t56_literal_div_ir.miko'
        What   = '除/余：i32 / 字面量，必须在 32 位路径里且带 INT_MIN 两臂'
        Before = @{ Must = @('\bsdiv i64\b', '\bsrem i64\b'); MustNot = @('\bsdiv i32\b', 'div\.min\d+') }
        After  = @{
            Must    = @('\bsdiv i32\b', '\bsrem i32\b',
                        'div\.min\d+:', 'div\.norm\d+:',
                        'div\.min\d+:\s*\r?\n\s*store i32 -2147483648,',
                        'div\.min\d+:\s*\r?\n\s*store i32 0,')
            MustNot = @('\bsdiv i64\b', '\bsrem i64\b')
        }
    },
    @{
        Name   = 't56_literal_cmp_ir'
        Source = 'tools\t56-ir\t56_literal_cmp_ir.miko'
        What   = '比较：i32 < 字面量（值不可见，只能看指令宽度）'
        Before = @{ Must = @('icmp slt i64'); MustNot = @('icmp slt i32') }
        After  = @{ Must = @('icmp slt i32'); MustNot = @('icmp slt i64') }
    },
    @{
        Name   = 't56_char_arith_ir_boundary'
        Source = 'tools\t56-ir\t56_char_arith_ir_boundary.miko'
        What   = '边界标记：char + 字面量必须仍是 64 位（T56 不得替 T65 决定）'
        # 这一格 Before 与 After 相同，且与上面四格方向相反。它守的不是"char 算术
        # 正确"，而是"T56 没有越界"。将来 T65 裁决后它要翻转——翻转的人应当知道
        # 自己翻的是边界标记，不是修 bug。
        Before = @{ Must = @('\badd i64\b'); MustNot = @('\badd i32\b') }
        After  = @{ Must = @('\badd i64\b'); MustNot = @('\badd i32\b') }
    }
)

# 由调用方决定"现在该看哪一套"：默认看 After（T56 已落地）。
# 但 Before 不是装饰——每格都会额外核对"Before 是否仍能命中"，用来发现基线漂移。
$useBefore = $env:T56_VERIFY_PHASE -eq 'before'

$problems = New-Object System.Collections.ArrayList
$notes    = New-Object System.Collections.ArrayList

Write-Host ""
Write-Host "IR 格（判据双向：Must 与 MustNot 都要满足）：" -ForegroundColor Cyan
foreach ($chk in $irChecks) {
    $src = Join-Path $script:RepoRoot $chk.Source
    if (-not (Test-Path $src)) {
        [void]$problems.Add("$($chk.Name) : fixture 不存在 —— $($chk.Source)")
        Write-Host ("  {0,-32} 红 —— fixture 不存在" -f $chk.Name) -ForegroundColor Red
        continue
    }
    $prefix = Join-Path $script:WorkFull $chk.Name
    Remove-Item "$prefix.ll" -ErrorAction SilentlyContinue
    # 只发 IR 不链接：--emit-ir 的第三参为 false。参数顺序是
    # `miko --emit-ir <src> <prefix>`（另一种写法 `miko <src> --emit-ir <prefix>` 会把
    # --emit-ir 当成源文件名，实测报 failed to open file '--emit-ir'）。
    $emit = & $script:SelfExe '--emit-ir' $src $prefix 2>&1
    $llPath = "$prefix.ll"

    # 没发出 IR 一律计红，绝不跳过。
    # 跳过是本文件最容易退化成的形态：如果"没有 IR"被当成"不适用"，那么任何一次
    # 让 fixture 编译失败的回归都会让整张表变绿——判据在编译器最坏的时候最安静。
    if (-not (Test-Path $llPath)) {
        $firstErr = ($emit | Where-Object { $_ -match 'error' } | Select-Object -First 1)
        if (-not $firstErr) { $firstErr = ($emit | Select-Object -First 1) }
        [void]$problems.Add("$($chk.Name) : 没发出 IR ⇒ 计红 —— $firstErr")
        Write-Host ("  {0,-32} 红 —— 没发出 IR" -f $chk.Name) -ForegroundColor Red
        Write-Host ("      编译器说: {0}" -f $firstErr) -ForegroundColor Red
        continue
    }
    $ir = [System.IO.File]::ReadAllText($llPath)

    $want = if ($useBefore) { $chk.Before } else { $chk.After }
    $missMust  = @($want.Must    | Where-Object { $ir -notmatch $_ })
    $hitMustNot = @($want.MustNot | Where-Object { $ir -match    $_ })
    $ok = ($missMust.Count -eq 0) -and ($hitMustNot.Count -eq 0)

    # 基线漂移自检：另一套期望若"完全不可能命中"，说明判据已经不在测这件事。
    # 这里只做提示不判红——因为 T56 落地后 Before 本来就该不再命中，这是预期的。
    # 但两者同时命中（=宽度两边都有）必须报红：那说明同一处既有 i32 又有 i64，
    # 无论哪套期望都不该通过。
    $bothMust = @($chk.Before.Must | Where-Object { $ir -match $_ })
    $bothMust2 = @($chk.After.Must | Where-Object { $ir -match $_ })
    if ($chk.Name -ne 't56_char_arith_ir_boundary' -and $bothMust.Count -gt 0 -and $bothMust2.Count -gt 0) {
        [void]$notes.Add("$($chk.Name) : 同一份 IR 里既有 Before 形态又有 After 形态 —— 请确认是否有多条运算路径")
    }

    $phase = if ($useBefore) { 'Before' } else { 'After' }
    if ($ok) {
        Write-Host ("  {0,-32} 绿（{1}） —— {2}" -f $chk.Name, $phase, $chk.What) -ForegroundColor Gray
    } else {
        Write-Host ("  {0,-32} 红（{1}） —— {2}" -f $chk.Name, $phase, $chk.What) -ForegroundColor Red
        foreach ($m in $missMust)   { Write-Host ("      缺少应有的形态: {0}" -f $m) -ForegroundColor Red }
        foreach ($m in $hitMustNot) { Write-Host ("      仍存在不该有的形态: {0}" -f $m) -ForegroundColor Red }
        [void]$problems.Add("$($chk.Name) : 缺 [$($missMust -join '; ')] 多 [$($hitMustNot -join '; ')]")
    }
}

# ---------------------------------------------------------------- 判据自检
#
# 一个"永远绿"的判据与没有判据等价，所以脚本必须能证明自己会红。
# 做法：拿一个故意编译不过的源文件跑同一条 IR 判据路径，要求它被记为红。
# 若这条自检自己是绿的，说明"没发出 IR 计红"那一支根本没生效。
Write-Host ""
Write-Host "判据自检（故意弄坏一个 fixture，必须报红）：" -ForegroundColor Cyan
$broken = Join-Path $script:WorkFull 'self_test_broken.miko'
# 这一条必须选一个 self 真的会拒绝的源，而**不能**用语法错误——这看起来绕，理由是实测的：
#
#   self 目前会接受语法错误的程序并照常发出 IR（exit=0）：
#     `let a: i32 = ;`        exit=0 发 IR     ← 空初始化式
#     `fn main() {`（未闭合）  exit=0 发 IR     ← 缺右花括号
#     `@@@`                   exit=0 发 IR     ← 非法记号
#     `let a: i32 = 1 2 3;`   exit=0 发 IR     ← 多余记号
#   C++ 侧对同样的四种形态全部正确拒绝，诊断精确到 token。两个实现给出相反结论，
#   所以这不是"语言允许省略"，是 self 前端的缺陷（已立 T60）。
#
# 后果：若自检用语法错误做"坏源"，它会 exit=0 并发 IR，于是"没发出 IR 计红"这一支
# 根本走不到，自检反而报绿 —— 一个证明判据有效的检查，自己被判据的缺陷骗过去了。
# 所以这里选语义错误（未定义函数），它在两个引擎上都确定被拒。

[System.IO.File]::WriteAllText($broken, "fn main() {`n    no_such_function(1);`n}`n", (New-Object System.Text.UTF8Encoding($false)))
$brokenPrefix = Join-Path $script:WorkFull 'self_test_broken'
Remove-Item "$brokenPrefix.ll" -ErrorAction SilentlyContinue
$brokenEmit = & $script:SelfExe '--emit-ir' $broken $brokenPrefix 2>&1
$brokenExit = $LASTEXITCODE
$brokenHasIr = Test-Path "$brokenPrefix.ll"
if ($brokenHasIr) {
    # 坏源竟然发出了 IR —— 那"没发出 IR 计红"这一支永远走不到，自检失败。
    [void]$problems.Add('判据自检 : 故意损坏的 fixture 竟然发出了 IR —— "没发出 IR 计红"这一支无法被触发，判据退化')
    Write-Host "  红 —— 损坏的 fixture 仍发出了 IR，判据无法被触发" -ForegroundColor Red
} else {
    Write-Host ("  绿 —— 损坏的 fixture 未发出 IR（exit={0}），「没发出 IR 计红」这一支有效" -f $brokenExit) -ForegroundColor Gray
}

if ($useBefore) {
    Write-Host ""
    Write-Host "注意：当前是 Before 阶段（T56_VERIFY_PHASE=before），期望表取 T56 落地前的形态。" -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- 边界除数探针（三分状态）
#
# 为什么需要它：T56 让字面量除数第一次进入 S5b 的 32 位除法 CFG，而那条 CFG 里
# 有 INT_MIN/-1 的特殊分支。difftest 表达不了"崩溃"——崩溃与"被拒绝"在 self 列里
# 都是非零退出码，不分开就会把一次崩溃读成一次合法拒绝。
#
# 三种状态，缺一种就会误读：
#   正常运行 : exit==0 且 stdout 非空
#   拒绝     : exit!=0 且 stderr 有诊断文本（这是合法结果，不是失败）
#   崩溃     : exit!=0 且 stdout 空且 stderr 无诊断（这是失败，必须点名）
# 三分状态分类器，抽成纯函数以便独立自检。
# 输入只有三个量：退出码、stdout、stderr。输出四个标签之一。
function Get-ProbeState([int]$ExitCode, [string]$Stdout, [string]$Stderr) {
    if ($ExitCode -eq 0 -and $Stdout -ne '') { return '正常' }
    if ($ExitCode -ne 0 -and $Stderr -ne '') { return '拒绝' }
    if ($ExitCode -ne 0 -and $Stdout -eq '' -and $Stderr -eq '') { return '崩溃' }
    return '未分类'
}

if (-not $SkipProbe) {
    Write-Host ""
    Write-Host "边界除数探针（三分状态：正常 / 拒绝 / 崩溃）：" -ForegroundColor Cyan

    # 先证明分类器每一支都会触发。这一步与上面的"没发出 IR 计红"自检同一个理由：
    # 分类器若有一支永不触发，它就退化成二元判断，而这两支正是它存在的理由。
    # 用合成三元组测——不依赖能否在真实程序上造出该状态。
    $clsCases = @(
        @{ Name = '正常'; Exit = 0; Out = '-2147483648'; Err = '' },
        @{ Name = '拒绝'; Exit = 1; Out = ''; Err = 'error: division by zero' },
        @{ Name = '崩溃'; Exit = 1; Out = ''; Err = '' }
    )
    $clsOk = $true
    foreach ($c in $clsCases) {
        $got = Get-ProbeState -ExitCode $c.Exit -Stdout $c.Out -Stderr $c.Err
        if ($got -ne $c.Name) { $clsOk = $false; [void]$problems.Add("分类器自检 : 期望 $($c.Name)，实得 $got") }
    }
    if ($clsOk) {
        Write-Host '  分类器自检：正常 / 拒绝 / 崩溃 三支均能触发' -ForegroundColor Gray
    } else {
        Write-Host '  分类器自检：红 —— 有分支无法触发' -ForegroundColor Red
    }

    # 实测崩溃向量的尝试记录（负结果也要留证据，否则下次有人会重复找）：
    #   字面量除零 a/0            -> 编译期拒绝
    #   变量除零 a/d (d==0)       -> 运行期检查，打印 error: division by zero
    #   数组越界读/写             -> 运行期检查，打印 error: array index out of bounds
    #   char_at 越界              -> 运行期检查，打印 char_at index out of range
    #   读不存在的文件            -> 运行期检查，打印 failed to open file
    #   超大数组初始化            -> 编译期拒绝（初始化元素数不符）
    #   尾递归 deep(n+1)          -> 被优化成循环，长期运行不溢出
    #   非尾递归 1+deep(n+1)      -> 一亿帧仍正常返回（调用不消耗原生栈）
    # 结论：今日 miko 运行时把可预见的失败都变成了带诊断的拒绝，真正"无输出无诊断的
    # 崩溃"没有找到可达向量。分类器仍保留三支，并用上面的合成三元组证明它接对了；
    # 将来若引入原生指针或 unchecked 内存操作，这一支才可能被真实走到。

    # 链接需要 clang/lld 在 PATH 上，所以走与门禁同一套环境实现。
    $envLib = Join-Path $script:RepoRoot 'tools\lib'
    . (Join-Path $envLib 'miko-outcome.ps1')
    . (Join-Path $envLib 'miko-env.ps1')
    . (Join-Path $envLib 'miko-ir.ps1')
    $envResult = Get-MikoEnv -RepoRoot $script:RepoRoot -Mode auto -SelfCompiler $script:SelfExe
    foreach ($k in $envResult.Env.Keys) { [System.Environment]::SetEnvironmentVariable($k, [string]$envResult.Env[$k]) }

    $divisors = @(1, 2, 3, 5, 2147483647)
    foreach ($d in $divisors) {
        $probeSrc = Join-Path $script:WorkFull ("div_probe_" + $d + '.miko')
        $body = "fn main() {`n    let a: i32 = -2147483648;`n    print(a / " + $d + ");`n    print(a % " + $d + ");`n}`n"
        [System.IO.File]::WriteAllText($probeSrc, $body, (New-Object System.Text.UTF8Encoding($false)))
        $probePrefix = Join-Path $script:WorkFull ("div_probe_" + $d)
        # 先清掉上一轮的产物，否则"这一轮没编译出 exe"会被上一轮的 exe 冒充，探针就永远正常。
        Remove-Item "$probePrefix.exe" -ErrorAction SilentlyContinue

        # 分流落盘，绝不用 *> 合并：合并后的行序不可复现，会让"诊断变了"成为噪声。
        & $script:SelfExe $probeSrc $probePrefix 1> "$probePrefix.c.out.txt" 2> "$probePrefix.c.err.txt"
        $cExit = $LASTEXITCODE
        $cOut = if (Test-Path "$probePrefix.c.out.txt") { [IO.File]::ReadAllText("$probePrefix.c.out.txt").Trim() } else { '' }
        $cErr = if (Test-Path "$probePrefix.c.err.txt") { [IO.File]::ReadAllText("$probePrefix.c.err.txt").Trim() } else { '' }
        # lld-link 的 section name 提醒是 warning 不是诊断，混进来会把"有 stderr"当成"有诊断"。
        $cDiag = @($cErr -split "`r?`n" | Where-Object { $_ -match 'error' -and $_ -notmatch 'warning' })
        $hasExe = Test-Path "$probePrefix.exe"

        if (-not $hasExe) {
            # 编译没产出可执行文件：这不是"正常运行"，只能是拒绝或崩溃。
            $state = Get-ProbeState -ExitCode $(if ($cExit -ne 0) { $cExit } else { 1 }) -Stdout ($cOut -join '|') -Stderr ($cDiag -join '|')
            $detail = "编译未产出 exe (exit=$cExit) stdout=[$($cOut -join '|')] 诊断=[$($cDiag -join '|')]"
        } else {
            # 关键一步：真的把程序跑起来。只编译不运行，量到的是编译器的输出，
            # 拿它判断"程序是否崩溃"是拿错的对象——这一步曾让本探针把五次正常
            # 运行全报成"未分类"。
            & "$probePrefix.exe" 1> "$probePrefix.r.out.txt" 2> "$probePrefix.r.err.txt"
            $rExit = $LASTEXITCODE
            $rOut = if (Test-Path "$probePrefix.r.out.txt") { ([IO.File]::ReadAllText("$probePrefix.r.out.txt") -replace "`r`n", "`n").Trim() } else { '' }
            $rErr = if (Test-Path "$probePrefix.r.err.txt") { ([IO.File]::ReadAllText("$probePrefix.r.err.txt") -replace "`r`n", "`n").Trim() } else { '' }
            $rDiag = @($rErr -split "`n" | Where-Object { $_ -ne '' })
            $programOut = ($rOut -split "`n" | Where-Object { $_ -ne '' }) -join '|'

            $state = Get-ProbeState -ExitCode $rExit -Stdout $programOut -Stderr ($rDiag -join '|')
            $detail = "运行 exit=$rExit 输出=[$programOut] stderr=[$($rDiag -join '|')]"
        }

        if ($state -eq '正常') {
            Write-Host ("  divisor={0,-12} 正常  {1}" -f $d, $detail) -ForegroundColor Gray
        } elseif ($state -eq '拒绝') {
            Write-Host ("  divisor={0,-12} 拒绝（有诊断，合法结果）  {1}" -f $d, $detail) -ForegroundColor DarkYellow
            [void]$notes.Add("divisor=$d : 被拒绝 —— $($cDiag | Select-Object -First 1)")
        } else {
            Write-Host ("  divisor={0,-12} {1}  {2}" -f $d, $state, $detail) -ForegroundColor Red
            [void]$problems.Add("divisor=$d : $state —— $detail")
        }
    }
}

# ---------------------------------------------------------------- 报告
Write-Host ""
if ($notes.Count -gt 0) {
    Write-Host "提示：" -ForegroundColor Yellow
    foreach ($n in $notes) { Write-Host ("  - {0}" -f $n) -ForegroundColor Yellow }
    Write-Host ""
}
if ($problems.Count -gt 0) {
    Write-Host "t56-verify: 红" -ForegroundColor Red
    foreach ($p in $problems) { Write-Host ("  - {0}" -f $p) -ForegroundColor Red }
    exit 1
}
Write-Host "t56-verify: 全表相符 —— 字面量参与的 i32 运算保持在 32 位，char 边界未越界。" -ForegroundColor Green
exit 0
