# T117d 方案：一元链 `!!!!…x` 的显式栈折叠

**状态**：方案已批准（Lead，2026-12-17）；开始实现。基线 HEAD `a71ca5a`，本机 `build-vs-llvm/Release/miko.exe`，2026-12-17 实测。
**批准的作用域**：只做一元脊柱在每一层的显式栈折叠；index / field 不在此任务里修，作为 **T117e / T117f** 单独登记并给出实测上限。
**写作用域**：`src/codegen/NativeCompiler.cpp`、`src/sema/Sema.cpp`、`src/runtime/Interpreter.cpp`、`src/main.cpp`（仅当实测证明需要）、`tools/t117-shape-matrix.ps1`、`docs/T117d_*.md`。不碰 Lead 的 `docs/GLOBAL_QUEUE.md` 与 `tools/fixedpoint-ledger.json`。

## 1. 先校正前提（已实测，不是推断）

| 记录里的说法 | 实测 |
|---|---|
| `emitUnary` 在 `NativeCompiler.cpp:1655` | T117b 插入代码后行号已漂到 **`NativeCompiler.cpp:1677`**：`ValueInfo operand = emitExpr(expression.operand());` |
| sema 的一元脊柱「已修 `206cff1`」 | **没有修**。`206cff1` 只把 `Sema::inferExpr` 的二元脊柱改成迭代；`Sema.cpp:590` 仍递归。`--debug-types`（parse→load→sema，不进 codegen/interp）`!`×80 exit 0，×81 exit `-1073741571` |
| 索引/字段脊柱 sema 已修 | **也没有修**。`Sema.cpp:644` / `:660` 仍递归；`--debug-types` 两条链都是 78 过 / 79 崩，`500` 三模式全崩 |

`--debug-ast` 在 `!`×500 exit 0：parser 不在链里。结论：**T117d 不是单点 bug，`--compile` 要过 sema+codegen，`--run` 要过 sema+interp；只改 `emitUnary` 两个判据都会继续红。**

Lead 在主树独立复核：`git log --all -S'inferUnaryResult'` 为空，`206cff1` 只交了 `inferBinaryResult`；frontend 先前上报的「sema 四脊柱已修」从未落地。Lead 的树上 `!`×80 已崩（本机 ×80 过 / ×81 崩），同一事实、阈值随栈状态漂移。这三条更正（16/16 口径、行号、sema 已修）都要写进结果文档交 Lead 改队列口径。

## 2. 递归普查：四类脊柱 × 五个遍历器（行号为本树）

| 形状 | `main.cpp rewriteExpr`（load 阶段） | `Sema::inferExpr` | `NativeCompiler::inferExprType` | `NativeCompiler::emitExpr` | `Interpreter::evalExpr` | 500 实测 |
|---|---|---|---|---|---|---|
| 一元 `!!!!x` | :777 | :590 | :2740 | `emitUnary`:1677 | :847 | 三模式崩；sema 81 崩 |
| 索引 `a[i][i]…` | :789 | :644 | :2766 | `emitIndex`:1332 | :881 | 三模式崩；sema 79 崩 |
| 字段 `s.f.f…` | :795 | :660 | :2774 | `emitFieldAccess`:1298 | :898 | 三模式崩；sema 79 崩 |
| 二元（对照） | :771 | :571（T117 已修） | :2720 | `emitBinary` 已修（T117b） | :936 | 500/1200 过 |

其余 `emitExpr` 调用点（语句、实参、数组元素、结构字面量字段、内置函数参数）深度 = 源码嵌套深度，不是链长；`rewriteExpr` / `inferExprType` 帧较小，`+`@1200 在新旧二进制都通过，但仍要在 `!`@500/1200 上量，不靠推断。

## 3. 修法：每一层同一形状——显式 spine + 单一决策 helper

1. 沿单孩子边（`operand` / `target`）把节点指针压入 `std::vector`，先求值最内层操作数，再由内向外逐层弹栈；每层只处理本层，不复制 AST。
2. 每层的「决策」抽成唯一 helper，迭代路径是唯一调用点，杜绝两份规则漂移：
   - codegen `emitUnaryOp(const UnaryExpr&, ValueInfo)`：`!` / `-`、`negatedIntegerLiteralValue` 的 i32 边界快路径、浮点支路全在这里，`emitUnary` 只管 spine；
   - codegen `inferExprType` 的一元结果由同一 helper 的形状计算；
   - sema `inferUnaryResult(const UnaryExpr&, Type)`：诊断与注解留在原处，逐层调用；
   - interp `applyUnary(const UnaryExpr&, Value)`：`!` / `-` 与 T55 的 i32 回绕注解逐条照搬。
3. 不改栈大小、不加深度诊断、不改 AST 结合性；`!!x` 奇偶语义与 T55 负号宽度必须保持。
4. **只修 unary**。index / field 的本轮实测是 78 过 / 79 崩（`--debug-types`），500 在 `--debug-types`/`--compile`/`--run` 三模式全崩；它们确实是同一类单孩子 spine，但 Lead 裁定另立 **T117e（index）/ T117f（field）**，本任务只做 survey、报数、记录形状与上限，不改它们。

## 4. 判据（形状优先，不写「项数=通过」）

- `!`×500 与 ×1200：`--compile`（IR 写出 + `clang -c` 合法）与 `--run`（值正确）全绿；`!!x` 短对照真/假各一，偶次回原值、奇次取反。
- `-`×500：`--compile`/`--run` 全绿；偶数次回到原值；与 5 项左结合手算一致。
- `tools/t117-shape-matrix.ps1`：unary 两格纳入 pass gate，矩阵 16/16；追加 unary@1200、`!!` 语义、`-`@500 三个判据，保留负对照。
- 速度：交错 A/B 5 对编译 `compiler/*.miko`，中位/最小差 <10%。
- `difftest.ps1` 3 次；`bootstrap.ps1 -Generations 3 -NoLedger` 定点 `4743717dae8d7ea8`；`clang -c` 验证新产 IR。

## 5. 不做

- 不改 `dist/miko.exe`/台账（自举编译器不消费 C++ 源码，IR 预期逐字节不变）。
- 不把 index/field 的红格伪装成 unary 判据的一部分：它们的数单独报。
