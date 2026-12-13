# Miko 全局待办任务队列（Lead 维护）

> 本文件是项目唯一的任务排序来源。Lead 每完成一轮验收与发布后重写本文件。
>
> **排序原则**：正确性 > 验收可信度 > 运行时性能与可证明性 > 跨平台可复现 > 编译器基础能力 > 生态/工具链/文档。

---

## 一、当前基线（2026-12-12，HEAD `da1e9fd`）

| 维度 | 事实 | 证据 |
|---|---|---|
| difftest | **119 pass / 2 known / 0 fail / 0 stale-ledger / 0 env-unready（121 用例）** | `tools/difftest.ps1` |
| 台账 | **2 条**（`module_private_error`、`module_alias_error`，均绑 T19b/T19c） | `tools/known-defects.psd1` |
| 自举定点 | `4022334146993df5`，gen1 == gen2 == gen3，每代 68/68 | `tools/bootstrap.ps1` |
| 诊断 | static15 16/16、type-matrix 16/16 | `tools/static15.ps1`、`tools/type-matrix.ps1` |
| 标准库 | stdlib-diff 9/9，0 real-defects，0 unexpected-pass | `tools/stdlib-diff.ps1` |
| 示例 | examples-gate 30 ran / 3 compile-only，全部匹配 | `tools/examples-gate.ps1` |

**最近两轮已清掉的缺陷**（本轮之前）：
- T64 `let x: T;` 无初始化器时丢弃声明类型 → 三引擎三方分歧
- T47a 结构体数组元素存的是地址而非拷贝 → cpp 静默返回栈地址

---

## 二、四个团队与当前轮次

隔离方式：每个团队一个独立 `git worktree`（`C:\Users\Administrator\project\miko\miko-team-<name>`，detached HEAD `da1e9fd`），各自有自己的 `dist/miko.exe` 与 `build/`。原因：本仓库的 stage0 重建与 `tools/fixedpoint-ledger.json` 写入是**共享资源**，四团队共用一个工作树会互相踩（纪律 75 / T71）。

| 团队 | 写作用域 | 本轮任务 | 轮次状态 |
|---|---|---|---|
| **frontend** | `src/sema/` `include/miko/sema/` `compiler/sema.miko` `compiler/type.miko` `docs/TYPE_RULES.md` | T55 声明返回类型不被强制 | 方案编写中 |
| **runtime** | `runtime/miko_runtime.c` `runtime/miko_runtime.h` | GC 自适应阈值（吞吐随活集崩塌） | 方案编写中 |
| **toolchain** | `tools/` `benchmarks/` `CMakeLists.txt` `.github/workflows/` | 跨语言基准 | **方案已审（有条件通过）→ 开发中** |
| **stdlib** | `stdlib/core/` `docs/STDLIB_API.md` | `pad_start` 宽度语义 | 方案编写中 |

**规则**：团队间并行，团队内严格串行。一个任务必须走完【方案评审→开发测试→验收→发布】才能领下一个。

---

## 三、本轮新发现的缺陷（团队方案实测撞出）

### T84/T85 —— 保守 GC 的可见性边界：一个缺陷，两个实例

**归属：runtime**。状态：**根因已定位，但按设计不能"修"，只能写契约**。

两条用例曾经分开记（T84 = `43_vec_string_across_gc`、T85 = `runtime_gc_objects.c`），**已合并**——它们被证明同源：保守栈扫描看不到某些引用，于是对象在使用中被回收。

#### 决定性证据（runtime 与 Lead 各自独立得到）

**同一个可执行文件，只改它自己的文件名长度**，每个长度跑 5 次：

```
Lead  前缀 x:  L1=00000 L3=00000 L5=00000 L7=00000 L9=00000 L11=00000 L13=00000 L15=03333
runtime 前缀 n:  L1–7 红，L9–13 绿，L15 起红
runtime 前缀 m:  几乎全绿，只有 L13、L15 各红一次
```

**三次测量，三个不同的分界。** 关键不是"哪个长度会红"，是：

1. **每个长度内部 100% 确定**（5 次全同）；
2. **长度决定结果，非单调**；
3. **换前缀/换构建，分界点就移动。**

`argv[0]` 长度 → 进程栈对齐 → 局部变量落在哪个栈槽 → 决定保守扫描能否看见它。**不是堆 bug，不是编译 bug，是一个没人声明过的可见性边界。**

#### 为什么不能"修"

三条路，只有第三条今天可做：

| 路 | 代价 |
|---|---|
| 精确 GC（每栈槽类型信息） | 需要重写 runtime + 全部代码生成 |
| 强制 spill（每个 safepoint 前所有引用落栈） | 需要代码生成配合，改性能 |
| **写契约**（用户保证引用能从栈上到达） | **最小、最诚实** |

**runtime 的拒绝是对的**：「我现在说不出改成什么样能保证对，只能说换文件名能换结果。没有预测能力的修复就是碰运气。」

#### 已交付：`docs/GC_VISIBILITY_CONTRACT.md` + `runtime/miko_runtime.h` 注释（`d2bfee5`）

写清了：扫描看得见什么（已提交栈页、`setjmp` spill slot、可达对象的 scan 回调）、看不见什么（寄存器活跃值、全局变量、收集器未分配的堆缓冲、死存储）、规则（跨 safepoint 的引用必须可扫描到达）、以及**违反会怎样**（不崩溃、不报错、`degrades` 也不动，对象被回收后下一次读拿到分配器留下的东西）。

#### 仍未定：`runtime_gc_objects.c` 该测哪一件事

两条路，二选一：

- **测契约**：加 `volatile` 强制落栈，断言扫描可见性——会稳定绿，但测的是契约不是用法；
- **测用法**：保持现状，红着——测的是用户真实写法，但红的时机取决于文件名。

**要回答的问题**：一个只会随布局变化而红的用例，是"红着的缺陷"还是"绿着的假象"？在答之前保持现状（红着）。

#### 清除条件

不是"找到一次复现"，而是：**上面那条问题有了答案，并且用例按答案改写成能确定性判断的形式。**

---
### BENCH-INVALID —— 我的质疑打偏了：**两个同名 `str_scan.miko`，我测错了文件**

**归属：toolchain**。Lead 提出质疑，toolchain 澄清后**质疑不成立**；但顺带撞出一个真 bug。

**实际存在的两个文件**（Lead 复核）：

| 文件 | 规模 | 用途 |
|---|---|---|
| `benchmarks/str_scan.miko` | `while scan < 20` 写死 | `bench.ps1` 的 T1，**相对回归线**（差值抵消启动） |
| `benchmarks/xlang/str_scan.miko` | `scans` 从 `arg_at(1)` 取，表中用 **28000** | 跨语言比值 |

**Lead 测的是前者（20 遍，4.30 ms，比空程序 5.39 ms 还快），质疑的是后者的读数。打偏。**

**H3 没有洞，剂量证据**（toolchain 实测，五列中位）：

```
scans=20     4.94 ms (1.0x,  NO-RATIO)     ← 正是 Lead 算出的 0.8–1.15× 那一档
scans=200    7.02 ms (1.5x,  NO-RATIO)
scans=2000  34.34 ms (7.3x,  NO-RATIO)
scans=28000 411.58 ms (87.3x ✅)           ← 表中报的是这个
```

`str_build` 同样：1600 万遍，miko 577 ms（122x），线性验证 16M→32M→64M = 577→1183→2640 ms。

---

### 但这一轮撞出两个真 bug，都在 toolchain 的摘要里

**① `$benchmarks.Count` 数的是 Hashtable 的键数，不是基准个数**

```powershell
$totalCells = $benchmarks.Count * $columns.Count
# -Only 过滤后 $benchmarks 是单个 Hashtable
# Hashtable.Count = 3（Name/Args/High），不是 1
# 于是 1 个基准 × 5 列 → 印出 "5/15"
```

修复：`@($benchmarks).Count`。**这是「一个看起来像数字的东西，在数另一件事」的第五个实例**（前四次：启动地板 5.5×、H2 阈值 1.5、`int_loop` 闭式折叠、`str_build` 常量载荷、T81 的 guard）。

**② `.Elapsed.Milliseconds` 是毫秒分量（0–999），不是总毫秒**

用它测跨秒负载会回绕，得出「3200 万比 1600 万还快」。toolchain 自己发现并重测。

---

### 已完成（`benchmarks/README.md` + 注释）

- `benchmarks/str_scan.miko` 加注释，说明 20 遍是**为 T1 的相对性质**、不是 char_at 吞吐基准；
- README 记录上面那张剂量表，并写一句「**一个基准的规模是它结论的一部分**」。

**清除条件**：`.Count` 修复合并；README 剂量表与两个同名文件的分工说明入库。

---
### T87 —— **已关闭**：vec 与定长数组天然可分

runtime 实测（不是读代码推的）：vec 的 `.ty` 是完整字符串 **`vec < i64 >`**，而 `is_array_type` 的判据是 `char_at(ty,0) == '['`。**`'v' ≠ '['`，分得开。**

**T63 那个形态在这里不存在** —— 因为 A 的改动（`tc_vec_elem_type`）让元素类型一路传到了 codegen。

**方法论留下的教训**：这个前置问题是我从「两个类型都可能标 `[...]`」推出来的，**而实测一秒就否定了它**。**推断出的前置条件必须被实测确认，否则会阻塞一个本来能做的工作。**

---
### T86 —— self 的 f64 一元负号发出非法 IR（gate 发现，方案已定）

**归属：frontend**。方案 `docs/T86_PLAN_F64_UNARY_MINUS.md`。

**根因**：`parse_unary` 只有 `i32` / `char` 两个精确匹配分支（T80 加的），**`f64` 两个都不匹配，落进 i64 兜底**：

```
%t1 = load double, ptr %t0
%t2 = sub i64 0, %t1        ← 非法
%t4 = sitofp i64 %t2 to double  ← 错类型往返的第二半
```

**`sitofp` 是 `ty` 标签的后果，不是独立缺陷** —— `parse_unary` 返回 `ty: "i64"`，存储层以为要往 f64 存 i64。**改对 `ty` 后自动消失。**

**修法**：`if operand.ty == "f64"` → 发 `fneg double`，返回 `ty: "f64"`。

**判据 2 的关键更正（Lead 原判据错了）**：必须是 **`fneg double`**，**不许 `fsub double 0.0, %x`** 代替。实测：

```
fneg(-0.0)   = -0   1/x = -inf
fsub(0.0-0.0)=  0   1/x = +inf
```

**`-0.0` 在 miko 里可观察**（`1.0 / -0.0` 的符号），所以两种实现三引擎不一致。

**两条用例，缺一不可**：
- `105_f64_unary_minus`：`-1.5` —— **两种实现都能过**，只测「能不能编」；
- `106_f64_negative_zero`：`-0` / `-inf` —— **唯一能分开 `fneg` 与 `fsub` 的用例**。

**「一条判据如果它的两种实现都能让用例通过，那它就不是判据。」**

**兜底问题单独立项**：`f64` 只是第一个撞上兜底的类型，`f32` 若启用会一模一样，`byte` 亦然。立项时**必须枚举所有可能落进兜底的类型**。

---
### T82 —— `char_at` 跨 TU 不内联：**LTO opt-in 已落地，1.19×**

**归属：runtime**。Lead 实测。

同样 7200 万次访问，同一台机器：

| 形状 | 耗时 | IR |
|---|---|---|
| 数组 `a[j]` | **19.5 ms** | `getelementptr` + `load`（内联） |
| 字符串 `char_at(s,j)` | **130.4 ms** | **`call i32 @miko_char_at`**（跨模块函数调用） |

```llvm
; char_at 版本，循环体内
%t = call i32 @miko_char_at(ptr %s, i64 %j)
```

toolchain 的跨语言基准把这定位为 `str_scan`（慢 4.04–8.25×）与 `str_build`（慢 6.44–7.68×）的主因：关掉 gcc 向量化只让 gcc 慢 59%，而 Miko 比关掉向量化的 gcc 还慢 3.5 倍。

**判据方向**（比 T84 可靠，因为有确定的 IR 层断言）：
- `char_at` 在 IR 里应内联成 `gep + load`，或至少把 `miko_char_at` 标记为可内联（`alwaysinline` / 把实现搬到头文件 / 开 LTO）；
- 判据：`str_scan` 的 miko/go 比值从 4.04 降到某阈值，**且 IR 里 `call @miko_char_at` 出现次数为 0**；
- 反向约束：越界检查不能丢（`10_array_bounds`、`vec_index_error` 必须仍绿）。

---

### T81 —— `type-matrix.ps1` 在多配置生成器下**静默选错编译器**

**归属：toolchain**。Lead 在验收 stdlib 时查出。

`tools/type-matrix.ps1:16-23` 的 C++ 编译器候选顺序：
```
build-vs-llvm/Release/miko.exe
build-vs-llvm/miko.exe
build/miko.exe            ← 单配置（Ninja）布局
dist/miko.exe             ← 兜底
```
**缺 `build/Release/miko.exe`**（Visual Studio 多配置布局）。在只有 VS 构建的 worktree 里，候选全部落空，退到 `dist/miko.exe` —— **用自举编译器冒充 C++ 前端**。

实测后果（stdlib worktree）：`type-matrix` 报 **0/16**，失败原因是 **`decision=True position=False`** —— 16 条决策全对、位置全无。自举编译器不做 `static15` 要求的位置标注，于是「两个前端是否一致」变成了「自举编译器与自己是否一致」，**测不出任何分歧**。

**为什么这比找不到更坏**：找不到会报错，选错会给出一个看起来像结论的数字（0/16），而且归因方向完全错——会让人去查被测代码，而不是查仪器。

**判据**：
- 候选表补 `build/Release/miko.exe` 与 `build-vs-llvm/bin/miko.exe`；
- **选中的编译器必须被打印出来**（现在不打印，所以没人知道它用了哪个）；
- **负对照**：把 C++ 编译器指向 `dist/miko.exe`，harness 必须**拒绝运行并说明理由**，而不是给出 0/16。

---

### T78 —— self 前端的窄化通路**根本不存在**（比 T55 严重一档）

**归属：frontend**（frontend 团队在 T55 方案 §1.2 中撞出，Lead 独立复核）

`compiler/main_ll.miko:1463`：
```miko
if tc_is_numeric(have) && tc_is_numeric(want) { return true; }
```
**任意两个数值类型永远相容**，于是 `i64 → i32` 的窄化在 self 上从未被拒。

实测（Lead 复核，HEAD `da1e9fd`）：

| 形状 | interp / cpp | self |
|---|---|---|
| `let a: i64 = 1; let b: i32 = a;` | REJECT `cannot initialize variable 'b' of type 'i32' with 'i64'` | **success** |
| `let a: i64 = 1; take(a);`（形参 `i32`） | REJECT `argument 1 ... expects 'i32', got 'i64'` | **success** |
| `let a: i32 = 1; let b: i64 = a;`（加宽） | ok | ok |

**为什么这比 T55 严重**：
- self 是**发布用的编译器**（`dist/miko.exe`，六平台发布包用它）；
- 它**接受** cpp 与 interp 都**拒绝**的程序 —— 同一份源码在发布编译器上能过、在开发编译器上不能过；
- `docs/TYPE_RULES.md` 声称 16 条规则由两个前端共同验证，而 `tools/type-matrix.ps1` **16/16 全绿**。**门禁绿着，缺陷活着。**

**独立判据（不得与 T55 合并验收）**：
- 一条用例：`i64 → i32` 窄化在 self 上必须被拒，且诊断与 cpp 同形；
- `type-matrix.ps1` 必须**扩充覆盖这一整类**，且新规则要能在**当前产物上红**；
- 回答：矩阵的 16 条里为什么没有一条测窄化。

### T80 —— self 的一元负号把运算宽度抬回 i64，**绕过已落地的 i32 回绕语义**

**归属：runtime（`codegen_ll.miko`）**。frontend 在 T55 方案 §7.5 登记，Lead 独立复核。

```
let a: i32 = -2147483648;
print(to_string_i64(a + -1));
```
- interp / cpp：`2147483647` ✅（i32 回绕）
- **self：IR 实测 `%t7 = add i64 %t6, %t5`** —— 发出的是 64 位加法

根因 `compiler/codegen_ll.miko:3182-3185`：`parse_unary` 无条件 `coerce_i64` 并返回 `ty: "i64"`。

**为什么这是本族最严重的一条**：`8d40c8d` 用一整个提交让 `i32` 在三引擎上都是精确 32 位，`t56_*` 11 条钉着它。而 `a + -1` 让这个语义**在 self 上重新失效，且不需要任何窄化**——一个只需加个负号就能绕过的已发布语义。

**判据**：
- 用例：`let a: i32 = -2147483648; print(a + -1);` 三引擎都输出 `2147483647`；
- **IR 层断言**：self 产物里这条加法必须是 `add i32`，不许 `add i64`（比 stdout 更强——stdout 对了也可能是巧合）；
- 反向约束：`t56_*` 11 条不受影响（已实测）。

---

### T78 补充：`type-matrix` 16/16 为什么没抓到窄化

frontend 查明：16 条规则里 4 条叫「类型不匹配」的（`03`/`04`/`05`/`10`），**实际测的全是 `string → i64`**，数值↔数值一条都没有。

更深一层：`type-matrix.ps1:66` 的判据是「两前端决策一致」，**结构上只能发现分歧、不能发现「双方都错」**，且没有「应当接受」的用例。这是仪器设计缺陷，不是覆盖不足。

**归属：frontend**。同一轮撞出。

### T79 —— 静态范围检查**只覆盖正数半边**（所有负数都不被检查）

**归属：frontend**。同一轮撞出，frontend 自我更正两次后的最终形态。

**第一版写错了，这里记的是更正后的**：初稿说「`-2147483649` 紧凑写法能解析、带空格才失败」。**实测：紧凑写法也失败**——tree dumper 用空格分隔 token，载荷**恒为** `- 2147483649`。所以不是某种写法的问题，是**所有负数都不被检查**。

| 源码 | self | cpp |
|---|---|---|
| `let x: i32 = 2147483649;`（正） | **REJECT** `integer literal 2147483649 does not fit in 'i32'` | REJECT，同措辞 |
| `let x: i32 = -2147483649;`（负） | **success** | REJECT |

self 的 AST 把负数写成 `Expr - 2147483649`（**减号与数字之间一个空格**）。`compiler/type.miko:52` 的 `int_literal_digits` 只接受 `-` 紧跟数字，遇到 `- 2...` 返回 `""`，而 `""` 的语义是「无法判定」，于是 `literal_range_error` 返回 `""`，检查静默通过。

**`literal_range_error` 没坏，但它永远收不到可判定的输入。**

**cpp 为什么不受影响（已查明，两者都不是）**：cpp 根本不解析文本。`tryIntegerLiteralValue` 从 AST 节点取幅度，`Sema.cpp:402` 是 `value = -magnitude;` —— **负号在数值上生效**，「空格」这个概念在它那里不存在。

**立项要求（两件事，不能只做一件）**：
- (a) `int_literal_digits` 跳过负号后的空格；
- (b) 负号参与定型（照 cpp 的形态）。
- **(a) 是 (b) 的前提，(b) 不能省**——只做 (a) 会把判据继续绑在 tree dumper 的排版上，是脆的。

---

### T77 —— `let sum = 0;` 静默推断成 `i32`，累加回绕无诊断

**归属：frontend**（toolchain 团队在基准任务中撞出，Lead 复核）

```
fn main() {
    let sum = 0;
    let i = 0;
    while i < 10 { sum = sum + 1000000000; i = i + 1; }
    print(to_string_i64(sum));
}
```
- `--debug-types` 实测：`let sum: i32`、`let i: i32`
- interp 实测输出 **`1410065408`**（10 × 10 亿回绕后的值）
- **无任何诊断**

**为什么这是缺陷而不是设计**：用户写 `let sum = 0` 做累加是语言最基础的写法。推断成 i32 意味着**任何超过 21 亿的累加都会静默回绕**，而用户无从知道。

**注意与 T55/T78 的关系**：T55 处理「运算结果越出**已声明**类型」，T78 处理「窄化不被拒」，T77 处理「**未声明**时被推断成过窄类型」。三者同族但机制不同，**必须分开立项**，否则一条红会说错名字。

**判据（待方案）**：
- 至少一条用例让「i32 回绕」与「i64 正确」产生不同输出；
- 三引擎一致；
- 必须回答：整数字面量的**默认类型**是什么？`0` 是 i32 还是 i64？与 T55 的裁定必须自洽；
- **改动面积可能很大**：大量现有用例依赖 `let x = 0` 是 i32。方案必须先枚举影响面。

---

## 四、待办队列（按优先级）

状态：`完成` / `进行中` / `待方案` / `待开发` / `阻塞`

| # | 任务 | 团队 | 维度 | 状态 |
|---|---|---|---|---|
| **T84/85** | 保守 GC 可见性边界（`43` 与 `runtime_gc_objects` 同源） | runtime | 成熟（正确性，按设计只能写契约） | **契约已写 `d2bfee5`；用例归属待裁** |
| **T86** | self 的 f64 一元负号发非法 IR → **`fneg double` 已修**（`9ba856f`），`math` 从 self-codegen 变 environment | frontend | 成熟 | **完成 2026-12-13** |
| **T86b** | **f32 是同一个缺陷，今天可复现**（`sub i64 0, %float`），且 `is_float_ty` 只认 f64 不认 f32，修它要放宽下游 | frontend | 成熟 | **待**
| **T81** | `type-matrix.ps1` 多配置布局下静默选错编译器（报 0/16 而非报错） | toolchain | 成熟（验收可信度） | **✅ 2026-12-13 `1c9a449`** |
| **T78** | **self 窄化通路不存在**（`tc_compatible:1463` 任意数值互相容） | frontend | 成熟（正确性，最高） | **并入 T55 方案，独立验收** |
| **T79** | 静态范围检查只覆盖正数半边（所有负数不被检查） | frontend | 成熟（正确性） | **并入 T55 方案，独立验收** |
| **T80** | self 一元负号抬高运算宽度到 i64 | frontend | 成熟（正确性） | **完成 2026-12-13 `de9a968`** |
| **T77** | `let sum = 0` 推断成 i32 → **裁定 C**：不改默认，写规格 + 给出口（`let sum: i64 = 0`） | frontend | 成熟 | **C 文档与用例进行中** |
| **T55** | 声明返回类型不被强制 | frontend | 成熟（类型健全性） | **本轮进行中** |
| **T12A** | GC 自适应阈值：`L/T + 1` 吞吐崩塌 | runtime | 高性能 | **本轮进行中** |
| **BENCH** | 跨语言基准：让「高性能」有对外数字 | toolchain | 高性能（可证明性） | **本轮进行中** |
| **PAD** | `pad_start` 宽度公式错（纯 ASCII 就错） | stdlib | 生态（可用性） | **本轮进行中** |
| **T47b** | 含托管指针的结构体数组必须被拒绝（而非算错） | frontend+runtime | 成熟（正确性） | 待（T47a 之后） |
| **T16b** | `vec` 缓冲区永不回收（F5） | runtime | 高性能 | 待（T12A 之后） |
| **T73** | self 不拒绝同块 `let` 重名（另两引擎拒绝） | frontend | 成熟（一致性） | 待 |
| **P0-STD-003** | self 的 `vec<T>`：**A/B/E + 返回类型统一完成**，gate 4/4 建立基线；剩 C 档 A、D 档 B codegen | runtime | 成熟（自举范围，最大单点） | **C 档 A 进行中** |
| **T4c** | `commonType` 同类型短路先于非数值拒绝 | frontend | 成熟 | 待 |
| **T19b/c** | 同首段模块体被丢弃 / 模块命名规则 | frontend | 成熟 | 待（台账 2 条绑在这） |
| **T46** | `MIKO_HEADER_SIZE` 抄成 2294 份字面量 16（32 位上是活缺陷） | runtime | 跨平台 | 待 |
| **T43** | 自举 IR 缺 triple / datalayout | runtime | 跨平台 | 待 |
| **T45** | `append_str` 是内建但 C 后端零引用 | frontend | 成熟 | 待 |
| **T18** | `findStdlibRoot` 按目录名判身份 | toolchain | 成熟 | 待 |
| **T24** | `parser.miko` 的 `parse_program` 无失败通道 | frontend | 成熟 | 待 |
| **T13** | fuzz lexer/parser + 崩溃回归库 | toolchain | 成熟（可靠性） | 待 |
| **T8** | 工具链硬门禁：configure 阶段 LLVM 版本失败、macOS 进 gate | toolchain | 跨平台 | 待 |
| **T14** | LICENSE / 治理 | Lead（需所有者拍板） | 生态 | **阻塞** |
| **T5** | 自举 IR 正确性：f64 负号 / `alias.Type` / 字符串路径 import | frontend | 成熟 | 待 |
| **T22** | 单行 `struct { x: i64 }` 解析失败 | frontend | 成熟 | 待裁 |
| **H3/H4/H5/H7** | 空格集合 / 大小写 / 逐字节分类 / `split` 留 `\r` | stdlib | 生态 | 待（PAD 之后，逐条立项） |

---

## 五、执行纪律（从 `docs/TASK_QUEUE.md` 继承，全员适用）

1. **串行**：一个团队同一时间只跑一个任务，走完【方案评审→开发测试→验收→发布】才领下一个。
2. **证据只对被量的那棵树有效**：出读数前先贴 `rebuild-stage0.ps1 -Check` 的 verdict，并注明 `dist/miko.exe` 是用哪棵树建的。
3. **「exit 0」不是通过**：自举产物必须经 `clang -c` 校验；stdlib 用例必须三列分别判定。
4. **门槛要能红**：任何新判据必须配负对照，证明它在被测对象坏掉时会响。
5. **说不出「好方案最坏值」与「坏方案最好值」两个锚，就是判据没被校准**（纪律 33）。
6. **绝对量进台账，结构量进闸门**（纪律 13）。会抖的性能门禁两周内会被绕过。
7. **跨后端的缺陷优先于单引擎的缺陷**（纪律 161）。
8. **三引擎一致不是正确性证据**，只是一个假设被贯彻了三遍（纪律 54）。
9. **不要让一个任务同时承担两件事的判据** —— 会让一条红说错名字（纪律 68）。
10. **PowerShell 变量名大小写不敏感**：内部变量不得复用强类型参数名。

---

## 六、环境事实（新成员必读）

- `tools/run-in-vs-env.ps1` 的 `-Target` **相对主树解析**，不是相对 `-RepoRoot`。在 worktree 里跑必须传绝对路径。
- 裸 shell 里 clang 报 `stdio.h not found`；`$env:TMP`/`$env:TEMP` 必须指向可写目录。两者缺一，自举链接就失败。跑门禁一律套 `run-in-vs-env.ps1`。
- `--opt` 默认 **0**，`miko-link.bat` 默认 **`-O2`**。两条路径默认档不同，基准必须显式写 `--opt 2`。
- `dist/miko.exe` 不在版本控制，每个新 worktree 都要 `rebuild-stage0.ps1`。
- 对照工具链本机可用：`go 1.25.6` / `rustc 1.98.0` / `gcc 15.2.0` / `clang 22.1.8`。
