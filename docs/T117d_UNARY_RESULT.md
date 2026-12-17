# T117d 实测结果：一元脊柱的显式栈折叠

**实现提交**：本工作树（`a71ca5a` + 本任务改动）。**方案**：`docs/T117d_PLAN_UNARY.md`。
**编译器**：`build-t117b/Release/miko.exe`（本次从本树源码重建）；对照基线 `build-vs-llvm/Release/miko.exe`（本任务改动前）。
**时间**：2026-12-17。所有数字是本机这两棵二进制上的读数，不推广到别的机器。

---

## 1. 三条被实测推翻的前提

| 原说法 | 实测 |
|---|---|
| `emitUnary` 递归在 `NativeCompiler.cpp:1655` | 本树在 **`NativeCompiler.cpp:1677`**（T117b 插入代码使行号漂移 22 行） |
| 「sema 四脊柱已修 `206cff1`，500 全绿」（`T117b_ARITH_CHAIN_UNFIXED.md` §2/§8） | `206cff1` 只交了 `inferBinaryResult`。`git log --all -S'inferUnaryResult'` 为空；`Sema.cpp:590` 的一元递归从未被修。`--debug-types`（不进 codegen/interp）`!`×80 exit 0 / ×81 exit `-1073741571`；index/field 各 78 过 / 79 崩 |
| 「!×500 的 16/16 矩阵」 | 原矩阵脚本本树实跑：T117b 14/14、T117d **0/2** |

`--debug-ast` 在 `!`×500 exit 0：parser 不在 80～1200 这条链里。`!`×1400 时连 `--debug-ast` 都崩，那是 parser 的另一条上限，不是本任务声称修掉的部分。

## 2. 递归普查（本树，行号为改动前）

| 形状 | `main.cpp rewriteExpr`（load 阶段） | `Sema::inferExpr` | `NativeCompiler::inferExprType` | `NativeCompiler::emitExpr` | `Interpreter::evalExpr` | 500 链式实测 |
|---|---|---|---|---|---|---|
| 一元 `!!!!x` | :777 | :590 | :2740（只 `-`） | `emitUnary`:1677 | :847 | `--debug-types`/`--compile`/`--run` 全崩 |
| 索引 `a[i][i]…` | :789 | :644 | :2766 | `emitIndex`:1332 | :881 | 同上；sema 79 崩 |
| 字段 `s.f.f…` | :795 | :660 | :2774 | `emitFieldAccess`:1298 | :898 | 同上；sema 79 崩 |
| 二元（对照） | :771 | :571（T117 已修） | :2720 | `emitBinary`（T117b 已修） | :936 | 500/1200 全过 |

其余 70 余处 `emitExpr` 调用（语句、实参、数组元素、结构字段、内置函数参数）的深度等于源码嵌套深度，不构成链长递归。`rewriteExpr` / `inferExprType` 在 1200 量级未成为首个栈底（修复后 `!`/`-`@1200 双模式通过），没有为它们增加改动。

### 2.1 构造与读数

- 一元链：`('!' * N) + 'true'`、`('-' * N) + ' x'`（`let x = 7`）。
- 索引链：`let a0 = 7; let a1 = [a0]; … let aN = [aN-1];` 然后 `aN[0][0]…[0]`；N=5 输出 7，N=78 过、79 崩、100/200/500 全崩。
- 字段链：`struct S0 { v: i32; }`、`struct Si { f: Si-1; }`，逐层 `let si: Si = Si { f: s(i-1) };` 然后 `sN.f.f.…v`；N=5 输出 7，N=78 过、79 崩、100/200/500 全崩。
- 三种模式的阈值与 `T117_PLAN_STACK_OVERFLOW.md` 的「阈值是内存、随形状漂移」一致；本机 sema 一元 80/81，Lead 树上 80 已崩。

**T117e（索引脊柱）与 T117f（字段脊柱）**：按 Lead 裁定，本任务只登记不修。形状如上；上限 78 过 / 79 崩（`--debug-types`），500 在 `--debug-types`/`--compile`/`--run` 三模式均为 `exit -1073741571`。修复方法与一元同族（单孩子 spine + 每层一个 helper），但一个红一个名字，留待单独任务。

## 3. 改动

1. `Sema::inferUnaryResult(const UnaryExpr&, Type)`：从 `inferExpr` 抽出的唯一一元定型决策（bool 兼容检查、`-` 的数值检查、T55 负号字面量宽度、结果注解）。`inferExpr` 一元分支只收集 `operand` spine，从内向外逐层调用它。
2. `NativeCompiler::emitUnaryOp(const UnaryExpr&, ValueInfo)`：唯一的「已求值操作数 → 结果」决策（`!`→`convertToBool`+`CreateNot`，`-`→浮点/整数分支，`negatedIntegerLiteralValue` 的 i32 边界快路径）。`emitUnary` 只收集 spine 并调用它。
3. `NativeCompiler::inferUnaryType(const UnaryExpr&, Type)`：`let v = - - … x;` 在 emitStmt 里先问类型；这是 codegen 侧的第二个递归消费点，与上面的 op helper 共用同一条 T55 规则。
4. `Interpreter::applyUnary(const UnaryExpr&, const Value&)`：`--run` 的一元决策，含 T55 的 i32 回绕注解；`evalExpr` 只走 spine。
5. `tools/t117-shape-matrix.ps1`：unary 两格纳入退出码门禁；追加 `!`@1200、奇次 501、`!!true`/`!!false`、`-`@500 与 `@501` 判据。

**IR 不变**：旧/新编译器对 `!!x`、`---x`、`a+b*c`、`compiler/main_ll.miko`、`compiler/codegen_ll.miko` 的 `--emit-ir` 输出逐字节相同（SHA-256 相等）。本改动只减少发出代码所需的 C++ 栈深。

## 4. 判据读数

| 判据 | 结果 |
|---|---|
| `!`×500 `--compile` / `--run` | exit 0 / exit 0，输出 `true`（偶次回原值） |
| `!`×1200 `--compile` / `--run` | exit 0 / exit 0，输出 `true` |
| `!`×0..5 短对照 | `true/false/true/false/true/false`，奇次取反 |
| `!!x` | `!!true` → `true`，`!!false` → `false` |
| `-`×500、`-`×1200（变量 x=7） | exit 0，输出 `7` |
| `-`×0,1,2,3,5 | `7,-7,7,-7,-7`；`-`×500 作用于字面量 7 也是 `7` |
| 矩阵（新编译器） | **T117b 14/14 + T117d 2/2 = 16/16**；长判据 31/31，exit 0 |
| 矩阵（旧编译器，负对照） | T117d 两格 `CRASH -1073741571`，新增 8 个 unary 格也 CRASH；总 23/31，exit **1** |

`--debug-types` / `--compile` / `--run` 三个模式在 ×500/×1200 全部 exit 0。×1400 起 parser 自己的递归崩（`--debug-ast` 同崩），与 T117b 的 ×2000 上限同族，本任务不声明修掉 parser。

### 4.1 门禁

| 门禁 | 读数 |
|---|---|
| `tools/t117-shape-matrix.ps1`（新编译器） | 16/16 + 31/31，exit 0 |
| 同上（旧编译器，负对照） | 10 格 CRASH `-1073741571`，23/31，exit 1 |
| `difftest.ps1` ×3（`-CppCompiler` 指向新编译器） | 三次都 **170 pass / 2 known / 0 fail / 0 stale-ledger / 0 env-unready（172 例）**，exit 0。GLOBAL_QUEUE 基线写 168/2/2，本机今天三次都是 170/2/0；T117b 记录里同树也出现过 158/2/0，属已知时点/环境漂移，不是本改动带来的改善 |
| T111（`dist/miko.exe --self` 的 IR 跑 `t111-count.ps1`） | 2448 module-local calls / **0 undefined**，exit 0。`--self` exit 0，IR 5,221,692 字节。队列登记的 412 是早一轮口径；本判据的断言是「未定义符号 == 0」，本轮成立 |
| `clang -c`（`run-in-vs-env.ps1` 内） | `bang_1200.ll`、`neg_1200.ll`、`bang_bang_x.ll` 三份新产 IR 全部 exit 0，目标文件写出 |
| `rebuild-stage0.ps1 -Check -NoLedger` | verdict `current`，指纹 `bb18a980eab15915`；bootstrap 起点不是陈旧产物 |
| `bootstrap.ps1 -Generations 3 -NoLedger` | exit 0，864.7 s；gen1 = gen2 = gen3 = **`4743717dae8d7ea8`**，三代都 111/111 用例通过；定点与队列登记一致 |
| 矩阵判据数 | 16/16 形状格 + 31/31 长/一元判据（本脚本口径）；形状矩阵合计 16 格全部为 PASS |

**bootstrap 的两次运行，以及一个必须说清的假红**：第一次运行 exit **3**，`gen1/gen2/gen3` 各 2 个用例报 `103_h3_trim_invariants`、`99_pad_width_invariants`「want≠got」。两次运行的 IR 定点、字节数完全相同（`4743717dae8d7ea8`，5,221,692 B）。原因是**我采集输出的方式**：bootstrap 被我重定向到日志文件时，`pwsh` 把日志写成 ASCII，`Get-Content` 再按 ASCII 读回 expected 文件，非 ASCII 字符全成 `?`，于是「want」列是乱码、「got」列是真实 UTF-8。把输出强制为 UTF-8（子进程 `[Console]::OutputEncoding` = UTF-8，重定向日志）重跑后同一份 expected、同一份产物 111/111 全过。直接运行 `gen1_103_h3_trim_invariants.exe` 的输出与 expected 逐字符相等（`match=True`），证实了这一点。**这条不是代码缺陷，是管道编码**，但它是「一次失败、随后不复现」的典型样本，必须写在这里而不是删掉。
