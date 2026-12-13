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

### T85 —— `runtime_gc_objects.c` 在 `runtime-resource-test` 里 exit=3，单独运行却 pass

**归属：runtime**。Lead 在合并 `fda26c0` 后发现。

**症状**（`tools/runtime-resource-test.ps1`，索引 5）：

```
DIAG test=0 exit=0 out=[runtime-resource: pass]
DIAG test=1 exit=0 out=[runtime-resource-threads: pass]
DIAG test=2 exit=0 out=[runtime-mutex: pass]
DIAG test=3 exit=0 out=[runtime-thread: pass]
DIAG test=4 exit=0 out=[gc-threads: pass]
DIAG test=5 exit=3 out=[]          ← runtime_gc_objects.c，无输出
```

**退出码 3 的确切来源**（`tests/runtime_gc_objects.c:35`）：

```c
if (strcmp(first->name, "node") != 0 || second->next != first) return 3;
```

`miko_gc_collect_now()` 之后断言「`first->name` 仍是 `"node"`」且「`second->next` 仍指向 `first`」。返回 3 意味着**其中之一不成立**——`first` 或 `second` 被回收了。

**已知的排除项**（都实测过）：

| 假设 | 验证 | 结论 |
|---|---|---|
| 优化级别 | `-O0/-O1/-O2/-O3` 各 6 次，**全部 0** | 排除 |
| 工作目录 | 仓库根 / `out` / `tests` 各 4 次，**全部 0** | 排除 |
| `MIKO_GC_STRESS` | 带与不带，各 **0** | 排除 |
| `fda26c0` 改了索引 5 之前的测试 | `git show --stat` 只新增索引 12；test 0–4 未变 | 排除 |
| `runtime_gc_objects.c` 本身被改 | 最后改动 `8a16264`，早于本轮 | 排除 |

**所以：同一个源、同一个 `-O2`、同一个工作目录，单独跑 6/6 通过，在脚本里跑 1/1 失败。** 差别只剩「脚本在 test 0–4 之后运行它」。

**最可能的机制**（与 T84 同族）：这是**保守栈扫描看不到寄存器里的引用**的第二个实例，而 `runtime_gc_objects.c` 是它最小的可复现体。

```c
Node* first  = miko_gc_alloc_object(...);   // 局部变量，可能在寄存器
Node* second = miko_gc_alloc_object(...);   // 同上
first->next  = second;
second->next = first;
miko_gc_collect_now();                       // 保守扫描栈 + spill
if (strcmp(first->name, "node") != 0 || second->next != first) return 3;
```

`second->next` 要读 `second`，`strcmp` 要读 `first`。**若 `first` 或 `second` 在 collect 时只存在于寄存器**（没有 spill 到栈），保守扫描看不见它们，两个对象都成垃圾被回收。

**为什么「第一次 vs 后续」不同**：`rebuild5.ps1` 实测到过 `首次 exit=0、后续 5 次 exit=3`。寄存器的分配取决于进程初始状态（环境块、加载器布局），这在同一次会话内可以稳定，跨进程可以变化。

**判据方向**：
1. **不要用「跑 N 次看几次失败」**——那不可靠，今天已经证明它会给出两组不同的敏感条件。
2. **让它确定性红**：在 `miko_gc_collect_now()` 前后把 `first`/`second` 写进一个 `volatile` 数组，断言 `miko_gc_freed_count()` 的增量；或者反过来，用一个**故意不写回栈**的构造证明它必红。
3. **修复方向不在测试里，在收集器**：`miko_gc_collect_now()` 是显式调用，`miko_gc_safepoint` 存在——**检查 safepoint 是否要求调用方 spill 活跃指针**。若没有，这是收集器的契约缺口，不是测试的写法问题。
4. **反向约束**：修好后 `43` 与 `47` 也应一并稳定（同族）。若只稳定了这个而那两个仍抖，说明还有第二个缺口。

**与 T84 的关系**：**同族，同一个机制的两个实例**。建议合并排查——这条比 `43` 更小、更快、输出更少，是更好的起点。

---

### T84 —— `43_vec_string_across_gc` 间歇性读已释放内存：**机制未定位**（队列项，不进台账）

**归属：runtime**。状态：**未定位，已知形态，不可预测**。

**症状**：cpp 列输出 `175 / 0 / 7 / 441`（正确）或 `-6944656592455360536 / <二进制垃圾> / <二进制垃圾> / 441`（读已释放内存）。

**2026-12-13 一天之内，Lead 与 runtime 各自给出过一个诊断，都被推翻了**：

| 诊断 | 提出者 | 推翻方式 |
|---|---|---|
| `miko_gc_mark` 的 `- 1` 是指针算术，多退 585 字节 | Lead | 用真实 `MikoGcBlock` 复验：`(MikoGcBlock*)(x - 16) - 1 == x - 16 - 40`，**代码是对的**。错在 Lead 的探针把强转写在了不同位置 |
| 进程启动方式（相对 vs 绝对路径） | runtime | Lead 用 `Start-Process`+文件重定向+逐字节比较复现不出 |

**现有最可靠的事实：对齐敏感，非单调。**

Lead 独立实验（同一二进制，只改 exe 文件名长度，`Start-Process` + 文件重定向 + 逐字节比较，每长度 6 次）：

```
长度:  5     11    16    20    28    32    40
失败: 0/6   0/6   0/6   5/6   1/6   1/6   0/6
```

runtime 在同一台机器上测到的是「11 最敏感、16 起消失」——**两组敏感长度不同**。这本身说明触发条件不是「长度」这个可测量，而是它造成的二级效应（栈对齐或分配器状态）。

**为什么它进队列而不进 `known-defects.psd1`**：
- 台账的语义是「已知形态、等修复」，判据能在修复后验证；
- 一个自己都预测不了何时红的判据，红的时候没人能判断是真缺陷还是碰到了某个长度；
- 更关键：它会随机器抖动，形成一条有人维护的豁免——纪律 13 的形态。

**它现在红着，这是诚实状态。** 不许用 `hold`、短路径、或任何「让它暂时绿」的办法收口。

**清除条件**：找到机制，而不是找到一次复现。

---

### T82 —— `char_at` 不走内联，字符串逐字符访问慢 **6.7 倍**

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
| **T85** | `runtime_gc_objects.c` 在 harness 里 exit=3、单独跑 pass —— **保守栈扫描的第二个实例，最小可复现体** | runtime | 成熟（正确性，与 T84 同族） | **待（优先于 T84，是更好的起点）** |
| **T84** | `43_vec_string_across_gc` 间歇性 UAF，**机制未定位**（对齐敏感，非单调） | runtime | 成熟（正确性，不可预测） | **队列项，不进台账，现在红着** |
| **T82** | `char_at` 不内联，字符串访问慢 **6.7×** | runtime | 高性能（有确定判据） | **待（下轮首要）** |
| **T81** | `type-matrix.ps1` 多配置布局下静默选错编译器（报 0/16 而非报错） | toolchain | 成熟（验收可信度） | **✅ 2026-12-13 `1c9a449`** |
| **T78** | **self 窄化通路不存在**（`tc_compatible:1463` 任意数值互相容） | frontend | 成熟（正确性，最高） | **并入 T55 方案，独立验收** |
| **T79** | 静态范围检查只覆盖正数半边（所有负数不被检查） | frontend | 成熟（正确性） | **并入 T55 方案，独立验收** |
| **T80** | self 一元负号抬高运算宽度到 i64，**绕过已落地的 i32 回绕** | runtime | 成熟（正确性，能绕过已发布语义） | **待（frontend 本轮之后第一优先）** |
| **T77** | `let sum = 0` 推断成 i32，累加静默回绕 | frontend | 成熟（正确性） | **待方案（下一轮）** |
| **T55** | 声明返回类型不被强制 | frontend | 成熟（类型健全性） | **本轮进行中** |
| **T12A** | GC 自适应阈值：`L/T + 1` 吞吐崩塌 | runtime | 高性能 | **本轮进行中** |
| **BENCH** | 跨语言基准：让「高性能」有对外数字 | toolchain | 高性能（可证明性） | **本轮进行中** |
| **PAD** | `pad_start` 宽度公式错（纯 ASCII 就错） | stdlib | 生态（可用性） | **本轮进行中** |
| **T47b** | 含托管指针的结构体数组必须被拒绝（而非算错） | frontend+runtime | 成熟（正确性） | 待（T47a 之后） |
| **T16b** | `vec` 缓冲区永不回收（F5） | runtime | 高性能 | 待（T12A 之后） |
| **T73** | self 不拒绝同块 `let` 重名（另两引擎拒绝） | frontend | 成熟（一致性） | 待 |
| **P0-STD-003** | self 后端不支持 `vec<T>` ⇒ 编不了 `collections.miko`/`string.miko` | runtime | 成熟（自举范围） | 待（最大单点） |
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
