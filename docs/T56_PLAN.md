# T56 方案 —— 字面量参与时 i32 运算退出 32 位路径

状态：**方案评审**（零代码改动，探针产物全部落 `out/t56/`）
作者：miko-frontend（前端席位）
日期：2026-12-07
基线：HEAD `b477bc6`，v0.5.0-89；两个产物均 0.5.0
读数基线（本轮实测）：difftest `104 pass / 4 known / 0 fail / 0 stale-ledger (108 用例)`、static15 16/16、type-matrix 16/16

---

## 0. 三条对派发信的更正（附实测）

### 0.1 【重要】C++ 前端**没有**同类缺陷 —— 只有 self 一个引擎偏离

派发信要求「若 C++ 侧也有同类缺陷，它就是与 self 同族的第二份实现」。**实测：C++ 侧已经是对的，与 interp 完全一致。**

| 探针 | 源码 | interp | cpp | self |
|---|---|---|---|---|
| p1 | `let a: i32 = 2147483647; print(a + 1);` | `-2147483648` | `-2147483648` | **`2147483648`** |
| p2 | `let a: i32 = 2000000000; if a + 2000000000 > 0` | `0` | `0` | **`1`** |
| p6 | `let a: i32 = 2147483647; let x: i64 = a + 1; print(x);` | `-2147483648` | `-2147483648` | **`2147483648`** |
| p7 | `print(2147483647 + 1);` | `-2147483648` | `-2147483648` | **`2147483648`** |
| q1 | `let y: i64 = 2147483647 + 1; print(y);` | `-2147483648` | `-2147483648` | **`2147483648`** |
| q4 | `let a: i32 = -2147483648; print(a / -1);` | `-2147483648` | `-2147483648` | **`2147483648`** |
| r5 | `let a: i32 = -2147483648; print(a - 1);` | `2147483647` | `2147483647` | **`-2147483649`** |

命令（三侧同构，完整脚本见 `out/t56/probe.ps1`）：

```
pwsh -NoProfile -File out/t56/probe.ps1 -Filter 'p*.miko'
pwsh -NoProfile -File out/t56/probe.ps1 -Filter 'q*.miko'
pwsh -NoProfile -File out/t56/probe.ps1 -Filter 'r*.miko'
```

真实输出：

```
  p1_add_wrap        interp=[-2147483648]  cpp=[-2147483648]  self=[2147483648]
  p2_overflow_cmp    interp=[0]            cpp=[0]            self=[1]
  p6_i64_context     interp=[-2147483648]  cpp=[-2147483648]  self=[2147483648]
  p7_lit_lit         interp=[-2147483648]  cpp=[-2147483648]  self=[2147483648]
  q1_i64_slot        interp=[5 -2147483648] cpp=[5 -2147483648] self=[5 2147483648]
  q4_div_min_1       interp=[-2147483648 0] cpp=[-2147483648 0] self=[2147483648 0]
  r5_lit_minus       interp=[2147483647]   cpp=[2147483647]   self=[-2147483649]
```

**⇒ 「三引擎之一偏离」而不是「两份实现同族缺陷」。** 这改变了任务形状：不需要改 C++，也不需要为 C++ 新增用例；T56 的全部工作量在 self 前端 + self codegen，判据是「self 对齐 interp/cpp」。

### 0.2 根因在**两层**，派发信只点了第一层；改第一层不会改变任何 IR

派发信说根因是 `compiler/main_ll.miko` 的 `tc_atom_type`。**那是一条规则的两份拷贝之一，而且不是生效的那份。**

```
main_ll.miko:1723           tc_atom_type 的整数字面量分支   → return "i64"     （sema 视图）
codegen_ll.miko:2984        parse_primary 的整数字面量分支  → ty: "i64"        （lowering 视图，实际决定宽度）
```

`codegen_ll.miko` 是**独立模块**，有自己的 `tokenize_flat`/`parse_primary`，**不读取** `main_ll` 的类型表。宽度只由 lowering 视图决定：

```
codegen_ll.miko:2191  fn int_arith_32bit(op, left_ty, right_ty)  → 要求 left_ty == "i32" && right_ty == "i32"
codegen_ll.miko:2318  div32 判定                                   → 同样要求两侧 == "i32"
codegen_ll.miko:2250  比较 `left.ty == right.ty && (...) `          → 类型不同即落到 coerce_i64 → icmp i64
```

**所以：只改 `tc_atom_type` ⇒ 发出的 IR 一个字节都不变。** 这是必须在方案里写死的，否则实现者会改错地方并得到一个「改了没效果」的结论。

### 0.3 `a < 5` **没有可观测值差** —— 它只能是 IR 判据

派发信说「`a < 5` 与 `a < b` 语法等价却给出不同结果」。**在 stdout 上这件事不成立**：

| 探针 | interp | cpp | self |
|---|---|---|---|
| p4 `let a: i32 = 2147483647; if a < 5` | `0` | `0` | `0` |

三个引擎给同一个值（有符号比较下把 i32 拓宽到 i64 不改变大小关系）。**一个 `a < 5` 的 stdout 用例会永远绿，是假用例。**

比较宽度的值差只在**比较里嵌套了溢出子表达式**时才出现 —— 那就是 p2：

```
interp=[0]  cpp=[0]  self=[1]
```

**⇒ 比较族需要一个 p2 形态的值用例（真红）+ 一个纯比较的 IR 判据（宽度）。** 两者缺一不可，且用途不同。

同理 **`a / 5`、`a % 5` 也没有值差**（p3 `7/2`、`q6 a%5` 三侧全同）。它们的唯一见证是 IR。

---

## A. 根因（三处，逐条附命令 + 真实输出）

### A.1 interp —— 正确，宽度由 sema 的表达式定型驱动

`src/runtime/Interpreter.cpp` 整数二元运算处：

```cpp
const bool toI32 = (resultType == "i32");
auto wrap = [toI32](long long value) -> long long {
    if (!toI32) { return value; }
    return static_cast<long long>(static_cast<std::int32_t>(static_cast<std::uint32_t>(value)));
};
```

`resultType` 来自 sema。sema 按**值**给字面量定型（`src/sema/Sema.cpp:447-459`，注释原文「a literal is typed by its VALUE, not by a fixed default」）：

```cpp
const long long value = parseIntegerLiteral(integer->value());
return (value >= -2147483648LL && value <= 2147483647LL) ? Type(TypeKind::I32) : Type(TypeKind::I64);
```

⇒ `a + 1`：`commonType(i32, i32) = i32` ⇒ `toI32 = true` ⇒ 回绕。**正确。**

### A.2 cpp —— 正确，与 interp 共享同一个 sema 规则

```
$ build-vs-llvm/Release/miko.exe out/t56/p1_add_wrap.miko --compile --emit-ir -o out/t56/work/p1_add_wrap.cpp.ll
$ grep 'add i32' out/t56/work/p1_add_wrap.cpp.ll
%0 = add i32 %a1, 1
```

p2 / p6 / f_div / f_cmp / f_mul 的 cpp IR（真实输出）：

```
[p2] %0 = add i32 %a1, 2000000000
     %1 = icmp sgt i32 %0, 0
[p6] %0 = add i32 %a1, 1
     %1 = sext i32 %0 to i64
[f_div] %0 = sdiv i32 %a1, 5      （含 div.overflow/div.normal/div.result CFG）
[f_cmp] %0 = icmp slt i32 %a1, 5
[f_mul] %0 = mul i32 %a1, 65536
```

**p6 的两条指令就是裁决 2 的答案**：`add i32` 然后 `sext i32 to i64` —— 先在操作数宽度上算，再在存储处扩展。

### A.3 self —— 两层都错，且第二层才是生效的那层

**第一层（sema 视图，`compiler/main_ll.miko:1723`）**

```
      if ch == '-' || tc_is_digit(ch) {
          ...
          if is_float { return "f64"; }
          return "i64";          ← 每个整数字面量都标 i64，与值无关
      }
```

**第二层（lowering 视图，`compiler/codegen_ll.miko:2984`）**

```
    if first >= '0' && first <= '9' {
        if is_float_literal(tok) { ... }
        return TokResult { state: state, pos: tok_next(toks, pos), value: number_to_text(text_to_number(tok)), ty: "i64" };
    }                                                                                          ↑ 生效的那份
```

**后果 —— self 今日 IR（真实输出，`out/t56/ir/*.self.ll`）**

```
[f_add]  %t1 = trunc i64 2147483647 to i32        ← 字面量先当 i64 常量再截断
         %t3 = sext i32 %t2 to i64
         %t4 = add i64 %t3, 1                     ← 64 位加，不回绕
[f_div]  %t7  = sdiv i64 %t3, 5                   ← 不进 S5b CFG
         %t15 = srem i64 %t11, 5
[f_cmp]  %t4 = icmp slt i64 %t3, 5                ← 64 位比较
[f_mul]  %t4 = mul i64 %t3, 65536
[f_char] %t3 = add i64 %t2, 1                     ← char 族：见 §4.4，不得动
```

### A.4 为什么这是**缺陷**而不是「另一种合法语义」

派发信要求「给出实测证据证明它产生可观测的值差」。**7 条，见 §0.1 表。** 其中最能说明问题的是 r5：

```
let a: i32 = -2147483648;
print(a - 1);        interp/cpp: 2147483647      self: -2147483649
```

`-2147483649` **不是 i32 能表示的值**。一个声明为 `i32` 的表达式在 self 上产出了一个 i32 装不下的数，然后被 `print` 按 i64 打印出来。T55 已确立「i32 每次运算后回绕」，self 在这条路径上没有回绕。

---

## B. 五条裁决（逐条给答案与依据）

### 裁决 1：字面量类型如何确定 —— **self 必须照 sema 的同一规则：按值，装得下 i32 则 i32，否则 i64**

**理由（不是「为了对称」，是三条实测）：**

1. interp 与 cpp **已经在用这条规则**，且两者是同一份实现（`src/sema/Sema.cpp:447-459`）。self 用另一条规则 ⇒ 同一份程序在三个引擎上给出不同值（§0.1）。
2. self **已经拥有这条规则的机器**：`compiler/type.miko:145 literal_range_error` 已能判定「某字面量装不装得下某类型」，内部有 `int_literal_digits`（:52）、`magnitude_exceeds`（:93）、`magnitude_limit`（:113）。**不需要新写数值解析，只需要暴露一个定型函数。**
3. 「另立规则」能成立的唯一情形是 self 有一个比 i32/i64 更精确的字面量模型（如任意精度 + 延迟定型）。**它没有** —— 它今天把字面量硬标 i64，这是信息**丢失**，不是更精确。

**落地形状（对应派发信写权限里的 `compiler/type.miko`）：**

```
compiler/type.miko 新增
    pub fn literal_type(text: string): string
        // 按值定型：i32 范围内 → type_i32()，否则 → type_i64()
        // 复用 int_literal_digits / magnitude_exceeds / magnitude_limit
        // 非整数字面量（含 '.'、含非数字）→ ""（交给调用方按原逻辑处理）

compiler/main_ll.miko:1723   tc_atom_type  → 改为调用 types.literal_type(...)
compiler/codegen_ll.miko:2984 parse_primary → 改为调用 types.literal_type(...)
```

**一条规则、一份实现、两处调用。** 这正好消除「同一规则两份拷贝可以漂移」这个隐患 —— 它今天已经在漂移了（两份都是 i64，所以看不出来；改了其中一份才会现形）。

### 裁决 2：`a + 1` 的结果类型由谁决定 —— **由操作数在各自宽度上算，再在存储处扩展**

**依据：cpp 与 interp 的实际行为，二者一致。**

```
cpp  p6: add i32 %a1, 1 ;  sext i32 %0 to i64      ← i32 算，扩到 i64 存
interp p6: -2147483648                             ← i32 回绕后才扩展
```

「全程 i64」这一选项会给出 `2147483648` —— **cpp 与 interp 都不这么做**。所以不是二选一，是只有一个选项与已实现的两个引擎一致。

推论（必须写进用例）：`let x: i64 = a + 1`（a 为 i32、a = INT_MAX）**必须等于 `-2147483648`**。

### 裁决 3【核心】：字面量参与运算时在哪个宽度进行 —— **i32（先回绕），当字面量的值装得下 i32 且另一侧是 i32**

这是裁决 1 的直接推论，不需要独立规则：字面量按值定型为 i32 后，两侧都是 i32，宽度判定（`int_arith_32bit` / `div32` / 比较的 `left.ty == right.ty`）自然成立。

**边界必须写清（实测，三侧一致，属「必须不变」）：**

```
r1  let a: i32 = 2147483647; print(a + 5000000000);      三侧 7147483647      ← 字面量装不下 i32 ⇒ 是 i64 ⇒ 混合宽度 ⇒ i64 运算
r2  let a: i32 = 2147483647; let b: i64 = 1; print(a + b); 三侧 2147483648   ← 两侧类型不同 ⇒ i64
```

⇒ 规则是「按值」，**不是「字面量一律 i32」**。这两条是防止实现者把规则写成「所有字面量都 i32」的守门用例。

### 裁决 4：`char` 参与 —— **显式排除，并用一对方向相反的 IR 判据守门**

**实测事实：cpp 的 `char + 1` 是 `add i32`，self 是 `add i64`。**

```
[f_char] cpp : %0 = add i32 %c1, 1
[f_char] self: %t3 = add i64 %t2, 1
```

这意味着：**如果 T56 把「字面量参与算术」一刀切成 i32，char 族会被顺带改变宽度 —— 那就等于替 T65 做了裁决。** 必须防止。

**守门方式（双向，可红可绿，见 §C.2）：**

```
f_add  的 After：Must \badd i32\b   MustNot \badd i64\b     ← 必须变成 32 位
f_char 的不变：  Must \badd i64\b   MustNot \badd i32\b     ← 必须仍是 64 位
```

**同一批、相反期望。** 任何「按用例名前缀批量套同一期望」的实现都会把其中一个判错（§C.3 演示 3）。

另外两条不动：`parse_primary:2967-2973` 的 char 分支（tag `char`）、`coerce_i64:1996` 的 char 用 `zext`。用例 90（`print(c + 1)` → 98）在 T56 前后必须一字不变。

### 裁决 5：一元取负是否纳入 —— **同意不纳入，且有一条技术理由比「控制范围」更强**

**实测：`parse_unary:3089-3094` 对 `-` 强制走 i64。**

```
    if tok == "-" {
        let operand: TokResult = parse_unary(...);
        let wide: TokResult = coerce_i64(operand.state, operand.value, operand.ty);   ← 强制拓宽
        let s: GenState = st_emit(t.state, t.name + " = sub i64 0, " + wide.value);
        return TokResult { state: s, pos: operand.pos, value: t.name, ty: "i64" };    ← 恒 i64
    }
```

**技术理由（这是关键）：排除一元负号 ⇒ S5b 的 CFG 分支不会被字面量新触及。**

S5b 里那个 `INT_MIN / -1` 分支今天只有「两侧都是 i32 **变量**」才进得去。若把一元负号也纳入，`a / -1`、`a % -1`、`a / -2147483648` 就会**第一次**从字面量侧进入那个 CFG —— 而那是 T55 七项语义里最危险的一格（LLVM `sdiv i32 INT_MIN, -1` 是 UB）。排除一元负号，T56 给 S5b 带来的新入口就只可能是**正整数除数**（1 … 2147483647），而正整数除数不可能是 `-1`、也不可能是 `INT_MIN` ——**`div.min` 分支对这种入口结构性不可达**。

**代价必须写明（这是本方案最不情愿的一处）：**

```
q4  let a: i32 = -2147483648; print(a / -1);   interp/cpp: -2147483648   self: 2147483648
```

T56 完成后 **q4 仍然是错的**，而且是**值可见**的错（不是纯宽度）。它必须：

- 进 T56 的**残留清单**（不是修好）；
- 进台账并在用例里用 `.expected` 或已知缺陷条目钉住**现状**，否则它会以「T56 没修干净」的形式被误报；
- **建议作为 T56b 的第一条**，不要无限期顺延 —— 值可见的残留比宽度残留更容易被用户碰到。

`r5`（`a - 1` 二元减、正字面量）**在范围内**，T56 会修。

---

## C. 红测试清单

### C.1 `tests/diff` 新增（命名只用 `[a-z0-9_]`，`-Filter` 是 `-like`，无 `[ ] * ?`）

**真红（今日 self 偏离，T56 后转绿）—— 5 条**

| 用例名 | 程序要点 | 今日 self | 目标 | 钉住什么 |
|---|---|---|---|---|
| `t56_literal_add_wraps` | `let a: i32 = 2147483647; print(a + 1);` | `2147483648` | `-2147483648` | 字面量参与加法回绕 |
| `t56_literal_sum_overflows_before_compare` | `let a: i32 = 2000000000; if a + 2000000000 > 0` | `1` | `0` | 溢出后才比较（比较族的**值**见证） |
| `t56_literal_sum_widened_to_i64_after_wrap` | `let a: i32 = 2147483647; let x: i64 = a + 1; print(x);` | `2147483648` | `-2147483648` | 裁决 2：先回绕再扩展 |
| `t56_literal_literal_wraps` | `print(2147483647 + 1);` | `2147483648` | `-2147483648` | 纯字面量对，无变量 |
| `t56_literal_sub_at_min_wraps` | `let a: i32 = -2147483648; print(a - 1);` | `-2147483649` | `2147483647` | r5：产出 i32 装不下的值 |

**必须不变（控制组）—— 6 条**（写在同一次提交里，防止「修过头」）

| 用例名 | 程序要点 | 三侧今日 | 钉住什么 |
|---|---|---|---|
| `t56_control_both_i32_unchanged` | `let a: i32 = 2147483647; let b: i32 = 1; print(a + b);` | `-2147483648` | T55 已钉住的形状不许动（= 64 的邻居） |
| `t56_control_i64_operand_unchanged` | `let a: i32 = 2147483647; let b: i64 = 1; print(a + b);` | `2147483648` | 混合宽度仍走 i64 |
| `t56_control_literal_beyond_i32` | `let a: i32 = 2147483647; print(a + 5000000000);` | `7147483647` | 字面量装不下 i32 ⇒ i64（防「一律 i32」误改） |
| `t56_control_i64_literal_unchanged` | `let x: i64 = 5000000000; print(x);` | `5000000000` | 与 91 同形，防范围检查收紧 |
| `t56_control_char_arith_unchanged` | `let c: char = 'a'; print(c + 1);` | `98` | 与 90 同形，T65 边界 |
| `t56_control_div_by_literal_value` | `let a: i32 = 7; print(a / 5); print(a % 5);` | `1` / `2` | 除/余的**值**不变（宽度由 IR 判据管） |

### C.2 为什么除法与纯比较**没有**值用例

实测（`out/t56/probe.ps1`）：

```
p3_div       interp=[3 1]  cpp=[3 1]  self=[3 1]      ← 值全同
q6_mod_lit   interp=[2]    cpp=[2]    self=[2]        ← 值全同
p4_cmp       interp=[0]    cpp=[0]    self=[0]        ← 值全同
```

**⇒ 除法与纯比较的宽度只能由 IR 判据见证。** 给它们写 stdout 用例会得到一个永远绿的假用例（T55 §C 的教训：88/89/93 就是为此放进 `tools/t55-ir/` 而不是 `tests/diff`）。

**除法在字面量侧唯一的值差是 `INT_MIN / -1`，而它需要一元负号 —— 已按裁决 5 排除。** 所以 T56 内除法只有 IR 判据。

### C.3 三条「假判据」演示（派发信要求：每个新判据都要能说清怎么让它红）

**演示 1 —— 宽度无关的正则必然恒绿**

```
今日 self 的 f_add IR：%t4 = add i64 %t3, 1
  \badd\b       匹配 = True    ← add i64 也满足 ⇒ 恒绿，测不到宽度
  \badd\s+i\d+  匹配 = True    ← 同上
  \badd i32\b   匹配 = False   ← 只有这条区分宽度
```

**演示 2 —— 只写 MustNot 会被「什么都不发」满足**

```
今日 self 含 add i64 = True（所以今天 MustNot 是红的）
但若某版本直接拒绝该程序（不发 .ll），"没有 add i64" 也为真 ⇒ 假绿
⇒ 判据必须同时要求 Must，且"没发出 IR"必须计红，不得计跳过
```

**演示 3 —— 按用例名前缀批量套期望会把方向相反的用例判错**

```
f_add  今日 Must(\badd i32\b) = False   ← 需要变
f_char 今日 Must(\badd i64\b) = True    ← 需要保持
两条同属「字面量参与算术」，期望相反。任何前缀批量规则必错其一。
```

---

## D. IR 判据（`tools/t56-ir/`，双向断言）

### D.1 fixture（4 个，落 `tools/t56-ir/`，**不进 `tests/diff`**）

```
f_add  let a: i32 = 2147483647; let s: i32 = a + 1; print(s);
f_mul  let a: i32 = 65536;      let p: i32 = a * 65536; print(p);
f_div  let a: i32 = 7;          let q: i32 = a / 5; let r: i32 = a % 5; print(q); print(r);
f_cmp  let a: i32 = 7;          if a < 5 { print(1); } else { print(0); }
f_char let c: char = 'a';       print(c + 1);                    ← 不变见证
```

### D.2 断言表（`Before` = 今日现状，`After` = T56 落地后；两份都写，才不会退化成假判据）

| fixture | Before（今日必须命中，否则说明基线已漂） | After（T56 后必须命中） |
|---|---|---|
| `f_add` | Must `\badd i64\b`；MustNot `\badd i32\b` | Must `\badd i32\b`；MustNot `\badd i64\b`、`trunc i64 2147483647 to i32` |
| `f_mul` | Must `\bmul i64\b`；MustNot `\bmul i32\b` | Must `\bmul i32\b`；MustNot `\bmul i64\b` |
| `f_div` | Must `\bsdiv i64\b`、`\bsrem i64\b`；MustNot `\bsdiv i32\b`、`div\.min` | Must `\bsdiv i32\b`、`\bsrem i32\b`、`br i1 [^,\r\n]+, label %div\.min\d+, label %div\.norm\d+`、`div\.min\d+:\s*\r?\n\s*store i32 -2147483648,`、`div\.min\d+:\s*\r?\n\s*store i32 0,`；MustNot `\bsdiv i64\b`、`\bsrem i64\b` |
| `f_cmp` | Must `icmp slt i64`；MustNot `icmp slt i32` | Must `icmp slt i32`；MustNot `icmp slt i64` |
| `f_char` | **不变见证**：Must `\badd i64\b`；MustNot `\badd i32\b`（前后同一份期望，且它必须与 `f_add` 的 After 相反） |

### D.3 关键：`f_div` 的 After 子句不是抄 cpp 的

cpp 的 CFG 用 `div.overflow` / `div.normal` / `div.result` + `phi`；**self 的 S5b 用 `div.min<N>` / `div.norm<N>` / `div.join<N>` + slot（无 phi）**。After 子句按 **self 自己的**形状写。

**它已经可达，无需等 T56 —— 用两侧 i32 变量的 93 fixture 实测（今日 self）：**

```
:78  br i1 %t13, label %div.min2, label %div.norm1
:79  div.min2:
:80  store i32 -2147483648, ptr %t14
:82  div.norm1:
:83  %t15 = sdiv i32 %t6, %t7
:102 div.min6:
:103 store i32 0, ptr %t26
:106 div.norm5:
:107 %t27 = srem i32 %t18, %t19
```

⇒ After 子句里的 `sdiv i32` / `srem i32` / `div.min` / 两个不同常量，**self 今天就能发出**（只是字面量入口进不去）。所以 T56 不需要新写 CFG，只需要让入口开对。这是本方案最省事的一点，也是最需要写清楚的一点。

同样，`f_cmp` 的 After（`icmp slt i32`）对 self 也已可达（两侧 i32 变量实测 `%t6 = icmp slt i32 %t4, %t5`）。

### D.4 判据可红可绿的实测（今日读数）

```
f_add  add i32          Must=False MustNot=True  ⇒ 红   （T56 后转绿）
f_mul  mul i32          Must=False MustNot=True  ⇒ 红
f_cmp  icmp slt i32     Must=False MustNot=True  ⇒ 红
f_char 保持 add i64     Must=True  MustNot=False ⇒ 绿   （T56 后必须仍绿）
```

**四条判据里三条今日红、一条今日绿且必须保持绿。** 这既不空（三条会变），也不恒红（三条会绿），也不恒绿（一条会因误改变红）。

### D.5 判据的结构性防线（三条，缺一条就有一类假绿）

```
① "没发出 IR" 必须计红，不得计跳过
   t55-verify.ps1:513-516 已经是这个写法（没 .ll 就记 problem），照抄即可。
   为什么必须有：否则"某版本直接拒绝该程序"会让 MustNot 侧为真 ⇒ 假绿（见 §C.3 演示 2）。

② Before 与 After 两份期望都要写，且 Before 必须能命中今日的产物
   若某次改动让 Before 不再命中（基线漂了），脚本必须报"基线已漂"而不是静默通过。
   为什么必须有：只写 After 的判据在"过早修好"与"根本没测"下表现相同。

③ 每格必须有一个"如何让它红"的复现步骤，且该步骤要么已实测、要么可一条命令执行
   本方案 §C.3 与 §D.4 已给出今日实测读数；开发阶段要能重跑同一条命令得到同一结论。
   为什么必须有：T55 那一格的注释写明它曾经"定义了但没人读"，与没有判据等价。
```

---

## E. 实现顺序（按依赖拆，每步独立可验，标出失败形态）

### Step 1 —— `compiler/type.miko`：新增 `pub fn literal_type(text: string): string`

**内容**：按值定型，复用 `int_literal_digits` / `magnitude_exceeds` / `magnitude_limit`。非整数字面量返回 `""`。

**独立验证（不改任何调用点，因此**不应有任何行为变化**）**：

```
pwsh -NoProfile -File out/t56/probe.ps1          # 全部探针读数必须与 §0.1 一字不差
pwsh -NoProfile -File tools/difftest.ps1 -SelfCompiler dist/miko.exe    # 104 pass / 4 known / 0 fail
```

**失败形态：值错，不崩溃。** 若读数为空或 literal_type 恒返回 `""`，所有调用点退化为原逻辑 ⇒ 探针读数不变（**这一步没有变化不代表做对了**，所以必须另有一条正向验证：临时用一个探针程序打印 `literal_type` 的返回值 —— 见 E.1 备注）。

### Step 2 —— `compiler/codegen_ll.miko:2984`：`parse_primary` 用 `literal_type`

**这是唯一改变行为的核心改动**（宽度闸门在 lowering 层）。

**独立验证（正面 + 反面同时看）**：

```
# 正面：5 条真红用例必须转绿
pwsh -NoProfile -File tools/difftest.ps1 -Filter 't56_*' -SelfCompiler dist/miko.exe
# 反面：全量不许有任何新增 fail / known 变化
pwsh -NoProfile -File tools/difftest.ps1 -SelfCompiler dist/miko.exe
# 宽度证据
pwsh -NoProfile -File tools/t56-verify.ps1 -Step 2
```

**失败形态：两种，必须分开探测。**

- **值错**：`t56_*` 仍红或控制组变红 ⇒ difftest 的 `WRONG-OUTPUT` 能表达。
- **崩溃**：本条改动把 `/ %` 的字面量入口打开，第一次进入 S5b 的 CFG。**difftest 表达不了崩溃**（崩溃是 exit≠0 且**无输出**，与「被拒绝」在 difftest 的 self 列里都是非 0）。必须单独探测：

```
# 崩溃探测：必须 exit 0、必须打印、必须无 stderr
foreach ($d in 1..2147483647 的若干边界除数：1, 2, 3, 5, 2147483647) {
    let a: i32 = -2147483648; print(a / $d); print(a % $d);
}
# 判据：exit==0 且 stdout 非空 且 stderr 为空。
# exit!=0 且 stdout 为空 ⇒ 崩溃，不是"被拒绝"，必须在报告里按崩溃记。
```

**为什么这里不会崩**：裁决 5 排除了一元负号 ⇒ 字面量除数只能是正的 ⇒ `div.min`（要求除数为 `-1`）对这种入口**结构性不可达**。这条推理必须由上面的边界除数探针来**验证**，而不是信。

### Step 3 —— `compiler/main_ll.miko:1723`：`tc_atom_type` 用同一函数

**独立验证**：

```
# T4c 的运算符适用性判据不许动（10 条）
pwsh -NoProfile -File tools/difftest.ps1 -Filter '*t4c_*' -SelfCompiler dist/miko.exe
# 五上下文一致性（struct 算术仍须三侧全拒）
（脚本见 out/t4c/，命令与 T4c 验收时相同）
# 类型规则门禁
pwsh -NoProfile -File tools/static15.ps1
pwsh -NoProfile -File tools/type-matrix.ps1
```

**失败形态：过度拒绝或拒绝不足**（sema 视图影响 `tc_compatible` 的输入）⇒ 表现为 difftest 出现 `REJECT`/`ACCEPTED` 变化，difftest 能表达。

**注**：这一步**不改变任何 IR**（§0.2）。它的作用是消除「同一规则两份拷贝可漂移」，并让后续所有需要字面量类型的 sema 检查拿到正确输入。若时间紧，它是可以被推迟的一步 —— 但**不能反过来先做它**，因为先做它得不到任何可观测变化，会让人误判「根因判断错了」。

### Step 4 —— `tools/t56-ir/` + `tools/t56-verify.ps1`

把 §D 的 5 个 fixture 与断言表落地，按 T55 的 `-Step` / `Before` / `After` / 「前移」形状写（照 `tools/t55-verify.ps1:269-310, 487-552`）。

```mermaid
graph LR
  S1[Step1 type.miko<br/>无行为变化] --> S2[Step2 parse_primary<br/>值 + IR 变]
  S2 --> S3[Step3 tc_atom_type<br/>仅 sema 视图]
  S2 --> S4[Step4 IR 判据<br/>Before→After 翻转]
  S3 --> S5[Step5 残留清单 + 台账]
  S4 --> S5
```

### Step 5 —— 残留清单与台账

- q4（`a / -1`，值可见）进 T56 残留 + T56b；
- §0.1 的 7 条值差逐条标注「已修 / 残留」；
- `docs/` 里 `T56_GUARD_STATUS.md` 的**编号冲突**必须处理（见 §H.1）。

---

## F. 验收矩阵

| # | 命令 | 期望输出 |
|---|---|---|
| F1 | `pwsh -NoProfile -File tools/difftest.ps1 -Filter 't56_*' -SelfCompiler dist/miko.exe` | `11 pass, 0 known, 0 fail`（5 真红 + 6 控制） |
| F2 | `pwsh -NoProfile -File tools/difftest.ps1 -SelfCompiler dist/miko.exe` | `115 pass, 4 known, 0 fail, 0 stale-ledger (119 用例)`（= 今日 104+11 pass，known 4 不变） |
| F3 | `pwsh -NoProfile -File tools/static15.ps1` | `16 / 16` |
| F4 | `pwsh -NoProfile -File tools/type-matrix.ps1` | `16 / 16` |
| F5 | `pwsh -NoProfile -File tools/t56-verify.ps1 -Step 5` | 5 个 IR 格全「符合」；`f_char` 仍 `add i64` |
| F6 | `pwsh -NoProfile -File tools/bootstrap.ps1 -Generations 3 -SkipCases -NoLedger -WorkDir out/t56/bootstrap` | `gen1 == gen2 == gen3`，IR 定点成立 |
| F7 | `pwsh -NoProfile -File tools/rebuild-stage0.ps1 -Check` | verdict 非 STALE（开发阶段用独立 `-Stage0Path out/t56/stage0/miko.exe` 隔离） |
| F8 | 崩溃探针（E.Step2 的边界除数循环） | 每个除数：`exit==0` 且 stdout 非空 且 stderr 为空 |
| F9 | `pwsh -NoProfile -File out/t56/probe.ps1` | p1/p2/p6/p7/q1/r5 六行 self 列与 cpp/interp 一致；q4 **仍不一致**（残留，须显式记录） |

**F2 的算术必须能对上**：104（今日）− 0（无 known 变动）+ 11（新增）= 115。**若 F2 出现 116 或 114，先查 `.reject`/`backends=` 是否漏写，不要直接改数字。**

**开发中期的正确读数（不要误读成失败）：**

```
Step 1 之后（还没改 codegen）   F1 = 6 pass / 5 fail      ← 5 条真红用例按设计仍然红，这是"红测试先行"的证据
Step 2 之后                     F1 = 11 pass / 0 fail     ← 验收点
Step 3 之后                     F1 仍是 11 pass（sema 视图不改变 IR 与值）
```

**⇒ 「Step 1 之后 F1 是红的」不是回归，是方案要求的顺序。** 若 Step 1 之后 F1 全绿，说明那 5 条用例没有钉住任何东西，必须回头查用例。

---

## G. 风险与回归面

### G.1 T55 七项语义 —— 逐格核对「为何不动」

| 用例 | 内容 | T56 后是否可能变 | 依据 |
|---|---|---|---|
| 64 | `max + 1`、`min - 1`、`max * 2`、`-min` | **值不变**（`i32 回绕` ≡ `i64 算后 trunc`，这几条恰好等价） | 实测：i64 算 `-2147483649` → trunc → `2147483647`；i32 算 → `2147483647` |
| 65 | `INT_MIN / -1` 边界 | 不变（一元负号排除，仍走 i64） | `parse_unary` 强制 i64 |
| 66 | 除法符号约定（`7 / -3` 等） | **值不变** —— 已实测：`min % 3` 走 S5b（两侧 i32 变量）给 `-2`，interp 也给 `-2`；`min / 3` 两者都给 `-715827882`。`7 / -3` 的分母是一元负号 ⇒ 仍走 i64。**⇒ 字面量除数入口打开后，66 的四个值一个都不变** | 实测 `out/t56/ir/f_s5b_check.miko`：`self(S5b)=-2 / -715827882`，`interp=-2 / -715827882` |
| 67 | 越界字面量拒绝 | 不变（`literal_range_error` 只看 `want`，不看字面量 tag） | 代码路径独立 |
| 68 | 越界赋值拒绝 | 同上 | — |
| 78 / 84 | `min / -1` 直接形 | 不变（一元负号） | — |
| 85 | `INT_MIN % -1 = 0` | 不变（一元负号 ⇒ 仍 i64 `srem`，数学上恰为 0） | 实测 fixture 原文：`min % -1` |
| 86 | `-2147483648` 作为 i32 字面量被接受 | 不变 | — |
| 87 | 越界字面量拒绝（self 侧） | 不变 | — |
| 88 | 聚合槽宽 `[N x i32]` | 不变（S4 路径，与字面量无关） | fixture 用 `[7, 8]`，改动后仍 `store i32` |
| 89 | `+ - *` 真实 32 位 + `sext` 保留 | **不变** —— fixture（`tools/t55-ir/89_*`）只有两个 i32 **变量**、无字面量参与，`parse_primary` 的改动对它不产生任何输入差异 | fixture 原文已核对：`let a: i32 = 7; let b: i32 = 5;` 后 `a + b` |
| 90 | `char + 1` → 98 | 值不变；**IR 必须仍是 `add i64`** | 见裁决 4 |
| 91 | 超 i32 字面量在 i64 上下文被接受 | 不变 | — |
| 92 | 溢出后比较（两 i32 变量） | 不变 | fixture 无字面量 |
| 93 | `/ %` 32 位 + `div.min` 两臂常量 | 不变 | fixture 的除数/被除数都是变量 |

**66 与 89 是两处需要额外实测确认的**（它们含字面量或含 `sext` 断言）。这两格不稳，T56 不能算通过。

### G.2 其它回归面

| 面 | 风险 | 守门 |
|---|---|---|
| `print(字面量)` | literal 变 i32 ⇒ 多一条 `sext i32 to i64` | `t56_control_i64_literal_unchanged` + q2 探针（`print(5)` → `5`） |
| 数组字面量 `[1,2,3]` → `[i64;3]` | 元素 i32 存 i64 槽 | `store_array_elem` 已调 `coerce_value`（实测代码）；q3 探针今日 `4`，T56 后必须仍 `4` |
| 结构体字面量字段 | 字段 i64、值 i32 | 同上经 `coerce_value`；58/63 必须不动 |
| `len()` 返回 | 显式 `ty: "i64"`（:2553），不经字面量 | 不受影响 |
| 枚举成员 `Color::Red` | 显式 `ty: "i64"`（:2992） | 不动（改动只碰 :2984 的数字字面量分支） |
| `char` 族 | 顺带改宽度 = 替 T65 裁决 | `f_char` 反向 IR 判据（裁决 4） |
| 三元/短路 | `1 == 2 && 10 / z > 1`（T4c 回归程序） | 该程序必须仍 exit 0 且 stderr 空 |
| T4c 十个用例 | `tc_check_arith` 的输入类型改变 | F3/F4 + focused t4c 10/10 |

### G.3 我**拒绝**做的一件事

不改 `src/codegen/NativeCompiler.cpp` 的 `INT_MIN` 分支、不改 `codegen_ll.miko` 的 `div.min` CFG 本体、不改 T63 的 `miko_type_for_table` / `ir_type_for` 分层。**T56 不新增任何代码生成路径，只打开既有路径的入口。** 若实现过程中发现需要改这三处之一，说明根因判断错了，应停下来重新量。

---

## H. 与 T53 / T65 的边界，以及三件必须由你裁决的事

### H.1 【需你裁决】编号 T56 已被占用

`docs/T56_GUARD_STATUS.md`（作者 miko-runtime，2026-11-30）已在库里，主题是**「含托管指针的 `[T;N]` 会不会进堆」**，与本任务无关。task-8 也叫 T56。

同一个编号指两件事，会在三处造成实际混淆：台账 owner、`docs/` 检索、以及未来「T56 的残留清单」到底指哪一份。

**建议**：本任务保留 task-8 / T56（因为它已在任务板与派发信里），把 `docs/T56_GUARD_STATUS.md` 重编号（例如按它自己的 `§7` 提到 T57/T53 的排列，改为 T58 或 T67），并在文件头加一行「本文件原编号 T56 与 i32 字面量宽度任务冲突，已重编号」。**这需要你点头，因为它改的是别人的文档。**

### H.2 与 T53 的边界（已实测，不再有「待确认」）

三组对照（`out/t56/ir/n*.miko`，真实输出）：

```
n1  let a: [i64; 2] = [1, 2];                  self: 1        cpp: ok
n2  let g: [[i64; 2]; 2] = [[1, 2], [3, 4]];   self: REJECT   cpp: REJECT
      self: error: unknown type '[ i64' for variable 'g'
      cpp : error: cannot convert '[i32; 2]' to '[i64; 2]' in native codegen
n3  let g: [[i32; 2]; 2] = [[1, 2], [3, 4]];   self: REJECT   cpp: ok
      self: error: unknown type '[ i32' for variable 'g'
```

**n3 是判定归属的关键一行**：元素类型全是 i32、不涉及任何宽度转换，self **照样拒绝**，报的还是同一个类型名截断。**⇒ self 的失败 100% 属于 T53 的类型名括号深度解析，与字面量宽度无关。**

**⇒ cpp 的失败也不是 T56**：n3 证明 cpp 处理嵌套数组本身没问题；n2 的失败是「内层数组字面量的**声明类型推断**没有向被声明的 `[i64;2]` 收敛」（内层推出 `[i32;2]`，不肯拓宽成 `[i64;2]`）。Sema 已经把字面量 `1` 定为 i32（裁决 1 已实测），所以这**不是**字面量定型问题，而是**数组字面量的元素类型推断**问题。

| 事项 | 归属 |
|---|---|
| `[[T; N]; M]` 的**类型名括号深度解析**（`tc_declared_type` 用 `find_char_in(t, 1, ']')` 取第一个 `]`） | **T53**（n3 证明与宽度无关） |
| 内层数组字面量的**元素类型向声明收敛**（cpp 侧 `[i32;2]` → `[i64;2]`） | **新任务**（既非 T55 也非 T56；建议并入 T53 或单开） |
| 字面量 `1` 自身的宽度（i32 还是 i64） | **T56**（裁决 1） |

**⇒ T56 不改这两处，且 T56 的完成与否不影响它们。** 若 T56 落地后有人发现 n2 仍红，那不是 T56 没修完，是这两条各自的缺陷。

### H.3 与 T65 的边界（不改，且守）

`char` 算术的结果类型（char 还是 i32）**不由 T56 决定**。T56 的守门是 `f_char` 的反向 IR 判据 + 用例 90 + `t56_control_char_arith_unchanged`。

另外**实测发现一件 T65 会关心的事**，记录但不裁决：**cpp 的 `char + 1` 是 `add i32`，self 是 `add i64`** —— 也就是说三个引擎在 char 算术的**宽度**上今天就分成两组，只是值恰好都是 98（T55 §90 已说「三者一致不是裁决的证据」，这里给出了它的第一条实证）。T65 裁决时如果要选 char，cpp 需要改；要选 i32，self 需要改。

### H.4 【需你裁决】r3 是新发现的第三种分歧，不属于 T56

```
r3  let a: i32 = 5; let c: i32 = a + 5000000000;
    interp: error: cannot initialize variable 'c' of type 'i32' with 'i64'
    cpp   : 同样的错误
    self  : 接受，打印 705032709
```

根因**不是**字面量宽度，而是 `tc_compatible`（`main_ll.miko:1456`）认为「两个数值类型永远相容」，因此 i64 表达式可以初始化 i32 变量。T56 的裁决 1/3 都**不会**改变它（`tc_type_of("a + 5000000000")` 返回左操作数类型 i32，与字面量 tag 无关）。

**⇒ 这是独立缺陷，建议单开任务。** 我不把它塞进 T56，因为塞进去会让 T56 的红用例出现一条「无论怎么修 T56 都不变绿」的条目 —— 那正是派发信说的「永不触发的检查等于没有检查」的反面：一条永远红的检查同样是坏仪器。

---

## I. 本阶段产物（全部在 `out/`，未触碰工作区）

```
out/t56/probe.ps1              三侧测量台（复用 tools/lib/miko-env.ps1 的同一套环境实现）
out/t56/p1_add_wrap.miko       字面量参与加法溢出
out/t56/p2_overflow_cmp.miko   加法溢出后比较
out/t56/p3_div.miko            a/2, a%2
out/t56/p4_cmp.miko            a<5
out/t56/p5_both_i32.miko       两侧 i32 对照（T55 已钉）
out/t56/p6_i64_context.miko    let x: i64 = a + 1
out/t56/p7_lit_lit.miko        2147483647 + 1
out/t56/q1..q10_*.miko         风险面（i64 槽、print、数组字面量、INT_MIN/-1、mod、比较）
out/t56/r1..r5_*.miko          混合宽度边界（超 i32 字面量、i64 操作数、越界赋值、一元负号、min-1）
out/t56/ir/f_*.miko            4+1 个 IR fixture（含 f_char 不变见证、f_cmp2 可达性证明）
out/t56/work/                  各引擎 .ll / .obj / .exe
```

`git status` 核对：本轮**零代码改动**，工作区里原有的 18 个未跟踪文档未动。

---

## J. 一句话总结

**根因是「同一规则的两份拷贝」——「整数字面量恒为 i64」同时写在 `main_ll.miko:1723`（sema 视图）和 `codegen_ll.miko:2984`（lowering 视图），而只有后者决定宽度。C++ 与 interp 已经按值定型，只有 self 偏离，7 条实测值差可证。修法是把这个规则收敛成 `compiler/type.miko` 里的一份实现，两处调用；T56 不新增任何 codegen 路径，只打开 `int_arith_32bit`、`div32`、`icmp` 三处既有闸门的入口 —— 那三处对「两侧 i32」已经正确，`div.min` 两臂常量在今日 self 的 93 fixture 里就能看到。除法与纯比较没有值差，只能由 `tools/t56-ir/` 的双向判据见证；比较族的值见证必须是「溢出后才比较」。`char` 与一元负号显式排除，前者用一对方向相反的 IR 判据守住 T65 边界，后者让 S5b 的 `div.min` 分支对字面量入口结构性不可达 —— 代价是 `a / -1` 仍是值可见的错，必须进残留清单并优先跟进。**
