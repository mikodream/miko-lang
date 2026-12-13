# T55 方案（运行时席位）

**状态**：**Lead 已通过（附 6 条强制修正 + 2 条附准 + 2 处事实更正），本版已全部补记。等待放行开发。**

## 审核修正记录

**版本**：v2（2026-12-07 修订）。v1 为提交审核的原稿；下表逐条记录 Lead 审核结论与本版的落点，**便于验收时对照"哪条修正落在哪一节"**。

| # | Lead 修正 | 落在本版哪里 |
|---|---|---|
| 1 | S2 范围检查**按目标类型判定**，不能一刀切 i32（`let x: i64 = 5000000000;` 合法） | C 节「S2 细则」，三条规则 + 两方向用例 |
| 2 | 新增 `91_i64_literal_beyond_i32_accepted` 与 87 成对 | B 节表第 91 行；D 节 D5b 格 |
| 3 | S5 拆成 **S5a（`+ - *`）/ S5b（`/ %` + CFG）**，各自独立验收格 | C 节表 S5a/S5b 两行；D 节 D8a/D8b 两格；顺序理由第 4 条 |
| 4 | `-Step 0` 退出码改 **1**（契约 0/1/78，无 2） | G 节第 4 步，含契约出处 `miko-outcome.ps1:17-25` |
| 5 | 88/89 **不得进 `tests/diff`**，IR 匹配串写死 | B 节「88/89 的 IR 断言表」（含"必须不匹配"栏）；D 节 D7/D8 |
| 6 | 新用例**显式声明** `[backends=interp,cpp-llvm,self-llvm]` | B 节规矩第 2 条 |
| 附准 a | E2 的 char 钉桩用例批准，命名 `90_char_arith_current_answer_pinned` | B 节表第 90 行；E2 末段；D6b 格 |
| 附准 b | S0 前置步骤正式化（toolchain 重建 `dist/miko.exe`） | C 节表 S0 行；D 节表头（**已由 Lead 执行完毕，数字已写入**） |
| 更正 a | 用例总数 89 → **100** | B 节开头，含 89 diff + 11 examples 的分解 |
| 更正 b | 确认文件完整落盘 | 本节末 |
| **更正 c** | **65 确实声明 `[backends=cpp-llvm,self-llvm]`，故 `interp = n/a` 合法**；v1 的"会立刻红"预测作废；interp 覆盖责任交给 84 | G 节「⚠ 本版更正」整段 |
| **更正 d** | **声明计数：36 声明 / 64 省略**（此前 61、98 均错），且**声明位置在 `.expected`/`.reject`，不在 `.miko`** | B 节规矩第 2 条；G 节计数块 |
| **更正 e** | 当前表中**不存在非法 `n/a`**（这条判据今天抓不到红格，价值在防将来填错） | G 节第 2 步结论 |

**文件完整性**：`Get-Item` = 29754 B（v1）→ 本版重测见交付回报；`Get-Content` 行数与原始 LF 计数差 1 是"末行是否计尾换行"的差异，非截断。**末行内容确认为 H 节最后一条**，文件完整。

**本文件不含任何代码改动**；所有读数都在 `out/t55plan/` 私有目录产生，未触碰工作区。

**基线**：HEAD `b04c217`（v0.4.0）。工作区除 `docs/` 下若干未跟踪文件外干净；`compiler/codegen_ll.miko`、`src/sema/Sema.cpp`、`src/codegen/NativeCompiler.cpp`、`src/runtime/Interpreter.cpp` 均为 clean。

**产物身份（本方案所有读数的出处）**

```
cpp  : build-vs-llvm\Release\miko.exe   36388352 B  12-02 14:42
       miko 0.3.0 (LLVM enabled)  commit: 1bdebb49fdd2-dirty
self : dist\miko.exe                    1013248 B   12-01 09:16  sha256[0:12]=81ea1a1a8cdf
       miko 0.3.0 (miko-implemented, LLVM IR backend)  commit: 8d64f4c7bb6c-dirty
```

> **已知产物滞后**：`dist/miko.exe` 的 commit 串指向 `8d64f4c7`，而 HEAD 是 `b04c217`（`8d64f4c7` 是 HEAD 的第 3 个祖先），且版本串仍是 0.3.0。它不是"完全过期"——`tools/t55-verify.ps1:29-38` 定义的活性判据（70-75 必须读 reject）实测 **6/6 reject**，说明它已含 `109f124`。但它缺 `ac98167`（T4c）之后的改动。**我另测了 T4c 语义在本产物上是否成立**：`struct P{x:i32;y:i32}` 的 `a + a` 被 `dist/miko.exe` 拒绝（`error: operator operands are incompatible`），cpp 也拒绝（`error: operator '+' cannot be applied to 'P' and 'P'`）——**语义在，故 dist 可作为 self 基线**。**但验收前必须由 toolchain 从 `b04c217` 重建 dist，并把新哈希写进本方案 D 节。产物不重建，D 节的 self 列不可验收。**

---

## A. 根因分析

五条结论，每条附命令与真实输出。**结论的形状是：三处不一致不是同一个 bug 的三个副本，而是五个独立选择，其中两个（A4、A5）只在 IR 层可见。**

### A1. interp 根本没有静态类型参与运算，i32 的语义无处安放

```
命令：build-vs-llvm\Release\miko.exe --run out\t55plan\p1_wrap.miko
源：  let a: i32 = 2147483647; let b: i32 = a + 1; print(b);
      let c: i32 = -2147483647 - 1; let d: i32 = c - 1; print(d);
      let m: i32 = 2147483647; let n: i32 = m * 2; print(n);
输出：interp : [2147483648 / -2147483649 / 4294967294]
      cpp    : [-2147483648 / 2147483647 / -2]
      self   : [-2147483648 / 2147483647 / -2]
```

**三个值全部越出 `i32` 的值域，而变量声明就是 `i32`。**

```
命令：build-vs-llvm\Release\miko.exe --run out\t55plan\p2_divmin.miko
源：  let min: i32 = -2147483647 - 1; let q: i32 = min / -1; print(widen(q));
输出：interp : [rem=0 / div=2147483648]
      cpp    : [rem=0 / div=-2147483648]
      self   : [rem=0 / div=-2147483648]
```

**根因在代码里，是结构性的**：`src/runtime/Interpreter.cpp:1029` `Interpreter::applyBinary` 的整数分支是

```cpp
const long long l = left.asInteger();
const long long r = right.asInteger();
if (op == "+") return Value::integer(l + r);
```

**运算只看到 `long long`，拿不到 `BinaryExpr` 的静态类型**，所以"i32 运算后回绕"这件事在 interp 里没有承载体。`Value` 也不携带类型。唯一的溢出守卫是 `:1059` 的 `l == std::numeric_limits<long long>::min() && r == -1`——**64 位的边界，与 i32 无关**，那正是 approved 语义 2 在 32 位上的位置。

**"拿不到"不是推断，`BinaryExpr` 上确实没有可拿的东西：**

```
命令：读 include/miko/ast/Ast.h:128-140
  :128 class BinaryExpr final : public Expr {
  :130     BinaryExpr(std::string op, ExprPtr left, ExprPtr right);
  :132     const std::string& op() const;
  :133     const Expr& left() const;
  :134     const Expr& right() const;
  :136 private:
  :137     std::string op_;
  :138     ExprPtr left_;
  :139     ExprPtr right_;
  :140 };
```

**三个成员：算子、左、右。没有类型字段。** 所以 approved 语义 5 的落地不是"读现成的定型"，而是**先在 AST 上把定型存下来，再让 interp 读它**——这与 64 的台账注释（`:172`）指出的一致。

> **A1 与 approved 语义 5 的关系**：语义 5 要求"interp 必须使用 sema 提供的表达式定型，不得另建第二套类型检查"。今天 interp **一套都没有**——不是有第二套，是没有。所以语义 5 的落地不是"把第二套删掉并接到 sema"，而是**新建这条通路**：sema 把 `BinaryExpr` 的定型结果写进 AST，interp 读它并按该宽度回绕。这与 64 的台账注释一致（`:172` 指出 interp 半边是 `applyBinary` 加 `include/miko/ast/Ast.h` 上缺失的 `BinaryExpr` 静态类型）。

### A2. cpp 的字面量定型存在，但符号不参与；越界拒绝发生在 codegen 而不是 Sema

```
命令：build-vs-llvm\Release\miko.exe --compile out\t55plan\p4_intmin.miko
源：  fn min_value(): i32 { return -2147483648; } let x: i32 = -2147483648;
输出：cpp    : REJECT  error: cannot convert 'i64' to 'i32' in native codegen
      interp : [-2147483648 / -2147483648]
      self   : [-2147483648 / -2147483648]
```

```
命令：build-vs-llvm\Release\miko.exe --compile out\t55plan\p3_oob.miko
源：  let x: i32 = 2147483648;
输出：cpp    : REJECT  error: cannot convert 'i64' to 'i32' in native codegen
      interp : 接受并打印 2147483648
      self   : 接受并静默回绕，打印 -2147483648
```

**根因两处，都在 C++ 侧**：

```
src/codegen/NativeCompiler.cpp:2418
    return integerLiteralFitsI32(parseIntegerLiteral(integer->value())) ? Type(TypeKind::I32) : Type(TypeKind::I64);
src/codegen/NativeCompiler.cpp:91
    bool integerLiteralFitsI32(long long value) { ... }
src/codegen/NativeCompiler.cpp:2654
    throw std::runtime_error("cannot convert '" + value.type.name() + "' to '" + target.name() + "' in native codegen");
```

1. **`:2418` 只看 `integer->value()`**，即去掉负号后的字面量。`-2147483648` 是"一元负号作用于 `2147483648`"，`2147483648` 不 fit i32 ⇒ 字面量被定成 `i64` ⇒ 负号之后仍是 `i64` ⇒ 转 `i32` 失败。**符号没有参与定型**，这是 68 的全部。
2. **越界拒绝在 `:2654`，即 native codegen**，不是 Sema。消息 `cannot convert 'i64' to 'i32' in native codegen` 报的是**内部转换失败**，既没点名"这个值不适合 i32"，也没给合法范围，而且**它发生在类型检查通过之后**。这违反 approved 语义 4 的两个要求（位置在 Sema、诊断点名值/类型/范围）。

> **A2 对边界的影响**：67 现在读 `cpp = reject`，但它"绿"的方式不满足语义 4——**一个用例通过不等于判据被满足**，这是 T55 里最容易糊过去的一格。

### A3. self 前端的字面量定型是第三套，且永远返回 i64

```
命令：读 compiler/type.miko:95-123
  :101  if first >= '0' && first <= '9' { ... return type_i64(); }
  :116  if first == '-' && len(expr) > 1 && is_digit(char_at(expr, 1)) { return type_i64(); }
```

**任何整数字面量，带不带负号，一律 `i64`；没有任何值域检查。** 这就是 A2 表格里 `self` 列两行的直接原因：67 接受并静默回绕（`2147483648` → `-2147483648`），68 接受（因为 `i64` 能装下，后续也没人要求它变 i32）。

> **A3 与 A2 的关系（重要）**：cpp 与 self 是**两套独立实现**，同一个语义要在两处各写一遍。这不是重复代码问题，而是 **F 节必须裁决的 parity 边界**：`compiler/type.miko` 是 self 前端的类型系统，`src/sema/Type.cpp+Sema.cpp` 是 C++ 前端的类型系统。**没有第三个"共享类型系统"可以接。**

### A4. self 的聚合元素槽按"首个初始化表达式"定型，声明的元素类型被忽略

```
命令：dist\miko.exe out\t55plan\p5b_agg.miko out\t55plan\p5b_self
源：  let a: i32 = 7;
      let v: [i32; 2] = [a, a];      // 元素是 i32 变量
      let w: [i32; 2] = [7, 8];      // 元素是整数字面量，声明 i32
      let u = [7, 8];                // 无声明
self IR（按源码顺序）：
      %t3  = alloca [2 x i32]        ← v，元素来自 i32 变量
      %t7  = alloca [2 x i64]        ← w，声明 i32 但元素是字面量
      %t10 = alloca [2 x i64]        ← u
```

```
命令：build-vs-llvm\Release\miko.exe --compile out\t55plan\p5b_agg.miko --emit-ir
cpp IR：
      %v = alloca [2 x i32], align 4
      %w = alloca [2 x i32], align 4
      %u = alloca [2 x i32], align 4
```

**同一个 `[i32; 2]` 声明，self 与 cpp 给出不同槽宽；而在 self 内部，`[a,a]` 与 `[7,8]` 又给出不同槽宽。**

**根因**：`compiler/codegen_ll.miko` 的 `lower_let_array` 用 `let elem_ty = first.ty;` 决定数组类型，**声明的 `[i32; 2]` 不参与**；而整数字面量的 `first.ty` 是 `i64`（A3），于是 `[2 x i64]`。

> **A4 是 approved 语义 7 的全部**（`[i32; N]` 在 IR 中必须是 `[N x i32]`）。**它只在 IR 层可见：** 三个程序打印的值都正确，`81_char_array_paired_with_i32_array` 今天三引擎全绿——**用例是绿的，语义是错的。** 这解释了为什么 `tools/t55-verify.ps1:102-124` 要单独设一格 IR 判据。

### A5. self 的 i32 算术"值正确、宽度错误"——靠 trunc 兜住，不是靠宽度

```
命令：dist\miko.exe tests\diff\64_i32_arithmetic_wraps.miko out\t55plan\r64.self
self IR：
      %t1  = sext i32 %t0 to i64
      %t3  = trunc i64 2147483647 to i32
      %t4  = sub i64 0, 2147483647
      %t5  = sub i64 %t4, 1
      %t7  = trunc i64 %t5 to i32
      %t9  = sext i32 %t8 to i64
      %t10 = add i64 %t9, 1
      %t12 = trunc i64 %t10 to i32
```

**每一次 i32 运算都被 `sext` 抬到 i64、在 i64 上算、再 `trunc` 回 i32。** 于是：

```
命令：dist\miko.exe tests\diff\64_i32_arithmetic_wraps.miko → [add=-2147483648 / sub=2147483647 / mul=-2 / neg=-2147483648]
命令：dist\miko.exe tests\diff\78_i32_min_div_neg_one_direct.miko → [-2147483648]
```

**值是对的**（trunc 恰好实现了回绕），**宽度是错的**（approved 语义 6 要求"发出真实宽度 i32 运算并保留 sext"）。

> **A5 是本次方案里最需要说清的一条**：64 与 78 的 `known-defects` 条目写着 self 是 DIFF（`:168`、`:225`），**今天 self 两格都已 ok**。台账落后于实测。但**"self 绿了"不等于 A5 消失了**——它绿的原因是 trunc 兜底，而不是宽度做对。**一个用用例看不见的缺陷，不能因为用例变绿而判定它修好了。**
>
> **A5 与 `/` `%` 的关系**：64 的三个形状（`+ - *` 与一元负号）在 i64 上算再 trunc，与在 i32 上算等价；**`/` 与 `%` 不等价**——`INT_MIN / -1` 在 i32 上是 poison，在 i64 上不是。C1（`5ed8fcd`）已经在 cpp 侧把这一对用 CFG 分支绕开，self 侧 `78` 也读 ok，**但这依赖的是"先算 i64 再 trunc"这条**，与 approved 语义 6 要求的分支不是同一条路径。**S5a 若把 `+ - *` 改成 i32 而 S5b 未同时处理 `/ %`，`INT_MIN / -1` 会从"trunc 兜住"变成"真的 poison"。这是本方案最大的单点风险，见 E3。**

---

## B. 红测试清单

命名规则先说清，因为 difftest 的 `-Filter` 用 `-like`（`tools/difftest.ps1:598`：`$_.BaseName -like $Filter`）：**`-like` 里 `[` `]` `*` `?` 是通配符。**

**当前用例总数（实测，含 T4c 发布后的 100 条）**：
```
tests\diff\*.miko        = 89      (difftest.ps1:591)
examples\*_error.miko    = 11      (difftest.ps1:596)
                        = 100 条
```
（本方案初稿写的"89 条"只数了 `tests/diff`，漏了 `examples` 那 11 条 **reject 用例**——**reject 用例同样在 difftest 的判据范围内，漏数它们会让"新用例加进去之后总数是多少"对不上账**。）

**这 100 条里没有任何一个名字含 `[ ] * ?` 四个字符（实测）**，所以风险只来自**新名字**与**过滤模式**。

**规矩（三条，全部为硬约束）**：

1. **命名**：一律 `83_`–`91_` 数字前缀（实测 83..92 全空），名字只用 `[a-z0-9_]`，**不含通配字符**；过滤时写完整前缀 `-Filter '83_*'`，不写 `-Filter '*i32*'`（后者会跨任务误捕）。
2. **每条新用例必须显式声明 `[backends=interp,cpp-llvm,self-llvm]`**（Lead 修正 6）。**声明位置是同名 `.expected` / `.reject` 文件的元数据行，不是 `.miko`**（这一点本方案初稿弄错过，见 G 节更正）。实测当前 100 条用例的分布：

```
用例总数            100     (tests/diff 89 + examples/*_error.miko 11)
声明 [backends=...]  36     其中 tests/diff 35 + examples 1 (vec_index_error)
省略                 64
```

`tools/difftest.ps1:734` 对每个省略的用例无条件 `Add`，`:875-876` 聚合成一条 WARNING。**新用例不再往上加这 64。**
3. **88/89 是 IR 用例，禁止写进 `tests/diff/`**（Lead 修正 5，见本节末的表）。

| 编号 | 用例名 | 覆盖的语义 | 今天三引擎读数（实测） | 期望（T55 完成后） |
|---|---|---|---|---|
| 83 | `83_i32_wrap_interp_witness` | 1 回绕 | interp 2147483648 / cpp -2147483648 / self -2147483648 | 三引擎全 `-2147483648` |
| 84 | `84_i32_div_min_by_neg_one_interp` | 2 除法边界 | interp 2147483648 / cpp -2147483648 / self -2147483648 | 三引擎全 `-2147483648` |
| 85 | `85_i32_rem_min_by_neg_one_interp` | 2 余数边界 | 三引擎全 `0` | 保持 `0`（回归守卫，防 S5b 把 `%` 改坏） |
| 86 | `86_i32_min_literal_accepted_cpp` | 3 负号参与定型 | cpp REJECT / interp ok / self ok | 三引擎全 ok |
| 87 | `87_i32_literal_out_of_range_rejected` | 4 越界拒绝（**需要 i32 时**） | interp ACCEPTED / cpp reject（措辞错位）/ self ACCEPTED | 三引擎全 reject，Sema 级诊断点名值/类型/范围 |
| 90 | `90_char_arith_current_answer_pinned` | 钉住 `char + i32` 的当前答案（**待 T65 裁决**） | 三引擎全 `98` | 保持 `98`，**文件头注明「当前答案，待 T65 裁决，不是已决定」** |
| 91 | `91_i64_literal_beyond_i32_accepted` | 4 的**对偶**：需要 i64 时不得拒绝 | `let x: i64 = 5000000000;` 待实测 | 三引擎全 ok，输出 `5000000000` |
| 88 | `88_i32_array_slot_width_ir` | 7 聚合槽宽 | self `[2 x i64]` / cpp `[2 x i32]` | **不属于 difftest**，见下方 IR 断言表 |
| 89 | `89_i32_arith_ir_width_no_promotion` | 6 真实宽度 + sext | self `add i64` + trunc / cpp `add i32` | **不属于 difftest**，见下方 IR 断言表 |

**87 与 91 是成对的红用例（Lead 修正 2）。** 87 证明"会拒绝"，91 证明"没拒绝过头"。**只有 87 的话，S2 可以用一把过宽的尺子通过——把 `let x: i64 = 5000000000;` 一起打死，87 依然红变绿。** 这就是 91 存在的全部理由。

**90 的性质必须写清（Lead 附准）**：它不是判据，是**钉桩**。它今天三引擎一致读 `98`，而一致的**原因是三者都还没对 `char + i32` 做过选择**，不是三者选了同一个答案（A/E2 已证）。**它的作用是在 S5a/S5b 改变这条路径时立刻变红，从而把"顺带决定"变成"显式决定"。**

**88/89 的 IR 断言表（Lead 修正 5：匹配串必须在这里写死，不留给开发阶段自由发挥）**

| 用例 | 引擎 | 必须匹配（正则，逐条断言） | 必须不匹配 |
|---|---|---|---|
| 88 | self-llvm | `alloca \[2 x i32\]` **出现于该 i32 数组的槽** | `alloca \[2 x i64\]`（该数组） |
| 88 | cpp-llvm | `alloca \[2 x i32\]`（对照组，须与 self 一致） | `alloca \[2 x i64\]` |
| 89 | self-llvm | `\badd i32\b`、`\bsub i32\b`、`\bmul i32\b` 各至少一次 | `\badd i64\b` 后 3 行内出现 `trunc i64 .* to i32`（即"抬宽再截断"形态） |
| 89 | self-llvm | `sext i32 .* to i64` **仍存在**（打印路径的合法提升） | — |

**"必须不匹配"的一栏是这一格真正的判据。** 只断言"存在 `add i32`"是不够的：一个实现可以**同时**发出 `add i32` 与旧的 `add i64`+`trunc` 路径（例如新增了正确路径却没删旧路径），此时"存在"成立而缺陷仍在。**这是纪律 250 的同一形状：让 A 与 B 可区分之后，不能只检查 A 出现了，还要检查 B 消失了。**

**为什么 83/84/85 需要三个独立用例，而不是复用 64/65/66/78**：那四个已存在，且各自绑定了 `widen()` 或 `to_string_i64` 的写法；**64 与 78 的台账条目说 self DIFF 而实测 self ok，复用它们会把"台账重对齐"和"新语义验收"两件事混在同一个格子里**（Lead 在 C 节要的正是这种可分性）。新建 83/84/85 三条**只断言值**、写法最短、没有辅助函数可争论。

**86 与 68 的区别**：68 同时含"变量形式"和"返回值形式"（cpp 两条不同代码路径）；86 是**只有变量形式的最小见证**，用于在 S 步骤推进时定位"哪一半修好了"。

**88 与 89 是 IR 用例，difftest 看不到。** 它们必须由 `tools/t55-verify.ps1` 的 IR 格断言（`$irChecks`，`:118`）。**这一点必须在评审时明确：B 节 9 条里有 2 条不属于 difftest 的能力范围，把它们写进 `tests/diff/` 会得到两个永远绿的假用例。**（Lead 修正 5 已把这条升为硬约束：88/89 **只允许**存在于 t55-verify 的 IR 断言里。）

---

## B'. B 实施记录（已完成，2026-12-07）

**产出**：7 条新用例（`tests/diff/83..87,90,91`）+ 2 个 IR fixture（`tools/t55-ir/88,89`）+ 台账 4 条 + `$irChecks` 真正执行。**未提交、未推送。**

### 新用例与实测读数（`b04c217` 产物，全部声明三引擎）

| 用例 | interp | cpp | self | 角色 |
|---|---|---|---|---|
| `83_i32_wrap_interp_witness` | DIFF `2147483648` | ok `-2147483648` | ok | interp 回绕缺口的最小见证 |
| `84_i32_div_min_by_neg_one_interp` | DIFF `2147483648` | ok `-2147483648` | ok | **interp 上 INT_MIN/-1 的唯一入口**（65 的 n/a 关掉了那条通道） |
| `85_i32_rem_min_by_neg_one_interp` | ok `0` | ok `0` | ok | S5b 加 CFG 分支时的回归守卫（绿着，必须一直绿） |
| `86_i32_min_literal_accepted_cpp` | ok | **REJECT** | ok | 声明位置能写 INT32_MIN = S1 的验收格 |
| `87_i32_literal_out_of_range_rejected` | **ACCEPTED** | reject | **ACCEPTED** | 越界必须在编译期拒绝（reject 用例） |
| `90_char_arith_current_answer_pinned` | ok `98` | ok | ok | **钉住当前答案，待 T65 裁决** |
| `91_i64_literal_beyond_i32_accepted` | ok `5000000000` | ok | ok | 范围检查不许过度（与 87 成对） |

门禁：`95 pass, 12 known, 0 fail, 0 stale-ledger, 0 env-unready (107 cases)`。
**新增 7 条全部声明了 `[backends=...]`，省略数仍是 64 —— 没让"默认三引擎"的警告变多。**

### 两处对方案原文的改动，各有理由

**① `87` 用「返回位置」而不是「声明位置」。**
方案 B 节原写 `87 = 4 越界拒绝（需要 i32 时）`，而 `let x: i32 = 2147483648;` **已经是 67**。再写一遍会得到一条同主语、同缺陷、同读数的用例 —— 看着是覆盖，其实没有信息。改用返回位置：`fn f(): i32 { return 2147483648; }`，这是两个前端里都独立的一条检查路径。

改完之后 87 与 68 构成一对，这是它真正的价值：

```
68  fn min_value(): i32 { return -2147483648; }    S1 之后必须 ACCEPTED
87  fn f(): i32 { return 2147483648; }            S2/S3 之后必须仍然 REJECTED
```

**这一对是 S1 的防过度闸门。** 一个"把接受范围放宽到什么都装得下"的 S1 会让 68 绿、87 也绿，而 87 永远不许绿。合起来说：边界在 INT32_MIN 处闭合、在 INT32_MAX+1 处排斥。

**② `88/89` 的 IR 判据此前是死代码。**
`$irCheck` 曾是单个哈希表（`:203`），定义了而**从未被任何断言读过**。一个定义了但没人读的判据，与没有判据在表现上完全一样 —— 与 `-Step 0` 的"注释承诺、代码没有"是同一个毛病。现在改成 `$irChecks` 列表 + 真正执行的断言块，并且**三条路径都验过能触发**：

```
符合                    -Step 1/2  → "现状…符合"
不符转红                -Step 4    → 88 缺 alloca [2 x i32] / 多 alloca [2 x i64]   exit 1
                        -Step 5    → 89 缺 add/sub/mul i32 / 多 add/sub/mul i64       exit 1
能力边界提前移动（提示）  私有副本把 DueAt 推到 6 且对调形态 → 报"提前移动"            exit 1
```

顺带纠正原注释的一处归属错误：旧注释写"IR 格（S6）"，但聚合槽宽是 **S4** 的事（S6 是 interp）。已改为 `DueAt = 4`（88）与 `DueAt = 5`（89，S5a）。

### fixture 的位置
`tools/t55-ir/`，**不在 `tests/diff`**。放进去会得到两条永远绿的假用例 —— difftest 比的是 stdout，看不见 IR。已实测确认两个 fixture 都不在 `tests/diff`。

### 台账改动（4 条新增 + 2 条收窄）
```
新增  83  interp DIFF        84  interp DIFF
      86  cpp REJECT         87  interp+self ACCEPTED
收窄  64  @(interp,self) -> interp
      78  @(interp,self) -> interp
```
**收窄的理由**：64/78 的台账写 self 是 DIFF，实测 self 早已 ok。留着这一半会把 self 永久遮蔽 —— 与 65 那个 n/a 同一形状。**但要说清收窄之后绿的意思**：self 靠 `sext→add i64→trunc` 拿到了对的**值**，**宽度仍然是错的**，宽度只在 IR 里看得见，那是 89，不是这两条用例。已写进两条 Note。

### B 造成的读数（Lead 要的那份）
`-Step 1`：只有 `68 [cpp]` 一格红，83–91 不出现（规矩：step1 不含新用例）。
`-Step 2`：4 格红 —— `68/86 [cpp]`（归 S1）、`67/87 [interp]`（归 S2）。**这就是 S1+S2 的工作清单，没有第五格。**

---
## S1'. S1 实施记录（已完成，2026-12-07）

**改动**：`src/codegen/NativeCompiler.cpp` 一处语义 —— 负号参与字面量定型。**未提交、未推送。**

### 重建（Lead 要求：不贴命令的读数不算）

```
重建前  miko 0.3.0 (LLVM enabled) ... commit: 1bdebb49fdd2-dirty      sha256[0:16]=bdc146c2b82526d0  mtime 12/02/2026 14:42:39
命令    cmake --build build-vs-llvm --config Release --target miko     exit 0，21s
重建后  miko 0.4.0 (LLVM enabled) ... commit: b04c217eb592-dirty      sha256[0:16]=540e56ab09757b24  mtime 12/07/2026 18:36:17
identity 行  cpp=miko.exe @b04c217eb592-dirty (HEAD b04c217eb592, current)   ← 不再是 STALE-BUILD
```

**一次要注意的观察**：恢复改动后再次重建，同一份源码得到 `sha256[0:16]=76b593ec9667b6fd`，与第一次的 `540e56a` 不同。PE 内嵌时间戳，**所以哈希不是源码身份**；能当身份的是 `--version` 的 commit 行 + 行为读数。把哈希写成"这就是那个二进制"会误导下一个人。

### 改法（三处，都是加法）

```
① :91 之后新增 negatedIntegerLiteralValue()
   负号直接作用于整数字面量时，返回取负后的值；否则返回 false，走原路径。
② inferExprType 的 UnaryExpr "-" 分支
   先试取负值，按取负后的值判 fitsI32，而不是按字面量本身的量值。
③ emitUnary 开头加常量快路径
   把带符号字面量发成**一个**带符号常量，宽度按取负后的值定。
```

**为什么必须改 ② 和 ③ 两处**：只改类型会造出"类型说 i32、值是 i64 常量"的错配；只改值会造出"值是 i32、类型说 i64"。原来的路径是先发正的量值（i64）再 `CreateNeg`，类型和值正是这样分开的。两处用同一个判据 `integerLiteralFitsI32(取负后的值)`，所以不可能不一致。

**没有动 `integerLiteralFitsI32` 本身**（它早就对负数正确，`>= -2147483648` 是真的），也没有动另外两个调用点 `:998`（纯字面量）与 `:2418`（纯 IntegerExpr）。S1 只加了一条**只对"负号+字面量"生效**的快路径。

### 五个验收格（真实读数）

```
68_int32_min_literal                 cpp REJECT → ACCEPTED   [lit=-2147483648 / ret=-2147483648]   ← 两种形式都通
86_i32_min_literal_accepted_cpp      cpp REJECT → ACCEPTED   [-2147483648]
87_i32_literal_out_of_range_rejected cpp **仍 REJECT**        error: cannot convert 'i64' to 'i32' in native codegen
91_i64_literal_beyond_i32_accepted   cpp 仍 ACCEPTED         [5000000000]
67_i32_literal_out_of_range          cpp 仍 REJECT
```

**87 没有变绿，这是 S1 通过的必要条件。** 一个"放宽到什么都装得下"的改法会让 87 变绿；它没变，说明边界是**找到了**而不是**挪走了**。

### 门禁

```
改前  95 pass / 12 known / 0 fail / 0 stale-ledger  (107 cases)
改后  97 pass / 10 known / 0 fail / 0 stale-ledger  (107 cases)
```
pass +2（68、86），known −2（两条移出台账）。**known 只减不增，符合 Lead 的约束。**

`-Step 1` → **exit 0，全表相符**。`-Step 2` → 2 格红，正是 S2 的清单：`67/87 [interp]`。

### Lead 第 5 项自查：用 A/B 而不是断言

"确认没被波及"不能靠读代码宣布。做法：`git stash push -- src/codegen/NativeCompiler.cpp`，重建出 pre-S1 二进制（实测它复现旧行为：68/86 REJECT），同一探针在两版上各跑一次，再 `git stash pop` 重建回来。

**探针覆盖必须不变的那一侧**：无符号小字面量进 i64 上下文（`let x: i64 = 100;`）、无符号超 i32（`2147483648`）、负号后接近 i64 下界（`-9223372036854775807`）、负号后仍超 i32（`-2147483649`）、i32 上界、负号+小字面量、负号+变量。

```
cpp 输出      两版逐行相同：100 2147483648 -9223372036854775807 -2147483649 2147483647 -5 -5
IR 关键行      store i64 100 / store i64 2147483648 / store i64 -9223372036854775807
              store i64 -2147483649 / store i32 2147483647 / store i32 -5      —— old/new 计数全等
IR 全文       规范化（去 !dbg 与临时编号）后**完全一致**，188 行对 188 行，零差异
```

**"零差异"比"读数相同"强**：读数相同只能证明这几个值出来了，IR 相同能证明中间每一步的宽度都没动。

### 一个仍然存在的缺口（不在 S1 范围，记录在案）
`-9223372036854775808`（INT64_MIN）今天仍然**不能写字面量**：`parseIntegerLiteral` 对 `9223372036854775808` 抛 "out of range for i64"，而负号在语法上是另一个节点。所以 i64 的下界只能 `-9223372036854775807 - 1` 到达。这与 S1 修好的 i32 下界是**同一个毛病在更宽的类型上重演**，但 i64 字面量的符号语义不在 T55 批准范围内，未动。

---
## S2'. S2 实施记录（已完成，2026-12-07）

**改动**：`src/sema/Sema.cpp` + `include/miko/sema/Sema.h`。**未提交、未推送。**

### 根因比我原方案写的更干脆

原方案 A2 说"cpp 的字面量定型存在但符号不参与"。落地时发现真正的一层在 **Sema**：

```cpp
// Sema::inferExpr，改之前
if (dynamic_cast<const IntegerExpr*>(&expression)) {
    return Type(TypeKind::I32);      // ← 每一个整数字面量都是 i32，不看数值
}
```

**它既不看数值，也不看符号，也不看范围。** 于是 `5000000000` 是一个装不下自己的 i32；`let x: i32 = 2147483648;` 因为"推断 i32、声明 i32"而**合法通过**。这三个前端对同一个数字给出三种答案：

```
Sema（interp 与 cpp 共用）      每一个整数字面量 = i32
NativeCompiler::inferExprType   fits i32 → i32，否则 i64（S1 之后符号参与）
compiler/type.miko（self）      一律 i64
```

### 改法

```
① inferExpr(IntegerExpr)   按**数值**定型：装得下 i32 → i32，否则 i64
② inferExpr(UnaryExpr "-") 负号直接作用于字面量时，按**取负后的数值**定型（S1 在 cpp 侧的镜像）
③ 新增 tryIntegerLiteralValue() / reportIfLiteralOutOfRange()
④ 接到 let / assign / return 三个位置，按**目标类型**判范围
```

**按目标类型判，不是按"是不是 i32 字面量"判** —— `let x: i64 = 5000000000;` 合法且必须保持合法。这是 Lead 强制修正 1 的代码体现，91 是它的守卫。

**诊断三要素齐全，且不再提 codegen**：
```
error: integer literal 2147483648 does not fit in 'i32' (legal range -2147483648..2147483647)
```
值（2147483648）、类型（i32）、合法范围（-2147483648..2147483647）三者都在，且**没有任何 "in native codegen" 字样** —— 出现它就说明这条路径没走 Sema。范围检查只覆盖 i32/i64：char 与 byte 有自己的转移规则和 T63，把它们并进来等于替未裁决的语义表态。

### 验收格（A/B 实测，pre-S2 = post-S1 基线）

```
                                pre-S2（post-S1）        S2 之后
67_i32_literal_out_of_range     interp ok   cpp REJECT   interp REJECT  cpp REJECT
87_i32_literal_out_of_range_rejected  interp ok  cpp REJECT   interp REJECT  cpp REJECT
91_i64_literal_beyond_i32_accepted    interp ok  cpp ok       interp ok      cpp ok      ← 不许变红，没变
86_i32_min_literal_accepted_cpp       interp ok  cpp ok       interp ok      cpp ok      ← S1 成果没被推翻
68_int32_min_literal                  interp ok  cpp ok       interp ok      cpp ok
```

**A/B 方式**：`git stash push -- src/sema/Sema.cpp include/miko/sema/Sema.h` → 重建 → 量 → `git stash pop` → 重建。这个 stash 只去掉 S2、保留 S1，所以基线正是"post-S1"。

### Lead 第 6 项自查：三条既有错误用例

```
26_let_type_mismatch  cannot initialize variable 's' of type 'string' with 'i32'
29_assign_type        cannot assign 'string' to variable 'x' of type 'i64'
30_return_type        cannot return 'string' from function returning 'i64'
```
**pre-S2 与 S2 之后逐字相同**，两版都实测。注意 26 里的 `42` 仍报 `i32` —— 42 装得下 i32，S2 没有把它变成 i64，措辞因此没动。若 S2 写成了"所有字面量都变成 i64"，这条会变成 `with 'i64'`，是一次没被要求的措辞变更。

### Lead 第 4 项：codegen 的拒绝路径已成守卫
全库 107 条用例（`tests/diff` 96 + `examples/*_error` 11）逐条用 `--compile` 扫 `in native codegen`：**命中 0**。`:2654` 那条路径从此是"走到这里就是 bug"的守卫。

### 门禁
```
S1 之后   97 pass / 10 known / 0 fail / 0 stale-ledger  (107 cases)
S2 之后   97 pass / 10 known / 0 fail / 0 stale-ledger  (107 cases)
```
pass 与 known 数都没动 —— 因为 67/87 在 self 上仍然红，S2 只把 interp 那半修好了。`-Step 2` → **exit 0**。

### 一个仪器缺口：difftest 的 stale-ledger 是按**用例名**判的，不是按引擎

S2 之后 67/87 的 interp 格已经修好，台账却仍写着 `@(interp, self)`，而门禁报 **0 stale-ledger**。原因在 `tools/difftest.ps1:811`：

```powershell
if ($entry -and -not $ledgerUsed.ContainsKey($name)) {   # ← 按名字
```
`$ledgerUsed[$name]` 只要有**任一**引擎命中台账就被置真（`:801`），于是整条 stale 扫描被跳过 —— **"某一半已修好"永远不会被发现**。

这是与 `-Step 0` 的假注释、死掉的 `$irCheck` 同族的第三个样本：**仪器的沉默与成功不可区分**。它也正是 64/78 当初能长期挂着 `self` 的原因。

我没有改 `tools/difftest.ps1`（不属 T55 范围，且是 toolchain 的仪器），**改为手工收窄台账** 67/87 → `self`，并在 Note 里写明是手工做的、为什么仪器没要求。修 difftest 那行需要单独授权。

---
## S3'. S3 实施记录（已完成，2026-12-07）

**改动**：`compiler/type.miko`、`compiler/main_ll.miko`、`tools/known-defects.psd1`（删 67/87 两条）、`tools/difftest.ps1`（授权仪器修复）、`tools/t55-verify.ps1`（值格前移判据）。**未提交、未推送。**

### 范围修正：拒绝通道不在 type.miko

Lead 给的范围是"`compiler/type.miko` 的字面量定型 + self 前端的范围检查"。落地时发现**前半句实现位置对、后半句位置必须改**：

```
compiler/type.miko::infer_literal_type   只返回类型字符串，没有任何诊断通道
compiler/sema.miko::check_program        只产出检查日志，从不拒绝
compiler/main_ll.miko::check_static_rules  真正的拒绝通道（返回错误串 -> report_error -> return 1）
```

所以 `type.miko` 无论怎么改都**不可能**让 self 拒绝 67 —— 它没有说"不"的能力。范围检查因此落在 `main_ll.miko::check_types` 的 let 与 return 两处，`type.miko` 负责定型一致。两件都做了。

### 为什么 self 原来会接受（比我预期的更糟）

```miko
// compiler/main_ll.miko::tc_compatible，改之前
if (tc_is_numeric(have) && tc_is_numeric(want)) { return true }
```

**任意两个数值类型都相容**，于是 `let x: i32 = <任何 i64>` 一律通过。而 `tc_atom_type` 把每个整数字面量定型为 `i64`。

更糟的是它的后果，A/B 实测：

```
pre-S3   dist/miko.exe 编 67  ->  接受，运行打印 -2147483648
```

`2147483648` 被**静默截断**成 INT32_MIN。它不只是"接受了越界字面量"，而是把越界值悄悄变成了另一个数，且没有任何诊断。这比 interp 打印 `2147483648` 更隐蔽 —— 后者至少把越界值原样交出来。

### 改法

```
type.miko    int_literal_digits()     数字归一化（去符号/去下划线/去前导零）
             magnitude_exceeds()      量级比较
             magnitude_limit()        各类型各符号的上限量级
             literal_range_error()    诊断构造（与 C++ Sema 逐字相同）
             infer_literal_type()     按值域定型，符号参与
main_ll.miko import type.miko as types
             check_types 的 let 处    tc_compatible 之前判范围
             check_types 的 return 处 同上
```

**比较在数字字符串上做，不在 i64 上做。** 若先 parse 成 i64 再比，检查本身会在它唯一要判的输入上溢出 —— 一个装不进 i64 的字面量没有可供比较的 i64。比长度、再逐位比字典序，任意位数都不溢出。

**范围检查读不懂就沉默**：`0xFF`、`1.5`、`f(2)` 都返回空串（不判）。在它读不懂的文本上猜，会把看起来像数字的正确程序拒掉。

### 验收格（A/B 实测，pre-S3 = 用 `rebuild-stage0.ps1 -Force` 重建的产物）

```
                                    pre-S3              post-S3
67_i32_literal_out_of_range         self ok  [-2147483648]   self REJECT
87_i32_literal_out_of_range_rejected self ok [-2147483648]   self REJECT
86_i32_min_literal_accepted_cpp     self ok  [-2147483648]   self ok  [-2147483648]
68_int32_min_literal                self ok  [lit/ret 各 -2147483648]  self ok  同
91_i64_literal_beyond_i32_accepted  self ok  [5000000000]    self ok  [5000000000]
```

拒绝时的诊断：
```
error: integer literal 2147483648 does not fit in 'i32' (legal range -2147483648..2147483647)
```
与 C++ Sema **逐字相同**，无 `in native codegen`。

### Lead 第 6 项自查：非字面量路径没被误伤（A/B）

```
                     pre-S3 与 post-S3 逐字相同
26_let_type_mismatch  cannot initialize variable 's' of type 'string' with 'i64'
29_assign_type        cannot assign 'string' to variable 'x' of type 'i64'
30_return_type        function returns 'i64' but 'return' supplies 'string'
```
29 与 30 正是我改的 assign/return 位置，措辞一字未动。

### 三代定点（`tools/bootstrap.ps1`，exit 0）
```
bootstrap: starting compiler is STALE (no-provenance, sources-newer)  -> 从当前源码重建
bootstrap: gen1  4216051 bytes  55/55 cases  70c6f86cba7c84d9
bootstrap: gen2  4216051 bytes  55/55 cases  70c6f86cba7c84d9
bootstrap: gen3  4216051 bytes  55/55 cases  70c6f86cba7c84d9
bootstrap: IR fixed point holds: gen1 == gen2 == 70c6f86cba7c84d9
bootstrap: converged, and every generation compiled every case correctly
```
哈希与 S1/S2 时不同是应有的：编译器源码变了。定点成立才是判据。**self 改坏最先崩的是它自己** —— 这条探针是绿的。

### 台账：67/87 整条删除
两格三引擎现已全绿，`known` 由 10 降到 **8**，`pass` 由 97 升到 **99**。条目原文以注释形式留在 psd1 里（记下它们为什么存在、68/87 的边界配对为何不能被单独满足），条目本身删除。

### 授权仪器修复：`tools/difftest.ps1` 半 stale 缺口

Lead 授权的范围：按"用例名 + 引擎"二元组记录台账命中。已改：

```
:801  $ledgerUsed["$name|$backend"] = $true
:811  逐引擎扫描，跳过本引擎已命中的，PASS 即报 STALE-LEDGER
```

**阴性对照（这是它必须附的"如何让它红"）**，用 64（interp 仍红、cpp 绿），外部台账 `Backend=@('interp','cpp')`：

```
                        修复前(HEAD)                修复后
stale-ledger            0                           1
消息                    （无）                      64: ledgered as known DIFF on cpp but it now passes
exit                    0（成功）                    1
```
修复前：一个引擎已修好、一个仍红时，仪器**完全沉默并返回成功**。修复后：点名引擎、点名声明、计入失败。

### 顺带修出的第二个仪器缺口：值格"前移"判据

S3 做完后 `-Step 2` 由 exit 0 变 exit 1，偏离两处：`67/87 [self] 期望 ACCEPTED 实际 reject`。这**不是台账遗漏**，而是 step 表记录的是"走到该步时的全表快照"，S3 合法改进了同一格，回到前面步骤来跑就会比当步期望更好。

判据因此改成**不对称**的：读数等于某个更晚步骤的期望 → 判为"前移"，列出但不计红；否则仍是偏离。这与 IR 格已有的 `DueAt`/"能力边界提前移动"是同一个概念。

**这条宽容第一次写错了，被阴性对照抓住**：它把见证用例（"任何一步都不许变"）也一起宽容了 —— 给一条见证用例填一个不存在的期望，读数会去匹配 step 表里的合法值，本该报红的 `CHANGED` 被解释成"前移"，**exit 0**。修正为见证用例调用 `Compare-Row -NoAdvance`。

三个对照（"如何让它红"的演示）：
```
对照 A  见证用例填假期望      -> CHANGED + exit 1   （修 -NoAdvance 之前是 exit 0）
对照 B  step 表填无后可救期望  -> DEVIATION + exit 1
对照 C  64 半 stale           -> 修复前 0/exit 0，修复后 1/exit 1
```

最终：`-Step 1/2/3` 全 **exit 0**，`-Step 0` 仍 exit 1（按设计拒绝执行第 0 步）。

### 门禁
```
S2 之后  97 pass / 10 known / 0 fail / 0 stale-ledger  (107 cases)
S3 之后  99 pass /  8 known / 0 fail / 0 stale-ledger  (107 cases)
```
pass +2、known −2，无新增 known、无 fail。

---
## S4'. S4 实施记录（已完成，2026-12-07）

**改动**：`compiler/codegen_ll.miko`（+57）。**未提交、未推送。**

### 现状：声明被读进来，然后没用
```miko
// lower_let_array，改之前
let elem_ty = first.ty;                 // ← 第一个元素的类型
if n == 0 { elem_ty = "i64"; }
let arr_ty = "[" + n + " x " + elem_ty + "]";
```
`let n: [i32; 2] = [7, 8];` 的元素是字面量，`first.ty` 是 i64，于是 `alloca [2 x i64]`、`store i64`、`load i64`。**声明类型被解析出来、传进这个函数、然后一个字都没用。** 这是 T55 标量缺陷在聚合存储上的同形：值对、宽度错。

顺带发现 `ir_type_for` :430-437 早已有 `if t == "i32" { return "i32" }`，注释写着 "S6: a declared i32 is a 32-bit value"，且 :395-398 明确写着 i32 故意不在透传列表里、因为"a width change that belongs to a separate, ordered step"。**转换层早就备好了，缺的只是让声明赢过 `first.ty`。**

### 改法
```miko
fn declared_array_elem_source(ty)     从声明里取元素，源码拼写
fn declared_type_in_stmt(text)        text 路径从 `:` 与 `=` 之间取声明
lower_let_array(..., declared)        elem_ty = 声明优先，first.ty 兜底
```

三个坑，逐个踩到：

1. **AST 在类型后面追加节点注解**：`Type [ Cell ; 3 ] ; a [ 0 ]`。最后一个 `;` 可能属于注解而不是数组。`array_ir_type` 已记录同一陷阱，这里做同样的截断。
2. **`ty` 已经是 IR 拼写**。调用点 2 的 `ty` 经 `miko_type_for_table` 转换过；拿它当元素标签，`[char; 2]` 会变成 i32 标签，`c[0]` 打印 65 而不是 A —— 正是 81 注释预言的第二种变红方式。所以另存 `raw_ty` 传源码拼写。
3. **源码拼写不能直接进标签**（第一次改完就崩在这里）：`Wide` 在 IR 层必须是 `%struct.Wide`。第一版只用源码拼写，58/60/61/63 四条用例全红：`codegen_ll: unknown type 'Wide', which this backend cannot lower`。改用 `miko_type_for_table` —— 它对 `char` 特例保留 `char`、对结构体给 `%struct.X`，两半都对。

### 验收：88 双向
```
必须匹配    alloca [2 x i32]    True
必须不匹配  alloca [2 x i64]    False（真值 False = 不存在）
必须不匹配  store i64           False（真值 False = 不存在）
实际 IR:  %t0 = alloca [2 x i32]
          store i32 %t1 / %t3
          load i32 %t11 / %t19 / %t21 / %t22
```
两条都断言，不只断言前者：一个实现可以新增正确路径而不删旧路径，`alloca [2 x i32]` 和 `alloca [2 x i64]` 能同时出现在一个模块里。

### 验收：81 输出逐字不变
```
interp = A B 7 8
cpp    = A B 7 8
self   = A B 7 8
self IR alloca: %t0 = alloca [2 x i32] | %t17 = alloca [2 x i32]
self IR 裸 char: 无
```
char 数组原本就是 `[2 x i32]`（T63 的副作用），i32 数组现在也正确了；输出一字未动，说明元素读写两侧都跟着走了。

### cpp 侧不受影响（Lead 第 3 项）
```
cpp 88 IR:  %array.literal = alloca [2 x i32], align 4
            %n = alloca [2 x i32], align 4
            store i32 7 / store i32 8
            load i32 %array.load
```
cpp 本来就是对的，S4 没碰 C++ 侧。

### 三代定点（`tools/bootstrap.ps1` exit 0）
```
gen1  4237214 bytes  55/55 cases  e0316a8fd75cdbb7
gen2  4237214 bytes  55/55 cases  e0316a8fd75cdbb7
gen3  4237214 bytes  55/55 cases  e0316a8fd75cdbb7
IR fixed point holds: gen1 == gen2 == e0316a8fd75cdbb7
converged, and every generation compiled every case correctly
```

### 门禁
```
S3 之后  99 pass / 8 known / 0 fail / 0 stale-ledger
S4 之后  99 pass / 8 known / 0 fail / 0 stale-ledger
```
pass、known、fail 三者一格未动。**中途一次 4 fail 是第 3 个坑，修好后归零 —— 那次红灯留在记录里，因为它证明了结构体数组这条路径确实被这条判据覆盖。**

### fixedpoint-ledger 变化对应关系（Lead 要求逐次可解释）
```
e68c6267...  S3 完成后 rebuild-stage0（含 S3 源码）
bdacc4d7...  S4 第一版（源码拼写直接进标签，会崩）
a86bb699...  S4 第二版（改用 miko_type_for_table）
近端          bootstrap 收敛记录 e0316a8fd75cdbb7
```
每次都由 `rebuild-stage0.ps1 -Force` 或 `bootstrap.ps1` 自动写入，无手改。

---
## S5a'. S5a 实施记录（已完成，2026-12-07）

**改动**：`compiler/codegen_ll.miko`（+45）。**未提交、未推送。**

### 现状：每个整数运算都经 i64
```miko
// emit_binop，改之前（所有 + - * / % 共用）
let lc = coerce_i64(state, left.value, left.ty);
let rc = coerce_i64(lc.state, right.value, right.ty);
st_emit(... opcode + " i64 " + ...)
```
`let sum: i32 = a + b;` 实际生成 `sext i32 a -> add i64 -> trunc i64 -> i32`：每个运算符三条指令、两次转换。

### 改法：只让「两侧都是 i32」的 + - * 停在 32 位
```miko
fn int_arith_32bit(op, left_ty, right_ty): bool {
    if op != "+" && op != "-" && op != "*" { return false; }
    return left_ty == "i32" && right_ty == "i32";
}
```
三处刻意排除，各有理由：

| 排除 | 理由 |
|---|---|
| `/ %` | `INT_MIN / -1` 在 i32 无解、sdiv 会 trap，正确做法是 CFG 分支（S5b）。混进这一步会让边界崩溃与这一步的回归无法区分。 |
| `char` | `char + 1` 的结果类型是 **T65 的未裁决问题**；90 只是钉住现状、不表态。把 gate 放宽到 char，等于用一步宽度工作替 T65 做了决定。 |
| 字面量 | 本层整数字面量带 i64 标签（`tc_atom_type`），所以 `a + 1` 是一侧 i32 一侧 i64，仍走旧路。**这是写明的限制，不是疏忽。** |

`coerce_i64` 本身**一字未改**（它还要服务 char 的 zext 与打印路径的 sext），只在算术调用点之前做选择。

### 验收：89 三条 IR 双向
```
判据 1  add i32 / sub i32 / mul i32 三条都存在            True / True / True
判据 2  add|sub|mul i64 后 3 行内 trunc i64 -> i32        命中 0
判据 3  sext i32 -> i64 必须仍存在（打印路径）            3 条
```
实际 IR：
```
%t1  = trunc i64 7 to i32
%t3  = trunc i64 5 to i32
%t6  = add i32 %t4, %t5
%t10 = sub i32 %t8, %t9
%t14 = mul i32 %t12, %t13
%t17 = sext i32 %t16 to i64
%t19 = sext i32 %t18 to i64
%t21 = sext i32 %t20 to i64
```
判据 3 是防过头的那条：把 sext 一起删掉看起来更"纯 i32"，但打印走 i64，删了就是拆过头。

### **这一步不只是宽度：它修了一个能从 stdout 看见的错值**

先记一处我自己的推理错误。改之前我认为"`+ - *` 下 i32 与 i64-then-trunc 结果必然相同，因为 trunc 是环同态"。**这个推理只在中间值被存进 i32 槽时成立**；中间值直接喂给比较时，i64 值未经截断就逃逸了。

A/B 实测（临时把 `int_arith_32bit` 对 `+` 返回 false，重建，测完恢复并复验无残留）：

```
a = 2000000000, b = 2000000000   (i32)
                                  pre-S5a(add i64)   post-S5a(add i32)
(a + b) > 0                        1  ← 错            0  ← 对
(a + b) < 0   (a,b 为负)           1  ← 错            0  ← 对
let s: i32 = a + b                -294967296         -294967296  ← 相同
```
a+b 在 i32 回绕成 -294967296，所以 `> 0` 必须是 false。**pre-S5a 在 i64 里算出 4000000000，比较为真，打印 1。** 这是判据当初没覆盖的一类缺陷：宽度错了，值也跟着错，而且错在 stdout 上可见。

因此 S5a 的性质是：**值也修、宽度也修**，不是纯粹的 IR 保真。

### 崩溃探测（Lead 硬要求）
```
crash_div    INT_MIN / -1, INT_MIN % -1        exit=0  输出=[-2147483648 0]   无 0xC0000095
crash_arith  INT_MIN + -1, - (-1), * (-1)      exit=0  输出=[2147483647 -2147483647 -2147483648]
crash_ovf    INT_MAX + 1                       exit=0  输出=[-2147483648]
```
`/ %` 仍走 i64，所以 `INT_MIN / -1` 在 i64 里算得 2147483648 再截断，**不 trap** —— 这正是"没被卷进来"的证据，不是"侥幸没崩"。三个形态都符合 64 钉住的 i32 回绕语义。

### 值判据五条，一格未回退
```
              interp  cpp    self
64_i32_arithmetic_wraps     DIFF*  ok   ok   known（cpp DIFF 属 T47a）
78_i32_min_div_neg_one      DIFF*  ok   ok   known
83_i32_wrap_interp_witness  DIFF*  ok   ok   known
84_i32_div_min_by_neg_one   DIFF*  ok   ok   known
85_i32_rem_min_by_neg_one   ok     ok   ok   pass   ← S5b 的回归守卫，必须绿
```
67/87 三引擎仍 reject，86/68/91 三引擎仍 ok：S1–S4 成果一格未回退。

### 三代定点（exit 0）
```
gen1  4253214 bytes  55/55 cases  6a335380ce9a192b
gen2  4253214 bytes  55/55 cases  6a335380ce9a192b
gen3  4253214 bytes  55/55 cases  6a335380ce9a192b
IR fixed point holds: gen1 == gen2 == 6a335380ce9a192b
converged, and every generation compiled every case correctly
```

### 门禁
```
S4 之后  99 pass / 8 known / 0 fail / 0 stale-ledger
S5a 之后 99 pass / 8 known / 0 fail / 0 stale-ledger
```

### 残留清单：S5a 之后仍然不精确之处

**已真的走 i32（实测 IR）**
```
a + b          (两侧 i32 变量)        add i32
a - b                                 sub i32
a * b                                 mul i32
参数 x + y     (形参 i32)             add i32
a < b          (两侧 i32)             icmp i32   ← 这一步之前就已是 i32
```

**仍靠 i64 兜住（实测 IR）**
```
a + 1          (i32 变量 + 字面量)     add i64    ← 字面量带 i64 标签
1 + a                                 add i64
c + 1          (char)                 add i64    ← T65 未裁决，刻意不动
-a             (一元取负, i32)         sub i64    ← 一元运算不在本步范围
a / b          (两侧 i32)              sdiv i64   ← S5b
a % b                                 srem i64   ← S5b
a + b          (结果参与比较时)        中间值 add i32，但比较仍 icmp i64
                                      ← 比较侧统一 sext 到 i64，本步未动
```
最后一条值得单独记住：`(a + b) > 0` 现在加法是对的 i32 回绕，但比较仍在 i64 域做。值正确（先回绕再 sext），只是多一条 sext。它不构成缺陷，只是宽度上还差一步。

**字面量截断**：`let x: i32 = 7` 仍生成 `trunc i64 7 to i32`。这个截断**是安全的**，因为 S2/S3 已经在 Sema 侧证明了字面量装得进 i32；codegen 的 trunc 是"已被证明安全"的落地，不是漏检。

**这份清单是 S5b 与 S6 的输入**，也是将来验证"宽度真的对了"的对照表。

### fixedpoint-ledger 逐次对应
```
a86bb699...  S4 第二版（miko_type_for_table）
6a335380...  S5a 三代收敛 IR 哈希（本轮 bootstrap）
87a52f33...  S5a rebuild-stage0（构建期 ledger 条目）
```
`17cdcb98` 是 A/B 探针那一版（`+` 被禁用），**只用于测量，已完全恢复**；恢复后源码与 `2f426666`/`d7020e28` 两版逐字相同（同源、同 1020416 字节，仅 PE 时间戳不同），探针残留检查 0 命中。

---
## S5b'. S5b 实施记录（已完成，2026-12-07）

**改动**：`compiler/codegen_ll.miko`（+78）；新增 `tests/diff/92_i32_overflow_comparison_after_wrap`。**未提交、未推送。**

### 为什么 `/ %` 必须单独一步

`-2147483648 / -1` 的数学答案是 `2147483648`，装不进 i32；而 `sdiv i32 -2147483648, -1` 在 LLVM 里**不是某种回绕，是未定义行为**，在 x86 上对应的指令直接 trap。S5a 敢把 `/ %` 留在 64 位，正因为这个边界是它唯一需要单独一一处理的原因。

### 为什么不用 select

```miko
// 看起来可以，实际不行
select i1 ovf, i32 -2147483648, (sdiv i32 l, r)
```
`select` 的两个臂都**先求值再挑**，所以那次会 trap 的 `sdiv` 已经写进程序里了，挑另一个值并不能把它取消。真正让它不存在的手段是**分支**：走不到那条边，就没有那条除法。

也没有用 phi。phi 要求入边与前驱块顺序对齐，这对手写 IR 发射器是"靠构造保证正确"的东西；用一个结果槽（`alloca` + 两条 `store` + 一条 `load`）不可能写错，而且两条路径在 IR 里**肉眼可见** —— 读 IR 的人真正要核对的正是这个。

### 结构
```
%ovf  = and(is_min, is_neg1)          ; l == INT_MIN && r == -1
br i1 %ovf, label %div.min, label %div.norm
div.min:  store i32 <常量>, ptr %slot  ; / 用 -2147483648；% 用 0
          br label %div.join
div.norm: %d = sdiv|srem i32 l, r
          store i32 %d, ptr %slot
          br label %div.join
div.join: %res = load i32, ptr %slot
```
常量**按运算符分别取**：`/` 得 INT_MIN，`%` 得 0。把这两个写成一个（比如都用 INT_MIN）就是 Lead 警告的那个失败点。

### 一个真实的编译期拦截：cpp parser 又拦了一次

```miko
if (op == "/" || op == "%") && left.ty == "i32" && right.ty == "i32" {
```
cpp 前端：`error: expected '{' before block, got AndAnd`；self 前端接受。这正是 Lead 在 S5a 验收时独立发现并登记的同一处 parser 分歧。`compiler/*.miko` 必须两个引擎都编得过才能 bootstrap，所以本文件改用可移植写法：
```miko
let div32: bool = false;
if op == "/" && left.ty == "i32" && right.ty == "i32" { div32 = true; }
if op == "%" && left.ty == "i32" && right.ty == "i32" { div32 = true; }
if div32 { ... }
```
**parser 本身没动**（那是前端席位的事），这里只是绕开。这条留在记录里，因为它证明那处分歧不是理论问题：它在下一小时就挡住了一次真实的改动。

### 崩溃探测（硬门槛）——两个边界臂分别验证
```
                            exit   输出            IR
INT_MIN / -1                 0     -2147483648    sdiv i32 + CFG（走 div.min）
INT_MIN % -1                 0     0              srem i32 + CFG（走 div.min）
INT_MIN /  1                 0     -2147483648    sdiv i32 + CFG（走 div.norm）
INT_MIN %  1                 0     0              srem i32 + CFG（走 div.norm）
INT_MAX / -1                 0     -2147483647    sdiv i32 + CFG（走 div.norm）
 100 / 7                     0     14
 100 % 7                     0     2
-100 / 7                     0     -14
   5 / 0                     1     error: division by zero
```
无 `0xC0000095`，无 exit 1073741675。**`INT_MIN % -1` 单独测是关键**：若两条臂共用一个常量，它会打印 `-2147483648` 而不是 `0`。只验证除法无法发现这一点。

### 值判据
```
                             interp  cpp    self
85_i32_rem_min_by_neg_one    ok      ok     ok    ← S5b 回归守卫，仍绿
78_i32_min_div_neg_one       DIFF*   ok     ok
84_i32_div_min_by_neg_one    DIFF*   ok     ok
64_i32_arithmetic_wraps      DIFF*   ok     ok
83_i32_wrap_interp_witness   DIFF*   ok     ok
92_i32_overflow_after_wrap   DIFF*   ok     ok    ← 本轮新增（S6 验收格）
```
67/87 三引擎 reject；86/68/91 三引擎 ok。

### 新增用例 92（Lead 批准，按红测试方式加）
```
tests/diff/92_i32_overflow_comparison_after_wrap.miko / .expected   [backends=interp,cpp-llvm,self-llvm]
期望 0，三引擎读数：interp 1（错）| cpp 0 | self 0
```
两件必须写清的事：
1. **这不是"新增 known 违规"**。已有用例没有任何一条回退；92 是一条此前**无人覆盖**的形态，登记它把既有缺陷从隐性变显性。known 8 → 9 记录的是"新识别出的既有缺陷"，不是"变差了"。
2. **条件写成 `if a + b > 0` 而不是 `if (a + b) > 0`**，因为 cpp 前端拒绝后者（`expected '{' before block, got Greater`）而 self 接受。一个引擎解析不了的用例，在那个引擎上什么都测不到。**代价要说明**：这使 92 在 cpp 上测的是无括号形态，括号形态的分歧本身没有被 92 覆盖，它是另一条待办。

### 三代定点（exit 0）
```
gen1  4301149 bytes  56/56 cases  98a5232513b12472
gen2  4301149 bytes  56/56 cases  98a5232513b12472
gen3  4301149 bytes  56/56 cases  98a5232513b12472
IR fixed point holds: gen1 == gen2 == 98a5232513b12472
converged, and every generation compiled every case correctly
```
用例数 55 → 56 是 92 进场。

### 门禁
```
S5a 之后  99 pass / 8 known / 0 fail / 0 stale-ledger  (107 cases)
S5b 之后  99 pass / 9 known / 0 fail / 0 stale-ledger  (108 cases)
```

### 仪器：IR 格也补上"前移"判据

加入 92 后 `-Step 1..4` 全部由 exit 0 变 exit 1。原因不是 92，而是 S4/S5a 做完之后，回到前面的步骤跑，IR 格读到的是**后步才该有的形态**，而 IR 格当时是"先记红、再补一条提示"，于是那些步骤**永远红**。

值格在 S3 时已经修成不对称判据（读数等于更晚步骤的期望 → 前移，不算红），IR 格漏了同一件事。这次补齐，两处判据一致。

宽容的边界（这是关键）：只有**完整满足后步 After 子句**才算前移；既非当步、也非后步的读数仍然是偏离。对照证明：
```
对照 D  把 88 的 After 改成不存在的形态，-Step 3 跑  -> 不符 + IR 格偏离 1 处 + exit 1
对照 E  同上，-Step 5 跑（已过验收点）              -> 不符 + IR 格偏离 1 处 + exit 1
真实运行 -Step 1..6                                -> 全 exit 0，提示仍可见
```

### 残留清单：S5b 之后仍然不精确之处（全部实测 IR）

**已真的走 i32**
```
a + b   a - b   a * b     两侧 i32 变量     add/sub/mul i32
a / b   a % b             两侧 i32 变量     sdiv/srem i32 + CFG（本轮新增）
a < b                     两侧 i32 变量     icmp i32
x + y                     i32 形参          add i32
```

**仍靠 i64 兜住**
```
a + 1   1 + a             i32 + 字面量       add i64
a / 5    a % 5            i32 与字面量       sdiv/srem i64      ← 连 CFG 也不进
a < 5     (比较)          i32 与字面量       icmp i64
c + 1     (char)                            add i64            ← T65 未裁决
-a        (一元取负, i32)                    sub i64            ← 一元不在 S5 范围
```

字面量那一族是最大的一块：它源于本层整数字面量统一带 i64 标签（`tc_atom_type`），所以任何"i32 与字面量"的组合都退出 32 位路径。**S6 之后若要让宽度真正一致，这是下一个要处理的面**，且它同时影响算术、除法与比较三处 —— 也就是说 92 修好后，`a < 5` 这类仍然在 i64 域比较。

**字面量截断**：`let x: i32 = 7` 仍生成 `trunc i64 7 to i32`；安全，因为 S2/S3 已在 Sema 侧证明装得进，codegen 的 trunc 是被证明之后的落地。

### fixedpoint-ledger 逐次对应
```
6a335380...  S5a 三代收敛
(本轮 rebuild)  S5b 构建期条目，见下
98a52325...  S5b 三代收敛 IR 哈希（56 用例）
```
S5b 过程中 `04ac5c97` 是 parser 报错前一版、`1cec78a7` 是语法绕过后但临时名冲突的一版（`%t8` 重复定义），两次都**编译期被拦下，未产生可用产物**。

---
## S6'. S6 实施记录（已完成，2026-12-07）—— T55 最后一步

**改动**：`include/miko/ast/Ast.h`、`src/ast/Ast.cpp`、`src/sema/Sema.cpp`、`include/miko/runtime/Interpreter.h`、`src/runtime/Interpreter.cpp`；用例 65 的声明与注释更新（interp 加入）。**`compiler/*.miko` 一行未动。未提交、未推送。**

### 一个位置决定：类型标签放在 Expr 上，不是 BinaryExpr 上

第一版只给 `BinaryExpr` 加字段，重建后 64 的 `neg=` 仍然印 `2147483648`。原因：`-min` 是 **`UnaryExpr`**，不是二元节点，标注不到。把字段提到 `Expr` 基类后一元与二元共用一份。

这不是顺手优化，是"同一个判断不要有第二种写法"的具体化：如果给 `UnaryExpr` 再补一份同名字段，两处一旦拼写不同（一处 `i32`、一处 `I32`）就又是一个静默分歧。

字段是**类型名字符串**而不是 `Type`：`Type` 在 `miko/sema`，`Ast` 在它下面，`#include "miko/sema/Type.h"` 会反转分层。字符串不是第二套类型系统，它是既有那套系统产出的标签。

`dump()` **不打印**这个字段，与 `location()`/`span()` 同一条规矩：AST dump 必须与字段存在之前逐字节相同。

### 不建第二套类型检查（批准语义 5）

interp 只**读** Sema 已算出的类型：

```cpp
// Sema.cpp：每个 return 处记录本次判定的结果
Expr* node = annotatable(expression);
return annotateResult(node, result);        // 写 node->setResultTypeName(type.name())

// Interpreter.cpp：只消费
const bool toI32 = (resultType == "i32");   // 空串 = Sema 没说话 = 保持旧行为
```

一处 `const_cast`，带注释说明其前提成立：所有调用方传的是自己拥有的 `Program`（`loadProgramWithImports()` 返回 `unique_ptr<Program>`），没有修改 const 对象。

### 回绕写法：显式转换，不依赖宿主的有符号溢出

```cpp
auto wrap = [toI32](long long v) -> long long {
    if (!toI32) return v;
    return static_cast<long long>(static_cast<std::int32_t>(static_cast<std::uint32_t>(v)));
};
```
先转 `uint32_t` 再转 `int32_t`，使 `INT_MIN` 那些情形也是良定义的。C++ 的有符号溢出本身是 UB，"让它自己绕"不能算实现。

### 一个必须限定、不能扩大的守卫

`applyBinary` 里原本有：64 位唯一会溢出的一对 `INT64_MIN / -1` 抛 `integer overflow in /`。

诱人的做法是把它也用于 i32。**那样 78 会"变绿"，但绿的方式是拒绝回答**：i32 的 `INT_MIN / -1` 按裁定应当回绕成 `INT_MIN`，而报错是另一种行为。所以守卫加条件：

```cpp
if (!toI32 && l == INT64_MIN && r == -1) { throw ...; }
```
64 位边界仍然报错，32 位边界回绕。

### 阴性对照：如何让它红（纪律要求）

把 `const bool toI32 = (resultType == "i32");` 强制为 `false`，重建，`-Step 7`：

```
-Step 7 exit = 1
值格偏离 6 处：
  64_i32_arithmetic_wraps [interp]        : 期望 ok，实际 DIFF
  65_i32_division_at_min [interp]         : 期望 ok，实际 DIFF
  78_i32_min_div_neg_one_direct [interp]  : 期望 ok，实际 DIFF
  83_i32_wrap_interp_witness [interp]     : 期望 ok，实际 DIFF
  84_i32_div_min_by_neg_one_interp [interp]: 期望 ok，实际 DIFF
  92_i32_overflow_comparison_after_wrap [interp]: 期望 ok，实际 DIFF
```
**恰好六格红，一格不多一格不少。** 85 **保持 ok** —— 它在 64 位下本来就是"意外正确"，这正好印证 65 头部那句"同一引擎一行偶然对、一行错"。

这个对照证明六格是 S6 的**完整**依赖集，不是随手挑的。

### 一个陷阱（自己踩的，留档）

恢复文件时用 `Copy-Item` 备份回去，MSBuild 认为不需要重编 —— 因为 `Copy-Item` **保留源文件时间戳**，恢复后的 mtime 比目标 .obj 还旧。表现极具欺骗性：`build exit = 0`，但门禁仍 98 pass / 6 fail，看起来像代码没修对。真正原因是没有重编。修法：`(Get-Item ...).LastWriteTime = Get-Date` 再建。

### 六组验收格读数

```
                             interp  cpp    self
64_i32_arithmetic_wraps       ok      ok     ok
65_i32_division_at_min        ok      ok     ok      ← 声明新增 interp
78_i32_min_div_neg_one_direct ok      ok     ok
83_i32_wrap_interp_witness    ok      ok     ok
84_i32_div_min_by_neg_one_interp ok   ok     ok
85_i32_rem_min_by_neg_one_interp ok   ok     ok      ← 回归守卫，未回退
67 / 87                       reject  reject reject  ← 未回退
86 / 68 / 91 / 90             ok      ok     ok      ← 未回退
```

64 的四行全部正确：`add=-2147483648 / sub=2147483647 / mul=-2 / neg=-2147483648`。

### 65 的声明过期，是仪器自己报出来的

`difftest` 报：
```
FAILED 65_i32_division_at_min [interp] UNEXPECTED-PASS: ... but interp satisfies it
```
65 当初不声明 interp，理由是"interp 在这两行不是看起来那样：余数偶然对、除法错"。S6 之后 interp 两条都对，那个理由消失了。于是：声明加 interp，头部注释改写成现在的事实（保留历史，因为它解释了声明为什么曾经相反）。

**这不是给 interp 加新主张，是删掉一个不再成立的主张。**

改声明后 `t55-verify` 立刻报矛盾：
```
n/a 背书检查失败 1 处：65 [interp] 期望 n/a，但声明里有 interp
修法：先读用例的声明，再决定是改表还是改声明。
不许直接把期望改成实测。
```
它拦对了，并且指明了修法方向。声明是对的，所以改表：1..6 步 interp 期望 `DIFF`（历史真实读数），第 7 步 `ok`。改完 `-Step 1..7` 全 exit 0。

**顺带记一件事**：合法的 n/a 会掩盖真实缺陷。65 的 interp 那格永远是 n/a，而它当时输出 `div=2147483648`（越出 i32），门禁永远不会因此变红。这就是 84 当初存在的理由。

### 三代定点：**未变化**，正是应有的结果

```
gen1  4301149 bytes  56/56 cases  98a5232513b12472
gen2  4301149 bytes  56/56 cases  98a5232513b12472
gen3  4301149 bytes  56/56 cases  98a5232513b12472
IR fixed point holds: gen1 == gen2 == 98a5232513b12472
```
与 S5b **完全一致**（`98a5232513b12472`）。S6 改的是 C++ interp，不参与 self 编译器自身的生成，所以定点必须不动 —— 动了就说明碰了不该碰的东西。

> 一致性修完之后，self 编译器的产物**一个字节都没变**。这是 T55 里唯一一次"正确的修复不产生任何产物变化"。原因是 S6 修的是第四个消费者（interp），三个引擎里的另外两个在前五步已经改完了。

`backends=` 跳过数仍是 7 —— bootstrap 按"声明里没有 self-llvm"跳过，那 7 条是 42/43/46/47/50/51/52；65 一直含 self-llvm，所以加 interp 不改变这个计数。

### 门禁

```
S5b 之后  99 pass / 9 known / 0 fail   (108 cases)
S6  之后 104 pass / 4 known / 0 fail   (108 cases)
```
known 9 → 4，去掉的正是 64/78/83/84/92 五条。**新 known 为 0。**

### fixedpoint-ledger
```
98a52325...  S5b 三代收敛
98a52325...  S6 三代收敛（同值 —— 有意为之，见上）
```

### 工具链陷阱留档

`Copy-Item` 保留时间戳 → MSBuild 跳过重编 → "改了却没生效"。这次在 S6 恢复代码时踩到，表现是 `build exit = 0` 但读数没变。

---
## C. 实现顺序

依赖方向：**重建产物 → 定型 → 消费定型的两个后端 → self 前端 → self 后端 → interp**。每一步都能独立验证，因为每步都有一个"只有它能转绿"的格子。

| 步 | 内容 | 改动文件 | 独立验证 |
|---|---|---|---|
| **S0** | **（Lead 附准，正式化）**toolchain 从 `b04c217` 重建 `dist/miko.exe`，把新 sha256 与 `--version` 写进 D 节表头 | 无源码改动；`tools/rebuild-stage0.ps1` | D 节表头的哈希不再是 `81ea1a1a8cdf`；70-75 仍 6/6 reject（活性判据，`t55-verify.ps1:29-38`） |
| **S1** | 字面量定型计入符号：`-2147483648` 定型为 `i32` | `src/codegen/NativeCompiler.cpp:2418`（`integerLiteralFitsI32` 的调用点，需接受"取负后"的值）；`src/sema/` 若定型在 sema 则改 sema | `86` 的 cpp 格 REJECT→ok；`68` cpp 格仍 REJECT（68 的返回值形式要 S2 之后才对）→ **这条区分是 S1 的验收点** |
| **S2** | 越界字面量在 Sema 拒绝，**按目标类型判定值域**（见下方 S2 细则） | `src/sema/Sema.cpp`（新增范围检查）；`src/codegen/NativeCompiler.cpp:2654` 保持不动（回归守卫：走到它就是个 bug） | `87` 的 cpp 格：从 `cannot convert ... in native codegen` 变成 Sema 诊断；**`91` 的 cpp 格必须仍 ok 且输出 `5000000000`** |
| **S3** | self 前端同样的三条（符号参与定型 + 按目标类型判定 + 越界拒绝） | `compiler/type.miko:95-123`（`infer_literal_type`），以及 self 前端里声明类型与字面量的结合点 | `87` 的 self 格 ACCEPTED→reject；`86` 的 self 格保持 ok；**`91` 的 self 格保持 ok** |
| **S4** | self 聚合槽宽：数组元素类型服从声明 | `compiler/codegen_ll.miko` `lower_let_array`（`elem_ty` 来源改为声明优先、`first.ty` 兜底） | `88` 的 IR 格：`[2 x i64]`→`[2 x i32]`；`81` 的 4 行输出不变 |
| **S5a** | self 真实宽度 i32 算术：`+ - *` 改到真实 i32（去掉 sext→i64→trunc 提升） | `compiler/codegen_ll.miko` `coerce_i64` 的调用点、`emit_binop` 的 `+ - *` 分支 | `89` 的 IR 格：`add i64` **消失**、`add i32` 出现；**失败形态 = 值错**；`64` 的 self 格保持 ok；`81`/`12` 输出不变 |
| **S5b** | self 真实宽度 i32 算术：`/ %` 改到真实 i32，并加 CFG 分支处理 `INT_MIN / -1` | 同上，`/ %` 分支 + CFG | `89` 的 IR 格其余项；**失败形态 = 进程崩溃 `0xC0000095`（不是值错）**；`65`/`78` 的 self 格保持 ok；`84`/`85` 的 self 格 ok |
| **S6** | interp 接 sema 定型并按 i32 回绕；`INT_MIN/-1`、`INT_MIN%-1` | `src/runtime/Interpreter.cpp:1029` `applyBinary` + `include/miko/ast/Ast.h` 的 `BinaryExpr` 静态类型 | `83`/`84` interp 格转绿；`85` 保持 `0`；`64`/`78` 的 interp 格转绿 |

**S5 拆成 S5a/S5b（Lead 修正 3，采纳 E3 的建议）**：两者**必须各有独立验收格**，因为它们**失败形态不同**——S5a 失败是**值错**（difftest 报 DIFF，能表达），S5b 失败是**进程崩溃 `0xC0000095`**（difftest 无法用 WRONG-OUTPUT 分类表达，只会看到 RUN/崩溃）。**把它们合成一步，一个崩溃会掩盖同一批改动里的值错。**

### S2 细则：范围检查按目标类型判定（Lead 修正 1，方案原稿的实质漏洞）

**原稿写的"越界字面量在 Sema 拒绝"如果实现成"无差别按 i32 值域拒绝"，会打死合法程序**：

```
let x: i64 = 5000000000;     ← 合法程序。i64 装得下，但它超出 i32 值域
```

**规则必须写成三条，缺一条就会错**：

```
① 字面量的合法范围由**它被要求的类型**决定：
     需要 i32 时 → 按 i32 值域 [-2147483648, 2147483647] 判定
     需要 i64 时 → 按 i64 值域 [-9223372036854775808, 9223372036854775807] 判定
② 无上下文可推断时：先试 i32（fit 则 i32），否则 i64；**两者都不 fit 才拒绝**，并按 i64 报范围
③ 诊断三要素里的「类型」与「范围」必须取**实际判定的那个类型**，不能一律印 i32
```

**⇒ 这条规则的两个方向各有一条用例**：87（需要 i32 而越界 → 必须拒绝）、91（需要 i64 而超出 i32 → 必须接受）。**只有 87，S2 可以用一把过宽的尺子通过。**

**顺序不可交换的理由**：
- **S0 必须最先**：self 列的所有读数都来自 `dist/miko.exe`，产物不重建则 S3/S4/S5a/S5b 的验收格全部不可信（A 节已证产物 commit 落后 HEAD）。
- **S1/S2 必须先于 S3**：S3 是"把 C++ 侧已经定义的语义在 self 前端再说一遍"。**先在一个实现里把语义定死，第二份才有对照物**；反过来做会得到两份各自猜的语义。**S2 的"按目标类型判定"尤其必须先定死**，否则 self 前端会照抄一个错的规则。
- **S4 必须先于 S5a**：S4 改的是**存储槽**，S5a 改的是**运算宽度**。S4 先做，S5a 之后 `[i32;N]` 的元素加载宽度才与运算宽度一致；反过来会在中间态得到"槽是 i64、运算是 i32"的组合，而那个组合今天不存在，出错时没有基线可比。
- **S5a 必须先于 S5b**：先做无崩溃风险的一半（`+ - *`），把 `89` 的 IR 格推到绿，再动会崩溃的一半。**反过来做，S5b 的崩溃会让 S5a 的 IR 断言无法读数。**
- **S6 最后**：interp 是这个语义的**新承载者**（A1 说它今天一套定型都没有）。它接的是 S1/S2 在 Sema 里定下的语义。**先做 S6 等于让 interp 去追一个还在移动的目标。**

---

## D. 验收矩阵

**前置条件 S0 —— 已由 Lead 代为执行完毕（2026-12-07），本方案的验收读数以此产物为准**

```
D 节读数所用的产物（S0 后，实测核对）：
  self : dist\miko.exe
         sha256[0:16] = e477632dca41efd4          ← 可用于验收
         bytes        = 1015808
         --version    = miko 0.4.0 (miko-implemented, LLVM IR backend)
         commit       = b04c217eb592              ← 与 HEAD b04c217 一致
         ledger 条目  = 5d3589e2af44aa5fdddd9025e9669da5660c5933a53deac9eda7ba4573eec9ff/windows-x64
         活性判据     = 70-75 六条 reject，6/6

  cpp  : build-vs-llvm\Release\miko.exe           （T55 不改 cpp 产物重建流程；
         其 --version 仍报 0.3.0/1bdebb49fdd2-dirty，这是版本串滞后，不是语义滞后）

  ⛔ 不可用于验收的旧值：self sha256[0:12]=81ea1a1a8cdf / commit=8d64f4c7bb6c-dirty
     （v1 的全部 self 读数来自它。A 节用它是为了描述"改造前"，不是验收基线。）
```

| # | 判据 | 命令 | 期望输出 |
|---|---|---|---|
| D0 | 产物已重建且活着 | `dist\miko.exe --version`；`dist\miko.exe tests\diff\70_*.miko out\x`（70-75 各一次） | commit 不再是 `8d64f4c7`；70-75 **6/6 reject**（活性判据，`t55-verify.ps1:29-38`） |
| D1 | 门禁零失败 | `pwsh -File tools/run-in-vs-env.ps1 -Target tools/difftest.ps1` | `difftest: N pass, M known, 0 fail, 0 stale-ledger`（N/M 以 S1..S6 落地后重算） |
| D2 | i32 回绕三引擎一致 | `miko.exe --run tests/diff/83_*.miko` / `--compile ... -o x.exe && x.exe` / `dist\miko.exe tests/diff/83_*.miko out\x && out\x.exe` | 三处均 `-2147483648` |
| D3 | `INT_MIN / -1` | 同上，`84_*` | 三处均 `-2147483648` |
| D4 | `INT_MIN % -1` | 同上，`85_*` | 三处均 `0` |
| D5 | `-2147483648` 可写 | `--compile tests/diff/86_*.miko` | 编译通过，输出 `-2147483648` |
| D5b | **91：需要 i64 时不得拒绝**（Lead 修正 2） | `--compile tests/diff/91_*.miko`；`--run`；`dist\miko.exe ...` | 三引擎全 ok，输出 `5000000000`。**这一格不过，说明 S2 的尺子过宽** |
| D6 | 越界字面量被拒绝且诊断合格 | `--compile tests/diff/87_*.miko`；`dist\miko.exe tests/diff/87_*.miko out\x` | stderr 含三要素：`2147483648`（值）、`i32`（类型）、合法范围；**且不出现 `in native codegen`** |
| D6b | 90 钉桩：char 算术答案未漂移 | `--run`/`--compile`/`self` 跑 `90_*` | 三处均 `98`；若变红**先归因 T65 裁决，不得直接改期望** |
| D7 | 聚合槽宽（**IR 断言，88 不进 `tests/diff`**） | 用 `out\t55plan\p5b_agg.miko` 形状的私有源发 IR，或 `t55-verify.ps1` 的 `$irChecks` | 按 B 节 IR 表：`alloca [2 x i32]` 匹配；该数组 `alloca [2 x i64]` **不匹配** |
| D8 | 算术宽度与 sext（**IR 断言，89 不进 `tests/diff`**） | 同上 | 按 B 节 IR 表：`add/sub/mul i32` 匹配；`add i64` 后 3 行内 `trunc i64 .* to i32` **不匹配**；`sext i32 .* to i64` 匹配 |
| D8a | **S5a 独立格**：`+ - *` 已到 i32 | 89 的 IR 断言中 `add i32`/`sub i32`/`mul i32` 三条 | 三条全匹配；且 `64` 的 self 格仍 ok（值不错） |
| D8b | **S5b 独立格**：`/ %` 边界不崩 | `65`/`78`/`84`/`85` 四条在 self 上各跑一次 | 全部 ok，**无 `0xC0000095`**；`84` 给 `-2147483648`，`85` 给 `0` |
| D9 | 静态检查 | `pwsh -File tools/static15.ps1` | 16/16 |
| D10 | 类型矩阵 | `pwsh -File tools/type-matrix.ps1` | 16/16 |
| D11 | 三代 bootstrap 定点 | toolchain 的 stage 脚本 | 三代源指纹一致 |
| D12 | 台账无 stale | `tools/difftest.ps1` 输出中 `stale-ledger` 计数 | `0 stale-ledger` |

---

## E. 风险与回归面

### E1. 聚合 IR 形状（array / struct）— 风险：中，最易被忽略

`81_char_array_paired_with_i32_array` 今天三引擎全绿，而 A4 显示 self 的槽宽是错的。**S4 会改变 81 的 IR 而不改变它的输出** —— 这意味着 **81 不能作为 S4 的验证**。守门方式：**D7 的 IR 断言 + `81` 的输出必须逐字不变**（今天 `A B 7 8`）。若 S4 之后 81 的输出变了，说明元素读写的宽度转换漏了一侧。

**struct 侧同理**：`12_structs`（`10 / 20 / 30`）、`58_struct_array_no_pointer`、`61`、`63` 都含聚合。守门：这三条的输出逐字不变。

### E2. char 运算 — 风险：高，且**今天没有裁决**

`char` 与 `i32` 在 T63 之后是两个名字（`compiler/codegen_ll.miko` 的 `miko_type_for_table` / `ir_type_for` 分离），`coerce_i64` 里 `char` 走 `zext i32`、`i32` 走 `sext i32`（实测 `:1996` 与 `:2001`）。**S5a 一旦把 i32 运算改到真实宽度，`char + 1` 的结果类型就必须被裁决：是 `char` 还是 `i32`？** 今天 `print(c + 1)` 的行为是按 i64 算再 trunc，答案取决于实现细节而不是语义。

**这不属于 T55 的六条 approved 语义**，但 S5a/S5b 会把它从"隐式"变成"显式"。**实测今天的读数（三引擎一致，这是"可以钉住"的前提）**：

```
命令：build-vs-llvm\Release\miko.exe --run out\t55plan\e2_chararith.miko   （源：let c: char = 'a'; print(c + 1);）
输出：interp : [98]
      cpp    : [98]
      self   : [98]
```

**三引擎今天一致给出 `98`（即"字符 + 1 得到整数"，不是 `'b'`）。** 一致性使它可以被钉住——但**一致不等于已裁决**：它一致的原因是三者都没有对 `char + i32` 的结果类型做过选择，而不是三者选择了同一个答案。

**已批准（Lead 附准）**：S5a 之前先立 `90_char_arith_current_answer_pinned` 把 `print(c + 1) = 98` 钉住，**文件头注明「当前答案，待 T65 裁决，不是已决定」**，注释里写清三引擎今天是「都还没做选择」而不是「选了同一个」。**不裁决而让 S5 顺带决定它，等于让一个副作用决定语义**——而 `82_char_four_boundaries` 覆盖的是四条**传递路径**（局部/字段/返回/形参），实测**不含任何 char 算术**（`:56-76` 全部是 `print(<char 值>)`），所以它守不住这一格。

### E3. `/` 与 `%` 的边界（本方案最大单点风险）

A5 指出：self 今天靠"i64 上算再 trunc"兜住 `INT_MIN / -1`。S5a 把 `+ - *` 改到 i32 后，`/ %` 若在 S5b 里**同时**改到 i32 而未加 CFG 分支，`INT_MIN / -1` 从"被 trunc 兜住"变成"真的 poison"（LLVM `sdiv i32` 对该对是 poison，不是定义好的回绕）。

**守门方式（三层，缺一不可）**：
1. `84`/`85` 两条用例；
2. `65`/`78` 两条既有用例保持 ok（它们是 C1 之后的分支见证）；
3. **S5 只改 `+ - *`，`/ %` 单独一步**——把 S5 拆成 S5a（`+ - *`）与 S5b（`/ %` + CFG 分支）。**拆开的理由是它们失败形态不同：S5a 失败表现为值错，S5b 失败表现为进程崩溃（`0xC0000095`），而崩溃无法被 difftest 的 WRONG-OUTPUT 分类表达。**

### E4. f64 链路 — 风险：低

`applyBinary` 的浮点分支（`:1035-1043`）先于整数分支。S6 只加整数宽度，不动浮点。守门：`14_floats` 类用例（含 f64 的四则）读数不变；实测现有 f64 用例今天全绿。

### E5. T3 stdlib 用例 — 风险：中

T3 的 stdlib 用例大量使用 i32（`abs_i32` 内部就是"取负 i32 最小值"，即 64 台账注释里点名的那个操作）。**S6 落地前 `abs_i32(INT_MIN)` 在 interp 上给出 2147483648；落地后应给出 INT_MIN。** 若 stdlib 有用例断言了前者，它会变红并且**红得对**。守门：D1 的 known 计数变化必须逐条归因，不许"known 从 8 变 9 就接受"。

### E6. 产物滞后被当成 T55 缺陷 — 风险：中（已发生过一次）

`tools/t55-verify.ps1:29-38` 已记录：70-75 六条在 self 上读 ACCEPTED 是**产物滞后**，不是六个缺陷。今天的活性判据 6/6 reject，产物是活的；**但版本串仍是 0.3.0 / `8d64f4c7`，任何人读 `--version` 都会以为产物比 HEAD 老一个发布**。守门：验收第一步先记录 `dist/miko.exe` 的 sha256 与 `--version`，写进 D 节。

---

## F. `compiler/type.miko` 的 parity 边界 —— 显式裁决

**裁决：同步修改，不能声明为"不同层"。**

**理由（三条，均为实测或结构性事实，不含推测）**：

1. **它不是"另一层"，它是同一层的第二份实现。** `compiler/type.miko:95` `infer_literal_type` 与 `src/codegen/NativeCompiler.cpp:2418` 做的是同一件事：给定一个字面量表达式，回答它的类型。两者的输出被下游以同样方式消费（一个决定 self 后端的槽宽，一个决定 cpp 后端的槽宽）。**两处不一致，就是两个引擎不一致** —— 这正是 T55 要消除的东西。若声明为"不同层"，等于承认引擎不一致是设计，与 T55 的目标直接矛盾。

2. **今天它已经在产生可见差异，且方向明确。** A4 的读数：同一个 `let w: [i32; 2] = [7, 8];`，`compiler/type.miko` 路径给出 `[2 x i64]`，C++ 路径给出 `[2 x i32]`。**这不是边界设计，是一处尚未对齐的语义。**

3. **approved 语义 5 已经把"第二套"判为不可接受**（"interp 必须使用 sema 提供的表达式定型，不得另建第二套类型检查"）。如果 self 前端保留一套独立定型而被允许漂移，那么同一条纪律对 interp 成立、对 self 前端不成立，**判据就自相矛盾了。**

**但"同步修改"不等于"共享一份代码"**（这是必须写清的一点，否则会被读成要求运行时把两套合成一套）：

```
共享的只能是**语义**，不能是**代码**。
  C++ 前端（Sema.cpp/Type.cpp）与 self 前端（compiler/type.miko）各自实现，
  但必须被**同一组用例**钉住。
做法：B 节 86/87 两条用例同时覆盖 cpp 与 self 两列；
      任一列偏离，用例红。这就是"同步"的可执行定义。
```

**并且必须记录一处已知的、可接受的差异**（写清比含糊强）：
```
compiler/type.miko 的定型基于**表达式文本**（infer_literal_type 接收 string），
而 Sema 的定型基于 AST 节点。文本级定型无法区分 `- 2147483648` 与 `-2147483648`
之外的形态（例如 `-(2147483648)`），也无法处理常量折叠。
⇒ 裁决：S3 不追求两侧算法相同，只追求**两侧对同一组用例给出同一答案**；
   文本级实现覆盖不到的形态，由用例显式列出并排除，不假装支持。
```

---

## G. `tools/t55-verify.ps1` 的台账重对齐（Lead 指明的客观障碍）

**问题（实测）**：脚本 `:61-100` 的期望表与今天的产物不符，至少三处：

| 用例 | 表里写的 | 今天实测 | 结论 |
|---|---|---|---|
| `64_i32_arithmetic_wraps` | step1 `DIFF, ok, DIFF`；step6 `ok, ok, ok` | interp `2147483648...`（DIFF）；cpp ok；**self ok** | step1 的 self 格过期 |
| `65_i32_division_at_min` | 每一步 `n/a, ok, n/a` | 三引擎都声明了吗——**没有**：65 声明 `[backends=cpp-llvm,self-llvm]`，所以 `interp = n/a` **合法**；cpp/self 实测 ok | **`n/a` 合法，保留**（见下方更正） |
| `68_int32_min_literal` | step1/2 `ok, REJECT, ok`；step3 `ok, ok, ok` | cpp 仍 REJECT | step3 过期（S1/S2 未落地） |

**⚠ 本版更正（v1 在此处有两处事实错误，Lead 指出）**

v1 写"这五条用例都没有 `backends=` 行"、并预测"`65` 的 `n/a` 会立刻红"。**两条都错。实测：**

```
tests\diff\65_i32_division_at_min.expected 第 1 行：
    [backends=cpp-llvm,self-llvm]
```

**⇒ 65 确实声明了，只是不含 `interp`。因此「`interp = n/a`」在 65 上是**合法**的，来源正是它自己的声明；v1 的"会立刻红"预测不成立，按 v1 自己写的判据（该行不存在**或包含该引擎**才红）它也不会红——**判据是对的，被套错了对象。**

**v1 的错因（值得记下）**：我只在 `*.miko` 里 grep `backends=`，而**声明写在同名 `.expected` / `.reject` 文件里，不在 `.miko` 里**。`44_vec_struct_element_rejected.miko:26`、`50_map_lookup_absent_vs_empty.miko:23` 那两处只是注释正文提到这个词，被我误当成声明——**这正是 v1 得出"98 条省略"的原因**。

**正确的计数（实测，按 `.expected`/`.reject` 里真实的元数据行）**：

```
用例总数            100        (tests/diff 89 + examples/*_error.miko 11)
声明 [backends=...]  36        其中 tests/diff 35 + examples 1 (vec_index_error)
省略                 64
声明位置             .expected / .reject 文件，**不在 .miko**；
                     36 条中 30 条在首行，6 条在 `[[]` 头之后的 1-3 行内
```
（Lead 报的 35/65 按 `tests/diff` 口径算，视 `examples` 不声明；差异就是 `examples/vec_index_error.expected` 这一条。）

**责任重新分工（Lead 指示）：`65` 管 `cpp`/`self`，`84` 管 `interp`**

```
65_i32_division_at_min              声明 [backends=cpp-llvm,self-llvm]
                                    → 它结构上**不覆盖 interp**，n/a 合法且保留
                                    → 它守的是 cpp/self 的 INT_MIN/-1 与 INT_MIN%-1

84_i32_div_min_by_neg_one_interp    声明 [backends=interp,cpp-llvm,self-llvm]
                                    → **interp 上 INT_MIN/-1 的覆盖责任在这里**
                                    → 84 是三引擎声明，正是补 65 那个缺口的地方
```
**这样 65 与 84 的分工才清楚：65 不覆盖 interp 不是缺陷，是声明；84 存在就是为了补上 interp 那一格。** v1 试图让 65 承担 interp 的覆盖，是错把"声明的空白"当成"台账的空白"。

**重对齐办法（四步，每步都有可执行的判据）**：

1. **把"期望表"改成"观测表 + 期望表"两张。** 现状是 `$table[$Step]` 直接存期望，**无法区分"这个格子本来就该这样"和"上次跑出来是这样"**。改法：新增 `$observed` 由门禁输出填充（机制已在 `:155-165`），期望表只保留**每步必须改变的格子**；未列出的格子不参与比对，但**必须在报告里打印出来**（"未声明"≠"不检查"）。

2. **`n/a` 必须由用例自身的声明背书（判据本身不变，对象改为全表）。** difftest 的默认集合是三引擎（`tools/difftest.ps1:619`），**只有用例声明了 `[backends=...]` 子集时某格才是 `n/a`**（`:608-609`）。判据：脚本读**同名 `.expected` / `.reject` 里的元数据行**（不是 `.miko`！），**若某格写 `n/a` 而该声明不存在、或不含该引擎，脚本 exit 1**。

   **实测这七条 T55 用例的声明（`.expected` 文件）：**
```
64_i32_arithmetic_wraps                    [backends=interp,cpp-llvm,self-llvm]
65_i32_division_at_min                     [backends=cpp-llvm,self-llvm]        ← 唯一的子集声明
66_i32_division_width                      [backends=interp,cpp-llvm,self-llvm]
67_i32_literal_out_of_range                [backends=interp,cpp-llvm,self-llvm]
68_int32_min_literal                       [backends=interp,cpp-llvm,self-llvm]
78_i32_min_div_neg_one_direct              [backends=interp,cpp-llvm,self-llvm]
81_char_array_paired_with_i32_array        [backends=interp,cpp-llvm,self-llvm]
```

   **⇒ 结论必须收窄，v1 与 v2 初改都夸大了**：**当前表里不存在非法的 `n/a`。** 65 是七条里唯一声明子集的，它的 `n/a` 因此合法；其余六条声明三引擎，而它们在表里**没有一格写 `n/a`**。**这条判据今天抓不到任何红格** —— 它的价值是**防止将来手工填错**（一个人把 `n/a` 抄进一条声明了三引擎的用例），不是今天能清理出问题。

   **记下这个错误的形状（两次都犯在同一处）**：v1 说"这五条都没有声明"，是在 `*.miko` 里 grep；v2 初改说"会红的是 66/64/68/78/81"，是**从"只有 65 有子集声明"推出"其余都没有声明"**——两步都跳过了"真的去读那六个 `.expected` 文件"。**结论收窄不是保守，是必须：一个判据如果被描述成"能抓到东西"而实际抓不到，下一个读它的人会以为台账已经干净。**

3. **每一步的期望改成"从当前实测出发的 delta"，而不是绝对值。** 例：S1 的期望不是"cpp = ok"，而是"`86` 的 cpp 格 REJECT→ok，且其他格子不变"。实现：脚本在 step 开始时取一次全量读数存为基线，step 结束时再取，**只比对 baseline 与新读数之间的差**。理由：绝对值会随别人的任务漂移（`:135-142` 已经踩过 58 的坑），**delta 不会**。

4. **删除 `-Step 0`。** `:50-56` 已说明"step 0 的产物状态已不存在、也无法重建"，但参数仍允许 `0` 并静默等价于 1。**一个测不出来的期望值就是假判据**——脚本自己这么写了，就应该让 `-Step 0` 直接报错退出，而不是打印一行说明后继续。

   **判据（Lead 修正 4）**：`pwsh -File tools/t55-verify.ps1 -Step 0` 必须 **exit 1** 并打印「该基线不可重建，历史读数见 docs/T55_BASELINE_READINGS.md」。

   **退出码只能是 1，不能是 2**：本仓库的退出契约是 **0 成功 / 1 失败 / 78 环境不可用**（`tools/lib/miko-outcome.ps1:17-25`，78 取 sysexits.h 的 EX_CONFIG 以便 ctest 用 `SKIP_RETURN_CODE` 区分）。**`2` 不在契约内**——用一个契约外的码会同时骗过"按 1 判失败"的调用方和"按 78 判跳过"的 CI，得到**既不算失败也不算跳过**的第三种状态。本方案初稿写 `exit 2` 是错的，此处更正。

**重对齐与新用例的先后**：**先做 G（重对齐），再写 B 节的新用例。** 理由：G 第 2 步会把 `65` 的 `n/a` 判为红，若同时新增 83-91，红格与新格混在一起，**归因会退化成"红的那几条去查"**。这是纪律 237 的同一形状：**坏得够响才不会被误读，而"红得刚好够多"会被误读。**

---

## G'. G 实施记录（已完成，2026-12-07）

**产出**：`tools/t55-verify.ps1`  +189 / −40 行。**未提交、未推送**（按纪律 6）。

### 做了什么

| 项 | 改动 | 验收读数 |
|---|---|---|
| 期望表重写 | 键改为**实现步号 1..7**（S5a=5、S5b=6、S6=7）；值全部按 `b04c217` 产物实测 + 每步语义推出 | `-Step 1` 只剩 **1 处偏离**：`68 [cpp] 期望 ok 实际 REJECT` |
| `-Step 0` | 直接 `exit 1` 并在跑门禁**之前**退出（实测 1 秒），带说明与历史读数指引 | `-Step 0` → exit 1 |
| 步号校验 | `$table.ContainsKey($Step)` 不存在则 exit 1 并列出可用步号；`ValidateRange(0,7)` | `-Step 9` → 参数校验 exit 1 |
| `n/a` 背书判据 | 读同名 `.expected`/`.reject` 的元数据行，**双向**判定（详见下） | 当前零违规；四个阴性对照全部命中 |

### `n/a` 判据是双向的（两个方向都要查，只查一个方向会漏一半）

```
① 期望 n/a，但声明里**有**该引擎       → 该引擎会跑，不可能 n/a
② 期望 n/a，但用例**没有任何** backends= 声明 → 默认三引擎全跑，n/a 无背书
③ 期望一个值，但声明**排除**了该引擎    → 该格本来不可能有值，表在说谎
```

**阴性对照（证明判据不是空判据——一个永不触发的检查等于没有检查）**：

```
neg1  65.self = n/a（声明含 self-llvm）      → 命中①: "声明里**有** self-llvm"        exit 1
neg2  64.interp = n/a（声明含 interp）        → 命中①                                  exit 1
neg3  66.interp = n/a（声明含 interp）        → 命中①                                  exit 1
neg4  12_structs.interp = n/a（无声明）       → 命中②: "没有任何 [backends=...] 声明"   exit 1
```

四个对照都在**跑门禁之前**被拦住（1 秒内），所以它们不会伪装成"引擎失败"。控本保留在 `out/t55g/`。

### 实施中踩到并记下的两个坑

**坑 1：`[ordered]@{}` 的整数索引是"位置"不是"键"。**
```
([ordered]@{1='S1';2='S2'})[1]  →  'S2'    ← 位置索引（实测：step=1 打印出 S2 的名字）
(@{1='S1';2='S2'})[1]           →  'S1'    ← 键查找
```
`$table` 是普通哈希表所以一直没出问题，`$stepNames` 我一开始写成 `[ordered]` 就错了。**两张表行为不同不是设计，是容器类型不同** —— 已在脚本里写明注释，免得下一个人"统一"成 `[ordered]` 又踩一遍。

**坑 2：`n/a` 的合法条件是"声明**排除**该引擎"，我的第一版判据写成了"包含"。**
后果是：真脚本第一次跑就报了 `65 [interp]` 违规 —— **它把唯一一条合法的 n/a 判成了矛盾**。这正是 Lead 指出的那个事实错误的代码版：判据本身对，方向写反。

### G 造成的红格清单（Lead 要求单独报）

**只有一格：`68_int32_min_literal [cpp] : 期望 ok，实际 REJECT`。**

它不是新缺陷，就是 **S1 的工作清单**：`-2147483648` 被定型为 `i64` 导致转 `i32` 失败。表里 `68` 的 cpp 格在 step1 写 `ok`，是因为 step1 的语义定义就是"S1 完成之后"。

除它之外，**全表相符，无一格因 G 而红**。旧表里那些"过期读数"（64 的 self DIFF、65 的 self n/a、68 的 step3 ok）在 G 里被改成实测真值，所以它们不再产生红格 —— **它们是台账错误，不是引擎缺陷，清掉不产生红格是对的。** 同理 `stale-ledger` 计数仍为 0：64/78 的台账条目还挂着，因为 interp 那两格确实仍红（DIFF），台账没失效。

### 与 B 的边界
`83`–`91` **尚未创建**，因此**不在**当前期望表里。B 落地时把它们的格子加进 step 2..7，并在 step1 保持"不出现"。**G 先于 B 的结果就是：现在这份红格清单只含 S1 的工作，不含任何尚未写出的用例。**

---
## H. 本方案不做的事（划清边界）

- 不改 `src/codegen/NativeCompiler.cpp:1608-1660` 既有的 INT_MIN 分支（C1 成果）。
- 不改 `src/sema` 的 T4c 逻辑（非数值算术拒绝）：实测 cpp 与 self 都拒绝，`struct P + P` 被两侧拒绝，**这条语义不动**。
- 不动 `compiler/codegen_ll.miko` 里 T63 的标记分层（`miko_type_for_table` / `ir_type_for` 分离、`char` 走 `zext`、`i32` 走 `sext`）。
- 不裁决 `char` 算术的结果类型（E2，属 T65）。
- 不实现 `i8/i16/u*`（70-75 明确拒绝，是设计而非缺陷）。
