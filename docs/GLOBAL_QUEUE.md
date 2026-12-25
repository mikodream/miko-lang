# 全局待办任务队列（Lead 维护）

> 本文件是项目唯一的任务排序来源。Lead 每完成一轮验收与发布后重写本文件。
>
> **排序原则**：编译器核心基础能力 > C/C++ 组件迁移 > 自举流水线 > 自举闭环验证 > 工具链/标准库/稳定性/文档。

---

## 零、完全自举路线图（2026-12-24 立项，取代下文散落的排期）

**范围已由项目所有者确定三项**：解释器算自举范围（用 Miko 重写）；采用「用 Miko 写的最小
后端」而非种子二进制；C++ 实现最终删除。本节是这三条决定的执行序，下文的历史表格保留作
记录，但**排期以本节为准**。

### 阶段 A —— 修地基（只产出判断，不写产品代码）

| # | 任务 | 产出 | 状态 |
|---|---|---|---|
| A1 | 修正本文件失效状态 | T104/T105 标为已完成；T96/T97 从「阻塞」改为「可搬 + shim 划分」；T98 顾虑改写 | **✅ 本轮完成** |
| A2 | C 符号分类表 | 每符号标 `可搬` / `平台shim` / `永久边界`，只对「可搬」开工 | **✅ 本轮完成，见下** |
| A3 | 实测自编译栈深 | 判定 T117c/d/e/f、T121、T122 是真阻塞还是伪问题 | **✅ 本轮完成，结论见下** |

### A3 结果：六项递归任务都不是自举的阻塞

队列把这六项当成阻塞，但那些天花板是在**生成的极端源**上量的，没人检查过编译器
自己的源码是否接近它。用两条独立证据回答：

**证据一：源码实测深度 vs 天花板**（新工具 `tools/a3-selfcompile-depth.ps1`，
从 token 流算嵌套深度，不编译探针）

| 形状 | 源码实测 | 天花板 | 比值 | 判定 |
|---|---|---|---|---|
| paren | 83 | 259 | 0.32 | FAR-BELOW |
| index | 11 | 79 | 0.14 | FAR-BELOW |
| binary | 8 | 214 | 0.04 | FAR-BELOW |
| typname | 88 | 3371 | 0.03 | FAR-BELOW |

最深处分别在 `codegen_c.miko`（paren）、`main_ll.miko`（index/typname）、
`codegen_ll.miko`（binary）。14 个文件 17560 行里，没有任何一处超过天花板的 1/3。

**证据二：它已经在做了。** `bootstrap.ps1` 的 `StartCompiler` 默认就是 `dist/miko.exe`，
也就是 self 编译器用 `--self` 编译 `compiler/` 下的源码；实测 gen1/gen2/gen3 各
140/140，fixed point `8ad11a69188b8b54`，`converged`。递归深度若是阻塞，这一步根本
不会成功——不是理论推断，是已跑通的事实。

**这条证据的限定**：它证明的是「self 前端能处理自己的源码」，不是「已无需外部工具」。
`--self` 产出 IR 后仍由 **clang 负责汇编与链接**，并链接 `runtime/miko_runtime.c`。
所以 A3 回答的是递归深度问题，**不能**被引用为点火链已打通的证据——那是阶段 E 的事。

**结论**：T117c/d/e/f、T121、T122 从「自举阻塞」降级为「输入健壮性」——它们是真实缺陷
（深层嵌套的源确实会崩），但与自举无关，不应排在阶段 A–G 的关键路径上。这也解释了
为什么它们挂了很久却无人处理：它们从来没有挡住过任何东西。

**这个结论的边界**，避免被过度引用：它说明的是**当前**源码深度安全，不是「递归永远
安全」。如果未来引入深层嵌套的生成代码或更复杂的表达式，比值会变。工具留在仓库里，
改动 compiler/ 后可以重跑。

### A2 结果：真实数字是 86，不是 79

先修了量尺。`tools/runtime-symbol-audit.ps1` 与 `runtime-migration-gate.ps1` 的原正则
**同时**有两个缺陷，合起来会让分类表建立在错误的集合上：

1. **把声明算成定义**。`runtime/miko_runtime.c` 里有 `void miko_gc_mark(void* object);`，
   它存在只是为了让 C 调用 Miko 的定义。旧正则把它算成 C 定义，于是**一个已完全迁移的
   符号看起来没迁移**。
2. **只认六种返回类型**（`char*`/`void`/`int`/`long long`/`double`/`unsigned long long`）。
   返回 `void*`、`MikoFile*`、`MikoMutex*`、`MikoThread*` 的 8 个定义对它**完全不可见**：
   `miko_file_open`、`miko_file_read`、`miko_file_write`、`miko_gc_alloc_object`、
   `miko_mutex_create`、`miko_thread_create`、`miko_vec_new`、`miko_vec_reserve`。
   对门禁来说这不只是漏数——**它无法证明一个定义已经消失**。

两个脚本现在共用同一条规则：参数表后跟 `{` 才算定义，后跟 `;` 只是声明；并排除 `static`。
门禁另外改为同时读 `miko_runtime.miko` 与 `miko_gc.miko`（`miko_gc_mark` 的定义在后者的
里，只读前者会误报未迁移）。验证：4 个已迁移符号在两侧模块均通过，`miko_vec_new` 与
`miko_file_open`（指针返回类）都被正确拒绝。

**修正后：86 个非 static C 定义 / 12 个 Miko 定义 / 0 重复 / 4 个纯声明**
（`miko_gc_mark`、`miko_gc_slab_chunk_of`、`miko_gc_slab_class_of`、`miko_slab_alloc`——
它们的唯一函数体在 Miko）。

### 86 个符号的分类（按「Miko 能否表达」判，不按前缀）

分桶是**算出来的**，不是估的：每一桶列出符号名，脚本核对 `claimed + movable == 86`。
中途修正过两次——第一版把 `miko_file_*` 写成 10 个（实为 13），把「可搬」写成 34 个
（实为 18），那份草稿会让阶段 F 多排 16 个本不属于它的符号。

| 分类 | 数量 | 判据 |
|---|---|---|
| **永久边界** | 16 | `miko_print_*`(5)、`miko_eprint_*`(2)、`miko_runtime_fail`、`miko_runtime_error`、`miko_mutex_*`(4)、`miko_thread_*`(3)。写字节给 OS 或线程/互斥；Miko 无对应拼写，搬了只是把同一段 C 挪个位置 |
| **必须留 C** | 1 | `miko_str_len`。`len()` 直接 lowering 到它；Miko 定义会无限递归 |
| **宿主分配/OS 栈** | 6 | `miko_gc_alloc_object`、`miko_gc_register_root_range`、`miko_gc_safepoint`、`miko_gc_scan_vec`、`miko_gc_thread_register`、`miko_gc_thread_unregister`。需要 malloc、全局区地址、线程身份或回调 ABI |
| **文件句柄适配** | 13 | `miko_file_*` 全体。`FILE*` 不可用 Miko 表达；**策略已迁**，这批是适配层 |
| **需补原语** | 2 | `miko_to_string_f64`、`miko_str_to_f64`。`%.12g` 与 `strtod` 是宿主策略 |
| **宿主状态** | 12 | 时钟(`miko_clock_ms`/`miko_mono_ms`)、PRNG(`miko_seed_i64`/`miko_rand_i64`)、argv(`miko_arg_at`/`miko_arg_count`/`miko_set_args`)、GC 触发与报告(`miko_gc_collect_now`/`miko_gc_debug_report`/`miko_gc_stat*`) |
| **GC 计数器** | 18 | `miko_gc_addr_index_*`(4)、`miko_gc_freed_count`、`miko_gc_live_longs`、`miko_gc_run_count`、`miko_gc_slab_*`(11)。读整数；本身可搬，但要先决定计数器归属 |
| **可搬** | 18 | 见下 |

**可搬的 18 个**：`miko_char_at_byte`、`miko_char_at_fail`、`miko_str_alloc`、`miko_str_concat`、
`miko_str_append`、`miko_str_set_byte`、`miko_str_set_byte_i32`、`miko_str_payload_offset`、
`miko_str_adopt_public`、`miko_substring`、`miko_vec_new`、`miko_vec_reserve`、
`miko_vec_header_bytes`、`miko_read_file_fail`、`miko_write_file_fail`、`miko_make_parent_dirs`、
`miko_input`、`miko_run_command`。

**注意「可搬 18」比预期小得多**：86 个里 68 个是边界或宿主耦合。这说明「把 C 清零」不是
迁移问题，而是**原语补全**问题——要动的是 `miko_print_*`、`FILE*`、线程、`%.12g` 这些，
它们各自需要新原语，不是把 C 重写成 Miko。

**阶段 F 顺序**：先 `miko_vec_header_bytes`/`miko_str_payload_offset`（常量，零风险），
再 `miko_str_*`（6 个），最后文件策略 3 个（`read_file_fail`/`write_file_fail`/`make_parent_dirs`）。

### B1 状态：T124 已定位为 use-after-free，仍未关闭（2026-12-25）

**已确证的事实**（全部为实测，非推断）：

| 事实 | 证据 |
|---|---|
| 读到的是释放毒值 | `0x9F9F9F9F9F9F9F88`，即 `MIKO_GC_POISON_BYTE` |
| 关闭释放即消失 | `MIKO_GC_NO_FREE=1` 下 47 与 299 都通过 |
| 已加一个真实缺失的根 | `materializeAggregate` 对含托管指针的聚合改用 volatile store，IR 里可见 |
| 该改动的效果 | 同一二进制在固定布局下 8/8 失败 → 0/20 通过 |
| bootstrap 不受影响 | fixed point `8ad11a69188b8b54` 不变（只动 C++ backend） |

**为什么不关闭**：difftest 仍稳定报 DIFF。两个二进制逐字节只差 PE 头的 `TimeDateStamp`(0x88)
与 `CheckSum`(0xD8) 四个字节，`dumpbin /disasm` 22761 行输出完全一致——**代码相同，行为不同**。

我完整复刻了 difftest 的启动路径（同一个 `Invoke-MikoCaptured`、同一份注入环境、
同一个 `WorkingDirectory`、同样的 `TMP`/`TEMP`），结果 0/10 通过；独立 pwsh 宿主 6/6 通过；
但从 WorkDir 启动是 1/10 失败，从 RepoRoot 是 0/10。**失败概率随宿主进程布局浮动**，
而 difftest 恰好是能稳定暴露它的那个布局。

**结论与后续方向**：

1. T124 不是"某处少一个根"，而是**概率依赖堆栈布局的 use-after-free**。
2. 判断修复是否有效只能看 difftest——本地复现器不是证据。这一条要写下来，因为它反直觉。
3. 下一轮应从**收集器本身**查：某些布局下持有活根的栈槽是否落在扫描范围之外，
   而不是继续加 codegen volatile。

### 阶段 B —— GC 与代码生成

| # | 任务 | 理由 | 状态 |
|---|---|---|---|
| B1 | 修 T124 | 有最小复现 `299`；编译器符号表本身就是 `vec<...>`，根不可靠则自编译成功只是没踩中 | 待 |
| B2 | self 补 `vec<string>` | `vec_elem_ir` 只认 i64/i32/char/f64/bool | 待 |
| B3 | struct 字段的 vec 元素类型推断 | 实测 `found ''`；`StringMap` 正是此形 | 待 |

### B2 完成：self 后端支持 `vec<string>`（T125，2026-12-25）

不是"加两个类型分支"那么简单。真正的约束在别处：**tier B 的 vec 头必须由收集器分配**。
元素缓冲区是 `realloc` 出来的、收集器从不看它，所以字符串元素唯一的存活途径是
**头部的 scan 回调**；而 malloc 出来的头对保守栈扫描不可见。

三处改动，第三处是靠测量才找到的：

| 位置 | 改动 |
|---|---|
| `vec_elem_ir` / `vec_elem_size` | `string` 是 `ptr` 元素，stride 8 |
| `emit_vec_new_typed` | 按元素类型选分配器：tier A 走 `miko_vec_new`（逐字节不变），tier B 走 `miko_gc_alloc_object` + `@miko_gc_scan_vec` |
| Let 处理器 | 分支必须放在 **AST 节点**处，不是 `lower_stmt_text`。后者只处理 `ident = ...` 赋值，前两次尝试根本没执行 |

`main_ll` 原本在两处（变量声明、返回类型）拒绝 tier 1 以上。现在只拒 tier 3——那是真边界
（指针元素的偏移只有该类型知道，需要 per-layout 回调）。继续拒绝 tier 2 会是一句后端已经
无法支撑的话。

第三次尝试时诊断输出救了一次：它打印出
`raw_ty=[vec < string >] elem=[string] ty=[ptr]` 而 `vt=[Call vec_new ( )]`，
证明唯一不匹配的是我拿**源码拼写** `vec_new()` 去比对**AST 拼写** `Call vec_new ( )`。

**证据**：

- `300_self_vec_string`：interp/cpp/self 全绿
- `301_self_vec_string_across_gc`：三引擎全绿——32 个字符串跨 20 万次分配仍存活（79/49/217）
- `43_vec_string_across_gc`：self 从 `n/a` 变为通过，声明已扩
- `297`、`350`：同样因能力扩展而扩了声明
- `self-stdlib-gate`：`string` 从 `tier-b-vec` 变为 `environment`——它现在能走到链接，
  只差 `io`/`math` 也已声明的那同一个 `stdio.h` 缺失
- 全量 **222 pass / 4 known / 0 fail**（226 例）

`collections` 仍失败，但原因已经是 B3 而非 tier B：`vec_set` 在 struct 字段上取不到元素类型
（`found ''`）。门禁保留该期望并在失败信息里注明。

### B3 状态：两处真实缺陷已定位，改动回退（2026-12-25）

`302_self_struct_field_vec`（新用例）钉住了形状：`vec_push(h.items, 7)` 在 self 上被拒绝，
cpp 通过。追下去发现**两个**缺陷，不是原以为的一个：

**缺陷一：`vec_call_target` 拿到的是源码文本，却按 token 流解析。**

`group_at(arg_groups, 0)` 返回 `h . items`——空格分隔的源码，不是 `tokenize_flat` 的输出。
单标识符能工作纯属巧合：字符串里没有换行时 `tok_peek` 返回整串，恰好等于名字。
多 token 时 `tok_next` 直接返回缓冲区末尾，`tok_peek` 返回 `""`，于是永远走不到多 token 分支。
诊断打印 `toks=[h . items] t1=[]` 是这条的证据。改成先 `tokenize_flat` 后，错误从
`found ''` 变成 `found 'ptr'`——因为 `parse_place` 报告的 `ty` 是 **IR 形式**（所有 vec 都是
`ptr`），元素类型正是被那次转换丢掉的。改从 struct 表读源类型后，能做到底层 push/len 正确。

**缺陷二（未解决）：struct 字面量初始化后，字段 vec 的写入与读取不是同一个头。**

改成源类型后 `len(h.items)` 与 `len(h.names)` 都正确（2 和 2），但元素读出来是空。
IR 里能看到 `%t1409` 和 `%t1417` 两个 `alloca %struct.Holder`，字面量结果经
`store %struct.Holder %t1416, ptr %t1417` 落到变量槽，后续 GEP 都基于 `%t1417`——
结构本身是自洽的，问题在 push 的元素写入与 index 读取落到了不同位置。

**为什么整段回退**：这个改动还引入了两个回归——`352_h7_lines_iterator` 与
`360_h7_lone_cr_is_content` 在 self 上出现
`error: multiple definition of local value named 'tNNNN'`，正是 `vec_call_target` 注释里
警告过的 temp 号冲突。回退后两者立即恢复通过（已实测）。带着两个回归换一个未完成的特性不划算，
所以 `compiler/codegen_ll.miko` 回到 B2 之后的状态，改动存在 `git stash`（`b3-wip`）。

**留给下一轮的起点**：

1. temp 号冲突的成因要单独查清。`vec_call_target` 的调用方传的是 `second.state`，
   而多 token 分支里再分配 temp 会让两个计数器从同一点并行推进——这与注释描述的历史缺陷同型。
2. 缺陷二需要在 IR 层面对比 push 写入地址与 index 读取地址，而不是读源码。
3. `302` 暂时只声明 `[backends=interp,cpp-llvm]`，self 由 B3 完成后加回。

### 阶段 C —— 语义对齐（两个后端必须是同一门语言）

| # | 任务 | 实测差异 | 状态 |
|---|---|---|---|
| C1 | self 拒绝 `f64` 下标 | cpp 拒绝，self 接受并生成 IR | 待 |
| C2 | T4c `commonType` 同类型短路 | 咬过两次 | 待 |
| C3 | T114 19 个重复私有函数 | — | 待 |
| C4 | T116 `f().field` 两模式不一致 | — | 待 |

### 阶段 D —— Interpreter 用 Miko 重写

`src/runtime/Interpreter.cpp`（1309 行）→ `compiler/interp.miko`。现状 `dist/miko.exe`
没有 `--run`。完成后 interp 列从 C++ 切到 self，这是阶段 G 的前置。

### 阶段 E —— 最小后端

目标是把点火火柴从 **C++ 10931 行** 降为 **clang + `codegen_c.miko`（1637 行）**：
输入 Miko 源，输出 C 源，由 C 编译器点火，之后 `miko-c.exe` 自编 `compiler/*.miko` 并收敛。
严格零依赖物理上不成立（总要有人把字节交给 OS），这是务实边界。

### 阶段 F —— 缩减 C 运行时

按 A2 分类表搬「可搬」部分。**`miko_str_len` 必须留 C**（`len()` 直接 lowering，搬了递归）；
`miko_print_*`/`miko_eprint_*` 搬了等于没搬；`miko_to_string_f64` 的 `%.12g` 需补原语或
接受为边界。目标是把 C 缩到平台适配层，不是清零。

### 阶段 G —— 删除 C++（有顺序要求）

| 序 | 前置条件 |
|---|---|
| G1 | 阶段 D 完成——interp 列不再依赖 C++ |
| G2 | 阶段 E 完成——不再需要 C++ 点火 |
| G3 | 阶段 C 完成——语义已对齐 |
| G4 | 建立替代可观测性——self 与 `.expected` 不符时能定位到哪一层（`--debug-ast`/`--debug-sema` 是否够用需确认） |
| G5 | 归档 `src/**/*.cpp`（T98） |

**关于删除 C++ 的一个前提更正**：`difftest` 的判据是**手写 `.expected` 文件**，不是跨引擎
一致。harness 原话：「Golden snapshots 无法发现两个实现分歧，本 harness 能」。所以 cpp 是
**第二个意见**，不是**唯一意见**；删它不会让 213 个用例的判据失效，损失的是「另一个实现能
跑对」这条诊断线索，由 G4 补偿。

---

## 一、基线（2026-12-17，**HEAD `116342d`**，T93+T16b+T117ef+T95b 已合入）

| 维度 | 事实 | 证据 |
|---|---|---|
| difftest | **204 用例（tests/diff 193 + examples 11）**：**202 pass / 2 known / 0 fail**（本轮）。**基线是抽样** —— T84 的 43/47 会时有时无 | `tools/difftest.ps1` |
| 自举定点 | `e7675888e68c1fdf`，gen1 == gen2 == gen3 | `tools/bootstrap.ps1` |
| T111 | **0 undefined**（6525 条真实 call 指令；`tools/t111-undefined-symbols.ps1` 只数 call，不被字符串字面量骗） | 工具已交付 |
| **集成** | **四团队 26 提交全部合入主线** | `docs/INTEGRATION_COMPLETE.md` |

**四条分支的产出在一个程序里共存且正确**：
```miko
extern fn strlen(p: ptr): i64;
vec_push(v, 0x4E2D);
s.code_point("中", 0);
s.line_at("a\r\nb", 0);
```
```
cpp  : 2  20013  20013  1
self : 2  20013  20013  1
```

### 目标的三个条款

| 条款 | 状态 | 缺什么 |
|---|---|---|
| release 产物可以编译 Miko | **✅ 成立**（并有 T91 门禁） | — |
| 可持续迭代升级 | **✅ 成立**（相邻代恒等） | — |
| **移除全部 C/C++ 依赖** | **❌ 约 5%** | 见 §二 |

### 「移除 C/C++」的精确规模

| 组件 | 文件 | 大小 | 状态 |
|---|---|---|---|
| `src/**/*.cpp` + `include/**/*.h` | 11 | 428 KB | 可移除，但需先回答「谁给第二个意见」 |
| `runtime/miko_runtime.c` + `.h` | 2 | 185 KB | 可移除大部分，收集器核心约 130 行留平台 shim |

**T94 的分级（161 个函数）**：

| 分级 | 合计 | 前提 | 前提状态 |
|---|---|---|---|
| `needs-collector-internals` | **87（54%）** | 位运算 + 全局变量 | **都已交付**（T104 `4379c43`、T105 `31ce489`） |
| `needs-threads` | 33 | `extern fn` | ✅ 已交付 |
| `needs-ffi` | 30 | `extern fn` | ✅ 已交付 |
| `pure-computation` | 11 | 无 | ✅ |

**迁移路径：`5% → 44% → 100%`**（toolchain 把 `24%` 与 `44%` 两档合并了）。

**剩下的墙是那 87 个函数** —— 它们操作 `MikoGcBlock` 双向链表、slab 页、set 散列表，而 Miko 表达不了。

### T123 part 3: GC sweep policy moved to Miko (2026-12-19)

`gc_sweep(sets_broken, no_roots)` now owns the unreachable-block walk, unlink, live/free/block counters,
degraded no-free path, and slab release decision in `compiler/miko_gc.miko`. C retains the stack/mark
phase, platform stack probing and the state accessors because the underlying counters and arrays remain
private process storage. `file_exists` is also defined by the Miko runtime and uses the length-aware file
handle path; `282_file_exists_embedded_nul` proves a C-string prefix no longer yields a false positive.

Current verification after these changes: 205 difftest pass / 2 known / 0 fail; bootstrap gen1/gen2/gen3
each passed 136/136 applicable behavioural cases and converged at `f8d4967e374f9ab1`; T111 reports 0
undefined calls; stage0 provenance is current. This is a narrow runtime-policy migration, not removal of
the C runtime: platform stack scanning, OS file/thread primitives, and the GC storage adapters remain.

### T123 part 4: `read_file` policy moved into Miko (2026-12-22)

`miko_read_file(path)` now opens, reads, closes and destroys a managed file handle in
`compiler/miko_runtime.miko`; the C file now retains only `miko_read_file_fail` for host diagnostics.
The self backend's builtin result is tagged as a string, and type inference recognizes `read_file(...)`
as string-valued. Existing binary fixture `19_embedded_nul` remains green across all three engines.

Verification on the current source snapshot: full difftest **206 pass / 2 known / 0 fail** (208 cases),
T111 **0 undefined**, and bootstrap gen1/gen2/gen3 **137/137 applicable cases each**, converged at
`24427401f895e021`. This is still an adapter-boundary migration: file handles and host I/O remain C.

### T95e: decimal i64 formatting moved into Miko (2026-12-22)

`miko_to_string_i64` is now implemented in `compiler/miko_runtime.miko` with a
non-positive accumulator, so `INT64_MIN` is formatted without attempting to negate
an unrepresentable magnitude. C retains only `miko_str_set_byte`, a checked byte-write
adapter required because managed string indexing is immutable in Miko.

`tools/runtime-migration-gate.ps1 -Symbol miko_to_string_i64` passes. The
`284_to_string_i64_contract` case covers zero, signed limits, and adjacent negative
values across all engines. Current gates remain 206 pass / 2 known / 0 fail, T111 0
undefined, and bootstrap gen1/gen2/gen3 137/137 at fixed point `a23e462376a458a9`.

### T95f: byte character formatting moved into Miko (2026-12-23)

`miko_to_string_char(i32)` is now defined in `compiler/miko_runtime.miko`. Miko owns
the 0..255 domain check and the exact managed one-byte result; C retains only
`miko_str_set_byte_i32`, the checked mutation primitive. The C `miko_to_string_char`
implementation is removed, while C++ uses `getOrDeclare` to reuse the generated Miko
definition. `tools/runtime-migration-gate.ps1 -Symbol miko_to_string_char` passes.

The gate also accepts `-Symbols` for checking a migration set in one invocation; the
current migrated set (`miko_to_string_i64`, `miko_to_string_char`) passes together.

`tools/runtime-symbol-audit.ps1` now enumerates the remaining exported runtime C
symbols. The current snapshot reports 80 non-static `miko_*` C definitions and no
duplicate ownership with the two migrated formatter symbols; this is the measured
inventory for selecting the next slice rather than an estimate of completion.
The audit also supports `-FailOnDuplicate` for use as a CI-style ownership gate.
It now supports `-Json` as well, reporting the measured C/Miko symbol arrays,
counts, and duplicate list for automated dashboards.

The declared self-stdlib gate also passes on the current stage0: all four modules
match their recorded states (io/math environment-bound, string/collections tier-B
vec support). This is a baseline boundary check, not a claim that those tier-B
modules have been rewritten.

The full diff and three-generation bootstrap were refreshed again after this audit:
206 pass / 2 known / 0 fail, 137/137 per generation, and fixed point
`2427e48d592d1dfd`.

Round 29 targeted refresh also passes: `34_to_string_char`,
`284_to_string_i64_contract`, and the self-stdlib gate all remain green.

Round 33 final audit remains green: ownership is 80 C / 11 Miko / 0 duplicates,
T111 is 0 undefined, stage0 is current, and `git diff --check` reports no errors.

Targeted behavior: 34 (managed/NUL byte), 36 (above-range refusal), 37 (negative
refusal), and 211 (unchanged byte semantics) all pass across applicable engines.

Current full verification after T95f: difftest 206 pass / 2 known / 0 fail, T111 0
undefined, bootstrap gen1/gen2/gen3 137/137 each, IR fixed point `6f7f7909335c10c6`.

After the subsequent declaration-comment cleanup, the same gates were rerun against
the rebuilt stage0: difftest remains 206 pass / 2 known / 0 fail, T111 remains 0
undefined, and bootstrap remains 137/137 for all three generations with fixed point
`2427e48d592d1dfd`.

### Remaining runtime boundary inventory (2026-12-23)

The next pure-looking candidates were audited rather than moved speculatively:

- `miko_str_len` must remain a C header accessor because `len()` lowers directly to
  that symbol; defining it in Miko would recurse.
- `miko_str_to_i64` remains C because the current self IR checker forbids the required
  i32-to-i64 character widening in the Miko implementation.
- `miko_to_string_f64` remains C because its exact `%.12g` formatting contract is a
  host `printf` policy, not expressible with the current Miko primitive set.
- file, thread, clock, command, GC storage, and stack scanning functions remain
  platform/adapter boundaries rather than pure Miko policy.

This inventory is the current hard boundary for the next migration slice; moving any
of these requires first changing the language/IR contract or adding a new tested host
primitive, not a source-only rewrite.

### IR contract expansion: index-local widening (2026-12-23)

`tools/vec-ir-check.ps1` previously rejected every `zext i32 -> i64` and every
`trunc i64 -> i32` anywhere in the generated module. That was over-broad: character
comparisons legitimately use `zext`, and unrelated checked i32 arithmetic may narrow.
The contract is now index-local: it still requires signed `sext` for the i32 vector
index and requires the actual byte GEP to consume an i64 address index, while allowing
unrelated arithmetic conversions. The gate was red before this change (2 false-positive
assertions) and is green afterward (22 assertions).

### T95h: signed integer parsing moved into Miko (2026-12-23)

`miko_str_to_i64` now parses bytes in Miko. It widens each byte as an unsigned
code unit, handles optional sign and ASCII leading whitespace, accumulates negatively
to represent `INT64_MIN`, and checks cutoff/cutlim before multiplying. C's `strtoll`
implementation and the C++ backend's inline `strtoll` lowering have been removed;
all three backends now call the generated Miko definition.

The vec IR gate expansion permits the necessary zext boundary while retaining the
signed i32-index `sext` and i64 GEP requirements. Targeted contracts 16_builtins,
284_to_string_i64_contract, 285_str_to_i64_contract, 286_str_to_i64_overflow, and
355_t110_parser_rejects_non_ascii_digits are the focused behavior checks.

The migration is gated by `tools/runtime-migration-gate.ps1 -Symbol miko_str_to_i64`.
Current focused evidence after fixing signed cutoff/cutlim selection: 16_builtins,
285_str_to_i64_contract (whitespace/sign/INT64 limits), 286_str_to_i64_overflow, and
355_t110_parser_rejects_non_ascii_digits all pass across applicable engines. C's
`strtoll` path and the C++ backend's inline `strtoll` call are removed.

Final round evidence after T95h: difftest **208 pass / 2 known / 0 fail** across 210
cases; bootstrap gen1/gen2/gen3 each **139/139**, fixed point `2b1c33bb73a1b7b4`;
T111 0 undefined; runtime ownership **79 C / 12 Miko / 0 duplicates**; stage0 current.

The next frontend-facing slice starts at the integer parser boundary: `str_to_i64`
is now Miko-owned, but the C++ lexer still validates escape syntax in `Lexer.cpp`.
The Miko lexer currently tokenizes escaped strings without the same validation, so
the next safe frontend migration is to add a differential negative escape case and
port the C++ escape scanner's exact accepted escape set before moving the lexer proper.

### Self lexer escape-validation slice (2026-12-24)

Added `has_valid_string_escapes` to the Miko lexer and applied it to string and
character token spans. It mirrors the native scanner's accepted simple escapes and
requires exactly two hex digits after `\\x`. Differential negatives
`287_invalid_escape_rejected` and `288_invalid_char_escape_rejected` were observed
red on self before the change (both accepted), then green on all engines afterward;
the positive `09_escapes` case remains green. This is a lexer behavior slice, not a
claim that the entire C++ lexer has been removed.

`289_unknown_string_escape_rejected` additionally covers an unknown simple escape
(`\\q`) and now rejects on all three engines. The first fixture mistakenly contained
two source backslashes and therefore did not exercise the invalid escape; after fixing
the fixture to one source backslash, the case was rerun and passed as intended.

Latest full verification: difftest **211 pass / 2 known / 0 fail** across 213 cases;
bootstrap gen1/gen2/gen3 **139/139** with fixed point `44bf2a7697d62092`; T111 0
undefined; ownership **79 C / 12 Miko / 0 duplicates**; stage0 current.

Post-slice full verification: difftest **210 pass / 2 known / 0 fail** across 212
cases; bootstrap gen1/gen2/gen3 **139/139** with fixed point `44bf2a7697d62092`;
T111 0 undefined; runtime ownership 79 C / 12 Miko / 0 duplicates; stage0 current.

`290_unterminated_string_rejected` adds another red-to-green lexer slice: the self
lexer previously emitted a StringLiteral at EOF without a closing quote; it now
marks unterminated string and char spans Invalid. The case and malformed escape
cases pass; the positive `09_escapes` case remains green.

`291_unterminated_char_rejected` pins the already-added char terminator check with a
separate differential case; self, C++ and interpreter all reject the incomplete char.

`292_multi_character_char_rejected` and `293_empty_char_rejected` add both remaining
cardinality boundaries from the C++ scanner's contract; they are rejected on all
three engines by the self lexer path.

`294_newline_char_rejected` exposed the remaining char-literal EOF mismatch: the self
lexer consumed a raw LF as a character and then treated the next line's quote as the
closing delimiter, while native lexers refuse a raw line break in a char. The Miko
lexer now marks a raw LF immediately after the opening quote Invalid; the new case
was red on self and green after the fix, while `09_escapes` stayed green.

### Self lexer block-comment slice (2026-12-24)

The C++ lexer supports `/* ... */` comments but the self lexer had no block-comment
path, so a valid program with a block comment treated its body as code. `295_block_comment_ignored`
was red on self before the change. Miko now skips block comments, advances source line
accounting for embedded LFs, and emits Invalid for an unterminated block; multiline
positive `295` and negative `296_unterminated_block_comment_rejected` both pass across
all three engines. This is another behavioral slice, not full C++ lexer removal.

Latest full verification after `294`: difftest **216 pass / 2 known / 0 fail** across 218
cases; bootstrap gen1/gen2/gen3 **139/139** at fixed point `cea22b28ef6bd651`;
runtime ownership 79 C / 12 Miko / 0 duplicates; T111 0 undefined; stage0 current.

### T124: a callee-returned aggregate is not a reliable GC root (2026-12-24)

`47_stringmap_across_gc` had been failing on cpp with `32|6||217` while interp printed
the expected `32|79|49|217`. Two new cases located the shape instead of the symptom:

- `298_struct_vec_string_survives_gc` builds the same `vec<string>` in `main`, holds it
  in a struct field, and survives the same 150k-allocation pressure: `79 / 49 / 217` on
  interp and cpp. The struct field and the vec header are therefore not the problem.
- `299_vec_string_created_in_callee_survives_gc` builds it inside a callee and returns
  the struct: cpp prints a garbage length sum and a corrupt element. That is the minimal
  shape, and it is why T124 is named after the call boundary rather than after StringMap.

Three explanations were ruled out by measurement rather than by reading the code:

1. **Not this session's work.** With `src/`, `runtime/`, `compiler/` and `include/`
   stashed back to HEAD and the binary rebuilt, `47` still failed (`32|3||217`, a
   different wrong value). The defect predates the working tree.
2. **Not the optimization level.** `299` compiled directly at `--opt 0` and `--opt 2`
   both print `79 / 49 / 217` correctly.
3. **Not a missing scan hook.** The emitted IR calls
   `miko_gc_alloc_object(i64 24, ptr @miko_gc_scan_vec)` for these headers, so the vec
   header is a collector object and does carry a scan callback.

What remains is stated as the open question, not as a conclusion: the same IR prints
correctly under one link and not the other, so the root that goes missing is the
aggregate value crossing the call, and whether the conservative stack scan can see it
depends on where the object code keeps it. A conservative scan sees a stack slot, not a
register. Closing T124 needs a root that does not depend on register allocation - a
codegen change, not a runtime one.

Both cases are ledgered in `tools/known-defects.psd1` under T124 and stay in the suite:
the red cell is the instrument reporting a shape nothing else covers. An earlier attempt
to fix this by spilling string call arguments into volatile slots was reverted - it did
not change the reading and it could have passed an alloca where a string was expected.

Full verification after the ledger entry: difftest **220 pass / 4 known / 0 fail** across
224 cases.

### T95g: migration gate set coverage (2026-12-23)

`runtime-migration-gate.ps1` now supports checking multiple migrated symbols in one
run. The gate is intentionally negative-tested against retained `miko_str_to_i64`:
it rejects the symbol because no Miko definition exists, while the migrated pair
`miko_to_string_i64` and `miko_to_string_char` passes together. This makes the C/Miko
boundary auditable without claiming that the remaining host-boundary functions have
already moved.

### T95c：第一块 `pure-computation` 已落地（2026-12-18）

`miko_str_cmp` 从 C 搬进 `compiler/miko_runtime.miko`，C 侧定义删除。

| 判据 | 读数 |
|---|---|
| 自举收敛 | gen1 == gen2 == `481B22C614915098…`，5,615,611 B |
| 逐代等价 | 第二代用第一代产物自举，IR 逐字节相同 |
| 行为 | 11 项比较语义全对（相等/前缀序/首异字节/空串/UTF-8 高位/长前缀） |
| 回归 | difftest **202 pass / 2 known / 0 fail**，与基线一致 |
| 符号 | IR 里 `define @miko_str_cmp` 1 处、`declare` 0 处 |

**这次迁移暴露了两个必须记下的缺陷，都不是语法问题，是"迁移只做了一半"：**

1. **`ir_runtime_decls` 的 `declare` 没有随定义一起删除**（`codegen_ll.miko:4867`）。
   IR 同时 declare 和 define 同一符号，clang 报 `invalid redefinition`。
   **diff 看起来完整，链接才知道没做完。**

2. **C++ 前端 `declareRuntime` 用 `Function::Create` 无条件创建 `miko_str_cmp`**（`NativeCompiler.cpp:471`）。
   同名第二份被 LLVM 改名为 `miko_str_cmp.1`，链接报 `undefined symbol: miko_str_cmp.1`，**被引用 1288 次**。
   该函数旁边已有 `getOrDeclare` 先例（T95 写的），这一处漏用了。

**给下一个迁移者的硬规则**：搬一个 runtime 符号要同时改**四处** ——
C 定义、Miko 定义、`ir_runtime_decls` 的 declare、`NativeCompiler.cpp` 的 `getOrDeclare`。
少任何一处，**diff 通过、编译通过、链接失败**，而且报错名字不是你以为的那个。

**另一条不显然的边界**：`miko_str_len` 不能这样搬。`len()` 会降低成 `call @miko_str_len`，
在 Miko 里定义它、再用 `len()` 就是无限递归。这和 `miko_to_string_char` 是同一个陷阱。

---

## 二、执行纪律（全员适用，本轮新增三条）

1. **串行**：一个团队同一时间只跑一个任务，走完【方案评审→开发测试→验收→发布】才领下一个。
2. **证据只对被量的那棵树有效**：出读数前先贴 `rebuild-stage0.ps1 -Check` 的 verdict。
3. **「exit 0」不是通过**：自举产物必须经 `clang -c` 校验。
4. **门槛要能红**：任何新判据必须配负对照。
5. **说不出「好方案最坏值」与「坏方案最好值」两个锚，就是判据没被校准**。
6. **绝对量进台账，结构量进闸门**。
7. **跨后端的缺陷优先于单引擎的缺陷**。
8. **三引擎一致不是正确性证据**。
9. **不要让一个任务同时承担两件事的判据**。
10. **PowerShell 变量名大小写不敏感**。
11. **推断出的前置条件必须被实测确认**（T87 的教训）。
12. **新增用例编号必须落在本团队区间**（frontend 200–249、runtime 250–299、toolchain 300–349、stdlib 350–399）。
13. **【新】性能声明需要交错测量**。顺序 A/B 含机器漂移：`main_ll.miko` 三次顺序中位数 123.0 → 130.6 → 134.2，二进制未变。
14. **【新】oracle 声明需要三部分**：oracle、输入集、以及**输入集排除什么**。只陈述两者是偏好，不是证据。
15. **【新】一次失败、随后不复现，是记录而非侥幸**。一次不复现的 flake 与每次都失败是同一个缺陷，证据更差。
16. **【新】任务完成后立即合入主树，其余团队变基**。代价是变基成本；另一个选项是 26 个提交、四棵互不知情的树。

---

## 三、四个团队与当前轮次

隔离：每团队一个独立 `git worktree`，**全部在 `6d43b7f`**，各有自己的 `dist/miko.exe` 与构建目录。

| 团队 | 写作用域 | 本轮任务 |
|---|---|---|
| **frontend** | `compiler/{lexer,parser,sema,type,ast,symbols,token,main_ll}.miko`、`src/{lexer,parser,sema,ast,diagnostic}/`、`src/main.cpp`、`docs/TYPE_RULES.md` | **T107** `to_string_code_point` |
| **runtime** | `compiler/codegen_ll.miko`、`compiler/codegen_c.miko`、`runtime/`、`src/codegen/`、`src/runtime/` | **T95 首片**（3 函数 / 36 行 / 358 调用） |
| **toolchain** | `tools/`、`CMakeLists.txt`、`.github/workflows/`、`dist/miko-link.*` | **T117b** 算术链（跨域，我裁定） |
| **stdlib** | `stdlib/core/`、`examples/`、`docs/STDLIB_API.md`、`tools/stdlib-depmap.ps1` | **T112 `is_letter`**（二分查找形式） |

---

## 四、待办队列（按优先级）

### 第一优先级 —— 编译器核心基础能力

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T107** | **`to_string_code_point(cp) -> string`** | frontend | 真 UTF-8 编码器（`to_string_char` 只能发单字节，`utf8_char_count` 返回 -1）。**传输条件**：三条拒绝（超范围、代理项、负数）分开；`65535` 不是代理项；`36`/`37` 不动 | **✅ 完成 `f8cc161`**（167/2/0，169 例，bootstrap 7c5c969，108/108） |
| **T95** | **runtime 首片迁移：3 函数 / 36 行 / 358 调用** | runtime | `miko_char_at`(323)、`miko_write_file`(28)、`miko_str_index_of`(7)。**排除 `file_exists`**（失败伪装成编译器缺陷）；**排除 `print_*`**（搬了等于没搬） | **✅ 完成 `e20c8c5`**（miko_runtime.c −32 行，新增 compiler/miko_runtime.miko 67 行；bootstrap a30c5a16 99/99；T111 0） |
| **T112** | **`is_letter(cp)` 二分查找形式** | stdlib | 677 区间，函数局部 `[i64; 677]` 数组，15 行源码，109× IR。**依赖已撤回** | **✅ 完成 `17eddee`+`cb0bbce`**（161/2/0，163 例；新例 361–363；跨 170/170/170/167 四段避 __chkstk） |
| **T117b** | **算术链 `+ - * / %` 的 `emitBinary` 左递归** | toolchain（跨域） | 700 项崩溃。短路链的扁平化不适用于算术链：每层必须求值两个操作数。**判据含结合性（`-`）与混合优先级** | **✅ 完成 `156c271`**（+ - * / % @1200 全过；速度交错 +1.3%/+4.4% 在噪声内；bootstrap 不动） |
| **T117c** | `Interpreter::evalExpr` 递归 | frontend | 1000 通过 / 2000 崩溃。**单独任务，不与 T117b 合并** | 待（**非自举阻塞**，见 A3） |
| **T117d** | **一元 `!` 脊柱递归（四层：sema `Sema.cpp:590` + codegen `NativeCompiler.cpp:1677 emitUnary` + interpreiler）**：`!`×80 已崩，天花板 ~60/100 | toolchain | **本轮**：frontend 报告的「sema 四脊柱已修」未落地（无 commit 含 inferUnaryResult，206cff1 只修了 binary） | 进行中（**非自举阻塞**，见 A3） |
| **T117e** | sync index 脊柱递归（sema/codegen）—— 78 过 / 79 崩，500 三模式全崩 | toolchain | 从 T117d 量出，**登记未修** | 待（**非自举阻塞**，见 A3） |
| **T117f** | sync field 脊柱递归（sema/codegen） | toolchain | 同上 | 待（**非自举阻塞**，见 A3） |
| **T4c** | `commonType` 同类型短路先于非数值拒绝 | frontend | 咬过两次（`enum`、`ptr`），第二次让一张评审表出现错格 | 待 |
| **T108** | `f64` 数组下标在 self 被接受 | frontend | `check_types` 问 `tc_is_numeric`，应问「能不能当位置」 | T4c 之后 |
| **T114** | **19 个重复私有函数，零判据** | frontend | 10 个逐字节相同、9 个不同；`is_space` 是唯一同引擎不同答案的两个 | T108 之后 |
| **T116** | **`f().field` 在 `--run` 接受、`--compile` 拒绝** | frontend | 项目里**零个存续示例**（所有人都写 `let v = f(); v.field`） | T114 之后 |
| **T111** | `--self` 产物未定义符号 == 0 | runtime | **工具已交付**，现为每次变基后的必跑判据 | 常驻 |
| **T93** | **函数宣称有调试信息却没有位置** | frontend | **✅ 完成 `8b3668d`**：62→0 零位置函数，clang 16→0 警告，链接产物有 `producer "miko"` 的 CU（472 subprograms / 3779 行） | **已发布** |
| **T113** | **cpp host 的 `--version` commit 是 configure 期 `-D` 值，代码改动不触发重配 → 陈旧标记**（本轮实测：重编后仍报 `bb63bca-dirty`，重配后才变 `b0de9c1`）。difftest 的 identity 行因此对 cpp 报 `STALE-BUILD`，而那是假象 | toolchain | 与 T102 同族（发布产物读不到自己的身份），但这里是**开发侧**的 cpp host | 待（**补充形态**：`build-vs-llvm` 的 cache 生成器是 *Visual Studio 18 2026* 而非 17，按 17 重配会失败——`-D` 值陈旧之外，生成器名也会被记错） |
| **T119** | **self 后端对 `vec_reserve(v, <变量>)` 发出重复的 IR 临时名**（`%t85` 定义两次），`--emit-ir` 报 success、clang 拒绝 `multiple definition of local value` | frontend | `emit_vec_reserve`（codegen_ll.miko:2815-2822）对已由 `coerce_i64` 推进的 state 又调一次 `st_new_temp`。**变量容量零覆盖**（全仓只有字面量 64 一例） | **待** |
| **T120** | `vec_destroy`：显式归还 `data` 缓冲区 | runtime | T16b 方案 (c)：小改动、低风险，但**不减少任何现存程序的泄漏**——是减损不是修复。方案 (b)（tier A 进收集器）被否：会把可恢复泄漏换成 T84 的 UAF | **待裁** |
| **T112b** | **通道 C（`print("parse error")` 裸打印）全开**：缺 `;`、缺 `}`、括号不匹配、未闭合字符串 **四条全部 `success` exit 0、写出 `.ll`、`clang -c` 通过**（程序确实被编译了，只是不是用户写的那一个）。全仓仅两处：`parser.miko:86`（`expect_kind`，所有文法错误的统一出口）与 `:810` | **stdlib**（跨域授权，写作用域以实际动手的团队为准） | 与 T100 同族且更广：T100 是十个非法字节，这里是所有文法错误。修法：`expect_kind` 的错误接入 `first_parser_error` 记账 + 词法未闭合发 `Invalid`；**不修诊断质量**（那是 T24） | 进行中 |
| **T121** | `Parser::parseTypeName` 递归：**参数位置 bisect 到 3371 过 / 3372 崩**（`--debug-ast`）。队列原记的「254」是**字面量**上限——生成器必须写出 N 深字面量满足 N 深类型，于是测到的是字面量（`a: 7` 变体 N=1200 通过，已分离） | toolchain | **进行中**：扁平化 type-name 递归（后缀栈 + cursor 动作保持源序），3371 → ≥4000，IR 逐字节不变 | 进行中（**非自举阻塞**：源码实测 typname 深度 88，见 A3） |
| **T122** | **parser 的真实栈底是 214（`binary_right`）**：九形状×四模式实测，`paren` 259 / `literal` 254 / `binary_right` 214 / `call` ast 356 但 `--compile` 75 / `block` 776 / `typdecl` 类型侧 ≥1300 | frontend | `parsePrimary`→`parseArrayElements`、`parsePrimary "("`、`parseArguments`、`parseBlock`、`parseBinaryExpression` 右操作数。**扁平化会改变 AST 构造顺序，`IR 逐字节相同` 判据在这里难得多**——所以不并入 T121 | 待（**非自举阻塞**：源码实测 paren 83 / binary 8，见 A3） |

### 第二优先级 —— 把 C/C++ 组件迁移为 Miko

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T96** | slab 分配器 + 空闲链 + 地址索引 | runtime | 策略已迁（`slab_bits_*`、`addr_index_find`、`slab_class_of`）；剩 75 个 `extern fn` 存取器与宿主分配 | **可搬部分待分类** |
| **T97** | GC 标记清扫 + 保守栈扫描 | runtime | `miko_gc_mark`/`gc_sweep`/`gc_find_object` 已在 Miko；C 侧只剩 `mark_words`/`mark_stack` 与 OS 栈边界 API | **平台 shim 已划清** |
| **T104** | **位运算符 `& \| ^ << >>`** | frontend | **✅ 完成**：`213`–`227` 15 例三引擎全绿 | **已实现** |
| **T105** | **顶层 `let`（全局变量）+ 运行时扫描全局区** | frontend+runtime | **✅ 完成**：`268`–`279` 12 例全绿；`miko_gc_register_root_range` 在 main 顶部注册 | **已实现** |
| **T98** | `src/**/*.cpp` 归档判定 | toolchain | release 已不依赖。原顾虑「谁给第二个意见」需改写：difftest 判据是手写 `.expected`，cpp 是第二意见；删它失去的是 self 失败时的对照线索 | 待（前置见阶段 G） |

**上表五行已于 2026-12-24 逐项复核，其中四行的状态是错的**，留着它们会让任何基于此表的
排期都从错数据出发。复核方法与结论：

| # | 表格原记 | 实测 | 依据 |
|---|---|---|---|
| **T104** | 完全不存在 | **✅ 已实现** | `213`–`227`（15 例）三引擎全绿；`vec-ir-check` 依赖的 `sext`/GEP i64 均成立 |
| **T105** | 完全不存在 | **✅ 已实现** | `268`–`279`（12 例）全绿；`miko_gc_register_root_range` 在 main 顶部注册全局区 |
| **T96** | 阻塞（需 T104） | **策略已在 Miko，剩平台原语** | `compiler/miko_gc.miko` 已有 `slab_bits_put/has`、`addr_index_find`、`miko_gc_slab_class_of/chunk_of`；75 个 `extern fn` 是存取器与宿主分配，不是策略 |
| **T97** | 阻塞 | **标记/清扫已在 Miko，栈扫描确为 shim** | `miko_gc_mark`、`gc_sweep`、`gc_find_object` 在 Miko；C 侧只剩 `miko_gc_mark_words/mark_stack` 与 `VirtualQuery`/`pthread_getattr_np` |
| **T98** | 待（谁给第二个意见） | **前提已部分失效** | difftest 的判据是手写 `.expected`（harness 原话：golden snapshots 无法发现两个实现分歧，本 harness 能），cpp 是**第二意见**不是**唯一意见**；删它损失的是可观测性，不是判据 |

因此 T96/T97 不再是「阻塞」，而是「可搬部分 + 平台 shim」的划分问题；T104/T105 应从
待办里划掉；T98 的顾虑要改写——不是「没有 oracle」，而是「self 失败时失去对照线索」。

### 第三优先级 —— 自举流水线（基本完成）

| # | 任务 | 团队 | 状态 |
|---|---|---|---|
| **T91** | release 包内自举门禁 | toolchain | **✅ 完成** |
| **T102** | 发布编译器读不到自己的版本 | toolchain | **✅ 完成 `2dea907`** |
| **T91b** | 不完整 SDK 报成「没有 C 编译器」 | toolchain | **✅ 完成 `d7e4c7a`** |
| **T101** | 链接脚本应优先选它能满足的 target | toolchain | **✅ 完成 `91e3a70`** |
| **T99** | release 包内一键自建 `miko bootstrap` | toolchain | 待 |
| **T102b** | `--version` 不该依赖 cwd | frontend | 待 |
| **T102c** | `buildinfo.ps1` 同依赖，今天只是碰巧对 | toolchain | 待 |

### 第四优先级 —— 标准库与生态

| # | 任务 | 团队 | 状态 |
|---|---|---|---|
| **T92** | stdlib 依赖图 + `-Check` 门禁 | stdlib | **✅ 完成** |
| **H7 / H5** | `split`/`trim_end` 边界、`code_point` | stdlib | **✅ 完成** |
| **T110** | ASCII-only 分类器的继任者 | stdlib | **✅ 文档完成** |
| **T118** | oracle 声明三段式审计 | stdlib | **✅ 完成** |
| **H4** | Unicode 大小写映射 | stdlib | **等 T107**（T107 让它可生成） |

### 状态为「已完成」的登记

T81、T82、T100、T103、T109、T110(vec_pop)、T115、T78、T88（三阶段）、T89、T94、BENCH、PAD、T77

---

## 五、环境事实

- `dist/miko.exe` 不在版本控制，**每个新 worktree 第一个动作就是 `pwsh -NoProfile -File tools/rebuild-stage0.ps1`**。
- **传绝对路径给 `-RepoRoot`**。相对路径会让 `Get-MikoEnv` 的 scratch 目录在子进程里解析成别处，产生**假的 `NO_SDK`**。
- `vcvars64` 本机可用；`bootstrap.ps1 -Generations 3` 与 `rebuild-stage0.ps1 -Force` 在 `auto` 模式都验通。
- 裸 shell 里 clang 报 `stdio.h not found`（**本机 SDK 最新目录 `10.0.28000.0` 缺 `ucrt/`**，这是 T91b 已诊断的环境事实）。链接要么套 `run-in-vs-env.ps1`，要么走 `bootstrap.ps1`/`rebuild-stage0.ps1` 自带的环境准备。
- `run-in-vs-env.ps1 -Target` 只接受 `.ps1`。要跑 `.bat` 需包一层。
- `--opt` 默认 **0**，`miko-link.bat` 默认 **`-O2`**。
- **主分支是 `publish`，不是 `main`**（`main` 停在 `b04c217`/0.4.0，落后 65 个提交）。
- 对照工具链：`go 1.25.6` / `rustc 1.98.0` / `gcc 15.2.0` / `clang 22.1.8` / `.NET 10.0.16`（Unicode 16.0）。
