# T55 裁定方案：运算结果越出声明类型时，语言管不管

**状态**：方案，未实现。**本文件不含任何代码改动**（只读探针与读数，全部落在 `out/probe/`）。

**基线**：worktree `miko-team-frontend`，detached HEAD `da1e9fd`。

---

## 0. 一句话裁定

> **裁定 A（静态）。语言对"越出声明类型"的回答是：静态可查的在 Sema 报错，动态的按 `i32` 回绕。回绕是语义，不是缺陷；不检查是规格，不是漏检。**

**但 A 的正确性今天不成立** —— 不是因为 A 选错了，是因为 **A 只落地了八分之二**。下面是实测。

---

## 0.1 Lead 三处补充的落点（v2 增加）

| Lead 补充 | 落在 | 一句话结论 |
|---|---|---|
| **1. 窄化通路不存在 → 独立缺陷** | **§4.4** | 编号 **T78**；位置 `main_ll.miko:1463`；`type-matrix` 漏它是因为**16 条规则里 4 条"类型不匹配"测的全是 string→数字，没有一条数值↔数值**；验收独立（§4.4.4 六格） |
| **2. cpp 为什么不受影响** | **§1.4** | cpp **不做文本解析**：`tryIntegerLiteralValue` 从 AST 节点取幅度、在**数值**上取负（`Sema.cpp:402` `value = -magnitude;`），"空格"在它那里不存在。**修 `int_literal_digits` 与修"负号参与定型"是两件事**，且前者是后者的前提 |
| **3. 定点验证的具体方法** | **§7.3** | 改前 `4022334146993df5`（两边一致）；**判据是 gen1==gen2==gen3，不是哈希变不变**；`verdict current` 是定点读数的**准入条件**（顺序不能反）；69 个正例给**枚举命令**不给名单 |

## 0.2 v2 的两处自我更正（第一版是错的）

| 第一版写的 | 实测 | 影响 |
|---|---|---|
| 「`-2147483649` 紧凑写法能解析，带空格才失败」 | **紧凑写法也失败**。树载荷恒为 `- 2147483649`（dumper 用空格分隔 token），源码有没有空格不影响 | 从「一种写法」升级为**「所有负数都不被检查」**（§1.3 重写） |
| 「`literal_range_error` 本身是对的，只坏 `int_literal_digits`」 | **`literal_range_error` 在树载荷上也返回 `""`** —— 它没坏，但它**永远收不到可判定的输入** | 修法必须包含 §1.4 的 (b)，不能只有 (a) |

## 0.3 v2 新登记的一个缺陷（**不在 Lead 的三处补充里**）

**T79：self 的一元负号把运算宽度抬回 i64**（§7.5）。

```
let a: i32 = -2147483648;  print(a - 1);   interp 2147483647  cpp 2147483647  self 2147483647   ← 对
let a: i32 = -2147483648;  print(a + -1);  interp 2147483647  cpp 2147483647  self -2147483649  ← 域外
```

根因 `compiler/codegen_ll.miko:3182-3185`：`parse_unary` 无条件 `coerce_i64` 并返回 `ty: "i64"`。**它让 T55 已落地的回绕语义在 self 上重新失效，且不需要任何窄化。** 已实测 `t56_*` 11 条**不受影响**（唯一用负号的 `t56_literal_sub_at_min_wraps` 把负号用在初始化，不在运算位）。

**只登记，不修** —— 它在后端，不在 frontend 写作用域（§7.5.4）。

---

## 1. 先修正任务前提：本任务不止一个未答问题

任务描述说 `8d40c8d` 已把「`i32` = 恰好 32 位补码」落地，所以本任务**只剩一个**规格问题。**实测证明这个前提不完整**：回绕（值的宽度）确实落地了，但**「静态可查」这件事只覆盖了 8 个写入点里的 2 个**，而且 self 与 cpp 在**窄化**上完全相反。

### 1.1 复现 Lead 报的现象（三引擎逐格实测）

```
源：fn f(a: i32): i32 { return a + 1; }
    fn main() { print(to_string_i64(f(2147483647))); }
```

| 引擎 | 编译 | 运行 | 输出 |
|---|---|---|---|
| interp（`--run`） | ok | exit 0 | **`-2147483648`** |
| cpp（`build-vs-llvm/Release/miko.exe`） | ok | exit 0 | **`-2147483648`** |
| self（`dist/miko.exe`） | ok | exit 0 | **`-2147483648`** |

**三引擎一致，无任何诊断。与 Lead 的读数相符。** 这一格是「动态」那一半，A 与 B 在此分歧 —— 见 §3。

### 1.2 但「静态可查」那一半，八个写入点只有两个被拦

口径：`let x: i32 = 2147483648;` 这一族，逐个写入位置。

| # | 写入点 | interp | cpp | self |
|---|---|---|---|---|
| w1 | `let x: i32 = 2147483648;` | **REJECT** | **REJECT** | **REJECT** |
| w2 | `fn f(): i32 { return 2147483648; }` | **REJECT** | **REJECT** | **REJECT** |
| w3 | `take(2147483648)`（`v: i32` 形参） | REJECT | REJECT | **ACCEPT** → `-2147483648` |
| w4 | `x = 2147483648;`（`x: i32`） | REJECT | REJECT | **ACCEPT** → `-2147483648` |
| w5 | `P { a: 2147483648 }`（`a: i32` 字段） | REJECT | REJECT | **ACCEPT** → `-2147483648` |
| w7 | `[1, 2147483648]`（`[i32; 2]` 元素） | REJECT | REJECT | **ACCEPT** → `-2147483648` |
| w8 | `a[1] = 2147483648;`（`a: [i32; 2]`） | REJECT | REJECT | **ACCEPT** → `-2147483648` |
| w9 | `let x: i32 = -2147483649;` | REJECT | REJECT | **ACCEPT** → `2147483647` |

（w10 `-2147483648` 三引擎 ok，w11 `2147483647 + 1` 三引擎 ok，w12 `let x: i64 = 5000000000` 三引擎 ok —— 这三条是**必须保持**的对照。）

**self 的 6/8 接受是本次方案最重要的读数**：self 的 `tc_compatible`（`compiler/main_ll.miko:1456-1470`）写着

```miko
if tc_is_numeric(have) && tc_is_numeric(want) { return true; }
```

**任意两个数值类型永远相容**，于是 `i64 → i32` 的窄化在 self 上从未被拒。实测验证（不依赖字面量）：

| 形状 | interp / cpp | self |
|---|---|---|
| `let a: i64 = 1; let b: i32 = a;` | REJECT | **ok 1** |
| `let a: i64 = 1; take(a);`（`v: i32`） | REJECT | **ok 1** |
| `let a: i64 = 1; let b: i32 = 0; b = a;` | REJECT | **ok 1** |
| `fn f(): i32 { let a: i64 = 1; return a; }` | REJECT | **ok 1** |
| `let a: i32 = 1; let b: i64 = a;`（加宽） | ok | ok |

**⇒ 「静态可查」在 self 上不是覆盖不足，是那条通路根本不存在。** 这与 T55 方案 F 节的判断矛盾：F 节写 self 前端与 cpp 前端是「同一层的第二份实现」，实测是**两份不同的类型规则**。

### 1.3 self 的 w9 是第三个独立缺陷：**负号在树里恒被空格分开**

> **本节按 Lead 补充 2 重写。第一版有一处事实错误**：我写「`-2147483649` 紧凑写法能解析、带空格才失败」。
> **实测：紧凑写法也失败。** 见下方 「更正」小节。**结论方向不变，但严重性从「一种写法」变成「所有负数」** —— 因此修法也必须跟着变。

#### 树里的载荷恒为 `- 2147483649`，与源码是否带空格无关

实测三种源码写法，`--debug-ast` 与 self 的 `.sema` 报告给出的载荷**逐字相同**：

| 源码 | 树载荷 | self `.sema` 报告 |
|---|---|---|
| `-2147483649` | `Expr - 2147483649` | `ExprType unknown for - 2147483649` |
| `- 2147483649` | `Expr - 2147483649` | `ExprType unknown for - 2147483649` |
| `-5` | `Expr - 5` | `ExprType unknown for - 5` |

**⇒ 不是「某种写法带空格」，是「树在渲染 AST 时一律用空格分隔 token」。** 源码里有没有空格不影响载荷。

#### 更正：`int_literal_digits` 对**每一个**负数都返回 `""`

直接调用（探针放在 `compiler/` 下以解析相对 `import "type.miko"`）：

```
digits(- 2147483649)  => []      digits(-2147483649)  => [2147483649]
digits(- 2147483648)  => []      digits(2147483649)   => [2147483649]
digits(- 2147483647)  => []      digits(5)            => [5]

literal_type(- 5)          => []     ← 空
literal_type(2147483647)   => [i32]
literal_type(2147483648)   => [i64]

range(- 2147483649, i32)  => []     ← 空 = 不报错
range(- 2147483648, i32)  => []     ← 空 = 不报错（域内，空是对的，但对的理由不对）
range( 2147483649, i32)   => [integer literal 2147483649 does not fit in 'i32' (...)]
```

**⇒ `int_literal_digits`（`compiler/type.miko:52-87`）只接受 `-` 紧跟数字，而树载荷里 `-` 后恒有一个空格，所以它对每一个负数都返回 `""`。** 而 `""` 在 `literal_range_error`（`:145-162`）里被定义为「无法判定，不是错误」，于是**所有负字面量都绕过值域检查**。

**同一个幅度、同一个目标类型，正数被拒、负数放过：**

| 源码 | self | 结论 |
|---|---|---|
| `let x: i32 = 2147483649;` | **REJECT** | 域外被拒 ← 正确 |
| `let x: i32 = -2147483649;` | **ok `2147483647`** | **域外静默** ← 缺陷 |
| `fn f(): i32 { return -2147483649; }` | **ok `2147483647`** | 同一缺陷的 return 形态 |
| `let x: i32 = -2147483648;` | ok `-2147483648` | 域内，值对（但检查从未执行） |
| `let x: i32 = -1;` | ok `-1` | 同上 |

**注意最后两行**：它们在**值上是对的**，但**检查从来没有跑过**。这与 T55 自身的教训同族 —— `65` 的 `min % -1` 也给对了值，理由是错的。**一个在正确输入上沉默的检查，不能用它在正确输入上的沉默来证明它工作。**

#### 为什么这不是「少一个检查」，是「一整类输入从未进入检查」

正数字面量走 `int_literal_digits` 成功路径 → `literal_range_error` 判定 → 报告或放行。
负数字面量走 `""` 早退路径 → **连判定都没做**。

**⇒ T55 的静态那半边对负数是完全不设防的。** 这不是空格的形式问题，是**半个值域（负数那一半）从未被检查过**。

---

### 1.4 补充 2：cpp 为什么不受影响 —— 它不是靠"跳过空格"，是靠"不解析文本"

> Lead 的问题：cpp 怎么处理 `- 2147483649`？是靠 Parser 折叠了一元负号，还是字面量扫描越过空格？
> **答案：两者都不是。cpp 从不把字面量当文本解析 —— 它读 AST 节点。**

#### cpp 的通路是结构化的，不是文本的

```
Parser::parseUnaryExpression()            src/parser/Parser.cpp:830-841
    match(TokenKind::Minus) → 造 UnaryExpr(op="-", operand=下一层)
    ↓
Sema::tryIntegerLiteralValue()            src/sema/Sema.cpp:384-407
    if IntegerExpr            → value = parseIntegerLiteral(integer->value())
    if UnaryExpr && op == "-" → if operand 是 IntegerExpr:
                                     magnitude = parseIntegerLiteral(...)
                                     value = -magnitude        ← 负号在【数值】上生效
    ↓
Sema::reportIfLiteralOutOfRange()          src/sema/Sema.cpp:409-443
    拿到的已经是 long long，直接与 i32 的 [-2147483648, 2147483647] 比大小
```

**关键点三条**：

1. **没有"从文本里剥负号"这一步。** `parseIntegerLiteral` 拿到的只是 `IntegerExpr` 的**数字部分**（`"2147483649"`，无符号、无空格），符号由 `UnaryExpr` 那个节点承载。
2. **负号在数值上生效，不在字符串上生效。** `Sema.cpp:402` 是 `value = -magnitude;` —— 一次算术取负，不是字符串拼接。**因此"空格"这个概念在 cpp 的这条路径上根本不存在。**
3. **AST 里也没有空格。** 树载荷 `- 2147483649` 里那个空格是 **self 的 tree dumper 打印时加的**，它属于 self 的**文本化表示**；cpp 拿到的是 `UnaryExpr` + `IntegerExpr` 两个对象，中间没有文本通道。

#### 所以「修 `int_literal_digits` 跳过空格」与「修 cpp 那种负号参与定型」是**两件事**

| 做法 | 改什么 | 本质 |
|---|---|---|
| **(a) 让 `int_literal_digits` 跳过 `-` 后的空格** | `compiler/type.miko:52-87` | **在文本层打补丁**：让文本解析器接受 tree dumper 的输出格式 |
| **(b) 让负号在值上参与、不依赖文本** | `main_ll.miko` 的类型检查段 | **复制 cpp 的形态**：把「符号」与「幅度」当成**两个事实**分别处理 |

**Lead 问的是：`literal_range_error` 本身对，只坏 `int_literal_digits` —— 那么 (a) 与 (b) 是不是一件事？**

**答：不是一件事，但 (a) 是 (b) 的前提，且 (a) 单独做不够。** 三条理由：

1. **`literal_range_error` 的签名是 `(value_text, want)` —— 它只收文本。** 在它之上无法表达「符号是一个独立事实」，因为符号在文本里已经被空格分开了。**要 (b)，必须先让 `int_literal_digits` 能把 `- 2...` 认成负字面量** —— 这就是 (a)。
2. **(a) 单独做会留下一个漏洞：它靠"允许 `-` 后有空格"来工作，而空格是**渲染格式**，不是语法。** 若 tree dumper 将来改成 `-2147483649`（无空格），(a) 仍成立；若改成 `-  2147483649`（两个空格）或 `-(2147483649)`，(a) 就再次失效。**(a) 把判据绑在别人的输出格式上**，这是脆的。
3. **(b) 是自足的：它在 AST 层就知道"这是一个一元负号作用在一个整数字面量上"，与打印格式无关。** cpp 正是这么做的，而它工作得很好。

**⇒ 我选 (a) + (b) 的最小组合，且顺序固定：**

```
① (a) 让 int_literal_digits 跳过 `-` 后的空白          ← 立刻修好所有负数（step ①）
② (b) 在 self 的返回/赋值检查处按 cpp 的形态处理       ← 让判据不依赖渲染格式（并入 step ③）
```

**为什么 ① 必须先做**：它是 ② 的前提（② 需要 `literal_range_error` 能正确认出负数），而且它**单独就能让 §5.2 的用例转绿**，可独立验收。

**为什么 ② 不能省**：(a) 修的是「文本解析器认不认空格」，(b) 修的是「符号是不是一个独立事实」。**只做 (a) 等于说"我们的类型检查依赖 tree dumper 的排版"** —— 那句话不成立为一条规格。

**并且 (a) 的修法要写清边界**：只跳过 `-` 后的**空白**，不跳过 `-` 后的一切 —— `-a`（变量）与 `-(1+2)`（括号表达式）必须仍然返回 `""`（交给别的分支），否则「无法判定」这个语义会被撑破。**`int_literal_digits:47-51` 的注释逐字写了这条**：「`""` 是 `cannot decide` 的答案，不是错误」。修 (a) 必须保住这条，只扩大它能判定的那一小块。

---

## 2. 裁定：A，以及为什么不是 B

### 2.1 裁定 A 的正面理由（三条，均可用当前产物验证）

**理由 1：A 已经是这个语言的既定语义，B 是改语义，不是加检查。**

`i32` = 恰好 32 位补码已在 `8d40c8d` 落地，并由 **11 条 `t56_*`** 与 `64`/`66`/`78`/`83`/`85`/`92` 钉住。这些用例的期望值**是回绕后的值**，例如：

| 用例 | 期望（全部实测自 `.expected`） | 若按 B（越界即 runtime error）则应为 |
|---|---|---|
| `t56_literal_add_wraps` | `-2147483648` | **runtime error** |
| `t56_literal_literal_wraps` | `-2147483648` | **runtime error** |
| `t56_literal_sub_at_min_wraps` | `2147483647` | **runtime error** |
| `t56_literal_sum_overflows_before_compare` | `0`（求和回绕后才比较） | **runtime error** |
| `t56_literal_sum_widened_to_i64_after_wrap` | `-2147483648` | **runtime error** |
| `t56_control_both_i32_unchanged` | `-2147483648` | **runtime error** |
| `64_i32_arithmetic_wraps` | `add=-2147483648 sub=2147483647 mul=-2 neg=-2147483648` | **runtime error** |
| `83_i32_wrap_interp_witness` | `-2147483648` | **runtime error** |
| `92_i32_overflow_comparison_after_wrap` | `0` | **runtime error** |

**⇒ B 与 15 条已入册用例里的 9 条直接冲突**（上表 9 行；`66` 的四行是域内值、`78`/`85` 是 `INT_MIN/-1` 的边界对，它们**不与 B 冲突但会被 B 一并改写** —— 见 §6.3）。B 不是「补上 A 的漏洞」，是**推翻 A**。这正是任务要求的反向约束（§6）所指的冲突，**且它无法调和**：回绕与报错是同一件事的两个互斥答案，一条用例只能断言一个。

**理由 2：B 把「溢出」变成不可测 —— 它使 `t56` 这整族失去意义。**

`t56_*` 存在的理由（`tools/t56-verify.ps1:6-10` 逐字）是：

> 加法、乘法、比较的「宽度」在值上常常不可见 …… 值上真正能分辨的只有「溢出发生在运算内部」的那几个形态。

**B 会让「溢出发生在运算内部」这个形态永远走不到值上** —— 它在第一个溢出点就终止程序。**于是 T56 花了整个任务把宽度从 IR 里逼到 stdout 上，B 一句话把 stdout 那条路掐掉。** 判据会退化成「看程序有没有报错」，而报错与「宽度错了」不是同一件事。

**理由 3：B 的真实代价在两个 LLVM 后端，而且这笔代价已经被 T55 自己实测过一次。**

**先更正一处事实**（`docs/T55_IMPLEMENTATION_PLAN.md:117` 与 `T55_PROPOSAL_RUNTIME.md` 的 A1 说 interp「收不到类型」，那是 T55 S6 之前的读数）。**实测今天 interp 已经收得到**：

```
src/runtime/Interpreter.cpp:1169
Value Interpreter::applyBinary(const std::string& op, const Value& left, const Value& right,
                               const std::string& resultType);
:899-900  applyBinary(binary->op(), ..., binary->resultTypeName());
```

`Expr` 基类上有 `setResultTypeName` / `resultTypeName`（`include/miko/ast/Ast.h:63-66`），Sema 在 `inferExpr` 里回填，interp 读它并按 `i32` 回绕（`:1185-1190` 的 `wrap` lambda 是**唯一**的收口点）。

**所以 B 在 interp 上确实便宜** —— `wrap` 是单点，把回绕换成越界报错是个局部改动。**但 interp 只是三个引擎里的一个，而 B 必须在三个引擎上同时成立，否则同一个程序在三个引擎上三种结局 —— 那正是 T55 要消除的东西。**

真实代价在两个 LLVM 后端，各 6 个运算符点：

| 引擎 | 要发出什么 | 代价 |
|---|---|---|
| cpp (`src/codegen/NativeCompiler.cpp:1708-1757`) | `+ - *`（`:1708-1710`）改 `llvm.sadd/ssub/smul.with.overflow` + 分支；`/ %`（`:1711-1757`，其中 `:1720-1756` 已有 `INT_MIN/-1` 的 CFG 分流）再叠越界分支 | 6 处 codegen 改写 |
| self (`compiler/codegen_ll.miko`) | 同上，但要**在 `.miko` 里手写 IR 分支发射** | 见下 |

**self 那侧的代价有实测依据，不用推测**：`T55_HANDOFF.md:90-103` 记录了 `sdiv i32 INT_MIN, -1` 的处理 —— **LLVM 的 `select` 保不住它，必须走 `br` 基本块分流，而「这会让 IR 变大，是这笔改动的真实代价」。** 那是**一个运算符、一个边界对**的代价。**B 要把同样的分流结构套到 6 个运算符、每一个 i32 运算实例上**，且 `with.overflow` 返回的是 `{i32, i1}` 结构体，`self` 的 IR 发射器今天没有元组解包的通路。

**⇒ 一句话：A 的静态那半边只需要在 Sema 加检查（纯前端，不动 IR）；B 要在两个后端把每一次 `add i32` 改成一个带溢出判定的基本块。前者是 6 处前端改动，后者是 6 × 两个后端的 codegen 重写，而它换来的语义与已落地的回绕互斥。**

### 2.2 为什么 B 的常见辩护不成立

**辩护一：「B 更容易发现错误」。** 在本语言里不成立：**A 已经让错误在静态侧被发现**（w1/w2 三引擎全拒，w3–w9 在 interp/cpp 全拒），而**动态那一半的错误，B 也不能让它变得更可发现** —— 因为动态越界的程序在 A 下是**有定义的结果**（回绕值），在 B 下是**程序终止**。**「有定义的结果」可以被写成用例并断言，「终止」只能断言退出码。前者是更强的可测性。** `92` 就是证明：它区分了「求和按 32 位回绕后比较 → 0」与「求和按 64 位算再截断 → 1」，**B 下这两个实现都会在求和处提前退出，`92` 再也分不开它们。**

**辩护二：「Rust/Go 也这样」。** Rust 的 debug 构建做运行期溢出检查、release 回绕，**这本身就是「两种都有人用」的中立表述，而任务明确禁止用它作为理由**。更关键的是：**Rust 的运行期检查之所以能存在，是因为它有 `checked_*` / `wrapping_*` 两套显式 API 让程序员选择。** 本语言一条都没有 —— 在 B 下用户**没有任何办法**表达「我要回绕」（而 `92` 证明回绕是编译器自己**必须**能做对的事）。**给一个类型系统加上一个用户无法退出、且编译器自己需要的检查，是纯粹的减法。**

**辩护三：「A 太弱，越界就静默错了」。** 这也是错的，而且错在最关键的地方：**在 A 下越界不是静默的 —— 它是回绕，回绕值是被断言的可见结果。** 真正「静默」的是**今天 self 的 6/8 个写入点**（§1.2），那不是 A 的语义，**那是 A 没写完**。**用「self 少写了 6 个检查」去论证「应该选 B」，等于用实现缺陷去推翻语义裁定。**

### 2.3 为什么不选 C

「C」通常指 **A + 一个 opt-in 的运行期检查模式**（如 `--checked-overflow` 或 `checked_add` 内建）。**本方案不做 C，三条理由：**

1. **它没有回答被问的问题。** 被问的是「语言管不管」，C 的答案是「看开关」。**一个由命令行开关决定的语义，不是语义，是两个语义，而两个语义必须有两条期望值** —— `t56_*` 的 `.expected` 只有一份。
2. **它会立刻产生第三个引擎差异面。** 今天已经有 interp/cpp/self 三份实现，**再加一个模式维度就是 6 个格子**，而 `tools/difftest.ps1` 的引擎维度是硬编码的三项（`interp, cpp-llvm, self-llvm`）。加维度不是改一行，是改台账格式。
3. **它把「未裁决」伪装成「已裁决」。** `T65`（`char` 算术结果类型）至今未裁，`90` 是钉桩用例不是裁决。**在一个连 `char + 1` 是什么类型都没定的语言里加溢出检查开关，是在给一个还没定的语义加修饰。** 顺序反了。

**⇒ 裁定 A。B 与 C 都不选，理由如上，不是「取舍」，是 B/C 在**本语言当前状态下**都更差。**

---

## 3. A 的完整形态：规格要写成两条

裁定 A 之后，「越出声明类型」这件事必须在规格里被写成**两条互不重叠的规则**，缺一条就会退化成今天的状态。

### 规则 1（静态）：值可静态判定且越界 ⇒ Sema 拒绝

**判定对象是「写入点 + 目标类型」这一对**，不是「字面量」本身。

诊断措辞固定为（已是 `8d40c8d` 的既有措辞，三引擎逐字相同）：

```
error: integer literal 2147483648 does not fit in 'i32' (legal range -2147483648..2147483647)
```

**必须报在 Sema，不许留到 codegen**（`NativeCompiler.cpp:2758,2762,2813` 的 `cannot convert ... in native codegen` 保留为**不可达的回归守卫** —— 类型检查已经拒绝的程序不该走到那里）。

**写入点必须穷举，八处一个不能少**（§1.2 的表就是验收表）：`let` 初始化、`return`、实参、赋值、结构体字段、数组元素初始化、数组元素赋值、以及**带负号的字面量**（它走的是 `UnaryExpr` 分支，不是 `IntegerExpr` 分支 —— cpp 的 `tryIntegerLiteralValue`（`Sema.cpp:384-407`）已经正确处理，self 的 `- 2147483649` 空格形态没有）。

### 规则 2（动态）：值不可静态判定 ⇒ 按 `i32` 回绕，且这是**已定义的语义**

**「不可静态判定」包括：任何包含变量、函数调用、或跨运算符的表达式。** 实测边界（三引擎一致）：

| 表达式 | 是否静态可判 | 三引擎今天 | 裁定后 |
|---|---|---|---|
| `let x: i32 = 2147483647 + 1;` | **否** | ok `-2147483648` | **ok `-2147483648`（不变）** |
| `let x: i32 = -2147483648;` | 是，且在域内 | ok `-2147483648` | ok（不变） |
| `f(2147483647)`（`f(a:i32)=a+1`） | 否（参数是变量） | ok `-2147483648` | **ok `-2147483648`（不变）** |

**`2147483647 + 1` 这一格是本方案最重要的一条设计约束**：它是**纯字面量**，但**不是字面量**，它在语义上是**两个 i32 的加法**。**若把静态检查扩到「常量折叠」上，它就会被拒 —— 而 `t56_literal_literal_wraps` 断言的正是 `print(2147483647 + 1)` 输出 `-2147483648`。**

**⇒ 规则 1 的边界必须精确写成「一个字面量（可带一个负号）直接写入一个声明类型的槽位」，不许扩到任何含运算符的表达式。** 否则 A 会与 `t56` 冲突，且冲突方式与 B 相同。

---

## 4. 改动点逐处清单

### 4.1 C++ 前端（`src/sema/Sema.cpp`）—— **0 处改动**，只作对照

| 处 | 函数 | 当前行为 | 目标行为 |
|---|---|---|---|
| `:223-230` | `analyzeStmt` / `LetStmt` | `canImplicitlyConvert` 失败后调 `reportIfLiteralOutOfRange` | **不变**（w1 已 REJECT，措辞合格） |
| `:298-308` | `analyzeStmt` / `ReturnStmt` | 同上 | **不变**（w2 已 REJECT） |
| `:281-286` | `analyzeStmt` / 赋值 | 同上 | **不变**（w4 已 REJECT） |
| `:409-443` | `reportIfLiteralOutOfRange` | 只处理 `I32`/`I64` 目标，`tryIntegerLiteralValue` 只认字面量与「一元负号 + 字面量」 | **不变**（边界正确：含运算符的表达式自然返回 `false`，正是规则 2 所需） |
| `:384-407` | `tryIntegerLiteralValue` | 负号参与；`LLONG_MIN` 幅值单独挡掉 | **不变** |
| `:445-460` | `inferExpr` / `IntegerExpr` | 按值定型 `i32`/`i64` | **不变** |
| `:562-575` | `inferExpr` / `UnaryExpr '-'` | 负字面量按值定型 | **不变** |

**C++ 侧结论：字面量族已无缺口**（w1/w2/w3/w4/w5/w7/w8/w9 全部 REJECT）。**唯一待改的是 `compiler/type.miko` 那条通路，不是这里。**

### 4.2 self 前端（`compiler/type.miko`）—— **改 1 处**

| 处 | 函数 | 当前行为 | 目标行为 |
|---|---|---|---|
| `:52-87` | `int_literal_digits` | `-` 后必须是数字；树载荷 `- 2147483649`（**有空格**）返回 `""` | **先去掉负号后的前导空格再判定**。这是 w9 的全部：`""` 表示「无法判定」，而这里其实**可以判定**，把可判定的形态报成不可判定就是漏检 |
| `:145-162` | `literal_range_error` | 依赖 `int_literal_digits` | **不变**（修好上面一处后自动生效） |

**注意 `:186-203` `literal_type` 与 `:269-309` `infer_literal_type` 共用 `int_literal_digits`，改一处三处同时受益** —— 这正是这些函数被抽出来的理由（`:164-185` 的注释逐字写了「一条规则两个调用者」）。**改这里不会产生新的第二份实现。**

### 4.3 self 前端（`compiler/main_ll.miko`）—— 改 5 处（**这是本方案的主体**）
**先说明一处容易误判的**：`compiler/sema.miko` **不是检查器，是报告生成器**。实测：`w3_arg`（self 接受、interp/cpp 拒绝）编出的 `.sema` 报告只有 `ExprType unknown for take ( 2147483648 )`，**没有任何拒绝，且 `.ll` 照常发出**（`compile_file` 在 `:3691` 调 `sema.check_program(tree)` 后只 `write_file(prefix + ".sema", ...)`，见 `:342-347` 的注释「only *describes* a program」）。

**⇒ 往 `compiler/sema.miko` 里加检查是无效改动：它跑得着，但没人读它的结论。** 本方案的 self 侧改动全部落在 `main_ll.miko` 的类型检查段（`tc_*` 家族）。

| # | 处 | 函数 | 当前行为 | 目标行为 |
|---|---|---|---|---|
| 1 | `:1456-1470` | `tc_compatible` | `tc_is_numeric(have) && tc_is_numeric(want) ⇒ true`，**任意两个数值类型相容** | 引入窄化规则：`i64 → i32` **不容**（与 cpp 的 `canImplicitlyConvert` 的 `:294 return false` 对齐）；`i32 → i64`、`i32/i64 → f64`、`char → 数值` 保持相容 |
| 2 | `:2684-2699` | `analyze` 的 `Let` 分支 | 已调 `types.literal_range_error`（w1/w2 因此正确） | **不变**，但它依赖 `tc_compatible` 才拦得住非字面量窄化 —— 即改动 1 |
| 3 | `:2744-2764` | `analyze` 的 `Assign` 分支 | **只查 `tc_compatible`，不查字面量值域** | **补上与 `Let` 分支同一条 `types.literal_range_error` 调用**（w4） |
| 4 | `:2476-2494` | `tc_check_calls` | 实参只查 `tc_compatible` | 已走 `tc_compatible`，**改动 1 生效后自动覆盖**；但**要先补 w3 的字面量值域**（`take(2147483648)` 今天在 self 上 ACCEPT） |
| 5 | `:754-785` | `check_struct_literals` + `tc_field_type` | **只数字段个数，不查字段值域**（w5 ACCEPT） | 补字段值的 `literal_range_error`；数组元素（w7/w8）同理 |
| 6 | `:2719-2742` | `analyze` 的 `Return` 分支 | 已调 `literal_range_error`，但 `tc_compatible` 过宽（w2 只因为字面量才被拦；`fn f(): i32 { let a: i64 = 1; return a; }` 仍 ACCEPT） | **改动 1 生效后覆盖** |

**改动点数：self 侧 6 处（`type.miko` 1 处、`main_ll.miko` 5 处）+ C++ 侧 0 处 + `compiler/sema.miko` 0 处。**

**合计 6 处改动，2 个文件。**

### 4.4 补充 1（Lead 要求）：`self` 的窄化通路不存在 = **独立缺陷 T78**

> **本文档的 §1.2 把它写成「任务前提的修正」。那是把一条独立缺陷塞进别人的编号里。**
> 按 Lead 指示，此处给它独立编号 **T78**，并说明为什么它必须独立验收。

### 4.4.1 现象

**`dist/miko.exe` 接受 `cpp` 与 `interp` 都拒绝的程序。** 这是发布用的编译器（六平台发布包用它），所以这不是「少一个检查」，是**两份不同的类型规则同时在发布**。

逐格实测（本产物，口径见 §A.1）：

| 形状 | interp | cpp | self（`dist/miko.exe`） |
|---|---|---|---|
| `let a: i64 = 1; let b: i32 = a;` | REJECT `cannot initialize variable 'b' of type 'i32' with 'i64'` | REJECT 同 | **ok `1`** |
| `fn take(v: i32)`；`take(a)` | REJECT `argument 1 ... expects 'i32', got 'i64'` | REJECT 同 | **ok `1`** |
| `let b: i32 = 0; b = a;` | REJECT | REJECT | **ok `1`** |
| `fn f(): i32 { let a: i64 = 1; return a; }` | REJECT | REJECT | **ok `1`** |
| `let a: i32 = 1; let b: i64 = a;`（**加宽**） | ok | ok | ok |

**⇒ 「窄化被拒」在 self 上不是覆盖不足，是那条通路根本不存在。** 加宽是对的，窄化是完全放过的。

这解释了 §1.2 里 w3/w4/w5/w7/w8 的全部五格：**它们都是「值经由一个非字面量路径进入 i32 槽位」** —— 而 self 的类型规则说"两个数值永远相容"，于是槽位宽度从不参与判定。

### 4.4.2 确切位置：`compiler/main_ll.miko:1463`

```miko
1456: fn tc_compatible(have: string, want: string): bool {
1457:     if have == "" || want == "" {
1458:         return true;
1459:     }
1460:     if have == want {
1461:         return true;
1462:     }
1463:     if tc_is_numeric(have) && tc_is_numeric(want) {   // ← 这一行
1464:         return true;
1465:     }
1466:     if have == "char" && tc_is_numeric(want) {
1467:         return true;
1468:     }
1469:     return false;
1470: }
```

**`tc_compatible` 是 self 所有类型相容判断的唯一出口**（`Let`/`Assign`/`Return`/实参/字段/数组元素全部经它）。`1463` 这一行把「数值型」当成一个不可分割的类别，于是 `i64 → i32` 与 `i32 → i64` 得到同一个答案。

**对照 cpp 的同一处**：`src/sema/Type.cpp:241-295` 的 `canImplicitlyConvert` 是**逐方向列举**的（`:278` `i32 → i64/f32/f64` 返回 true，`:294` 兜底 `return false`），所以 `i64 → i32` 落到 `:294` 被拒。**这是两份实现的结构性差异，不是一处笔误。**

### 4.4.3 为什么 `type-matrix` 16/16 没抓到它 —— **这是本条的关键**

**先回答 Lead 的原问题：16 条规则里，没有一条测 `i64 → i32` 窄化。实测证据**（`tools/type-matrix.ps1` 的 16 行在本产物上的输出，节选至相关四行）：

```
Rule                       Self   Cpp    Position Status
04_assign_type_mismatch    reject reject yes      pass
05_return_type_mismatch    reject reject yes      pass
03_wrong_arg_type          reject reject yes      pass
10_field_type_mismatch     reject reject yes      pass
```

**这四条名字都像在测类型不匹配，但每一条的**错误类型**都是 `string` 对 `i64`，不是 `i64` 对 `i32`。** 逐条读 `tools/static15.ps1:12-19` 的用例定义：

| 规则 | 实际源码 | 错配的类型对 |
|---|---|---|
| `03_wrong_arg_type` | `f("s")`，形参 `i64` | **string → i64** |
| `04_assign_type_mismatch` | `let x: i64 = 1; x = "s";` | **string → i64** |
| `05_return_type_mismatch` | `fn f(): i64 { return "s"; }` | **string → i64** |
| `10_field_type_mismatch` | `P { x: "s" }`，字段 `i64` | **string → i64** |

**⇒ 矩阵里 4 条「类型不匹配」规则，测的全是同一件事：字符串不能当数字。** 数值到数值的错配**一条都没有**。

**为什么矩阵漏了这一整类** —— 三条结构性原因，缺一条都不会漏：

1. **16 条规则不是「类型系统的 16 条规则」，是「16 个典型静态错误」。** `static15.ps1:1` 的自述是「16 typical static errors, one per file」。**「典型」由作者挑，而作者挑的都是跨类别的错配**（未定义、不存在、不可调用、字符串当数字）—— 这些在**任何**类型系统里都该被拒，因此**恰好全都不触及「同为数值、宽度不同」这一类**。
2. **矩阵的判据是「两个前端决策一致」，而不是「这个程序应该被拒」。** `type-matrix.ps1:66` `$sameDecision = $selfReject -eq $cppReject`。**只要两个前端同时接受，这一格就不算失败** —— 而矩阵根本没有「应当接受」的用例（`68` `$status` 只在 `$selfReject -and ...` 时为 pass）。所以矩阵**在结构上只能发现分歧，不能发现「双方都错了」**。T78 是分歧（self 独放行），本该被发现 —— **它没被发现，纯粹因为第 3 条**：
3. **没有任何一条用例把 `i64` 写进 `i32` 槽位。** 这是覆盖空白，不是判据缺陷。**补一条就够，但补的那条必须在当前产物上红。**

**⇒ 这是一条独立的门禁缺陷：`type-matrix` 自述验证 16 条规则，而「数值宽度错配」这一整类不在其中。矩阵绿了，缺陷活着。**

### 4.4.4 必须独立验收（纪律 68）

**T55 与 T78 的判据不同，合并会让对方的红说错名字：**

| 条目 | 判据 | 一条红用例应该说明什么 |
|---|---|---|
| **T55** | 静态可查的**越界值**被拒（值域错） | 「`2147483648` 装不进 `i32`」 |
| **T78** | **窄化**被拒（类型错） | 「`i64` 的值不能不经转换写进 `i32`」 |

**同一个写入点会同时触发两者**（`let b: i32 = some_i64;` 既是窄化、也可能越界）。**若合并报绿，一条红用例说不清是值域还是类型的问题** —— 而这两件事的修法不同（值域靠 `literal_range_error`，宽度靠 `tc_compatible`），**修错一处会让另一处的红继续存在，但看起来像"没修好"。**

**因此 T78 的验收独立于 T55：**

```
T78 验收格（全在 self 上，且必须在改动前先跑红）
  T78-a  let a: i64 = 1; let b: i32 = a;              self: ok → reject
  T78-b  take(a)   （形参 i32，实参 i64 变量）          self: ok → reject
  T78-c  b = a;    （b: i32，a: i64）                  self: ok → reject
  T78-d  fn f(): i32 { let a: i64 = 1; return a; }     self: ok → reject
  T78-e  let a: i32 = 1; let b: i64 = a;   （加宽）     self: ok → ok   ← 必须不动
  T78-f  type-matrix 新增规则 `17_i64_to_i32_narrowing` self: accept / cpp: reject → 改后双方 reject
```

**`T78-e` 与 `T78-f` 是这一组里最重要的两格**：前者防「收紧过头把加宽也拒了」，后者是**门禁覆盖的补丁**——它必须在**当前产物上红**（`17` 今天读 `self=accept cpp=reject`），否则加进去等于没加。

#### T78-f 的一处实现冲突（必须先解决，否则第 ② 步做不成）

**实测的依赖链**：

```
tools/type-matrix.ps1:39   & pwsh ... tools/static15.ps1 ...   ← 先让 static15 生成用例
tools/type-matrix.ps1:55   $casesDir = out/static15
tools/type-matrix.ps1:56   foreach ($source in Get-ChildItem $casesDir -Filter '*.miko')
```

**`type-matrix.ps1` 自己没有用例清单，它把 `static15.ps1` 生成的 `out/static15/*.miko` 全部枚举一遍。** 而要新增第 17 条规则，用例必须**由 `static15.ps1` 写出来** —— 但 `static15.ps1` 不在本任务的写作用域里（Lead 硬约束 5：只放行 `type-matrix.ps1`）。

**三条出路，我建议 (1)：**

| # | 做法 | 评价 |
|---|---|---|
| **(1)** | **在 `type-matrix.ps1` 里内建一份「追加用例」表**，生成到 `out/static15/` 之外（如 `$work/extra/`），与 `static15` 的用例合并枚举 | **只改 `type-matrix.ps1`，符合写作用域。** 且它把「矩阵自己的规则」与「static15 的 16 条」分开，**来源清楚** |
| (2) | 往 `static15.ps1` 的 `$cases` 加第 17 条 | 越界。且 `static15` 的名字数字固定（16 条），加第 17 条会让文件自我描述失准 |
| (3) | 另建 `tools/type-matrix-extra.ps1` | **新增一个 `tools/` 文件，同样越界**（硬约束 5 只放行 `type-matrix.ps1` 一个） |

**⇒ 第 ② 步按 (1) 做，实现要点：**

```powershell
# type-matrix.ps1 内新增（示意，不是最终代码）
$extraCases = [ordered]@{
    '17_i64_to_i32_narrowing' = @(
        'fn main() {',
        '    let a: i64 = 1;',
        '    let b: i32 = a;',
        '    print(b);',
        '}'
    )
}
# 写入 $work/extra/*.miko，与 $casesDir 的枚举结果合并后再跑同一个判定循环
```

**判据不变**：`17` 必须在**当前产物上红**（`self=accept`、`cpp=reject`、`$sameDecision=false` → `FAIL`），改后双方 reject → `pass`。**若 `17` 一加进去就是绿的，说明它测错了形状，必须改到它红为止。**

**同时把 `type-matrix.ps1:36-40` 的注释对齐**：那行写「static15.ps1 is the single source for the fifteen diagnostic inputs」——**加了 `17` 之后这句话不再完整**，要改成「16 条来自 `static15`，矩阵自身另有追加规则」。**一条说自己只有一个来源的注释，在有了第二个来源之后就是错的。**

### 4.4.5 与 T55 的改动重叠 —— 必须先说清

**`tc_compatible` 的收紧同时是 T55 的「改动 1」与 T78 的主体修复。** 这不是重复计数，是**同一处代码承担两条判据**，因此：

- **提交必须分开**（Lead 的硬约束 ①–⑤ 已经把这一步单列为第 ② 步）；
- **T78 的 6 个验收格必须先于 T55 的值域格跑红**，否则 T55 的「写入点被拦」会有一部分是 T78 改好的，**归因错**；
- **T78 修完之后，T55 的 w3/w4/w5/w7/w8 会「部分变绿」** —— 因为它们本来就同时被两个缺陷放过。**这不是「T55 提前修好了」，是 T78 先把类型错那一层堵上了。** 剩下的值域层（`2147483648` 这类字面量）仍要 T55 的 `literal_range_error` 补点。

---

### 4.6 提交顺序（Lead 硬约束 ①–⑤，与上表的对应）

**五步分开提交，每步自身必须绿。** 表里的「处」是代码位置，下面是**提交顺序**：

| 步 | 内容 | 覆盖上表哪几处 | 独立判据 |
|---|---|---|---|
| **①** | `int_literal_digits` 跳过 `-` 后的空白（**并保留 `-a`/`-(…)` 仍返回 `""`**） | `type.miko` 1 处 | **§5.2 的 `98` 用例**：self 由 ok `2147483647` → reject；`t56_*` 11 条不动 |
| **②** | `tc_compatible` 加窄化规则 **+ `type-matrix` 新增 `17_i64_to_i32_narrowing`** | `main_ll.miko` 改动 1 | **T78 的 6 格（§4.4.4）**；`17` 必须**改前红、改后绿** |
| **③** | 4 个值域写入点（Assign / 实参 / 字段 / 数组元素）**+ 按 cpp 形态处理负号（§1.4 的 (b)）** | `main_ll.miko` 改动 3/4/5 | 对应 w3/w4/w5/w7/w8 转绿；措辞与 cpp 一致 |
| **④** | 规格文档（`README.md` §5.6 + `TYPE_RULES.md`） | — | 规则 1/规则 2 成文；**不改任何代码** |
| **⑤** | 定点更新（重跑三代，还原 ledger） | — | §7.3.5 五条全绿；**提交不带 `fixedpoint-ledger.json`** |

**为什么 ① 必须独立且最先**：它是 ②③ 的前提（两者都要 `literal_range_error` 能认出负数），且它**单独就能让 `98` 转绿** —— 一个可独立验收的改动不应该与别的混在一起。

**为什么 ② 先于 ③**：② 修的是**类型错**（窄化），③ 修的是**值域错**（越界值）。同一个写入点两者都会触发，**② 先落地后，③ 剩下的红才是纯值域的** —— 反过来的话，③ 修完仍然红，而红的原因其实是 ② 没做，**归因会错。**

**为什么 ④ 在代码之后、⑤ 之前**：规格要照着**已落地的行为**写，不能照着计划写；定点要在**代码与文档都定稿后**跑一次，否则跑两次。

### 4.7 写作用域（Lead 硬约束 2/5）

**本任务只改 3 类文件：**

```
compiler/type.miko         ①
compiler/main_ll.miko      ②③
tools/type-matrix.ps1      ②（新增 1 条规则，判据的一部分）
README.md, docs/TYPE_RULES.md   ④
docs/T55_RULING_PLAN.md    本文档
```

**明确不碰**：`src/sema/*`（0 处，已认可）、`compiler/codegen_ll.miko`（T79 的域，**不在 frontend**）、`runtime/`、`stdlib/`、`tools/*` 除 `type-matrix.ps1`、`tests/diff/t56_*`（一条都不许动）。

**若开发中发现 cpp 侧也有洞 —— 停下来报 Lead，不顺手改。** 那会让写作用域跨出 frontend 边界。

### 4.8 规格文档该写什么（第 ④ 步的具体内容）

`README.md` 的 §5.6（`:282-294`）列了隐式转换表，**`i32 → i64` 在推荐列，`i64 → i32` 不在任何列**。这**没有说清 `i64 → i32` 是「不推荐」还是「禁止」**，而实测 cpp 拒绝、self 接受。

**必须补进 §5.6 的两条（照 §3 的措辞）：**

```
不推荐自动转换：          ← 现有
string -> number
number -> string
pointer -> number

禁止（实测 cpp/interp 已拒绝，self 修复后一致）：   ← 新增
i64  -> i32     （窄化；要用必须显式转换）          ← T78
i64  -> f32     （精度丢失）
f64  -> f32 / f64 -> i32 / f64 -> i64              （未验证，本轮不表态）
```

**并且必须写进 §「数值语义」一节的两条规则（§3 的规则 1 / 规则 2）：**

```
① 一个字面量（可带一个负号）直接写入声明类型的槽位，若其值不在该类型值域内
   → 编译期错误（Sema）。消息必须点名：值、类型、合法范围。
② 任何含运算符、变量或函数调用的表达式，其结果按操作数的类型宽度求值；
   i32 运算越界 → 二进制补码回绕，这是已定义语义，不是错误。
   注意 ① 不适用于 ② 的形状 —— `2147483647 + 1` 是两个 i32 的加法，不是
   一个越界字面量，它必须回绕而不是被拒。
```

**`docs/TYPE_RULES.md` 同步一处**：它今天只说「`let i = 0` 的 C++ 前端推断为 `i32`」（`:46`），**没有 `i64 → i32` 这一条**。补上，并注明「两个前端必须给出同一答案」。

---

## 5. 用例设计

### 5.1 让「越界」与「正确」产生不同输出的用例（任务硬要求的那一条）

**用例名**：`97_i32_return_site_narrowing_rejected`

```miko
// 同一个函数体，两种写法：值来自 i64（越界）vs 值来自字面量（正确）。
// 前者必须被拒，后者必须打印 1。两支的差别只有"值从哪个类型来"。
fn narrow(): i32 {
    let wide: i64 = 1;
    return wide;          // i64 值写入 i32 返回槽 —— 类型违约
}
fn main() {
    print(narrow());
}
```

`.reject`（不是 `.expected`），内容 `rejected by every engine`。

**对照写法（不单独入库，作为用例设计的一部分记下）**：

```miko
fn narrow(): i32 {
    return 1;             // 字面量直接返回 —— 合法
}
fn main() {
    print(narrow());
}
```

**为什么它能区分「越界」与「正确」** —— 两支都实测过：

| 分支 | 源码 | interp | cpp | self |
|---|---|---|---|---|
| 正确 | `fn narrow(): i32 { return 1; }` | ok **`1`** | ok **`1`** | ok **`1`** |
| 越界 | `fn narrow(): i32 { let wide: i64 = 1; return wide; }` | **REJECT** `cannot return 'i64' from function returning 'i32'` | **REJECT** 同上 | **ok `1`** ← 红 |

**两支的差别只有「值来自哪个类型」，而结果从「打印 1」变成「拒绝编译」—— stdout 与退出码都不同。**

> **注意一个反而更强的性质**：**self 在越界那一支打印的也是 `1`** —— 与正确分支**逐字节相同**。所以 self 今天不是「算错了」，是**把一次类型违约做成了正确答案的样子**。这正是「静默」的最坏形态：**没有任何输出上的痕迹可供事后发现**。用例用 `.reject` 而不是 `.expected`，就是为了把「拒绝」本身作为可断言的对象。

**改后符合裁定**：三引擎一致 REJECT。**这条用例改前在 self 上红，红在「接受并打印 1」而不是红在别的原因** —— 对照 §5.3 与 A.5 里 `w6` 的教训（那条是因为解析错误才红的，所以不可用）。

### 5.2 第二条：钉住负号形态（w9 / `int_literal_digits` 的空格缺陷）

**用例名**：`98_negative_literal_out_of_range_rejected`

```miko
fn main() {
    let x: i32 = -2147483649;   // 值域外，且带负号
    print(x);
}
```

`.reject`。**改前**：interp REJECT、cpp REJECT、**self ok 打印 `2147483647`**。**改后**三引擎一致 REJECT，措辞与 `87` 逐字相同。

**为什么必须是独立一条**：`87` 只覆盖了**正数**字面量越界。**正数与负数走的是两个不同的树节点**（`IntegerExpr` vs `UnaryExpr('-')(IntegerExpr)`），cpp 的 `tryIntegerLiteralValue` 为此专门写了第二个分支（`Sema.cpp:393-405`）。**把它们合成一条，负号分支坏了也看不出来。**

### 5.3 反向用例（裁定后必须保持，一条都不能动）

| 用例 | 断言 | 为什么必须留 |
|---|---|---|
| `t56_literal_literal_wraps` | `print(2147483647 + 1)` → `-2147483648` | **证明规则 1 没有扩到常量折叠**（§3） |
| `t56_literal_add_wraps` | `i32 变量 + 字面量` → 回绕 | 证明字面量按值定型后仍参与 32 位运算 |
| `t56_literal_sum_overflows_before_compare` | 溢出嵌套在比较里 → `0` | 证明回绕发生在运算内，不是存储边界 |
| `t56_control_i64_literal_unchanged` | `let x: i64 = 5000000000` → ok | 证明规则 1 **按目标类型**判定，没有一刀切 i32 |
| `t56_control_i64_operand_unchanged` | `i32 + i64 变量` → `2147483648` | 证明有一个真 i64 操作数时运算不回到 32 位 |
| `t56_control_both_i32_unchanged` | 两个 i32 → 回绕 | 对照 |

---

## 6. 反向约束：`tests/diff/t56_*` 11 条必须全绿

### 6.1 当前状态（实测，本产物上的门禁读数）

```
difftest: 119 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (121 cases)
```

**11 条 `t56_*` 逐条在三个引擎上 `ok`**（见附录 A 的门禁输出节选）。

### 6.2 冲突分析：A 与 t56 **不冲突**；B 与 t56 **冲突 11 条中的 6 条**

| 方案 | 与 `t56_*` 的关系 |
|---|---|
| **A（规则 1 严格限定为「一个字面量直接写入槽位」）** | **零冲突**。`t56_*` 断言的全是**含运算符的表达式**或**两个操作数的运算**，规则 1 明令不碰它们 |
| **A（若把规则 1 扩到常量折叠）** | **冲突 3 条**：`t56_literal_literal_wraps`、`t56_literal_sum_overflows_before_compare`、`t56_literal_sum_widened_to_i64_after_wrap` —— 这三条都含会溢出的折叠表达式 |
| **B（动态越界即报错）** | **冲突 6 条**：上述 3 条 + `t56_literal_add_wraps`、`t56_literal_sub_at_min_wraps`、`t56_control_both_i32_unchanged` |

**⇒ 这是本方案给出的一条硬边界：`t56` 系列本身就是「规则 1 不许扩到常量折叠」的证据。** 它们的注释逐字写着理由，例如 `t56_literal_sum_widened_to_i64_after_wrap.miko`：

> This is the case that separates the two candidate rules. "Compute everything in i64" would print 2147483648 here, and neither interp nor cpp does that.

**如果规则 1 扩到折叠表达式，这条用例的注释就要改成「两个候选规则都不成立」，而它现在钉的是一个已经成立的事实。**

### 6.3 若裁定为 B，必须处理什么（本方案不采用的路径，写清以备复核）

B 落地时必须**同时**改写 §2.1 表里的 9 条 + `78`（`INT_MIN/-1` 回绕成 `INT_MIN`）+ `85`（`%` 给 `0`），共 **11 条用例**的期望，从「值」改成「runtime error + 退出码 1」。**`66` 的四个值全部在 `i32` 域内（`min%3=-2`、`7%3=1`、`-7%3=-1`、`7/-3=-2`），B 下不变，所以 66 不在改写清单里 —— 但它在 T56 的 IR 格里有份。**

**这不是「更新期望」，是删掉这一族用例存在的理由**（§2.1 理由 2）。**而 `t56-verify.ps1` 的 5 个 IR 格（`add i32` / `mul i32` / `sdiv i32` / `srem i32` / `icmp slt i32`）会全部失去意义 —— 它们是为「宽度正确但值不可见」设计的，B 下宽度不再可辨。**

---

## 7. 对自举定点的影响

### 7.1 会动指纹的改动

`Get-MikoCompilerFingerprint`（`tools/lib/miko-stage0.ps1:38-52`）对 `compiler/*.miko` 全目录做指纹。本方案改 `compiler/type.miko` 与 `compiler/main_ll.miko`，**两个文件都在内 ⇒ 源指纹必然变**。

**当前基线（实测）**：

```
stage0: sources 12 files, 490220 bytes, fingerprint bf4d976b19034344
bootstrap: IR fixed point holds: gen1 == gen2 == gen3 == 4022334146993df5
bootstrap: converged, and every generation compiled every case correctly  (exit 0)
```

### 7.2 预期变化（分三步，每步独立可验）

| 步 | 改什么 | 预期 |
|---|---|---|
| S-a | `type.miko:52-87` `int_literal_digits` | 源指纹变；**IR 定点应仍收敛**（gen1==gen2==gen3）。**若 `w9` 之后 self 拒绝 `-2147483649`，而 self 编译器自己的源码里没有任何 `-<超 i32 字面量>` 形态，则 IR 不变** —— 这一点必须实测确认，不许推 |
| S-b | `main_ll.miko:1456-1470` `tc_compatible` 加窄化规则 | 源指纹变；**这是唯一可能打破定点的改动**。实测 `compiler/*.miko` 里 `i32` 声明共 **7 处**（非注释）：`build_compiler.miko:94`、`main.miko:15,57`、`main_ll.miko:3683,3772,3803,3903`。它们的返回表达式分两类 —— `0`/`1` **字面量**（`main_ll.miko:3697,3726,3737,3745,3778,3800,3908,3912,3928`）与**调用同型 i32 函数**（`:3804,3916,3918,3922,3925,3932,3935,3937` 的 `compile_self_to`/`compile_self`/`compile_file`）。**没有一处是 i64 变量**，所以**预期不破**；但这是抽样，必须逐个复核 |
| S-c | `main_ll.miko` 其余 4 处（Assign / struct field / array elem） | 源指纹变；新增拒绝只会让**本不该编译的**程序被拒，对自举语料应为空集 —— **必须用三代定点实测，不许用「应该没影响」代替** |

### 7.3 怎么验 —— 具体比对方法（Lead 补充 3）

> Lead 要求：「三条硬判据」的标题不够，要给可执行的比对方法。以下每条都实测过，**包括输出原文**。

#### 7.3.1 改前定点值（两边核对）

```
Lead 侧  : gen1 == gen2 == gen3 == 4022334146993df5
本 worktree: gen1 == gen2 == gen3 == 4022334146993df5      ← 一致
源指纹    : bf4d976b19034344dfc6824d0604dadc88a1a5bc63ceb08b4c6a73663c40b767  (12 files, 490220 bytes)
```

**两边一致，可作基线。** 复核命令：

```powershell
$env:TMP="$PWD\out\tmp"; $env:TEMP=$env:TMP
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/bootstrap.ps1 -RepoRoot .
# 取这两行：
#   bootstrap: sources fingerprint <16 hex>
#   bootstrap: IR fixed point holds: gen1 == gen2 == gen3 == <16 hex>
```

#### 7.3.2 改后预期

| 量 | 预期 | 判据 |
|---|---|---|
| **源指纹** | **必然变** | `compiler/type.miko` 与 `compiler/main_ll.miko` 都在 `compiler/*.miko` 指纹域内（`tools/lib/miko-stage0.ps1:45` `$Pattern = 'compiler/*.miko'`） |
| **IR 定点哈希** | **应当变** | 源码变了 IR 就该变。**指望它不变是错的** |
| **gen1 == gen2 == gen3** | **必须成立** | **这才是判据。** 哈希变了不算问题，不收敛才是 |

**⇒ 一句话：改后不要问「哈希变了吗」（必然变），只问「三代是否相等」。**

#### 7.3.3 `gen1 ≠ gen2` 时，怎么分清「stage0 陈旧」与「真不收敛」

**这是 Lead 明确要求的那一条。区分方法是把两个读数按固定顺序取，顺序不能反。**

**为什么顺序不能反**：`bootstrap.ps1` 的收敛判定建立在「起始编译器是当前源码编出来的」这个前提上。**若 `dist/miko.exe` 是陈旧的（比 `compiler/*.miko` 老），那么 gen1 复现的是**旧**编译器的行为**，它与 gen2 不等**必然**，而不是**不收敛**。先读定点、后查陈旧，会把「产物过期」读成「语言不收敛」—— 这两件事的修法完全相反（前者重建，后者改代码）。

**正确的顺序（两步，前一步决定后一步是否有效）：**

```powershell
# ── 第 1 步：先判产物是否陈旧（只报告，不重建、不写 ledger）
pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot . -Check -NoLedger `
     -HostCompiler build-vs-llvm\Release\miko.exe
```

**实测输出（本 worktree，改动前）**：

```
stage0: C:\Users\Administrator\project\miko\miko-team-frontend\dist\miko.exe
stage0: sources 12 files, 490220 bytes, fingerprint bf4d976b19034344
stage0: artifact built 2026-12-12 06:13:00Z
stage0: verdict current            ← 这一行是第一判据
exit=0
```

| `verdict` | 含义 | 下一步 |
|---|---|---|
| **`current`** | 产物由**当前**源码编出 | **第 2 步的定点读数有效**，可以继续 |
| **`STALE (...)`** | 产物与源码指纹不符（括号里列出原因，如 `missing` / `fingerprint`） | **停。** 先 `-Force` 重建，重建后**回到第 1 步重读**，直到 `current`。**此时绝不能去看定点** |

```powershell
# ── 第 2 步：只在第 1 步 verdict=current 之后，才读定点
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/bootstrap.ps1 -RepoRoot .
```

| 第 1 步 verdict | 第 2 步 gen1 vs gen2 | 结论 |
|---|---|---|
| `current` | 相等 | **收敛 —— 正确** |
| `current` | **不等** | **真不收敛**：改动的语义在自举语料上有依赖，必须查 |
| `STALE` | 不等 | **不可判**。产物过期是唯一已知原因，重建后重测 |
| `STALE` | （不许读） | 读了也是噪声，且容易被误当成不收敛 |

**⇒ 判据链是单向的：`verdict current` 是定点读数的**准入条件**，不是它的并列条件。**

#### 7.3.4 `69 个正例` 的**枚举**（不是计数）

Lead 要求给枚举命令而不是数字，因为分母会随改动漂移。**`69` 的构成**：`tests/diff` 的 110 个 `.miko` 里，34 个带 `.reject`（编译期负例，不进入这一环），剩下 76 个正例再减去 7 个声明了 `backends=` 且不含 `self` 的用例。

**可复跑的枚举命令（照抄可跑，输出即清单）：**

```powershell
$all  = Get-ChildItem tests/diff -Filter *.miko | Sort-Object Name
$neg  = $all | Where-Object { Test-Path ([IO.Path]::ChangeExtension($_.FullName,'.reject')) }
$pos  = $all | Where-Object { -not (Test-Path ([IO.Path]::ChangeExtension($_.FullName,'.reject'))) }

foreach ($f in $pos) {
    $exp  = [IO.Path]::ChangeExtension($f.FullName,'.expected')
    $decl = if (Test-Path $exp) { (Get-Content $exp | Where-Object { $_ -match '^\[backends=' } | Select-Object -First 1) } else { '' }
    $self = -not ($decl -and $decl -notmatch 'self')
    [pscustomobject]@{ Case = $f.BaseName; RunsOnSelf = $self }
} | Where-Object RunsOnSelf | Select-Object -ExpandProperty Case
```

**本产物上的实际输出（69 行，此处按来源分组便于复核）**：

```
—— 76 个正例中被排除的 7 个（声明 backends= 且不含 self）——
42_gc_stat_interp_refusal
43_vec_string_across_gc
46_vec_struct_interp_runs_it
47_stringmap_across_gc
50_map_lookup_absent_vs_empty
51_int_map_lookup_zero
52_map_lookup_after_remove

—— 其余 69 个全部进入 self 环 ——
（不做人工列举：上面那段命令的输出就是权威清单。
  写死一份 69 行的名单进文档，反而会在下一次增删用例时变成假证据。）
```

**⇒ 这是本条的设计选择**：**给命令，不给名单。** 名单是快照，命令是判据。Lead 要的是「能复跑」。

#### 7.3.5 完整验收顺序（五条，按此顺序跑）

```powershell
$env:TMP="$PWD\out\tmp"; $env:TEMP=$env:TMP

# 1  产物是否由当前源码编出（准入条件）
pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot . -Check -NoLedger `
     -HostCompiler build-vs-llvm\Release\miko.exe
#    → verdict current 才可以继续；STALE 则 -Force 重建后重跑本步

# 2  三代定点
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/bootstrap.ps1 -RepoRoot .
#    → "IR fixed point holds: gen1 == gen2 == gen3 == <新哈希>" 且 exit 0

# 3  门禁
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/difftest.ps1 -RepoRoot .
#    → 0 fail（pass/known 数允许因新用例而变化，必须逐条归因）

# 4  两个专项验证器
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/t55-verify.ps1 -RepoRoot .
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/t56-verify.ps1 -RepoRoot .

# 5  类型矩阵（含新增的 17_i64_to_i32_narrowing）
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/type-matrix.ps1 -RepoRoot .
```

**特别注意 `tools/fixedpoint-ledger.json`**：源指纹是 ledger 的键（`miko-stage0.ps1:197` `$key = "$SourceFingerprint/$platform"`），指纹变了会**新增一条 ledger 条目**而不是覆盖 —— **这是预期行为，不是回归。** 但**本任务交付时不带这个文件的改动**（Lead 已指示）：跑完验收后用 `git checkout -- tools/fixedpoint-ledger.json` 还原。**第 1 步用 `-NoLedger` 就是为了让这个还原成为例外而不是常态。**

### 7.4 一个必须写下的风险

**S-b 是最可能打破定点的一步，而它打破定点的方式会很难看**：`tc_compatible` 一旦收紧，**self 编译器自己的源码**如果含任何 `i64 → i32` 的窄化，就会**编译自己失败**。实测 `compiler/` 下 7 处 `i32` 声明**全部是函数返回类型**，返回字面量或**同型 i32 函数调用**，**预期安全**——但 `tools/bootstrap.ps1:264` 会遍历 **`tests/diff` 全目录**（实测 69 个正例），**那里面确实有 i64 与 i32 混用的用例**：`58`、`64`、`65`、`66`、`95`、`96`、`t56_control_i64_operand_unchanged`、`t56_literal_sum_widened_to_i64_after_wrap`，以及 `examples/vec_basics.miko`。**逐个查过：它们的形状全是「i32 → i64 加宽」或「无初始化声明」（`95` 是 `let small: i32;` 后直接 `to_string_i64(small)`），没有一处是 `i64 → i32` 窄化。** **所以 S-b 预期不破 —— 但「预期」在这里必须被实测替换。**

---

### 7.5 **新发现（本轮探针途中，非 Lead 要求）：T79 —— self 的一元负号把运算宽度抬回 i64**

> **这条不在原方案里，也不在 Lead 的三处补充里。它是补 §1.4 时为了确认「负号参与定型」而做的对照实验撞出来的。**
> **它比 T78 更严重：它让 T55 已经落地的回绕语义在 self 上重新失效，而且不需要任何窄化。**

#### 7.5.1 现象

```
源：fn main() { let a: i32 = -2147483647 - 1; print(a + -1); }

interp : 2147483647
cpp    : 2147483647
self   : -2147483649      ← 超出 i32 值域，且比正确值小 2^32
```

**`-2147483649` 装不进 `i32`。而变量 `a` 的类型就是 `i32`。** 这正是 T55 声称已经修好的那件事——**一个 `i32` 运算打印出域外值。**

#### 7.5.1b 按 Lead 指示并入：**静态范围检查只覆盖正数半边**（原属 §1.3，归 T79 的现象描述）

Lead 指出这段应放在 T79 而不是 T55，因为它是**同一类「判据被绑在渲染格式上」**的缺陷。原文如下：

| 源码 | self（修复前） | cpp |
|---|---|---|
| `let x: i32 = 2147483649;`（**正**） | **REJECT** `integer literal 2147483649 does not fit in 'i32'` | REJECT，同措辞 |
| `let x: i32 = -2147483649;`（**负**） | **success** | REJECT |

**⇒ 缺陷的范围不是「空格这个边界条件被漏掉」，是「静态范围检查只覆盖正数半边」。**

**`literal_range_error` 本身没有坏** —— 它在紧凑写法上给出与 cpp 逐字相同的消息。**它坏在「永远收不到可判定的输入」**：`int_literal_digits` 对树载荷 `- 2147483649` 返回 `""`，而 `""` 的定义是「无法判定，不是错误」，于是检查静默放行。

**这是 T79 的第二种形态**：`parse_unary` 把宽度抬回 i64（值层），`int_literal_digits` 把符号判据绑在 dumper 排版上（检查层）。**两者共同点是「判据依赖了 tree 的文本形式，而不是语义事实」。**

> **注意与 T55 的切分**：负数未被检查（本条，T79 域）与**窄化未被拒绝**（T78）是两件不同的事。T55 只做「把该拒绝的拒掉」，不承担这两条的修复。

#### 7.5.1c T79 的判据（Lead 要求写死，供 runtime 团队下一轮执行）

**下面三条是 T79 的验收定义。本方案只登记，不执行。**

```
判据 1（值层，三引擎）：
    源码：fn main() { let a: i32 = -2147483648; print(a + -1); }
    interp / cpp / self 三者都必须输出 2147483647

判据 2（IR 层，self 产物）：
    上述程序中 self 发出的加法必须是 add i32
    不许出现 add i64
    ← 比 stdout 更强。stdout 对了也可能是巧合（例如某条路径恰好截断），
      而 add i32 是「回绕语义真的生效」的直接证据。

判据 3（反向约束）：
    t56_* 11 条一条不能动，改前改后逐字节相同
    ← 已实测：唯一含负号的 t56_literal_sub_at_min_wraps 把负号用在初始化位、
      不在运算位，所以不走 parse_unary。见 §7.5 末尾的最小对照。
```

**判据 2 的读法（实测基线，修好前的样子）**：

```
self : %t7 = add i64 %t6, %t5     ← 现在是这样，T79 未修
cpp  : %0  = add i32 %a1, -1      ← 正确形态
```

**T79 修好后 self 那一行必须变成 `add i32`。** 只验 stdout 不验 IR，会把「碰巧算出正确值」当成修好了 —— 这与 T56 立 `t56-verify.ps1` 的 5 个 IR 格的道理完全相同（`tools/t56-verify.ps1:6-10` 逐字写了「宽度在值上常常不可见」）。

#### 7.5.2 根因：`compiler/codegen_ll.miko:3178-3186`

```miko
3178: fn parse_unary(state: GenState, toks: string, pos: i64): TokResult {
3179:     let tok = tok_peek(toks, pos);
3180:     if tok == "-" {
3181:         let operand: TokResult = parse_unary(state, toks, tok_next(toks, pos));
3182:         let wide: TokResult = coerce_i64(operand.state, operand.value, operand.ty);  // ← 无条件抬到 i64
3183:         let t: NameResult = st_new_temp(wide.state);
3184:         let s: GenState = st_emit(t.state, t.name + " = sub i64 0, " + wide.value);  // ← 发 sub i64
3185:         return TokResult { state: s, pos: operand.pos, value: t.name, ty: "i64" };   // ← 返回 ty = i64
3186:     }
```

**`parse_unary` 对一元负号无条件 `coerce_i64`，并返回 `ty: "i64"`。** 于是 `a + -1` 里的 `-1` 对下游是 **i64**，`emit_binop` 看到「有一侧是 i64」就走 i64 通路 —— **T56 刚刚修好的「两侧都是 i32 就停在 32 位」在这里被绕过。**

**IR 直证（同一份源码）：**

```
cpp  : %0  = add i32 %a1, -1        ← 32 位，回绕成 2147483647
self : %t8  = sub i64 0, %t7
       %t10 = add i64 %t9, %t8      ← 64 位，给 -2147483649
```

#### 7.5.3 触发边界（实测，7 个形状）

**关键是「负字面量 + 会回绕的 i32 值」这一对同时出现** —— 缺一个就看不出来：

| 形状 | interp | cpp | self | |
|---|---|---|---|---|
| `a + -1`（`a = INT32_MIN`） | 2147483647 | 2147483647 | **-2147483649** | ← **DIFF** |
| `a + -2`（同上） | 2147483646 | 2147483646 | **-2147483650** | ← **DIFF** |
| `a + -1 - 0`（同上） | 2147483647 | 2147483647 | **-2147483649** | ← **DIFF** |
| `a + b`（`b: i32 = -1`） | 2147483647 | 2147483647 | 2147483647 | 一致 |
| `a - 1` | 2147483647 | 2147483647 | 2147483647 | 一致 |
| `-a`（`a: i32 = -5`） | 5 | 5 | 5 | 一致 |
| `a * -7`（`a: i32 = -3`） | 21 | 21 | 21 | 一致 |

**第 4 行是这份表里最重要的一行**：把 `-1` 换成**一个 i32 变量**，self 就对了。**⇒ 缺陷不在"减法"或"负号"，而在"负号被 codegen 定型成 i64"。** 没有这一行，很容易误判成「负数字面量参与算术都有问题」。

#### 7.5.4 为什么它必须独立编号，且**不能并入本轮的 5 步**

| | T78 | T79 |
|---|---|---|
| 判据 | **窄化**被拒（类型错） | **回绕**在 self 上成立（值正确） |
| 层 | 前端类型检查 | **后端 codegen** |
| 文件 | `main_ll.miko`（前端） | **`codegen_ll.miko`（后端）** |
| 与 T55 的关系 | 独立缺陷 | **是 T55 回绕语义的漏洞** |

**不能并入的三条理由：**

1. **写作用域越界。** Lead 的硬约束 5 明确写了「不碰 `runtime/`、`stdlib/`、`tools/`」，并认可「`src/sema/Sema.cpp` 0 处改动」。**T79 要改 `codegen_ll.miko` 的 codegen 段** —— 那是后端，**不在 frontend 的写作用域内。**
2. **它会改变 IR。** T78/T55 的改动只改变「哪些程序被拒」，**被接受程序的 IR 一个字节都不动**。`parse_unary` 改完，**每一个含一元负号的程序的 IR 都会变**（`sub i64` → `sub i32`），三代定点哈希会大幅漂移，**归因会与 T55 的定点变化混在一起，无法分离。**
3. **修法需要 Lead 裁一个新问题**：`-x` 的结果类型应该是 `x` 的类型，还是「提升后的类型」？`char` 参与时又是什么（那是 T65）？**这条语义今天没有裁决，与 `90_char_arith_current_answer_pinned` 同一族。**

**⇒ 本方案的动作：登记 T79，附完整读数与 IR 证据，不修。** 交由 Lead 决定是否立为独立任务。

**但必须指出一条连带影响，并且它是实测的**：**`t56_*` 11 条不受 T79 影响。** 查法：`t56_*.miko` 里出现负号的只有 `t56_literal_sub_at_min_wraps`（`let a: i32 = -2147483648;` 与 `print(a - 1);`），**负号用在初始化，不在一元运算位**。用同一份语义的最小对证明：

```
let a: i32 = -2147483648;  print(a - 1);    interp 2147483647   self 2147483647   ← t56 的写法，正确
let a: i32 = -2147483648;  print(a + -1);   interp 2147483647   self -2147483649  ← T79 的写法，错
```

**两行只差「减法 vs 加一个负字面量」，而后者逃出 `i32`。** ⇒ `t56` 安全**是查过的**，不是推的；同时这一对也是 T79 的最小复现。

---

## 7.6 T80 裁定：`parse_unary` 改成「保持操作数类型」（方案 A）

> Lead 把 `compiler/codegen_ll.miko` 的 `parse_unary` 扩进本轮写作用域，要求**先出裁定、放行后改代码**。本节是裁定与影响面分析，不含代码改动。测量日期 2026-12-13，基线 `6e361d2`。

### 7.6.1 三个候选

| 方案 | 内容 | 代价 |
|---|---|---|
| **A（裁定）** | `-x` 的类型 = `x` 的类型。i32 的 `-x` 是 i32（按 i32 回绕），i64 的是 i64，`char` 的是 `char` | 1 个函数、1 个分支 |
| **B** | 只在 i32 上下文里保持 | **需要类型上下文，而 `parse_unary` 的签名是 `(state, toks, pos)` —— 没有任何类型信息传入**。要么加参数并改 5 个调用点，要么做一遍上下文推断（＝第二套类型系统） |
| **C** | 保持但发 `sub`：`-x` → `0 - x`，类型跟 `x` | **字面上就是 A**。差别只在 `0` 的类型要不要跟着走 —— 见 §7.6.4 |

**裁定 A。B 不可行的理由不是"代价大"，是"它要求的输入在那一层不存在"**：`parse_unary` 是**自底向上**的，它在知道两侧类型之前就把值算出来了。给它加类型上下文等于把前端的方向反过来，那不是"改动面大"，是另写一套。

**C 与 A 是同一件事**，且 C 的写法会引入一个新问题：`0` 若按 i64 发出，`sub i64 0, %x` 在 `%x` 是 i32 时是类型错误的 IR；若按 i32 发出，得到的就是 `sub i32 0, %x` —— **正是 A**。所以选 A，并把 C 记为"同义表述"而不是备选。

### 7.6.2 Lead 的问题：`-2147483648` 走的是哪条路？改动会不会弄坏它？

**走的是 `parse_unary`**：字面量扫描（`codegen_ll.miko:3049`）只接受以数字开头的令牌，`-2147483648` 是 `<->` + `<2147483648>` 两个令牌。实测 IR（`let x: i32 = -2147483648;`）：

```
%t0 = sub i64 0, 2147483648
%t2 = trunc i64 %t0 to i32
store i32 %t2, ptr %t1
```

**改动后它会变，但不会坏**。改成 A 之后：

```
%t0 = sub i32 0, 2147483648      ← 注意：这个 i32 常量是 2147483648，超出 i32
```

**这是 A 唯一需要小心的地方**：`2147483648` 的令牌类型是 **i64**（`literal_type` 说它装不进 i32），所以 `operand.ty == "i64"`，A 走的是 **i64 分支**，IR **完全不变**。**`let x: i32 = -2147483648;` 一个字节都不动。**

**⇒ 这条反向约束自动成立，理由是令牌的定型，不是运气。** 我会把它作为第一条实测项。

### 7.6.3 影响面：实测 14 个形状

自报产物的实测（`out/t80/survey.ps1`）：

| 形状 | interp | self（改前） | self IR | 改后预期 |
|---|---|---|---|---|
| **`a + -1`**（`a = INT32_MIN`） | 2147483647 | **-2147483649** | `add i64` | **2147483647**，`add i32` |
| **`a + -2`** | 2147483646 | **-2147483650** | `add i64` | 2147483646 |
| **`-a`**（`a = INT32_MIN`） | **-2147483648** | **2147483648** | `sub i64` | **-2147483648** |
| `let x: i32 = -2147483648` | -2147483648 | -2147483648 | `sub i64` + `trunc` | **不变** |
| `let b: i32 = -a`（`a=5`） | -5 | -5 | `sub i64` | -5（IR 变 i32） |
| `a * -7`（`a=3`） | -21 | -21 | `mul i64` | -21（IR 变 i32） |
| `-(-a)` | -5 | -5 | `sub i64`×3 | -5 |
| `-a < 0` | 1 | 1 | `sub i64` | 1 |
| `g(-a)` | -9 | -9 | `sub i64` | -9 |
| `return -x` | -7 | -7 | `sub i64` | -7 |
| `- -5` | 5 | 5 | `sub i64`×2 | 5 |
| `-a`（i64 变量） | -5 | -5 | `sub i64` | **不变** |
| `a + -1`（i64, INT64_MAX） | 9223372036854775806 | 同 | `add i64` | **不变** |
| `-1`（char 上下文） | -1 | -1 | `sub i64` | -1 |

**两处 stdout 变红，都必须变成 interp/cpp 的值**：`a + -1` 与 `-a`(INT32_MIN)。**第二处是本次新发现的** —— 它此前没被登记，因为它只在 `-a` 作用于 `INT32_MIN` 时可见。

### 7.6.4 A 的正确性不靠假设：四条机制已被读码 + 实测确认

1. **`int_arith_32bit`（`:2206-2211`）要求 `left_ty == "i32" && right_ty == "i32"`。** 这正是缺陷的成因，也是 A 的修复机制：`-1` 的令牌是 i32（装得下），`parse_unary` 把它抬成 i64 后这个门就不开了。
2. **`coerce_i64`（`:2014-2018`）对 i32 用 `sext`，不是 `zext`。** T55_HANDOFF §0.3 记录的那颗地雷（i32 值真走到 zext 会把 -1 变成 4294967295）**已经修过**，实测 `coerce_i64` 里 `i32` 走 `sext`、`char` 走 `zext`。
3. **`char` 必须留在 i64。** `tools/t56-ir/t56_char_arith_ir_boundary.miko` 是**边界标记**，它明确要求 `add i64` 且不许 `add i32`，并写明"T65 裁决后它要翻转，翻转的人应当知道自己翻的是边界标记不是修 bug"。**A 让 `-x` 的类型跟 `x` 走，`char` 因此仍标 `char`、仍走 `coerce_i64` 的 `zext i32` 分支 → 64 位。** 这条我会实测核。
4. **比较层（`:2265-2269`）已经处理"两侧都是 i32"**，所以 `-a < 0` 修完会发出 `icmp slt i32`，不是 `icmp slt i64`。`-a < 0` 的**值**在两种宽度下相同（`sext` 保序），所以它只能靠 IR 看。

### 7.6.5 一个必须先说清的语义决定：`-INT32_MIN`

**改动后 `-a`（`a = INT32_MIN`）会回绕成 `INT32_MIN`**，因为 i32 的 `-INT32_MIN` 没有正数表示。实测 interp 与 cpp **今天就给 `-2147483648`**（上表第 3 行），所以 A 让 self 与它们一致。

**但这意味着 `abs_i32(INT32_MIN)` 仍然是错的**（返回负数）。**这不是 A 引入的缺陷，是 T52 第一层的老问题**，且 T55 的实现计划 §5 早已写明"方案 A 落地后 `abs_i32(INT32_MIN)` 会回绕成 `INT32_MIN`，仍然违约"。**A 让这个状态从 self 上的两处不一致（2147483648 vs -2147483648）变成一个已定义的共同答案** —— 比现在好，但仍需 T52。

### 7.6.6 判据

```
T80-1（值层）  let a: i32 = -2147483648; print(a + -1);   三引擎 2147483647
T80-2（值层）  let a: i32 = -2147483648; print(-a);       三引擎 -2147483648   ← 新登记
T80-3（IR 层） 上条程序的 self IR 必须是 add i32 / sub i32，不许出现 add i64 / sub i64
T80-4（IR 层） 反向：char + 字面量仍 add i64（t56_char_arith_ir_boundary 不变）
T80-5（反向）  let x: i32 = -2147483648; 仍 ok 且 IR 逐字不变（令牌是 i64，走 i64 分支）
T80-6（反向）  t56_* 11 条 + t56-verify 5 个 IR 格全绿
T80-7（反向）  let a: i64 = INT64_MAX; print(a + -1); 仍 9223372036854775806
T80-8（定点）  gen1 == gen2 == gen3，新哈希报出
```

**T80-3 与 T80-4 是这一组里最要紧的两条**：一条要求 `add i32`，另一条要求 `add i64`。**任何"把所有算术都变 32 位"的粗暴改法会让 T80-4 红，任何"不动 parse_unary"的做法会让 T80-3 红。** 两条同时绿才说明改在了正确的位置。

### 7.6.7 为什么判据必须是 IR，不能只有 stdout

`-a < 0`（上表第 8 行）在两种宽度下**值相同**（`sext` 保序），stdout 永远看不出差别。`a * -7` 同理（积未越界）。**只用 stdout 判据，会让"宽度仍是 64 位、只是恰好没溢出"的实现通过** —— 这正是 `tools/t56-verify.ps1:6-10` 写着的那件事。

---

## 7.7 T77 留档：整数字面量的默认类型，与 T55 的关系

> Lead 要求单独留一节，作为下一轮的方案输入。**本轮不做。** 实测日期 2026-12-13，基线 `6e361d2`。

### 7.7.1 T77 是什么

`let sum = 0;` 没有类型注解，绑定拿到的是**字面量的类型**，而字面量按值定型（T55 S2 的规则 1），所以 `0` 是 **i32**。T77 问的是：这个默认类型该不该是 i32，还是该是 i64。

### 7.7.2 实测：推断等价于 i32，而且这个等价是承重的

三个累加器，唯一差别是声明：

| 写法 | interp | self | self `alloca` |
|---|---|---|---|
| `let sum = 0;`（**推断**） | **-294967296** | **-294967296** | `alloca i32` |
| `let sum: i32 = 0;` | **-294967296** | **-294967296** | `alloca i32` |
| `let sum: i64 = 0;` | **4000000000** | **4000000000** | `alloca i64` |

程序：`while i < 2 { sum = sum + 2000000000; i = i + 1; }`，两轮求和恰好越过 `INT32_MAX`。

**⇒ 推断出来的 `sum` 与显式 `i32` 逐字节相同，与显式 `i64` 相差 4294967296（= 2^32）。**

**这就是 T77 与 T55 的冲突点，而且是单向的：**

- **改 T77（默认改成 i64）会让上面第一行从 `-294967296` 变成 `4000000000`** —— 不是"回绕算错了"，是**这个程序不再发生回绕**，因为它的累加器不再是一个 32 位类型。
- **没有任何引擎会报错**，没有任何诊断会触发。**一个已发布、已被 `t56_*` 这一族钉住的语义（i32 运算回绕），会因为一个看起来无关的默认类型改动而静默失效一处。**

### 7.7.3 与 T55 裁定的关系

**T55 裁定 A 说的是**：静态可查的字面量越界 → Sema 拒绝；动态的 i32 运算 → 按 i32 回绕。

**T77 问的是**：一个没有声明类型的绑定，它的宽度从哪来。

**两者不矛盾，但 T77 会改变 T55 规则的适用面**：T55 的规则 2 说"i32 运算回绕"，而"这是不是一个 i32 运算"取决于操作数的类型——若默认变成 i64，那么所有 `let x = <字面量>` 的累加器都退出规则 2 的辖区。**规则没变，被它管辖的程序变了。**

**⇒ 结论：T77 不能当作一次孤立的"默认值调整"。** 它实际上是在改**多大一片程序被 T55 的回绕语义覆盖**，而那片程序目前没有任何用例在数。这也是为什么它需要单独一轮：**先要有办法数出"有多少程序依赖 `let x = 0` 是 i32"，才谈得上改。**

### 7.7.4 下一轮开工前必须先回答的三条

```
① 影响面怎么数：现有 tests/diff / examples / stdlib 里，有多少处 `let <名> = <整数字面量>`？
   其中多少处参与算术、多少处只做计数？（需要一个可复跑的枚举，不是估计）
② 判据成对：改 T77 必须同时有"应当仍然回绕"与"应当不再回绕"两条用例，
   否则改完之后分不清"语义变了"和"某处漏改"。
③ 与 T55 规则 1 的边界：`let x: i32 = 2147483647 + 1;` 现在是回绕（规则 2），
   若默认变 i64，`let x = 2147483647 + 1;`（无注解）会得到什么？必须写死。
```

**本轮已确认的一条事实供下一轮直接用**：`let big = 5000000000;` 已经是 i64（`alloca i64`），因为 `5000000000` 装不进 i32。**所以"默认类型"不是"所有字面量一个类型"，是"装得进 i32 就 i32，否则 i64"。T77 要动的是这条规则的一半，不是全部。**

---

### 8.1 本方案**不**覆盖（明确划界）

| 不做 | 理由 |
|---|---|
| **`char` 算术语义** | **T65 未裁**。`let c: char = 'a'; print(c + 1)` 三引擎给 `98`，`90_char_arith_current_answer_pinned` 钉的是**当前答案不是裁决**。本方案不碰 `char` 与 `i32` 的相容关系之外的任何 char 规则 |
| **`f32`/`f64` 的值域** | 浮点溢出是 IEEE 定义了的行为（`inf`），不是本条的同类问题 |
| **`i8/i16/u8/u16/u32/u64`** | 70–75 明确拒绝，**是设计不是缺陷**；不得因本条顺带放开 |
| **运行期宽度的语义** | 已由 `8d40c8d` 裁定并落地，**本条不改它** |
| **`abs_i32` 的契约（T52 第一层）** | T55 之后 `abs_i32(INT32_MIN)` 回绕成 `INT32_MIN`，**仍违约**；那是 T52 的事，**本条不碰 stdlib** |
| **常量折叠（`2147483647 + 1`）的静态检查** | **§3 规则 2 明令不做**，因为会与 `t56` 冲突 |
| **`Value` 携带宽度** | 若将来要做 B 或 C 才需要；A 不需要，且动全身 |
| **诊断文本的自动化断言** | `difftest` 比 stdout，不看 stderr 文本（`T55_HANDOFF.md:130` 已记）。措辞只能靠 `T59` 接住 |
| **T78 的完整修复** | **只做 `tc_compatible` 那一处（②）。** T78 作为独立缺陷登记，其**全部**验收（§4.4.4 六格）由 Lead 决定是否单独立项 |
| **T79（一元负号抬宽）** | **只登记，不修。** 要改 `compiler/codegen_ll.miko`，那是**后端，不在 frontend 写作用域**；且它会改变每个含负号程序的 IR，与 T55 的定点变化无法分离（§7.5.4 三条理由） |
| **`f64` 相关的窄化** | `f64 → f32`、`f64 → i32` 等**本轮不表态**；`tc_compatible` 收紧只针对 `i64 → i32`，其余方向维持现状（§4.8 逐条列出） |
| **`type-matrix` 其余判据缺陷** | 它在结构上「只能发现分歧、不能发现双方都错」（§4.4.3 第 2 条）。**这是独立于 T78 的门禁缺陷**，只补 `17` 一条规则，不改判据结构 |

### 8.2 三个真实风险

**风险 1（最高）：收紧 `tc_compatible` 会让 self 编译不过自己。**
`compiler/main_ll.miko:1456` 那条「两个数值永远相容」是**宽松的**，而宽松的规则**可能已经被依赖**。实测 `compiler/` 下 **7 处** `i32` 声明全是函数返回类型、返回字面量或同型 i32 调用（§7.2），**但这是一次抽样，不是全量证明**。**缓解**：S-b 必须先跑 `bootstrap.ps1` 三代定点 + 69 个用例，**在改动落地前就用一个「只加排斥、不加别的」的最小补丁试编译一次**。

**风险 2：self 的 `literal_range_error` 补到 4 个新写入点后，措辞会与 cpp 漂移。**
cpp 在 w3/w5/w7/w8 上说的是**类型错**（`argument 1 of function 'take' expects 'i32', got 'i64'`），**不是**值域错（`integer literal 2147483648 does not fit in 'i32'`）。**self 若在新写入点用值域措辞，同一份程序在两个引擎上会给出两种诊断。** **缓解**：**先对齐措辞再对齐行为** —— 新写入点优先复用 cpp 已有的**类型错**措辞（`tc_compatible` 收紧后自然产生），**只在 `let`/`return` 这两个 cpp 已经在用值域措辞的位置用值域措辞。**

**风险 3：这条裁定会关闭「越界即报错」这条路，而它可能是 Lead 想要的。**
**A 是一个语义裁定，不是一次修复。** 若 Lead 实际希望的是 B，那么本方案 §6.3 列出的 **11 条用例改写**是**前置条件**，且 `t56-verify.ps1` 的 5 个 IR 格需要重新设计。**本方案不能「先按 A 做，以后再改 B」** —— B 会让 11 条 `t56_*` 中的 **6 条**变红（§6.2），**那不是增量改动，是推翻。**

---

## 9. 工作量估计（按 Lead 的五步提交顺序）

| 步 | 内容 | 触及 | 估计 |
|---|---|---|---|
| **①** | `type.miko` `int_literal_digits` 跳过 `-` 后空白（保 `-a`/`-(…)` 仍返回 `""`） | `compiler/type.miko` | **1 h**（含 `98` 用例 + 三引擎读数 + `t56` 11 条复查） |
| **②** | `tc_compatible` 加窄化 + `type-matrix` 新增 `17_i64_to_i32_narrowing` | `main_ll.miko` + `tools/type-matrix.ps1` | **4 h**（含 T78 六格、`17` 改前红证明、定点） |
| **③** | 4 个值域写入点 + 负号按 cpp 形态处理（§1.4 的 (b)） | `compiler/main_ll.miko` | **4 h** |
| **④** | 规格文档（`README.md` §5.6 + `TYPE_RULES.md`） | 2 个文档 | **1.5 h** |
| **⑤** | 定点更新 + ledger 还原 + 五项验收 | — | **2 h** |
| | 用例：`97`、`98` 两条 `.reject` | `tests/diff/` | （并入 ①③ 的估时） |
| **合计** | **6 处代码改动 + 1 处判据扩充，3 个实现/判据文件 + 2 个文档 + 2 条新用例** | | **约 12.5 h（约 1.6 人日）** |

**比上一版多 2 h**，全部来自 ② 的 `type-matrix` 扩充（新增的规则必须**先证明它在当前产物上红**，这要单独跑一次改前读数）与 ⑤ 的五项验收。

**② 的 4 h 里约 2 h 不是写代码**：`tc_compatible` 是 self 所有类型相容判断的唯一出口，**改它等于改 self 的整个类型系统**，三代定点与 69 个正例必须真的跑。

### 9.1 每步的完成定义（Lead 要求「每步自身必须绿」）

| 步 | 绿的判据 |
|---|---|
| ① | `98` 三引擎一致 reject；`t56_*` 11 条逐字节不变；`difftest` 0 fail |
| ② | T78 六格（§4.4.4）全在期望上；`type-matrix` 17 条全 pass；`difftest` 0 fail |
| ③ | w3/w4/w5/w7/w8 全部 reject，措辞与 cpp 一致；`difftest` 0 fail |
| ④ | 无代码改动；文档与已落地行为逐条对照无误 |
| ⑤ | §7.3.5 五条全绿；`git status` 只含预期文件（**不含 `fixedpoint-ledger.json`**） |

---

## 10. 附录 A：本方案全部读数的出处

### A.1 产物身份（所有读数只对这一对产物成立）

```
cpp  : build-vs-llvm/Release/miko.exe   （commit da1e9fd53164，本 worktree 新构建）
self : dist/miko.exe  sha256[0:16]=2f1c255ff09bdf41  1030656 bytes
       由 tools/rebuild-stage0.ps1 从 bf4d976b19034344 源指纹重建
```

> **本 worktree 原本没有 `dist/miko.exe` 与任何构建目录** —— 两者的构建过程都在本方案内完成，命令见 A.3。**任何复核都必须先重建，否则读数属于别的产物。**

### A.2 门禁基线（改前，本产物）

```
difftest: 119 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (121 cases)
difftest: identity: cpp=miko.exe @da1e9fd53164-dirty (HEAD da1e9fd53164, current) . self=miko.exe@2f1c255ff09b . ir=clang 22.1.8
bootstrap: IR fixed point holds: gen1 == gen2 == gen3 == 4022334146993df5   (exit 0)
```

### A.3 复现命令

```powershell
$env:TMP="$PWD\out\tmp"; $env:TEMP=$env:TMP

# 1. C++ 前端（门禁要求 build-vs-llvm 布局）
cmake -S . -B build-vs-llvm -G "Visual Studio 18 2026" -A x64 `
      -DCMAKE_BUILD_TYPE=Release `
      -DLLVM_DIR="C:\Users\Administrator\env\llvm\lib\cmake\llvm" -DMIKO_ENABLE_LLVM=ON
cmake --build build-vs-llvm --config Release --target miko

# 2. self 产物（rebuild-stage0 默认只找 build-vs-llvm/Release/miko，故第 1 步必须先做）
pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot . `
     -HostCompiler build-vs-llvm/Release/miko.exe

# 3. 门禁与定点（必须套 run-in-vs-env，否则 stdio.h 找不到）
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/difftest.ps1  -RepoRoot .
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/t56-verify.ps1 -RepoRoot .
pwsh -NoProfile -File tools/run-in-vs-env.ps1 -Target tools/bootstrap.ps1  -RepoRoot .
```

### A.4 探针脚本（`out/probe/`，未入库）

| 脚本 | 产出 |
|---|---|
| `matrix.ps1` | §1.2 的八写入点 × 三引擎表 |
| `narrow.ps1` | §1.2 末的窄化表（`tc_compatible` 过宽的直接证据） |
| `sites.ps1` / `sites-self.ps1` / `sites-cpp.ps1` | 单引擎分列读数 |
| `static-boundary.ps1` | §3 规则 2 的边界（`2147483647 + 1` × 三引擎） |
| `digits.ps1` / `digits-direct.ps1` | §1.3 的端到端表 + 直接调用 `int_literal_digits` / `literal_range_error` 的证据 |
| `case97.ps1` | §5.1 用例两支的三引擎读数 |

> **`digits-direct.ps1` 会在 `compiler/` 下临时写一个探针文件再删掉**（为了解析相对 `import "type.miko"`）。**复核时若中断，请确认 `compiler/_probe_digits.miko` 已被清理** —— 它若残留会被算进源指纹。
>
> **另注**：跑 `tools/bootstrap.ps1` 会重写 `tools/fixedpoint-ledger.json` 的 `stage0Identity`（`builtFrom` / `builtAt` / `sha256` / `irBytes`）。**本次任务只写文档，所以该文件已用 `git checkout --` 还原。** 复核者若跑定点，请预期这条 tracked 文件变脏，并在交回前同样还原。

### A.5 一条读数的可信度说明

**`w6_struct_assign`（`p.a = 2147483648`）在三引擎上都被拒，但拒的理由是解析错误**（`expected ';' after expression, got Equal`），不是值域错误 —— **这条形状今天不可测**。所以 §1.2 的表里我把它列入 w5（字面量初始化）而不是单列，**并且没有把「结构体字段赋值」算作已验证的写入点**。**一个因为别的原因红的用例，绿了以后不能说明任何事。**
