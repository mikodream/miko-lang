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
    [Parameter(Mandatory = $true)][ValidateRange(0, 7)][int]$Step
)

$ErrorActionPreference = 'Stop'

# 仓库根与 self 产物：IR 格要用它们发 IR。
# 说明：这个脚本自己是由 run-in-vs-env 外面调起来的（它可以裸跑），但**发 IR 需要 clang/lld 在
# PATH 上**，所以下面实际调用时仍走 out\run-in-vs-env.cmd 包一层 —— 与门禁的调用方式一致，
# 免得"门禁能跑、IR 格跑不了"变成一种环境假象。
$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:selfExe  = Join-Path $script:RepoRoot 'dist\miko.exe'
$script:envWrap  = Join-Path $script:RepoRoot 'out\run-in-vs-env.cmd'

# ---------------------------------------------------------------- 期望表
#
# 键 = 实现步号；值 = @{ 用例名 = @(interp, cpp, self) }。
# 'n/a' 不是"没测"，而是一个期望值：它表示**该用例自己的声明排除了这个引擎**。
#
# 2026-12-07 重对齐（G 步）。旧表的读数已不是今天的真值，三处：
#
#   ① 64 的 self 格：旧表 step1 写 DIFF，实测 ok。self 早已回绕（值对、宽度错），旧读数停在
#      "self 也越界"的年代。⇒ 改成 ok。
#      **但这一格变绿不代表宽度做对了 —— 值对不等于宽度对，宽度只在 IR 层可见（88/89 两条
#      IR 断言，不在 difftest）。**一个用例从红转绿，只能证明它测的那件事对了。
#
#   ② 65 的 self 格：旧表每一步都写 n/a，实测 **ok**。65 声明 [backends=cpp-llvm,self-llvm]，
#      排除的只有 interp；cpp 与 self 都跑、都 ok。⇒ self 从 n/a 改成 ok。
#      interp 的 n/a 是**合法**的（有声明背书），保留。
#
#      上一版曾把 65 的 n/a 当成"台账错误"要清掉，那是错的：判据是"n/a 必须有声明背书"，
#      65 恰好有。**判据没写错，套错了对象。**
#
#      但这里有一件必须记下的事：**合法的 n/a 会掩盖真实缺陷。** 直接跑
#          build-vs-llvm\Release\miko.exe --run tests/diff/65_i32_division_at_min.miko
#      实测 interp 输出 div=2147483648（越出 i32），而门禁因声明不判 interp，这一格永远是 n/a。
#      ⇒ interp 上 INT_MIN/-1 的覆盖责任**不在 65**，在 84（三引擎声明）。
#        65 管 cpp/self，84 管 interp。这个分工是声明决定的。
#
#   ③ 68 的 cpp 格：旧表 step1/2 写 REJECT、step3 起写 ok。实测今天仍 REJECT。
#      本表记录的是"**该步完成之后**"的真值，所以 68 的 cpp 格在 step1 就是 ok（S1 让
#      -2147483648 定型为 i32 之后）。⇒ 在 S1 落地前跑 -Step 1，红格必是 68 的 cpp 列，
#        那一格红得对：它就是 S1 的工作清单。
#
# 步号与实现步的对应（S5 已拆成 S5a/S5b，理由见 docs/T55_PROPOSAL_RUNTIME.md E3：
# S5a 失败是值错、S5b 失败是进程崩溃 0xC0000095，崩溃无法被 difftest 的 WRONG-OUTPUT 表达）：
#
# 这张表必须是普通哈希表 @{ }，**不能用 [ordered]@{ }**。PowerShell 对 OrderedDictionary 的
# **整数**索引是"第 N 项"而不是"键 N"，实测：
#     ([ordered]@{1='S1';2='S2'})[1]  →  'S2'    ← 位置索引（踩过：step=1 打印出 S2 的名字）
#     (@{1='S1';2='S2'})[1]           →  'S1'    ← 键查找，这才是要的
# 同理 $table 也是普通哈希表，所以 $table[$Step] 一直是按步号查的，没出过这个问题 ——
# **两张表行为不同不是设计，是容器类型不同**，记在这里免得下一个人"统一"成 [ordered] 又踩一遍。
$stepNames = @{
    1 = 'S1  字面量定型计入符号（cpp）'
    2 = 'S2  越界字面量在 Sema 拒绝，按目标类型判定（cpp；interp 同享 Sema，故跟着变）'
    3 = 'S3  self 前端同样三条'
    4 = 'S4  self 聚合槽宽服从声明（IR 格，值格不动）'
    5 = 'S5a self + - * 改真实 i32（IR 格，值格不动）'
    6 = 'S5b self / % 改真实 i32 + CFG 分支（IR 格，值格不动）'
    7 = 'S6  interp 接 sema 定型并按 i32 回绕'
}

# 各步之后的值格真值。取值依据：2026-12-07 在 S0 产物上实测的门禁读数
# （commit b04c217eb592，dist sha256[0:16]=e477632dca41efd4，92 pass / 8 known / 0 fail），
# 加每步语义推出的变化。实测出发点：
#
#   64 DIFF     ok   ok        65 n/a  ok  ok        66 ok        ok  ok
#   67 ACCEPTED reject ACCEPTED                    68 ok        REJECT ok
#   78 DIFF     ok   ok        81 ok   ok  ok
#
#   S1 → 68.cpp REJECT→ok（-2147483648 定型为 i32）
#   S2 → 67.interp ACCEPTED→reject（interp 走同一份 Sema，范围检查落地它跟着拒绝）
#   S3 → 67.self ACCEPTED→reject（self 前端补上同样的规则）
#   S4 / S5a / S5b → 只改 IR，值格一格不动（这正是它们需要独立 IR 断言的原因）
#   S6 → 64.interp、78.interp 转 ok
$table = @{
    1 = @{
        '64_i32_arithmetic_wraps'       = @('DIFF', 'ok', 'ok')
        '65_i32_division_at_min'        = @('DIFF', 'ok', 'ok')
        '66_i32_division_width'         = @('ok', 'ok', 'ok')
        '67_i32_literal_out_of_range'   = @('ACCEPTED', 'reject', 'ACCEPTED')
        '68_int32_min_literal'          = @('ok', 'ok', 'ok')       # <- S1 的验收格
        '78_i32_min_div_neg_one_direct' = @('DIFF', 'ok', 'ok')
        # 83..91 在 step1 **不出现**：它们还不该被 S1 解释。从 step2 起进场。
    }
    2 = @{
        '64_i32_arithmetic_wraps'       = @('DIFF', 'ok', 'ok')
        '65_i32_division_at_min'        = @('DIFF', 'ok', 'ok')
        '66_i32_division_width'         = @('ok', 'ok', 'ok')
        '67_i32_literal_out_of_range'   = @('reject', 'reject', 'ACCEPTED')   # <- S2 的验收格
        '68_int32_min_literal'          = @('ok', 'ok', 'ok')
        '78_i32_min_div_neg_one_direct' = @('DIFF', 'ok', 'ok')
        '83_i32_wrap_interp_witness'    = @('DIFF', 'ok', 'ok')
        '84_i32_div_min_by_neg_one_interp' = @('DIFF', 'ok', 'ok')
        '85_i32_rem_min_by_neg_one_interp' = @('ok', 'ok', 'ok')
        '86_i32_min_literal_accepted_cpp'  = @('ok', 'ok', 'ok')              # <- S1 已落地
        '87_i32_literal_out_of_range_rejected' = @('reject', 'reject', 'ACCEPTED')  # <- S2 必须同时覆盖声明与返回两个位置
        '90_char_arith_current_answer_pinned'  = @('ok', 'ok', 'ok')
        '91_i64_literal_beyond_i32_accepted'   = @('ok', 'ok', 'ok')
        '92_i32_overflow_comparison_after_wrap' = @('DIFF', 'ok', 'ok')
    }
    3 = @{
        '64_i32_arithmetic_wraps'       = @('DIFF', 'ok', 'ok')
        '65_i32_division_at_min'        = @('DIFF', 'ok', 'ok')
        '66_i32_division_width'         = @('ok', 'ok', 'ok')
        '67_i32_literal_out_of_range'   = @('reject', 'reject', 'reject')
        '68_int32_min_literal'          = @('ok', 'ok', 'ok')
        '78_i32_min_div_neg_one_direct' = @('DIFF', 'ok', 'ok')
        '83_i32_wrap_interp_witness'    = @('DIFF', 'ok', 'ok')
        '84_i32_div_min_by_neg_one_interp' = @('DIFF', 'ok', 'ok')
        '85_i32_rem_min_by_neg_one_interp' = @('ok', 'ok', 'ok')
        '86_i32_min_literal_accepted_cpp'  = @('ok', 'ok', 'ok')
        '87_i32_literal_out_of_range_rejected' = @('reject', 'reject', 'reject')   # <- S3 的验收格
        '90_char_arith_current_answer_pinned'  = @('ok', 'ok', 'ok')
        '91_i64_literal_beyond_i32_accepted'   = @('ok', 'ok', 'ok')
        '92_i32_overflow_comparison_after_wrap' = @('DIFF', 'ok', 'ok')
    }
    4 = @{
        '64_i32_arithmetic_wraps'       = @('DIFF', 'ok', 'ok')
        '65_i32_division_at_min'        = @('DIFF', 'ok', 'ok')
        '66_i32_division_width'         = @('ok', 'ok', 'ok')
        '67_i32_literal_out_of_range'   = @('reject', 'reject', 'reject')
        '68_int32_min_literal'          = @('ok', 'ok', 'ok')
        '78_i32_min_div_neg_one_direct' = @('DIFF', 'ok', 'ok')
        '83_i32_wrap_interp_witness'    = @('DIFF', 'ok', 'ok')
        '84_i32_div_min_by_neg_one_interp' = @('DIFF', 'ok', 'ok')
        '85_i32_rem_min_by_neg_one_interp' = @('ok', 'ok', 'ok')
        '86_i32_min_literal_accepted_cpp'  = @('ok', 'ok', 'ok')
        '87_i32_literal_out_of_range_rejected' = @('reject', 'reject', 'reject')
        '90_char_arith_current_answer_pinned'  = @('ok', 'ok', 'ok')
        '91_i64_literal_beyond_i32_accepted'   = @('ok', 'ok', 'ok')
        '92_i32_overflow_comparison_after_wrap' = @('DIFF', 'ok', 'ok')
    }
    5 = @{
        '64_i32_arithmetic_wraps'       = @('DIFF', 'ok', 'ok')
        '65_i32_division_at_min'        = @('DIFF', 'ok', 'ok')
        '66_i32_division_width'         = @('ok', 'ok', 'ok')
        '67_i32_literal_out_of_range'   = @('reject', 'reject', 'reject')
        '68_int32_min_literal'          = @('ok', 'ok', 'ok')
        '78_i32_min_div_neg_one_direct' = @('DIFF', 'ok', 'ok')
        '83_i32_wrap_interp_witness'    = @('DIFF', 'ok', 'ok')
        '84_i32_div_min_by_neg_one_interp' = @('DIFF', 'ok', 'ok')
        '85_i32_rem_min_by_neg_one_interp' = @('ok', 'ok', 'ok')
        '86_i32_min_literal_accepted_cpp'  = @('ok', 'ok', 'ok')
        '87_i32_literal_out_of_range_rejected' = @('reject', 'reject', 'reject')
        '90_char_arith_current_answer_pinned'  = @('ok', 'ok', 'ok')
        '91_i64_literal_beyond_i32_accepted'   = @('ok', 'ok', 'ok')
        '92_i32_overflow_comparison_after_wrap' = @('DIFF', 'ok', 'ok')
    }
    6 = @{
        '64_i32_arithmetic_wraps'       = @('DIFF', 'ok', 'ok')
        '65_i32_division_at_min'        = @('DIFF', 'ok', 'ok')
        '66_i32_division_width'         = @('ok', 'ok', 'ok')
        '67_i32_literal_out_of_range'   = @('reject', 'reject', 'reject')
        '68_int32_min_literal'          = @('ok', 'ok', 'ok')
        '78_i32_min_div_neg_one_direct' = @('DIFF', 'ok', 'ok')
        '83_i32_wrap_interp_witness'    = @('DIFF', 'ok', 'ok')
        '84_i32_div_min_by_neg_one_interp' = @('DIFF', 'ok', 'ok')
        '85_i32_rem_min_by_neg_one_interp' = @('ok', 'ok', 'ok')
        '86_i32_min_literal_accepted_cpp'  = @('ok', 'ok', 'ok')
        '87_i32_literal_out_of_range_rejected' = @('reject', 'reject', 'reject')
        '90_char_arith_current_answer_pinned'  = @('ok', 'ok', 'ok')
        '91_i64_literal_beyond_i32_accepted'   = @('ok', 'ok', 'ok')
        '92_i32_overflow_comparison_after_wrap' = @('DIFF', 'ok', 'ok')
    }
    7 = @{
        '64_i32_arithmetic_wraps'       = @('ok', 'ok', 'ok')       # <- S6 的验收格
        '65_i32_division_at_min'        = @('ok', 'ok', 'ok')       # <- S6：interp 现在也通过
        '66_i32_division_width'         = @('ok', 'ok', 'ok')
        '67_i32_literal_out_of_range'   = @('reject', 'reject', 'reject')
        '68_int32_min_literal'          = @('ok', 'ok', 'ok')
        '78_i32_min_div_neg_one_direct' = @('ok', 'ok', 'ok')       # <- S6 的验收格
        '83_i32_wrap_interp_witness'    = @('ok', 'ok', 'ok')       # <- S6
        '84_i32_div_min_by_neg_one_interp' = @('ok', 'ok', 'ok')    # <- S6
        '85_i32_rem_min_by_neg_one_interp' = @('ok', 'ok', 'ok')
        '86_i32_min_literal_accepted_cpp'  = @('ok', 'ok', 'ok')
        '87_i32_literal_out_of_range_rejected' = @('reject', 'reject', 'reject')
        '90_char_arith_current_answer_pinned'  = @('ok', 'ok', 'ok')
        '91_i64_literal_beyond_i32_accepted'   = @('ok', 'ok', 'ok')
        '92_i32_overflow_comparison_after_wrap' = @('ok', 'ok', 'ok')       # <- S6 的验收格（interp 的 i32 回绕）
    }
}
# ---------------------------------------------------------------- 步号校验（Lead 修正 4）
#
# 旧版注释说"-Step 0 等价于 -Step 1 并打印一行说明"，**代码里没有这段**：$table[0] 是 $null，
# 脚本会在跑完整个门禁之后才因 $null.Keys 崩掉（$ErrorActionPreference='Stop'）。
# 两个坏处：① 用了一个测不出来的期望值当判据；② 先跑完门禁再崩，读者会以为"门禁跑过了"。
#
# 退出码只能是 1：本仓库契约是 0 成功 / 1 失败 / 78 环境不可用（tools/lib/miko-outcome.ps1:17-25）。
# 2 不在契约内 —— 用契约外的码会同时骗过"按 1 判失败"的调用方与"按 78 判跳过"的 CI。
if ($Step -eq 0) {
    Write-Host "t55-verify: -Step 0 已废止 —— 该基线不可重建。" -ForegroundColor Red
    Write-Host "  step 0 描述的是 C1（5ed8fcd）之前的产物状态；要重建它得 revert C1。" -ForegroundColor Red
    Write-Host "  历史读数见 docs/T55_BASELINE_READINGS.md；当前基线是 S0 之后的产物。" -ForegroundColor Red
    exit 1
}
if (-not $table.ContainsKey($Step)) {
    Write-Host ("t55-verify: 没有 step {0} 的期望表。可用：" -f $Step) -ForegroundColor Red
    Write-Host ("  " + (($stepNames.Keys | Sort-Object) -join ', ')) -ForegroundColor Red
    exit 1
}
Write-Host ("T55 验收 step={0} —— {1}" -f $Step, $stepNames[$Step]) -ForegroundColor Cyan
# ---------------------------------------------------------------- IR 格（S4 / S5a / S5b）
#
# 为什么需要这一格：T55 的两件事**在 stdout 上完全不可见**。
#
#   ① 聚合槽宽：`let n: [i32; 2] = [7, 8];` 今天发出 `alloca [2 x i64]` —— i32 数组的元素
#      按 64 位存。值打印正确，81 全绿，没有任何 diff 用例依赖它。
#   ② 算术宽度：self 今天把 i32 运算抬到 i64 再 trunc 回来（sext → add i64 → trunc）。
#      值也正确（trunc 恰好实现了回绕），64/78 的 self 格都是 ok。
#
# 所以这两件事必须单独断言，否则它们会在 S4/S5 之后仍然存在，而所有值格都是绿的。
# **值格全绿 ≠ 宽度做对了。**
#
# 2026-12-07：这一格此前是**死代码** —— $irCheck 是个哈希表，定义在此，从未被任何断言读过。
# 一个定义了但没人读的判据，和没有判据的表现完全一样（与 -Step 0 的注释同一个毛病）。
# 现在改成列表 + 下面真正执行的断言块。
#
# 设计要点（这一格不能写成"永远绿"或"永远红"）：
#   step <  DueAt   期望 Before（= 已知现状），**不是失败**；若看到 After 的形状，
#                   说明**能力边界提前移动了**，单独报出来（不报红，但要有人看见）
#   step >= DueAt   期望 After；看到 Before 的形状即失败，说明该步没生效
#
# 把"现状"写成"必须如此"是错的：该步落地时它会红，而红得对。用 step 决定期望，
# 才不会变成假判据。
#
# fixture 放在 tools/t55-ir/，**不进 tests/diff** —— 它们是 IR 判据的输入，不是 diff 用例。
# 放进 tests/diff 会得到两个永远绿的假用例（difftest 比的是 stdout，看不见 IR）。
$irChecks = @(
    @{
        Name   = '88_i32_array_slot_width_ir'
        Source = 'tools/t55-ir/88_i32_array_slot_width_ir.miko'
        Want   = 'i32 聚合元素槽是 32 位'
        DueAt  = 4                                     # S4：聚合槽宽服从声明
        Before = @{ Must = @('alloca \[2 x i64\]');            MustNot = @() }
        After  = @{ Must = @('alloca \[2 x i32\]');            MustNot = @('alloca \[2 x i64\]') }
    }
    @{
        Name   = '89_i32_arith_ir_width_no_promotion'
        Source = 'tools/t55-ir/89_i32_arith_ir_width_no_promotion.miko'
        Want   = 'i32 运算在 32 位上做，且 sext 保留'
        DueAt  = 5                                     # S5a：+ - * 改真实 i32
        Before = @{ Must = @('\badd i64\b', '\bsext i32 .* to i64\b'); MustNot = @('\badd i32\b') }
        After  = @{ Must = @('\badd i32\b', '\bsub i32\b', '\bmul i32\b', '\bsext i32 .* to i64\b');
                    MustNot = @('\badd i64\b', '\bsub i64\b', '\bmul i64\b') }
    }
    @{
        # / % 的宽度与 INT_MIN/-1 的 CFG。为什么必须是 IR 格、不能进 tests/diff：
        # 这两条运算的**值**在 self 上早就是对的（85 钉住 INT_MIN % -1 == 0），所以
        # 一个把余数算在 64 位里的版本、或把两条臂都写成 -2147483648 的版本，在本
        # 程序上打印的东西与正确版本完全相同。差异只在发出的模块里可见。
        #
        # 关键的一条是"两条臂的常量不同"。只断言 sdiv i32/srem i32 存在是不够的：
        # 复用除法常量的版本照样含有这两个 opcode。两个常量放进同一个模块，是为了
        # 让它们互相比较，而不是与一个记在注释里的数字比较。
        Name   = '93_i32_div_rem_ir_width_after_cfg'
        Source = 'tools/t55-ir/93_i32_div_rem_ir_width_after_cfg.miko'
        Want   = 'i32 除法/余数 32 位 + INT_MIN/-1 走 CFG 且两臂常量不同'
        DueAt  = 6                                     # S5b：/ % 改真实 i32 + CFG
        Before = @{ Must = @('\bsdiv i64\b', '\bsrem i64\b');
                    MustNot = @('\bsdiv i32\b', '\bsrem i32\b', 'div\.min\d+:') }
        # 分成四条，每条对应一种具体的变坏方式（见 fixture 头部注释）。
        After  = @{ Must = @('\bsdiv i32\b',
                             '\bsrem i32\b',
                             'br i1 [^,\r\n]+, label %div\.min\d+, label %div\.norm\d+',
                             'div\.min\d+:\s*\r?\n\s*store i32 -2147483648,',
                             'div\.min\d+:\s*\r?\n\s*store i32 0,');
                    MustNot = @('\bsdiv i64\b', '\bsrem i64\b') }
    }
)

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

# ---------------------------------------------------------------- n/a 必须有声明背书
#
# 为什么需要这一段：`n/a` 在看板上和"没测"长得一样，但它是一个**期望值**，必须有用例自己的
# 声明兜着。旧表里 65 的 self 格写 n/a 而实测 ok，就是"人工备注冒充 n/a"的样本。
#
# 判据双向，两个方向都要查，只查一个方向会漏掉一半：
#   ① 期望 n/a，但声明不存在或包含该引擎  → n/a 无背书
#   ② 期望一个值，但声明明确排除了该引擎  → 该格本来不可能有值，表在说谎
#
# 声明的位置：同名 .expected / .reject 文件的元数据行，**不在 .miko 里**。
# （这一点本脚本的作者与审阅者都弄错过一次：在 *.miko 里 grep backends= 只会命中注释正文。）
function Get-CaseDeclaredBackends([string]$name) {
    foreach ($dir in @('tests/diff', 'examples')) {
        foreach ($ext in @('.expected', '.reject')) {
            $f = Join-Path $dir ($name + $ext)
            if (Test-Path $f) {
                foreach ($line in (Get-Content $f -TotalCount 5)) {
                    if ($line -match '^\s*\[\s*backends\s*=\s*([^\]]*)\]') {
                        return @($Matches[1] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                    }
                }
                return @()   # 文件在，但没有声明行
            }
        }
    }
    return $null          # 连文件都没有
}

$engineDeclName = @{ 'interp' = 'interp'; 'cpp' = 'cpp-llvm'; 'self' = 'self-llvm' }
$naProblems = New-Object System.Collections.ArrayList
$auditRows = [ordered]@{}
foreach ($n in $table[$Step].Keys) { $auditRows[$n] = $table[$Step][$n] }
foreach ($n in $witnessCases)      { $auditRows[$n] = $witnessExpected[$n] }

foreach ($name in $auditRows.Keys) {
    $want = $auditRows[$name]
    $decl = Get-CaseDeclaredBackends $name
    $declText = if ($null -eq $decl) { '（无 .expected/.reject 文件，故无声明）' } elseif ($decl.Count -eq 0) { '（有文件但无声明行）' } else { ($decl -join ',') }
    for ($i = 0; $i -lt 3; $i++) {
        $eng = @('interp', 'cpp', 'self')[$i]
        $declName = $engineDeclName[$eng]
        $isDeclared = ($null -ne $decl) -and ($decl -contains $declName)
        # n/a 的合法条件是"声明**排除**了该引擎"。所以违规是它的反面：
        #   没有声明（默认三引擎全跑，不可能 n/a）或是声明里**包含**了该引擎。
        if ($want[$i] -eq 'n/a' -and $isDeclared) {
            [void]$naProblems.Add("$name [$eng] : 期望 n/a，但声明里**有** $declName —— 该引擎会跑，不可能 n/a（声明=$declText）")
        }
        if ($want[$i] -eq 'n/a' -and ($null -eq $decl -or $decl.Count -eq 0)) {
            [void]$naProblems.Add("$name [$eng] : 期望 n/a，但用例没有任何 [backends=...] 声明 —— 默认三引擎全跑，n/a 无背书（声明=$declText）")
        }
        if ($want[$i] -ne 'n/a' -and ($null -ne $decl) -and ($decl.Count -gt 0) -and -not $isDeclared) {
            [void]$naProblems.Add("$name [$eng] : 声明排除了 $declName，但期望表要求 $($want[$i]) —— 该格应为 n/a（声明=$declText）")
        }
    }
}

if ($naProblems.Count -gt 0) {
    Write-Host ""
    Write-Host "n/a 背书检查失败 $($naProblems.Count) 处 —— 这是台账与用例声明的矛盾，不是引擎的失败：" -ForegroundColor Red
    $naProblems | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    Write-Host "  修法：先读用例的声明，再决定是改表（声明是对的）还是改声明（表是对的）。" -ForegroundColor Red
    Write-Host "  不许直接把期望改成实测 —— 那会把'声明与台账矛盾'记成'引擎变了'。" -ForegroundColor Red
    exit 1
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
$advanced = New-Object System.Collections.ArrayList
$engines = @('interp', 'cpp', 'self')

function Compare-Row([string]$name, [string[]]$want, [switch]$NoAdvance) {
    if (-not $rows.ContainsKey($name)) {
        [void]$deviations.Add("$name : 门禁输出里找不到这一行")
        return
    }
    $got = $rows[$name]
    for ($i = 0; $i -lt 3; $i++) {
        if ($got[$i] -eq $want[$i]) { continue }

        # 值格也会"提前移动"，和 IR 格同理，所以判据必须一致。
        #
        # 表格的每一行是"走到这一步时全表应该长什么样"。一旦后面的步骤合法地改进了
        # 某一格，回到前面的步骤来跑，那一格就会比当步的期望更好 —— 这不是回归。
        # 例：step 2 的表记 self 上的 67 仍是 ACCEPTED（当步事实，S3 还没做），S3 做完
        # 之后 self 会 reject；再用 -Step 2 跑，读数 reject 与当步期望不符，但它正是
        # step 3 的期望值。
        #
        # 判据因此不对称，而且必须不对称：
        #   读数 == 某个更晚步骤的期望  -> 前移，不是偏离（列出来，不计红）
        #   读数 != 任何更晚步骤的期望  -> 偏离（比期望差，或走得比任何一步都远）
        #
        # -NoAdvance 关掉这条宽容。见证用例（"任何一步都不许变"）必须用它：那些格子
        # 的意思是"永远保持原样"，不存在"以后会变成这样"这回事。实测踩过：不关的话，
        # 给一条见证用例填一个不存在的期望，读数会去匹配 step 表里的合法值，于是一条
        # 本该报红的 CHANGED 被解释成"前移"，exit 0。宽容把坏消息吃掉了。
        if (-not $NoAdvance) {
            $movedTo = $null
            foreach ($later in @($table.Keys | Where-Object { $_ -gt $Step } | Sort-Object)) {
                if ($table[$later].ContainsKey($name) -and $table[$later][$name][$i] -eq $got[$i]) {
                    $movedTo = $later
                    break
                }
            }
            if ($null -ne $movedTo) {
                [void]$advanced.Add("$name [$($engines[$i])] : 当步($Step)期望 $($want[$i])，已按 step $movedTo 到达 $($got[$i])")
                continue
            }
        }
        [void]$deviations.Add("$name [$($engines[$i])] : 期望 $($want[$i])，实际 $($got[$i])")
    }
}

foreach ($name in $table[$Step].Keys) { Compare-Row $name $table[$Step][$name] }
# 见证用例关掉"前移"宽容：它们的意思是"永远保持原样"，不存在"以后会变成这样"。
foreach ($name in $witnessCases)      { Compare-Row $name $witnessExpected[$name] -NoAdvance }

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
        Where-Object { $_ -notmatch '^difftest: FAILED (64|65|66|67|68|78|83|84|85|86|87|90|91)_' })

# ---------------------------------------------------------------- IR 格断言
#
# 这一格的前提是"能把 IR 发到私有目录"。产物用 dist\miko.exe（self 后端），
# 输出到 out\t55-ir\，不碰工作区。
$irProblems = New-Object System.Collections.ArrayList
$irNotes    = New-Object System.Collections.ArrayList
$irOutDir   = Join-Path $script:RepoRoot 'out\t55-ir'
New-Item -ItemType Directory -Force -Path $irOutDir | Out-Null

Write-Host ""
Write-Host "IR 格（difftest 看不见的部分）：" -ForegroundColor Cyan
foreach ($chk in $irChecks) {
    $due  = $Step -ge $chk.DueAt
    $want = if ($due) { $chk.After } else { $chk.Before }
    $tag  = if ($due) { "验收（step $Step >= $($chk.DueAt)）" } else { "现状（step $Step < $($chk.DueAt)，还不是验收点）" }

    $src = Join-Path $script:RepoRoot $chk.Source
    if (-not (Test-Path $src)) {
        [void]$irProblems.Add("$($chk.Name) : fixture 不存在 —— $($chk.Source)")
        continue
    }
    $prefix = Join-Path $irOutDir $chk.Name
    Remove-Item "$prefix.exe", "$prefix.ll" -ErrorAction SilentlyContinue
    # 走环境包装：self 前端要 clang/lld 在 PATH 上才链接得起来。
    $emit = & $script:envWrap $script:selfExe $src $prefix 2>&1
    $llPath = "$prefix.ll"
    if (-not (Test-Path $llPath)) {
        [void]$irProblems.Add("$($chk.Name) : 没发出 IR —— $(($emit | Where-Object { $_ -match 'error' } | Select-Object -First 1))")
        continue
    }
    $ir = [System.IO.File]::ReadAllText($llPath)

    $missMatch = @($want.Must    | Where-Object { $ir -notmatch $_ })
    $missNot   = @($want.MustNot | Where-Object { $ir -match     $_ })
    $okHere    = ($missMatch.Count -eq 0) -and ($missNot.Count -eq 0)

    # "能力边界提前移动"：还没到该步，却已经是该步之后的形态。
    #
    # 判据必须和值格一致，否则同一个事实在两处得到相反结论：值格给了一条不对称
    # 宽容（读数等于更晚步骤的期望 -> 前移，不算红），IR 格原来是先记红、再补一条
    # 提示，于是 S4/S5a 做完之后回到 -Step 3/-Step 4 永远红 —— 一个只能红一次的
    # 判据，之后就只会教人忽略它。
    #
    # 宽容的边界：只有"完整满足后步的 After 子句"才算前移。既非当步、也非后步的
    # 读数仍然是偏离 —— 真回归同时破坏两边，不会被这条吃掉。
    $movedAhead = $false
    if (-not $due) {
        $early    = @($chk.After.Must    | Where-Object { $ir -match    $_ })
        $earlyNot = @($chk.After.MustNot | Where-Object { $ir -notmatch $_ })
        if ($early.Count -eq $chk.After.Must.Count -and $earlyNot.Count -eq $chk.After.MustNot.Count) {
            $movedAhead = $true
        }
    }

    if ($okHere) {
        Write-Host ("  {0,-40} {1} —— 符合" -f $chk.Name, $tag) -ForegroundColor Gray
    } elseif ($movedAhead) {
        Write-Host ("  {0,-40} {1} —— 前移" -f $chk.Name, $tag) -ForegroundColor DarkGray
        [void]$irNotes.Add("$($chk.Name) : step $Step 还没到 $($chk.DueAt)，但已经是该步之后的形态 —— 能力边界提前移动了，请确认是哪次改动带来的")
    } else {
        Write-Host ("  {0,-40} {1} —— 不符" -f $chk.Name, $tag) -ForegroundColor Red
        foreach ($m in $missMatch) { Write-Host ("      缺少应有的形态: {0}" -f $m) -ForegroundColor Red }
        foreach ($m in $missNot)   { Write-Host ("      仍存在不该有的形态: {0}" -f $m) -ForegroundColor Red }
        [void]$irProblems.Add("$($chk.Name) : $($chk.Want) —— 缺 $($missMatch -join '; ') / 多 $($missNot -join '; ')")
    }
}


# ---------------------------------------------------------------- 报告
Write-Host ""
Write-Host ("{0,-40} {1,-12} {2,-12} {3,-12} {4}" -f '用例', 'interp', 'cpp', 'self', '符合?') -ForegroundColor Cyan
foreach ($name in ($table[$Step].Keys | Sort-Object)) {
    $want = $table[$Step][$name]
    $got = if ($rows.ContainsKey($name)) { $rows[$name] } else { @('?', '?', '?') }
    $cells = for ($i = 0; $i -lt 3; $i++) {
        if ($got[$i] -eq $want[$i]) { $got[$i] } else { "$($got[$i])→需$($want[$i])" }
    }
    $isAdvanced = ($advanced | Where-Object { $_ -like "$name *" }) -ne $null
    $ok = (-not ($deviations | Where-Object { $_ -like "$name *" })) -and (-not $isAdvanced)
    $mark = if ($ok) { 'ok' } elseif ($isAdvanced) { '前移' } else { 'DEVIATION' }
    $color = if ($ok) { 'Gray' } elseif ($isAdvanced) { 'DarkGray' } else { 'Red' }
    Write-Host ("{0,-40} {1,-12} {2,-12} {3,-12} {4}" -f $name, $cells[0], $cells[1], $cells[2], $mark) -ForegroundColor $color
}
Write-Host ""
Write-Host "既有 i32 用例（任何一步都不许变）：" -ForegroundColor Cyan
foreach ($name in $witnessCases) {
    $want = $witnessExpected[$name]
    $got = if ($rows.ContainsKey($name)) { $rows[$name] } else { @('?', '?', '?') }
    $ok = "$($got -join ',')" -eq "$($want -join ',')"
    Write-Host ("  {0,-40} {1}" -f $name, $(if ($ok) { 'unchanged' } else { "CHANGED: $(($got -join ',')) 期望 $(($want -join ','))" })) -ForegroundColor $(if ($ok) { 'Gray' } else { 'Red' })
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

if ($irNotes.Count -gt 0) {
    Write-Host ""
    Write-Host "IR 格提示（$($irNotes.Count) 条）—— 不是失败，但需要有人看一眼：" -ForegroundColor Yellow
    $irNotes | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
}

if ($advanced.Count -gt 0) {
    Write-Host ""
    Write-Host "值格前移（$($advanced.Count) 处）—— 不是失败：读数已经到达后面某一步的期望，只是比当步更好：" -ForegroundColor DarkGray
    $advanced | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
}

if ($deviations.Count -gt 0 -or $irProblems.Count -gt 0) {
    if ($deviations.Count -gt 0) {
        Write-Host ""
        Write-Host "值格偏离 $($deviations.Count) 处：" -ForegroundColor Red
        $deviations | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    }
    if ($irProblems.Count -gt 0) {
        Write-Host ""
        Write-Host "IR 格偏离 $($irProblems.Count) 处 —— difftest 看不见，所以只能在这里红：" -ForegroundColor Red
        $irProblems | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    }
    exit 1
}

Write-Host ""
Write-Host "全表相符：step=$Step 的每一格都在期望上，包括必须一动不动的那几格。" -ForegroundColor Green
exit 0
