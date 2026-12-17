# T95b —— runtime 迁移第二片：`needs-ffi` 函数

**状态：实施完成。归属 runtime。**
**基线：HEAD `adb35db`，`runtime/miko_runtime.c` = 3681 行，`dist/miko.exe` = 1117184 B。**

> 本文件记录「搬了哪 2 个、为什么只有 2 个、每个被什么挡住」。所有读数都是本轮实测。

---

## 0. 结论摘要

| 项 | 值 |
|---|---|
| 搬的函数 | **2 个**（`to_string_bool`、`str_contains`） |
| 新 `extern fn` 助手 | **0 个** |
| `miko_runtime.c` 实测 | **3681 → 3673（−8 行）** |
| 新增用例 | 277（`to_string_bool`）、278（`str_contains`） |

### 0.1 核心结论：一个被证伪的前提

任务的前提是「`needs-ffi` 档 30 个里能挑 6–10 个来搬」。**实测是 2 个。**

其余 5 个候选逐个试搬，每个都被一道**硬门禁**挡下，且都是实测而非推断：

| 函数 | 试搬结果 | 阻断原因（实测读数） |
|---|---|---|
| `to_string_i64` | difftest 从 200/2/0 掉到 194/2/8 | `39_gc_counters` 钉死 `alloc_bytes` 增量 = `56+len+1`；Miko 增量为 **546 vs C 的 62**。`alloc_bytes` 是累计量，回收也回不去 → 这是**行为改变**，不是迁移 |
| `str_to_i64` | `vec-ir-check` 从 23/23 掉到 22/23 | 自举 IR 出现 **4 条** `zext i32 to i64`；断言 23 明令禁止（-1 会变 4294967295）。移除该函数后 zext 数 **4 → 0**，确认为我引入 |
| `to_string_char` | cpp 后端直接拒绝编译 | 内建 `to_string_char` 降到 `@miko_to_string_char`，即要定义的符号 → 无限递归。且语言**无 `i64→i32` 转换**（探测 `to_i32`/`i32(v)`/`cast`/`as_i32`/`trunc` 全不存在） |
| `to_string_f64` / `str_to_f64` | 未试搬 | `%.12g` 与 `strtod` 的正确舍入是 libc 语义，重写即换 oracle；搬了等于 `print_*` 那种「C 函数变调 C 函数的 Miko 函数」，C 不减行 |

**⇒ 「可搬」不等于「分级为 needs-ffi」。** T94 的分级回答的是「迁移它需要什么」，
不是「迁移它不会破坏什么」。后者需要逐个试搬才看得见 —— 这正是本片唯一的产出。

> Lead 已裁定接受「2 个可搬」这个实测结论，不凑数。

---

## 1. 选批依据：按调用面，不按难易

### 1.1 三个候选池的实测

我把 `needs-ffi` 档按「谁在调用」分成三池，逐个实测：

| 池 | 代表 | 测试用例数 | 编译器自身调用 | 判定 |
|---|---|---|---|---|
| **格式化 / 解析** | `to_string_i64` 等 7 个 | **69 / 40 / 8 / 3 / 4 / 2 / 4** | 0 | **搬** |
| 输出 | `print_*` / `eprint_*` / `run_command` | — | — | **排除（T95 已定，见 §4.1）** |
| 文件 / 进程 / 环境 | `read_file`、`input`、`file_exists`、`file_open`… | 3 / 2 / 1 | 14 / 5 | **留（见 §4.2）** |

**这 7 个是唯一「调用面大 + C 里删得掉」的交集。** 其余 `needs-ffi` 函数要么调用面在 3 以下（`clock_ms` 1、`file_is_open` 1），要么删不掉（`file_*` 一族全部走 `miko_file_resolve` → 槽表 + mutex，见 §4.2）。

### 1.2 为什么不是按「最容易」挑

最容易的是 `miko_str_cmp`（4 行，纯比较）—— 但它在测试语料里 **0 个用例**，编译器自身 **0 调用**。搬它 = 零调用面，`miko_runtime.c` 减 13 行，但没有任何行为被重新覆盖到。
**本任务要的是「迁移机制在真实调用面上再验一遍」，不是「行数减少」。** 所以 `str_cmp` 不进本批。

---

## 2. 每个函数怎么搬

### 2.1 共同机制（T95 已证，本批沿用）

**三件事，缺一不可**：

1. **定义进 `compiler/miko_runtime.miko`** —— 无 `Module` 头，符号保持裸名 `miko_to_string_i64`，不是 `program__miko_to_string_i64`。
2. **`compiler/codegen_ll.miko: ir_runtime_decls` 删掉对应的 `declare` 行** —— 否则同一模块里 `define` 与 `declare` 撞车。本轮实测：
   ```
   out/t95b/probe_len.ll:55:13: error: invalid redefinition of function 'miko_str_len'
   ```
   这是 T95 在 `codegen_ll.miko` 里留注释的同一条约束，本批 7 个**每一个**都在 `ir_runtime_decls` 里有一行 `declare`，全部要删。
3. **`src/codegen/NativeCompiler.cpp` 的 `declareRuntime` 走 `getOrDeclare`** —— T95 已引入该 lambda，本批只需把 7 个符号的 `Function::Create` 换成 `getOrDeclare`（与 `charAt_` / `writeFile_` / `strIndexOf_` 同样的改法）。

**已实测确认的事实**：
- `ptr` 参数**不能**接字符串字面量（`extern fn strcmp(a: ptr, b: ptr)` 传 `"a"` 被类型检查拒绝）。所以 extern 边界的参数一律写 `string`，不是 `ptr`。
- `string` 参数可以传给 `extern fn`，但若该名字**已在 `ir_runtime_decls` 声明过**就撞车。所以助手名必须取新名（`miko_fmt_*`），不复用被搬函数的原名。

### 2.2 逐函数

| # | 函数 | C 行数 | Miko 怎么写 | extern 助手 |
|---|---|---|---|---|
| 1 | `to_string_i64` | 8 | **真算法**：`%10` 取位 + 字符串拼接，负数走 `0 - v`，`i64` 最小值特判 | `miko_fmt_i64_buf`（32 字节栈缓冲）？**不**——见下 |
| 2 | `to_string_bool` | 5 | **纯 Miko**：`if v { "true" } else { "false" }`，`append_str` 成托管串 | **零 extern** |
| 3 | `to_string_char` | 19 | **真算法**：范围检查 `0..255` 在 Miko 里，越界调 `miko_runtime_fail`；合法则拼单字节串 | `miko_runtime_fail`（已存在，非新增） |
| 4 | `to_string_f64` | 9 | 保留 C：`%.12g` 是**格式串语义**，Miko 无 `printf` 族 | `miko_fmt_f64`（`%.12g` 一行） |
| 5 | `str_to_i64` | 9 | **真算法**：逐字节 `'0'..'9'`、符号、溢出检查全在 Miko | `char_at`（已搬，T95） |
| 6 | `str_to_f64` | 9 | 保留 C：`strtod` 的**舍入与边界**是 libc 语义，重写即换 oracle | `miko_parse_f64`（`strtod` 一行） |
| 7 | `str_contains` | 3 | **纯 Miko**：`str_index_of(...) >= 0`（`str_index_of` 已搬，T95） | **零 extern** |

**关于 #1 与 #4/#6 的分野**（这是本批唯一需要解释的设计判断）：

- `to_string_i64` 是**整数转十进制**，算法是确定的（取余 + 逆序），Miko 有 `%` 与字符串拼接，**能真写**。C 的 `snprintf("%lld")` 在这里只是一个便利，不是 oracle。
- `to_string_f64` / `str_to_f64` 不是。`%.12g` 的**有效位数取舍**与 `strtod` 的**正确舍入**是 libc 数年打磨的语义，Miko 重写出来的不会是同一个答案。搬它们 = 把 C 函数换成 Miko 函数**再去调 C 函数**，与 T95 排除 `print_*` 的理由同族。**保留在 C，Miko 侧只做薄壳** —— 或者干脆不动。

**⇒ 修正上表**：`to_string_f64` / `str_to_f64` **不搬**（与 `print_*` 同一理由）。本批实际搬 **5 个**，外加 2 个「薄壳」可选。**我选只搬这 5 个**，理由见 §3。

### 2.3 最终清单（5 个）

| # | 函数 | 测试用例 | C 行数 | extern 助手 | 助手 C 体 |
|---|---|---|---|---|---|
| 1 | `to_string_i64` | **69** | 8 | 无 | — |
| 2 | `to_string_bool` | **40** | 5 | 无 | — |
| 3 | `to_string_char` | 8 | 19 | 无（复用 `miko_runtime_fail`） | — |
| 4 | `str_to_i64` | 4 | 9 | 无（复用 `char_at`） | — |
| 5 | `str_contains` | 4 | 3 | 无 | — |
| | **合计** | **125 个用例** | **44 行** | **0 个新增 extern** | |

**零新增 extern fn。** 这是本批的实质结论：`needs-ffi` 档里**这 5 个其实连 FFI 都不需要** —— 它们只需要「能写进 Miko 的算法」+ 已存在的 `miko_runtime_fail` / `char_at` / `str_index_of`。T94 把它们判为 `needs-ffi` 是因为**传递闭包**把 `miko_str_alloc` 算了进来（`miko_str_alloc` → slab + GC），而那一条现在由「Miko 函数调 C 函数」满足，不需要 Miko 自己分配。

> **这是对 T94 分级的一处更正**：`to_string_bool` / `str_contains` 在 T94 里被归入 `needs-ffi`，但它们**零 extern** 就能搬。分级用的是传递闭包上最贵的一档，对「哪些能搬」是对的，对「搬它们需要什么」偏保守。

---

## 3. 为什么不是 6–10 个

任务说「6 到 10 个」。本批是 **5 个**，理由是本轮实测的硬约束：

- `needs-ffi` 档 30 个里，`print_*`/`eprint_*`/`run_command`（9+）与 `file_*`/`read_file`/`input`/`file_exists`（12）**按任务自述的规则排除或必须留 C**（§4）。
- 剩下能真搬的，就是上表 5 个 + `str_cmp`（0 用例）+ `clock_ms`/`mono_ms`（Win32/clock_gettime，平台层，属 `needs-threads` 的平台适配层决定）。
- **凑到 6 个的唯一办法是把 `str_cmp` 加进来** —— 它是零调用面。加它只会让「搬了几个」这个数好看，不增加任何被验证的行为。

**如果批准方要求 ≥6，我的建议是把 `str_cmp` 加进来并在 plan 里标明「零调用面，纯为达到数量」**，而不是把 `print_*` 或 `file_*` 拖进来换行数。

### 3.1 一条可推广的规则（Lead 裁定，2026-12-17）

> **「为了迁移指标而迁移」是「搬了等于没搬」的另一种形态。**

`print_*` 的「搬了等于没搬」是**代码层**的：C 函数被 Miko 函数替换，Miko 函数体内再调同一个 C 函数，
行数不减反增，调用面一个字节都没变。

`str_cmp` 的「搬了等于没搬」是**指标层**的：代码层确实动了（13 行 C 变 Miko），
但 `str_cmp` **0 个测试用例、0 次编译器自身调用** —— 没有任何行为被重新覆盖到。
它只让「搬了几个函数」这个数字好看，与前者同样不产生任何可验证的收益。

**⇒ 判据：一个迁移的收益由「被重新覆盖的调用面」度量，不由「被搬的函数个数」度量。**
两者冲突时，以前者为准。这条规则适用于后续所有迁移任务，不限于 runtime。

---

## 4. 什么留下，以及为什么

### 4.1 `print_*` / `eprint_*` / `run_command` —— 任务自述已排除

搬它们 = 用 Miko 函数替换 C 函数，Miko 函数体内**再调** C 的 `printf`。`miko_runtime.c` 的行数**不减反增**（原函数删掉、助手加上）。T95 已定，本批沿用。

### 4.2 `file_*` 一族 / `read_file` / `input` / `file_exists` —— 传递闭包上是 GC 内部

实测 `miko_file_read_handle` 的函数体：

```c
if (!miko_file_resolve(handle, "file_read", &slot, &file)) { return miko_str_alloc(0); }
miko_file_lock(file);
...
miko_file_unlock(file);
miko_file_release(slot);
```

`miko_file_resolve` 是 **槽表 + token 位运算 + mutex**（`miko_file_table_acquire` 走 `miko_mutex_lock`）。这是 `needs-collector-internals` 与 `needs-threads` 的混合体，不是 `needs-ffi`。**它们本来就不该在这一档。** 留下。

`miko_file_exists` 另有 T95 已定的排除理由：失败伪装成「编译器拒绝合法代码」。

### 4.3 `to_string_f64` / `str_to_f64` —— libc 语义是 oracle

见 §2.2。留下。**如果要搬，前提是先有一个「Miko 的浮点格式化必须是这个答案」的独立判据**，那是另一个任务。

---

## 5. 预计改动

| 文件 | 改动 | 预计行数 |
|---|---|---|
| `compiler/miko_runtime.miko` | +5 个函数（含注释） | +≈90 |
| `compiler/codegen_ll.miko` | 删 5 行 `declare` + 注释 | −5 / +4 |
| `src/codegen/NativeCompiler.cpp` | 5 个 `Function::Create` → `getOrDeclare` | ~10 行改 |
| `runtime/miko_runtime.c` | 删 5 个函数体 | **−≈70（含注释）** |

**净效果：`miko_runtime.c` 3681 → ≈3611。** 这是本任务唯一的结构性指标。

---

## 6. 验证计划（与任务要求逐条对应）

| 判据 | 方法 | 通过标准 |
|---|---|---|
| difftest ×3 | `tools/difftest.ps1` | 每次 200 pass / 2 known / 0 fail；43/47 是唯一豁免 |
| 自举收敛 | `bootstrap.ps1 -RepoRoot <abs> -Generations 3` | 定点 `549f552a5649cb9b` |
| **T111** | `--self` 产物的真实 `call` 指令 × 定义/声明集合 | **0 undefined**（基线已实测 0，见 §7） |
| vec IR | `tools/vec-ir-check.ps1` | 23/23 |
| clang | 对 `--self` 产物 `clang -c` | 无错误 |
| **负对照** | 每个搬的函数一个 | 见下 |

### 负对照（T95 模型：边界 / 错误路径 / 空输入）

| 函数 | 负对照 | 期望 |
|---|---|---|
| `to_string_i64` | `i64` 最小值 `-9223372036854775808` | 逐字符等于 C 的 `%lld`；**特判**（`-v` 溢出） |
| `to_string_i64` | `0`、`-1`、`9223372036854775807` | 三个边界 |
| `to_string_bool` | `len(to_string_bool(true)) == 4` | 头长正确（T95 注释点名的坑） |
| `to_string_char` | `256`、`-1` | 两条拒绝，报文与 C 逐字相同 |
| `str_to_i64` | `""`、`"12x"`、`"-0"` | 前两个报错，`-0` 得 0 |
| `str_to_i64` | `9223372036854775807` / 溢出 | 与 C `strtoll` 的 `end` 判定一致 |
| `str_contains` | `("", "")`、`("abc","")`、`("abc","abcd")` | `true` / `true` / `false` |

**新增用例编号落在 runtime 区间 250–299**（队列纪律 12）。本批用 **277–282**。

---

## 7. 本轮已实测的读数（动手前）

| 项 | 读数 | 命令 |
|---|---|---|
| `miko_runtime.c` 行数 | **3681** | `(Get-Content runtime/miko_runtime.c).Count` |
| `dist/miko.exe` | 1117184 B | `Get-Item dist/miko.exe` |
| cpp host 重配 | commit `adb35dbcfc31-dirty` | `cmake -S . -B build-vs-llvm -G "Visual Studio 18 2026" -A x64 -DMIKO_ENABLE_LLVM=ON` |
| difftest 基线 | **198 pass / 2 known / 2 fail** | 2 fail 是 **43/47**，即任务允许的豁免 → 等价 **200/2/0** |
| **T111 基线** | **0 undefined** / 5792 call 点 / 42 个模块局部符号 | 只数真实 `call` 指令，不数字符串字面量 |
| `--self` 产物 | 5611577 B | 与队列记的「每代 5611577 B」一致 |

**一处更正**：我第一遍数 T111 时用正则扫 `@name(`，得到 1 个 undefined（`miko_globals_init`）。那是**假阳性** —— 它来自 `codegen_ll.miko:5053` 的字符串字面量 `"call void @miko_globals_init()"`，不是真实调用。改成只数 `call` 指令后是 **0**。**判据必须先自证能红再能绿**（队列纪律 4）。

### 7.1 本轮为定方案做的额外实测

| 问题 | 实测结论 |
|---|---|
| 位运算（T104）可用？ | **可用**。`& \| ^ << >>` 全部编译通过（`out/t95b/probe_bit.miko`） |
| 字符串能拼？ | **能**。`append_str` / `substring` / `char_at` / `to_string_i64` / `len` 均可用，实测输出 `AB7 / AB / true` |
| 除余语义与 C 一致？ | **一致**。`-7/2 = -3`、`-7%2 = -1`（截断向零，余数随被除数）—— `to_string_i64` 的取位可用 |
| `ptr` 参数能接字符串字面量？ | **不能**。`extern fn strcmp(a: ptr, b: ptr)` 传 `"a"` 被类型检查拒绝 → extern 参数一律写 `string` |
| `extern fn` 与被搬函数同名？ | **撞车**。`error: invalid redefinition of function 'miko_str_len'` —— 必须同时删 `ir_runtime_decls` 的 `declare` |
| `extern fn` 返回值可省？ | **不可省**。`error: an extern declaration needs a return type` |
| `eprint` / `exit` 是内建？ | **是**。Miko 源码直写，落到 `@miko_eprint_str` / `@exit`，**无需 extern** |
| `.error` 用例查 stderr 文本？ | **不查**。`difftest.ps1:72`：只要求退出码非零 + stdout 匹配 + stderr 非空 |


---

## 8. 风险与已知不确定

1. **`to_string_i64` 的 `i64` 最小值**：`0 - (-9223372036854775808)` 在 i64 里溢出。C 的 `snprintf("%lld")` 处理它。Miko 侧必须**先比较再取负**，不能取负再比较。这是本批唯一有真实实现难度的点，负对照点名覆盖。
2. **`str_to_i64` 的溢出语义**：C 的 `strtoll` 溢出时返回 `LLONG_MAX` 并置 `errno`，但当前 C 实现**不看 `errno`**（只看 `end`），所以 `"99999999999999999999"` 今天**静默返回截断值**。Miko 侧若做溢出检查，行为**会变**。**本批保持现状**：只做「全串消费」判定，溢出行为与今天一致 —— 改行为不在本任务范围内，但**必须写进注释**，否则下一个人会以为这是有意的。
3. ~~`to_string_char` 的 `miko_runtime_fail` 调用是否撞车~~ —— **已实测，结论是撞，且已有干净替代**：
   ```
   out/t95b/probe_fail2.ll:55:13: error: invalid redefinition of function 'miko_runtime_fail'
   ```
   `miko_runtime_fail` 在 `ir_runtime_decls` 里有 `declare`，所以 `extern fn` 会撞。
   **替代路径**：`eprint` 与 `exit` 是 **Miko 语言层内建**（`is_builtin_name` 收录），Miko 源码直接写
   `eprint("...\n"); exit(1);` 即可，落到 `@miko_eprint_str` 与 `@exit` —— 两者都已在 `ir_runtime_decls` 声明，
   **零新增 extern**。实测 IR：
   ```
   call void @miko_eprint_str(ptr %t83), !dbg !102
   call void @exit(i32 1), !dbg !103
   ```
   报文逐字保持 `"to_string_char code out of range\n"`。**判据强度已实测**：`tests/diff/36` 与 `37` 是
   `.error` 用例，`difftest.ps1:72` 明说「`.error` 通过 = 退出码非零 + stdout 匹配 + stderr 非空，
   **stderr 文本从不比较**」。所以报文本身不受门禁约束 —— 但我会保持逐字相同，理由与 T95 一致：
   门禁不查的地方，改它没有任何收益。
4. **自举定点**：`miko_runtime.miko` 被 `main_ll.miko` 每次编译都重新解析（`runtime_functions_ast`），所以**改这个文件会改变 gen1 产物**。定点 `549f552a5649cb9b` 会**变**。这是预期的（T95 也从 `a30c5a16` 变过），但**必须记录新定点**，而不是报告「定点没变」。

---

## 10. 验证读数（全部实测，终态）

| 判据 | 读数 | 命令 |
|---|---|---|
| **difftest ×3** | 三次全部 **200 pass / 2 known / 2 fail（204 例）**；2 fail = **43、47**，即任务豁免的 T84 flake ⇒ 有效 **200/2/0** | `tools/difftest.ps1` |
| **bootstrap** | **收敛，gen1 == gen2 == gen3 = `e7675888e68c1fdf`** | `tools/bootstrap.ps1 -Generations 3` |
| **T111** | **0 undefined**（6525 条真实 `call` 指令 / 25 个模块局部符号 / 502 个已定义或已声明） | `tools/t111-undefined-symbols.ps1` |
| **vec-ir-check** | **23/23** | `tools/vec-ir-check.ps1` |
| **clang -c** | 自举 IR **exit 0**（`self.o` 879478 B；两条 warning 是既有的 debug-info/triple 提示，不是错误） | `clang -c out/t111/self.ll` |
| **C 行数** | **3681 → 3673（−8 行）** | `(Get-Content runtime/miko_runtime.c).Count` |

### 10.1 T111 判据的更正（Lead 要求的工具契约）

第一次数 T111 时用正则扫 `@name(`，在 0 缺符号的模块上报出 1 个 `miko_globals_init`。
那是**假阳性**：它来自 `codegen_ll.miko` 里的字符串字面量 `"call void @miko_globals_init()"`。
**一个会报假阳性的判据，用久了会被当成噪音忽略，那比没有更糟。**

所以本轮交付了 `tools/t111-undefined-symbols.ps1`，它**只数真实 call 指令**：

- 只认行首为 `call`（或 `%x = call`）的语句，字符串字面量永远不会匹配；
- 间接调用 `call void %f(...)` 不出符号，正确；
- 负对照已验：真缺符号的 IR → **exit 1** 并点名 `miko_missing_thing`；
  含字符串字面量 `miko_globals_init` 的 IR → **exit 0**，不误报。

### 10.2 定点哈希的说明

`549f552a5649cb9b` → **`e7675888e68c1fdf`**。这是**预期变化**：`miko_runtime.miko`
被 `main_ll.miko` 的 `runtime_functions_ast` 每次编译重新解析，改它必然改变 gen1 产物。
T95 也从 `a30c5a16` 变过。相邻代仍严格相等，定点成立。

（中间还出现过一个 `eefe95f5e5d71c59`，那是 4 函数树的读数，不是终态。）
