# T55 交接单（四处实现，逐处）

**作者**：miko-stdlib（非实现者）。**执行**：runtime（3 处）、frontend（1 处）。
**验收**：本人按 §6 的表格逐格核对。

**裁定前提**：`i32` = 恰好 32 位二进制补码。宽度**在每一次运算后成立**，不在存储边界成立。
**负数参与字面量定型**（纪律 180：一个类型的极小值必须能在该类型上下文里写成字面量）。

**基线**：`docs/T55_BASELINE_READINGS.md`。**每步之后必须与它对表**——「该转绿的格」和「必须一动不动的格」是两列，**只看前者发现不了越界**。

---

## 0. 一处必须先由 runtime 核对的事（不是任务，是一个读数与读码的矛盾）

`compiler/codegen_ll.miko` 的 `coerce_i64` 对 `i32` 用的是 **`zext`**：

```
if ty == "i32" {
    let s: GenState = st_emit(t.state, t.name + " = zext i32 " + value + " to i64");
```

**零扩展会破坏负数**：`i32` 的 `-1` 零扩展成 i64 得 `4294967295`。但实测是**对的**：

| 表达式 | interp | self |
|---|---|---|
| `let neg: i32 = -1; let wid: i64 = neg;` | `-1` | `-1` |
| `w(-2147483647)`（i32 → i64 形参拓宽） | `-2147483647` | `-2147483647` |
| `to_i64_add(-3, 1000000000000)` | `999999999997` | `999999999997` |

**结论：这些路径没有真正走到那条 `zext`。** 可能 i32 值在 IR 里本来就以 i64 存放，也可能走了 `coerce_value`。

> **所以这不是一条缺陷报告，是一条给 runtime 的核对项：动手改 §3 之前，先确认 i32 在 IR 里的真实表示，以及 `coerce_i64` 的 `i32` 分支到底何时被触发。** 如果它确实会被触发，那是一条独立的符号错误，必须先修；如果不被触发，那它是一段死代码——**两种情况的改法不同。**

---

## 1. cpp：`INT_MIN / -1` 与 `INT_MIN % -1`（runtime）

**文件**：`src/codegen/NativeCompiler.cpp`，函数在 `:1576-1598` 的整数分支。

**现状**（`:1588-1597`）：有除零检查，**没有 `INT_MIN / -1` 检查**。于是：

| 表达式 | 今天 |
|---|---|
| `INT_MIN / -1` | **exit -1073741675（`0xC0000095`），零输出** |
| `INT_MIN % -1` | 同上 |

**改法**：在现有的除零检查**之后**、发 `CreateSDiv`/`CreateSRem` **之前**，判掉这一对：

- `left == INT_MIN && right == -1` 时，`/` 返回 `INT_MIN`，`%` 返回 `0`；
- 用 `CreateAnd(CreateICmpEQ(left, INT_MIN), CreateICmpEQ(right, -1))` 求条件，`CreateSelect` 出结果；
- **但 `CreateSDiv` 本身仍会在 IR 里生成**——所以必须保证 `select` 的两个分支都是**已计算的值**，不能让 `sdiv` 的 UB 先发生。**安全做法是走基本块分流**（`if/else` 用 `CreateCondBr`），只在「不是那一对」的分支里发 `sdiv`/`srem`。**Reference：LLVM 的 `sdiv` 对 `INT_MIN / -1` 是 UB（不止是 poison 的近似说法），select 不能保护它。**

**判据**：
- `65_i32_division_at_min` 的 cpp 格由 `RUN`（崩溃）变 **`ok`**，输出 `rem=0` 与 `div=-2147483648`；
- **`64`/`66`/`67`/`68` 的 cpp 格必须一动不动**（64 已对、66 崩溃不变、67/68 拒绝不变）。

**必须不动**：`64` cpp 四条值；`67` cpp 的拒绝**措辞**；`68` cpp 的拒绝。**若 `64` 的 cpp 值变了，说明这个改动碰到了回绕路径，要停。**

---

## 2. frontend：字面量按值定型 + 值域诊断（frontend）

**文件**：`src/sema/Sema.cpp`，两处。

### 2.1 `:342-343` 字面量定型

**现状**：
```cpp
if (dynamic_cast<const IntegerExpr*>(&expression)) {
    return Type(TypeKind::I32);
}
```
**任何整数字面量都定型为 `i32`，不管多大。** 所以 `let x = 9223372036854775807;` 在类型系统里声称自己是 `i32`。

**改法**：按值定型——装得进 `i32` 就 `i32`，否则 `i64`。**并且负号参与**：`-2147483648` 必须定成 `i32`。

> **负号参与的实现点不在 `inferExpr`，在 `UnaryExpr` 的定型处**：对 `-<整数字面量>` 这个**特定形状**，把内层字面量按 `-(值)` 判断能否装进 `i32`。**不要对所有一元负号做这件事**（那会把 `-x` 的变量也卷进来）。

### 2.2 `:263-264` 返回值域诊断（可选，与 2.1 同批）

**现状**：返回检查只看类型（`canImplicitlyConvert`），不看值。

**改法**：当返回表达式是**字面量**（值可静态判定）且其值超出返回类型范围时，在 sema 报错。

**判据**：
- `68_int32_min_literal` 的 cpp 格由 `REJECT` 变 **`ok`**，输出 `lit=-2147483648` 与 `ret=-2147483648`；
- `67_i32_literal_out_of_range` 的 cpp 格保持 `reject`，**但措辞必须变成说"这个值超出 i32 范围"**，并且**报在 sema 而不是 codegen**。

**必须不动**：`64`/`65`/`66` 的 cpp 格全部不动。

> **`67` 的措辞与位置 diff test 看不见**（它比 stdout）。**等 T59 接住。** 在 T59 到位之前，这两条只能靠读代码核对——**所以请在提交信息里逐字写出改后的错误消息全文**，让我能核对。

---

## 3. runtime：self 按宽度发运算（runtime）

**文件**：`compiler/codegen_ll.miko`，`coerce_i64` 的调用处 `:2127-2128` 及其后的 `:2129-2146`。

**现状**：
```
let lc: TokResult = coerce_i64(state, left.value, left.ty);
let rc: TokResult = coerce_i64(lc.state, right.value, right.ty);
let opcode = "add";  ...
```
**每次算术前把两侧都 `coerce_i64`** —— 这就是「至少 32 位」的确切成因。

**改法**：
- 若 `left.ty == "i32" && right.ty == "i32"`：**直接发 `add i32` / `sub i32` / `mul i32` / `sdiv i32` / `srem i32`**，结果 `ty` 保持 `"i32"`；
- 否则维持现有的 i64 路径；
- 除零检查（`:2140-2142`）的 `icmp ne i64` 宽度**随操作数宽度**；
- **`INT_MIN / -1` 必须先分流**：LLVM 的 `sdiv i32 INT_MIN, -1` 是 UB/poison，**不能发出来再 select**，要先用 `br` 绕开（与 §1 同一个坑）。

**判据**：
- `64` 的 self 格由 `DIFF` 变 **`ok`**；
- `66` 的 self 格由 `DIFF` 变 **`ok`**（`rem=0` 仍对、`div=-2147483648` 转对）；
- **`65` 的 self 格 `n/a` 不变**（它不在 65 的声明里，不许因为改了就把它拉进来）。

**必须不动**：**`64`/`66` 的 interp 格必须仍红**（interp 未改）；**`67`/`68` 的 self 格必须仍 `ACCEPTED`/`ok`**（self 的字面量路径不在这处改动范围）。

> **特别注意**：改完之后 `64` 的 self 值会从「2147483648」变成「-2147483648」。**这是唯一一处预期「值发生翻转」的地方**，其余所有格只能「红转绿」或「不动」。**若 `12_structs`、`36`、`58` 这三条含 `i32` 的既有用例出现变化，立刻停手报我** —— 实测它们都不做 i32 溢出运算，**变化即越界**。

---

## 4. runtime：interp 截断（runtime，最贵）

**文件**：`src/runtime/Interpreter.cpp`（`:843`、`:1029`、`:1045-1064`）、`include/miko/ast/Ast.h`（`BinaryExpr` `:128-140`）、`src/sema/Sema.cpp`（回填类型）。

**现状**：`applyBinary(op, left, right)` **收不到类型**；`Value::integer` 是裸 `long long`；`BinaryExpr` **无类型字段**。所以解释器无从知道 `a + b` 是不是 `i32` 运算。

**改法（推荐路 i：AST 标注）**：
1. `BinaryExpr` 加一个静态类型字段（可与 `UnaryExpr` 同批）；
2. **Sema 在 `inferExpr` 里回填**（Sema 目前是单向遍历、不修改 AST，**这一处要改动这个约定，请显式说明**）；
3. `Interpreter::applyBinary` 收该类型；当它是 `i32` 时，对 `+ - *` 的结果做 32 位回绕（`(int32_t)` 语义），对 `/ %` 处理 `INT_MIN/-1`。

**不推荐**：在解释器内重做类型推断（两套语义必然分叉）；`Value` 带宽度（动全身）。

**判据**：
- `64` 的 interp 格由 `DIFF` 变 **`ok`**；
- `66` 的 interp 格由 `DIFF` 变 **`ok`**；
- `67` 的 interp 格由 `ACCEPTED` 变 **`reject`**（字面量越界被拒，来自 §2）。

**必须不动**：**self 三格全部不动**（self 已在 §3 改完）；`68` 的 interp 格保持 `ok`（`-2147483648` 本来就对）。

---

## 5. 顺序与交接点

```
步骤 0   runtime 核对 §0（i32 在 IR 的真实表示 / coerce_i64 的 i32 分支是否可达）
步骤 1   cpp   §1      → 我验 65 转绿，其余不动
步骤 2   self  §3      → 我验 64/66 的 self 转绿，interp 仍红
步骤 3   sema  §2      → 我验 68 cpp 转绿、67 措辞与位置改变
步骤 4   interp §4     → 我验 64/66 的 interp 转绿、67 interp 转 reject
步骤 5   台账：5 条逐条由「当前产物上的绿」授权删除
```

**每一步都必须是一次独立的可测状态。** 不要合并步骤 1-2 或 3-4：**合并之后无法判断是哪一处让哪一格变绿**（纪律 163）。

---

## 6. 验收表（我按这张表逐格核，不是按 diff）

| 用例 | 步骤1后 | 步骤2后 | 步骤3后 | 步骤4后 |
|---|---|---|---|---|
| 64 interp | DIFF | DIFF | DIFF | **ok** |
| 64 cpp | ok | ok | ok | ok |
| 64 self | DIFF | **ok** | ok | ok |
| 65 cpp | **ok** | ok | ok | ok |
| 66 interp | DIFF | DIFF | DIFF | **ok** |
| 66 self | DIFF | **ok** | ok | ok |
| 67 interp | ACCEPTED | ACCEPTED | ACCEPTED | **reject** |
| 67 cpp | reject | reject | reject（措辞变） | reject |
| 68 cpp | REJECT | REJECT | **ok** | ok |

**「不变」的格比「变绿」的格多** —— 这不是表格啰嗦，这是唯一能发现越界的东西。

---

## 7. 三条给实现者的提醒（都来自这一轮的实测，不是通用建议）

1. **LLVM `sdiv i32 INT_MIN, -1` 是 UB，`select` 保不住它** —— §1 与 §3 都踩这个坑，必须用基本块分流。
2. **`64` 的 self 列是唯一预期「值翻转」的格**（`2147483648` → `-2147483648`）。其余所有变化只能是「红转绿」。**出现别的值变化就是越界。**
3. **含 `i32` 的既有用例只有 3 条**（`12_structs`、`36_to_string_char_range`、`58_struct_array_no_pointer`），实测**都不做 i32 溢出运算**。它们任何一个变了，**立刻停手报我**。
