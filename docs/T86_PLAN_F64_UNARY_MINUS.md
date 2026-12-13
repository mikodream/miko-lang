# T86 方案：self 的 f64 一元负号发出非法 IR（零代码）

**状态**：方案，未实现。**本文件不含任何代码改动。**
**基线**：HEAD `08ffbf2`（T77 已并入）。所有读数为本轮实测，探针在 `out/t86/`。

---

## 0. 结论摘要

**`parse_unary` 对 `f64` 走进了整数兜底路径，发出 `sub i64 0, %double`。**

**T80 没有顺带修好它，因为 T80 加的是两个「精确匹配」分支，`f64` 从这两个分支的缝里掉了下去。** 这不是 T80 有缺口——**T80 的修复是对的，只是它的覆盖面本来就是"整数"**。

**但本轮发现一件 Lead 判据里需要更正的事**：`fsub double 0.0, %x` **不能**替代 `fneg double` —— 两者在 `-0.0` 上给出不同的符号，而 `-0.0` 在 miko 里**完全可观察**。见 §4。

---

## 0.1 **这是一类问题，不是一个**（Lead 要求写在显眼位置）

`parse_unary` 的结构是 **两个精确匹配分支 + 一个非精确兜底**：

```miko
if operand.ty == "i32"  { ... }     // 精确
if operand.ty == "char" { ... }     // 精确
// 兜底：不信 ty，一律当整数
coerce_i64(...) → sub i64 0, ...
```

**兜底不信 `ty`，它假设"剩下的都是整数"。** 于是**每一个不匹配上面两个分支的类型，都会静默走整数路径**：

| 类型 | self 侧今天 | 落进兜底的结果（**实测**） |
|---|---|---|
| `i64` | 正确 | 正确（本来就是整数） |
| **`f64`** | **本缺陷** | `%t2 = sub i64 0, %t1`，`%t1` 是 `double`；clang 报 `defined with type 'double' but expected 'i64'` |
| **`f32`** | **同一个缺陷，且今天就能复现** | `%t2 = sub i64 0, %t1`，`%t1` 是 `float`；clang 报 `defined with type 'float' but expected 'i64'` |
| `byte` | **self 拒绝**（`unknown type 'byte'`） | 不可达 —— **但若将来启用，同样会落进兜底** |

**⇒ 这不是"f64 有一个 bug"，是"兜底分支的类型假设是错的"。** 而且 **`f32` 不是假设，是今天就能复现的第二个实例** —— 实测：

```
let x: f32 = 1.5; let y: f32 = -x;
self IR:  %t1 = load float, ptr %t0
          %t2 = sub i64 0, %t1          ← 与 f64 完全同形
clang :   '%t1' defined with type 'float' but expected 'i64'
```

**一个必须同时记下的事实**：`f32` 在三个引擎上的状态**并不一致** ——

| 引擎 | `let x: f32 = 1.5;` |
|---|---|
| interp | **REJECT** `cannot initialize variable 'x' of type 'f32' with 'f64'` |
| self | **接受，然后发出非法 IR** |

**⇒ `f32` 是比 `f64` 更乱的格子：三个引擎三种态度（cpp 未测），而 self 是"接受却编不出可执行文件"。** 这不在 T86 的范围里（T86 的判据是 f64），**但它是"兜底是一类问题"这条论断最硬的证据** —— 同一个结构漏洞在两个类型上产生了两个不同形态的症状。

**本轮的修法只补 `f64` 一个分支**（§5.1），**兜底改动单独立项**（§5.3）。**立项条件（Lead 定）：必须枚举「所有可能落进兜底的类型」，不是只列 `f64`/`f32`。**

**那个枚举的正确起点是读码，不是猜**：从 `ir_type_for`（`:397-460`）反推 —— 凡是在那里有映射、但 `parse_unary` 里没有分支的 `ty`，都是候选。实测 `ir_type_for` 认识而 `parse_unary` 不认识的至少有：

```
f64  -> double      （本缺陷）
f32  -> float       （本缺陷，今天可复现）
```

**而 `is_float_ty`（`:2133-2135`）只认 `f64`** —— `f32` 不在其中。**这意味着即使给 `parse_unary` 加了 f32 分支，下游的浮点判定仍会把它当非浮点。** `f32` 的完整修理是一个独立的、比 f64 大的任务。

---

## 1. Lead 的第一个问题：`parse_unary` 现在处理 f64 的路径是什么

**读码答案（`compiler/codegen_ll.miko:3178-3225`，T80 之后的形态）：**

```miko
if tok == "-" {
    let operand: TokResult = parse_unary(state, toks, tok_next(toks, pos));
    if operand.ty == "i32"  { ... sub i32 0, ...  return ty "i32" }   // ← T80 新增
    if operand.ty == "char" { ... sub i32 0, ...  return ty "char" }  // ← T80 新增
    let wide: TokResult = coerce_i64(operand.state, operand.value, operand.ty);  // ← 兜底，f64 走这里
    let t: NameResult = st_new_temp(wide.state);
    let s: GenState = st_emit(t.state, t.name + " = sub i64 0, " + wide.value);  // ← 无条件发 sub i64
    return TokResult { state: s, pos: operand.pos, value: t.name, ty: "i64" };
}
```

**而 `coerce_i64`（`:1999-2025`）对 `f64` 做什么？**

```miko
fn coerce_i64(state: GenState, value: string, ty: string): TokResult {
    if ty == "i64" || ty == "" { ... }        // 原样
    if ty == "char" { ... zext i32 ... }      // 扩宽
    if ty == "i32"  { ... sext i32 ... }      // 扩宽
    if ty == "i1"   { ... zext i1 ... }       // 扩宽
    return TokResult { state: state, pos: 0, value: value, ty: ty };   // ← f64 走这里：原样返回，tag 仍是 "f64"
}
```

**⇒ f64 走兜底：`coerce_i64` 把 `<double 值>` 原样返回（`value` 不变、`ty` 仍是 `"f64"`），然后 `parse_unary` 无视 `ty`，直接发 `sub i64 0, <double 值>`。**

**实测 IR（`let x: f64 = 1.5; let y: f64 = -x;`）：**

```llvm
%t0 = alloca double
store double 1.5, ptr %t0
%t1 = load double, ptr %t0
%t2 = sub i64 0, %t1, !dbg !6              ← 非法：%t1 是 double
%t4 = sitofp i64 %t2 to double, !dbg !7    ← 还把结果当 i64 再转回 double
```

**clang 的判决（实测）：**

```
math.ll:217:23: error: '%t51' defined with type 'double' but expected 'i64'
```

**⇒ 注意第二行 `sitofp`**：缺陷不只是"发了一个非法指令"，而是**一条完整的错类型往返** —— 先把 double 当 i64 取负，再把 i64 转回 double。

**但 `sitofp` 不需要单独修**（我一度以为要，实测读码后更正）：

`parse_unary` 返回 `ty: "i64"`，于是存储层（`coerce_value` 的 `:2051-2058`）认为"要往 f64 槽位存一个 i64"，于是发 `sitofp i64 ... to double`。**一旦 `parse_unary` 对 f64 返回 `ty: "f64"`，`:2052-2053` 的"浮点到浮点"分支就会命中并原样返回，`sitofp` 自动消失。**

**⇒ `sitofp` 是 `ty: "i64"` 的后果，不是独立缺陷。** 修好 `ty` 它就没了 —— **这正是"根因是类型标签"的又一处证据**（与 T80 同形）。

**不过判据仍应包含 `sitofp` 的断言**（§5.2 第三条）：**它不修自动消失，但它消失与否是"ty 真的改对了"的独立证人** —— 若某次改动只把 `sub i64` 换成 `fneg double` 而忘了改返回的 `ty`，`fneg double` 的产物会被 `sitofp i64` 当整数用，**那是一条新的非法 IR，且 clang 会报在另一处**。

---

## 2. Lead 的关键问题：T80 为什么没顺带修好 f64

**答案：因为 T80 加的是两个「精确匹配」分支，而 `f64` 不是这两个中的任何一个。**

Lead 给了两个可能：
- **(a) T80 只改了 i32/i64 分支，f64 走另一条 ⇒ 同一处遗漏了两类类型；**
- **(b) T80 改了却没生效 ⇒ T80 的修复有缺口。**

**实测答案是 (a) 的变体，而且比 (a) 更精确：**

**T80 并没有"遗漏 f64"** —— T80 的任务范围就是 **i32 的宽度**（T80 的判据全部是 i32）。它加了 `i32` 分支（修 i32 回绕）与 `char` 分支（防止 char 掉进 i32 分支，T65 未裁）。**这两个分支各自精确匹配一个 ty 字符串，`f64` 两个都不匹配，于是落进原有的 i64 兜底。**

**⇒ 这是"两个精确分支 + 一个非精确兜底"这个结构的必然结果，不是 T80 写错了。**

**但它揭示了一件比"漏一个类型"更重要的事**：**兜底分支的存在让任何新类型都默认走整数路径**。`f64` 只是第一个撞上的；`f32` 若将来启用，会一模一样。**修 f64 的方式不该只是再加一个 `if`，而应让兜底不再假设"剩下的都是整数"。** 这一点写进 §5 的改动方案。

**⇒ 对 Lead 的判断：不需要先修 T80。T80 是对的，判据全部成立（本轮已复测，见 §6 反向约束）。**

---

## 3. 影响面：八个形态实测

**Lead 要求至少覆盖四种形态。实测做了八个（`out/t86/survey.ps1`）：**

| 形态 | interp | self（改前） | self IR |
|---|---|---|---|
| `let y: f64 = -x;`（变量） | `-1.5` | **no-exe** | `sub i64` |
| `let y: f64 = -1.5;`（字面量带负号） | `-1.5` | **no-exe** | `sub i64` |
| `let y: f64 = -(x + 1.0);`（表达式） | `-2.5` | **no-exe** | `fadd double` ; `sub i64` |
| `let y: f64 = -x * 2.0;`（与算术组合） | `-3` | **no-exe** | `sub i64` ; `fmul double` |
| `let y: f64 = -(-x);`（双重） | `1.5` | **no-exe** | `sub i64` ; `sub i64` |
| `let x = 1.5; let y = -x;`（无注解） | `-1.5` | **no-exe** | `sub i64` |
| `let x: f64 = 0.0; let y = -x;`（负零） | `-0` | **no-exe** | `sub i64` |
| `let y: f64 = -x + 2.5;`（负号在左） | `1` | **no-exe** | `sub i64` ; `fadd double` |

**⇒ 八个形态全部失败，且失败方式相同（`sub i64` 带 double 操作数）。**

**这说明 f64 的负号只有一条路，不是"某些形态走对了"。** 与 T80 的情况不同 —— T80 那次 14 个形状里有 11 个是对的，只有边界情形暴露缺陷；**这次是全部错**，因为 `f64` 从来不匹配任何分支。

**整数控制组（必须不动）：**

| 形态 | interp | self | IR |
|---|---|---|---|
| `let a: i32 = 5; let b: i32 = -a;` | `-5` | `-5` | `sub i32` ✅ |
| `let a: i64 = 5; print(-a);` | `-5` | `-5` | `sub i64` ✅ |
| `let a: i32 = -2147483648; print(a + -1);` | `2147483647` | `2147483647` | `sub i64` + `sub i32` + `add i32` ✅ |

---

## 4. **对 Lead 判据 2 的一处更正：`fsub double 0.0, %x` 不等于 `fneg double`**

Lead 的判据 2 写的是：

> self 产物必须是 `fneg double`（或 `sub double 0.0, %x`），不许出现 `sub i64` 带 double 操作数

**括号里的替代写法不成立。实测（手写 LLVM IR，clang 编译运行）：**

```
对 +0.0 取负：   fneg double  →  -0
                 fsub double 0.0, 0.0  →  +0
```

**两者在 `-0.0` 上给出相反结果。** 原因是指令语义不同：`fneg` 翻转符号位；`fsub 0.0, x` 是一次减法，而 `0.0 - 0.0 = +0.0`（IEEE 754 规定同号相减得正零）。

**而 `-0.0` 在 miko 里完全可观察**（实测三引擎一致）：

```miko
let a: f64 = 0.0;
let b: f64 = -a;
print(b);          // -0
print(b == a);     // true   （IEEE：-0.0 == 0.0）
print(1.0 / b);    // -inf    ← 这一行把符号暴露出来
```

**⇒ 若用 `fsub double 0.0, x` 实现，`1.0 / -0.0` 会给出 `+inf` 而不是 `-inf`，而 interp 与 cpp 给 `-inf`。这是一个三引擎不一致，且能被用户程序看见。**

**所以判据 2 应改为：**

> self 产物必须是 **`fneg double`**，**不许**出现 `sub i64` 带 double 操作数，**也不许**用 `fsub double 0.0, %x` 代替（它在 `-0.0` 上给出不同符号）。

**这一条是本轮实测出来的，不是推测。**

**cpp 的参考实现用的正是 `fneg`**（`src/codegen/NativeCompiler.cpp:1626`）：

```cpp
return {builder_.CreateFNeg(operand.value), operand.type};
```

注意它同时**保留了 `operand.type`** —— 与 T80 的形态一致。

---

## 5. 改动方案

### 5.1 核心：给 `f64` 一个精确分支，并让兜底不再假设整数

**位置**：`compiler/codegen_ll.miko` 的 `parse_unary`，在现有的 `i32` / `char` 分支旁加 `f64` 分支。

```miko
if operand.ty == "f64" {
    let t: NameResult = st_new_temp(operand.state);
    let s: GenState = st_emit(t.state, t.name + " = fneg double " + operand.value);
    return TokResult { state: s, pos: operand.pos, value: t.name, ty: "f64" };
}
```

**为什么用 `fneg` 而不是 `fsub`**：§4 的 `-0.0` 实测。且与 cpp 的 `CreateFNeg` 对齐。

**但只加这一个分支不够** —— 兜底仍然是"剩下的都当整数"。**建议同时改兜底的语义**：

```miko
// 兜底不再是"剩下的都是整数"，而是"不认识就不猜"
return TokResult { state: operand.state, pos: operand.pos, value: operand.value, ty: operand.ty };
```

**理由**：让一个不认识的类型**保持原样并通过**，比**把它当整数发一条指令**更安全 —— 前者会在下游的 `ir_type_for` 或 clang 处被拦住并报出真实类型，后者会产生一条**看起来合法、实际类型错**的指令（正是本缺陷的形态）。

**但这条有风险**，见 §5.3：它可能让某些今天是"静默错"的形态变成"另一种静默错"。**建议本轮只加 f64 分支，兜底改动单独立项。**

### 5.2 判据 2 要求的 IR 断言

不只看"有没有 `fneg`"，要**同时**验：

```
must  match:  = fneg double
must NOT match:  sub i64 0, %.*double      （无法直接匹配类型，改为下面两条）
must NOT match:  在含 double 的 load 之后 3 行内出现  sub i64 0,
must NOT match:  = sitofp i64 .* to double   （§1 那条错类型往返的第二半）
```

**第三条 `sitofp i64 ... to double` 是本轮读码后加上的**：它不是独立缺陷（§1 已说明，改了 `ty` 它自动消失），**但它是"ty 真的改对了"的独立证人**。若某次改动只把 `sub i64` 换成 `fneg double` 却忘了改返回的 `ty: "i64"`，`fneg` 的产物会被 `sitofp i64` 当整数用 —— **那是另一条非法 IR，且 clang 会报在另一处，与原来的报错不是同一行**。有这条断言，那种半吊子改动会在 IR 层就被抓住，不必等 clang。

### 5.3 一个必须写下的风险

**兜底改动（§5.1 第二段）会让"不认识的类型"从"发错指令"变成"原样透传"。** 后者更好，**但它把错误推到了下游**：`ir_type_for` 可能会给一个它不认识的 ty 发出错误的 LLVM 类型，而 clang 的报错会比现在更难归因。

**⇒ 本轮建议：只加 `f64` 分支（最小改动），兜底改动作为独立提案。** 理由与 T80 的 `char` 分支相同：**先让已知的形态正确，不顺手改结构。**

### 5.4 涉及的文件

| 文件 | 改动 | 说明 |
|---|---|---|
| **`compiler/codegen_ll.miko`** | `parse_unary` 加 `f64` 分支（1 处，约 6 行 + 注释） | 本轮唯一代码改动 |
| `tests/diff/105_f64_unary_minus.miko` + `.expected` | 新增 | 见 §6 |

**不碰**：`src/codegen/NativeCompiler.cpp`（cpp 已正确）、`compiler/main_ll.miko`（类型层无缺陷）、`runtime/`、`stdlib/`。

---

## 6. 用例设计

### 6.1 `tests/diff/105_f64_unary_minus.miko`

**按 Lead 指定，`[backends=interp,cpp-llvm]`**（self 现在坏，排除）：

```
[backends=interp,cpp-llvm]
-1.5
```

**为什么这样做是对的**（Lead 的理由，我确认）：**cpp 与 interp 是好的那一半，给它们值断言；self 现在坏，所以排除。而 `UNEXPECTED-PASS` 会保护——self 修好后如果通过，会报 UNEXPECTED-PASS，逼人更新声明。**

**这正是把"已知坏"写成声明的正确方式：不是静默跳过，是显式排除，且修好时仪器会喊。**

### 6.2 但要**多一条**覆盖 `-0.0` 的用例

**§4 的实测说明 `-0.0` 是 `fneg` 与 `fsub` 的唯一分歧点。** 若没有这条用例，**用 `fsub` 实现（错误实现）会通过 105**，因为 `-1.5` 两种写法都对。

**建议 `tests/diff/106_f64_negative_zero.miko`**：

```miko
fn main() {
    let a: f64 = 0.0;
    let b: f64 = -a;
    print(b);            // -0
    print(1.0 / b);      // -inf
}
```

**这是唯一能把 `fneg` 与 `fsub` 分开的用例**，且它的期望值三引擎今天已一致（interp 与 cpp 都是 `-0` / `-inf`，实测）。

**但六条判据里 Lead 只要求一条 105。** 我建议加 106，理由写在上面：**没有它，判据 2 的"必须是 fneg"无法被用例执行，只能靠人读 IR。** 而本项目已经有过"措辞与位置 diff test 看不见"的教训（T55_HANDOFF §6.1）。

### 6.3 修好之后

**把 105 的 `backends=` 改成三引擎，或删掉那一行。** 106 从一开始就该是三引擎。

---

## 7. 反向约束

```
R1  T80 的 i32 一元负号：let a: i32 = 5; let b: i32 = -a;   →  -5，IR sub i32
R2  T80 的边界：let a: i32 = -2147483648; print(a + -1);    →  2147483647
R3  i64 一元负号：let a: i64 = 5; print(-a);                →  -5，IR sub i64（不变）
R4  char：-1 在 char 上下文仍不受影响（T65 未裁）
R5  t56_* 11 条 + t56-verify 5 个 IR 格全绿
R6  t80_* 全部判据仍绿
```

**R1/R2 尤其重要**：f64 分支加在 `i32` 分支**之后**，若顺序写错（例如用 `!= "i32"` 之类的宽松条件），会把 i32 抢走。**实测会验。**

---

## 8. 判据 4：`math.miko` 在 gate 上的状态

**当前（实测）**：self 编 `stdlib/core/math.miko` 产出非法 IR，clang 报：

```
math.ll:217:23: error: '%t51' defined with type 'double' but expected 'i64'
```

**与 Lead 给的 gate 报错一字不差。**

**根因位置**：`stdlib/core/math.miko:70` 的 `abs_f64`：

```miko
pub fn abs_f64(value: f64): f64 {
    return -value;      // ← 这一行
}
```

（另外 `:22` `abs_i32` 与 `:53` `abs_i64` 的 `return -value;` 走整数路径，今天是对的。）

**修复后预期**：`math.miko` 的 self 编译从 `self-codegen` 变成 **`success`**（或更远，取决于 gate 后面是否还有别的问题）。**若仍是 `self-codegen` 但错误变了，说明还有第二处 —— 那时要停下来报告，不要在同一轮里连修两个缺陷。**

**注意**：我**没有** `tools/self-stdlib-gate.ps1`（本 worktree 落后主树 8 个提交，该脚本不在）。**判据 4 的最终读数需要在同步后的 worktree 上取。** 这一点请你确认。

---

## 9. 工作量

| 项 | 内容 | 估计 |
|---|---|---|
| 改动 | `parse_unary` 加 f64 分支 | **0.5 h** |
| IR 判据 | 三条断言（fneg / 无 sub i64 / 无 sitofp 往返） | **1 h** |
| 用例 | 105 + 106（含 `-0.0`） | **0.5 h** |
| 反向约束 | R1–R6 逐条 | **1 h** |
| 定点 | `codegen_ll.miko` 变了必然移动；三代 | **1 h** |
| gate | `math.miko` 状态变化 | **0.5 h** |
| **合计** | **1 处代码改动 + 2 条用例** | **约 4.5 h** |

---

## 10. 需要 Lead 确认的三点

1. **判据 2 的更正**：`fsub double 0.0, %x` 不成立（§4 实测）。接受只用 `fneg` 吗？
2. **是否加 106**（`-0.0` 用例）：它是唯一能执行"必须是 fneg"的用例；没有它，那条判据只能靠人读 IR。
3. **`tools/self-stdlib-gate.ps1` 不在本 worktree**：判据 4 需要它。要我先同步，还是判据 4 留到同步后？
