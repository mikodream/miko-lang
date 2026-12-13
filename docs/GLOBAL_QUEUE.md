# Miko 全局待办任务队列（Lead 维护）

> 本文件是项目唯一的任务排序来源。Lead 每完成一轮验收与发布后重写本文件。
>
> **排序原则**（按任务规划优先级）：编译器核心基础能力 > C/C++ 组件迁移 > 自举流水线 > 自举闭环验证 > 工具链/标准库/稳定性/文档。

---

## 一、基线（2026-12-14，HEAD `b44a34e`，Lead 本轮实测）

| 维度 | 事实 | 证据 |
|---|---|---|
| difftest | **129 pass / 2 known / 0 fail / 0 stale-ledger / 0 env-unready（131 用例）** —— **单次抽样值，不是树的属性**。`43`/`47` 两条有约 5% 的 flake 率，随路径长度变化，见 `docs/T84_2_DIFFTEST_BASELINE_IS_NOT_STABLE.md` | `tools/difftest.ps1` |
| 自举定点 | `b21bb24d9ef2fb12`，gen1 == gen2 == gen3，每代 78/78 | `tools/bootstrap.ps1` |
| 源码指纹 | `368fc511f8998b0d`（12 文件 / 526426 B），`dist/miko.exe` verdict **current** | `tools/rebuild-stage0.ps1 -Check` |
| 环境 | clang 22.1.8 / go 1.25.6 / rustc 1.98.0 / gcc 15.2.0 全部可用；`vcvars64` 可用；`bootstrap.ps1 -Generations 3` 与 `rebuild-stage0.ps1 -Force` 均 exit 0 | `tools/lib/miko-env.ps1`、`tools/bootstrap.ps1` |

### 本轮最重要的新测量：**从 release 产物出发的自举闭环已经成立**

Lead 手工搭了一个 release 形状的包（`miko.exe` + `miko-link.*` + `runtime/` + `stdlib/core/` + `compiler/*.miko` + `miko.toolchain`，共 22 个文件），**包内没有任何 C++ 编译器、没有 `src/`**，然后在包内跑三代：

```
release/miko.exe      --self out/gen1   → success   gen1.ll 4618035 B
miko-link.bat         gen1.ll → miko_gen1.exe        link exit=0
miko_gen1.exe         --self out/gen2   → success
miko-link.bat         gen2.ll → miko_gen2.exe        link exit=0
miko_gen2.exe         --self out/gen3   → success
miko-link.bat         gen3.ll → miko_gen3.exe        link exit=0

gen1 B21BB24D9EF2FB12  4618035
gen2 B21BB24D9EF2FB12  4618035
gen3 B21BB24D9EF2FB12  4618035
```

**结论：目标里「从仓库 release 产物出发，可以用 Miko 编译 Miko」这一条今天已经满足。** 但它是 Lead 手工做的，**没有任何门禁在守它** —— 见 T91。

### 目标三句话的当前真实状态

| 目标 | 状态 | 缺什么 |
|---|---|---|
| release 产物可以编译自身 | **✅ 已成立（本轮实测）** | 缺门禁（T91） |
| 可持续迭代升级 | **✅ 三代相邻代一致** | 缺 release 包内的一键自建脚本 |
| **移除全部 C/C++ 依赖** | **❌ 0%** | 见下 |

### 「移除 C/C++ 依赖」的精确缺口（本轮实测，不是估计）

| 组件 | 规模 | 能否移除 | 阻塞项 |
|---|---|---|---|
| `src/**/*.cpp`（C++ 前端 + 解释器） | 11 文件 / 480 KB | **可以**，release 包不需要它（本轮已证） | 仅 `rebuild-stage0.ps1` 的开发流程需要它 |
| `runtime/miko_runtime.c` | 162 KB / **160 个 `miko_*` 函数** | **不能，今天是 blocker** | Miko 没有 FFI、没有裸指针、没有字节类型 |
| `dist/miko-link.*` 里的 clang | 平台工具 | **不属于本项目 C 代码** | 见下方边界裁定 |
| `compiler/codegen_c.miko`（生成 C 的后端） | 75 KB | 可以归档 | 不在 release 链路上 |

**边界裁定（Lead，本轮）**：`clang` 是**平台工具链**，与操作系统同级，不是「本项目的 C/C++ 代码」。目标里的「移除 C/C++ 依赖」指**本仓库自己写的 C/C++ 源码**：`src/` 与 `runtime/miko_runtime.c`。libc 由 `extern fn` 声明后使用，等价于 Miko 直接依赖平台，这与任何自举语言（Go/Rust 的自举阶段）同构。**这条裁定会在最终报告里向所有者明示，不埋在文档里。**

### `runtime/miko_runtime.c` 为什么今天不可能用 Miko 重写（三条语言缺口的直接后果）

写运行时需要：拿到一块地址、按字节读、按偏移写、把地址交给平台函数、把平台的地址收回来。

| 需要的能力 | Miko 今天 | 实测 |
|---|---|---|
| 声明一个平台函数 | `extern fn` → **`parse error: unexpected top-level token KwExtern`** | 两个前端都拒绝 |
| 一个地址类型 | `let p: ptr` → **`error: unknown type 'ptr'`** | 两个前端都拒绝 |
| 一个字节类型 | `let b: byte` → cpp 有 `TypeKind::Byte`，self **`unknown type 'byte'`** | 两引擎不一致 |
| 取地址 | `&x` → 三个引擎**都发 `Invalid`** 然后各自失败；self 把 `Invalid` **静默丢弃** | 见 T100 |
| **位运算 `& \| ^ << >>`** | **一个都没有** | `a & b` 被 self **编译成 `false`** |
| 全局变量（顶层 `let`） | **不存在**，两引擎都拒 | `parse error: unexpected top-level token KwLet` |
| 指针算术 / 下标 | 不存在 | — |
| struct 字段偏移可计算 | 不存在 | — |
| 观测自己的栈 / `setjmp` | 不存在 | 收集器核心三块的必要条件 |

**所以 T88（FFI + 裸指针）不是一个「可以排后面」的特性，它是整条迁移路的闸门。**

### 一条更硬的边界：**纯 Miko 的收集器不可能**

frontend 团队实测并 Lead 复核。收集器要写出来需要四件语言里**根本没有**的东西，缺一不可：

1. `extern` / `ptr`（T88 交付）；
2. **位运算**（slab 位图、地址索引全建在掩码算术上）；
3. **全局变量**（根集），且运行时今天也不扫全局区 —— `GC_VISIBILITY_CONTRACT.md` §1.2 明写"全局变量不保命"；
4. **`&x` + 平台栈 API + `setjmp`**（`learn_stack_bounds` 用 `VirtualQuery` 且需要一个局部变量地址做探针；`collect` 用 `setjmp` 把寄存器摊到栈上）。

**consequence（写在批准之前，不是之后发现）**：`miko_runtime.c` 里收集器核心三块（栈范围发现 ~90 行、栈扫描 ~22 行、setjmp spill ~15 行，合计约 130 行）**必须留在一个平台 shim 里**。T88 推进的是"把 160 KB 里可移植的部分搬进 Miko"，不是"把 C 清零"。

**这条裁定会在最终报告里对所有者明示，不埋在文档里。**

### 边界裁定：什么算「移除 C/C++ 依赖」

**指本仓库自己写的 C/C++ 源码：`src/**/*.cpp` 与 `runtime/miko_runtime.c`。** libc 与 clang 是平台，与操作系统同级，不在此列 —— 任何自举语言（Go / Rust 的 stage0）都依赖平台。

stdlib 团队的依赖图给出的量化面：运行时 **160 定义 / 69 static / 91 external / 55 头声明 / 41 self 可达**。**50 个 external 函数 self 够不到** —— 那才是"self 无法替代 C"的实际面。

---

## 二、四个团队与当前轮次

隔离：每团队一个独立 `git worktree`（`C:\Users\Administrator\project\miko\miko-team-<name>`，detached HEAD `b44a34e`），各有自己的 `dist/miko.exe` 与构建目录。原因：`dist/miko.exe` 重建与 `tools/fixedpoint-ledger.json` 写入是**共享资源**。

| 团队 | worktree | 写作用域 |
|---|---|---|
| **frontend** | `miko-team-frontend` | `compiler/{lexer,parser,sema,type,ast,symbols,token,main_ll}.miko`、`src/{lexer,parser,sema,ast,diagnostic}/`、`src/main.cpp`、`docs/TYPE_RULES.md` |
| **runtime** | `miko-team-runtime` | `compiler/codegen_ll.miko`、`compiler/codegen_c.miko`、`runtime/`、`src/codegen/`、`src/runtime/` |
| **toolchain** | `miko-team-toolchain` | `tools/`、`CMakeLists.txt`、`.github/workflows/`、`dist/miko-link.*` |
| **stdlib** | `miko-team-stdlib` | `stdlib/core/`、`examples/`、`docs/STDLIB_API.md` |

**新增用例的编号区间（互不重叠，写死在纪律里）**：frontend `200–249`、runtime `250–299`、toolchain `300–349`、stdlib `350–399`。

**规则**：团队间并行，团队内严格串行。一个任务必须走完【方案评审→开发测试→验收→发布】才能领下一个。

---

## 三、待办队列（按优先级）

状态：`完成` / `进行中` / `待方案` / `待开发` / `阻塞`

### 第一优先级 —— 编译器核心基础能力（自举闸门）

| # | 任务 | 团队 | 为什么在这个位置 | 状态 |
|---|---|---|---|---|
| **T100** | self 静默丢弃 `Invalid` 记号：十个字节给出逐字节相同的 IR，`a & b` 编译成 `false` | frontend | **✅ 完成 `2e31c8f`** | **已发布** |
| **T88** | **`ptr` 类型（✅ Stage 1 `ebd3d42`）→ `extern fn` 声明（进行中）→ extern codegen** | frontend | 写运行时的唯一闸门 | **Stage 2 进行中** |
| **T4c** | `commonType` 同类型短路先于非数值拒绝 —— **咬过两次**（`enum`、`ptr`），第二次让一张评审表出现错格 | frontend | **T88 之后第一项** |
| **T89** | self 后端 **tier A `vec<T>` codegen**（八操作） | runtime | **✅ 完成 `da81cf6`**。self 与 interp 逐字节一致（3/20/30）；tier B/C 诊断逐字未变；T111 UNDEFINED=0 | **已发布** |
| **T109** | **vec API 三引擎真值表** —— `vec_len`/`vec_get` 是 self 认、cpp 不认的名字（Lead 在复核时一分钟内撞到）；`vec_pop` 有实现但无结果类型 | runtime | 需先出表再决定删还是补。Lead 倾向把 `vec_len`/`vec_get` 从 self 删除 | **S4** |
| **T110** | **`vec_pop`/`vec_get` 结果类型缺失**：`let s: string = vec_pop(v)` 在 `vec<i32>` 上 self 接受、cpp 拒绝 | runtime | 与 T109 同族，一起做 | **S4** |
| **T108** | **`f64` 数组下标在 self 被接受**（`%t5` defined with type double but expected i64），cpp 拒绝 | frontend | `check_types` 的下标分支问的是 `tc_is_numeric`；与 T4c 同族，归 frontend | **T4c 之后** |
| **T111** | **`--self` 产物里「被调用但无 `define` 也无 `declare`」的模块局部符号数必须为 0** | runtime | 本轮实测：修复前精确指出 `codegen_ll__tc_vec_elem_type` 一个符号；30 秒，不需链接、不需 SDK | **新，工具已交付** |
| **T115** | **含 `E`/`e` 的十六进制字面量在三个位置都被发成浮点常量**，`clang -c` 全部拒绝 | runtime | 根因：`is_float_literal` 逐字符扫 `.`/`e`/`E` 不看进制前缀；`0xE` → `0x.0E` | **进行中** |
| **T116** | **`f().field` 在 `--run` 接受、`--compile` 拒绝**（`cannot access field on non-struct value`）；self 编译但发非法 IR | frontend | `collections.map_lookup(m,"k").value` 同样；从未被覆盖因为所有人都自然写 `let v = f(); v.field` | 待 |
| **T117** | **cpp 在长二元表达式链上栈溢出，无诊断**（`exit -1073741571`）；五形状共用；self 不崩 | frontend | 根因 `Sema::inferExpr` 对左深 AST 递归，约 14 KB/帧 | **方案中** |
| **T111** | **`--self` 产物里「被调用但无 `define` 也无 `declare`」的模块局部符号数必须为 0** | runtime | 本轮实测：修复前精确指出 `codegen_ll__tc_vec_elem_type` 一个符号；30 秒，不需链接、不需 SDK | **新，工具已交付** |
| **T93** | self 对**大程序**发出的 DWARF 被 clang 整段丢弃 | runtime | 383 define 全带 `!dbg`，**55 个函数体零位置**（原 54，S1 新增 1 且团队自己报告） | **T89 之后** |
| **T112** | **未闭合字符串报告 `success`、写 `.ll`、退出 0** | frontend | 与 T100 同族，从另一条路逃出空失败通道。比 T100 更糟：它宣布坏产物为成功 | **T88 之后** |
| **T86b** | `f32` 一元负号发非法 IR（`sub i64 0, %float`） | runtime | 与已修的 T86 同源 | 待 |

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T94** | **runtime C API 可迁移性分级**（160 定义 / 69 static / 91 external；**50 个 external self 够不到**） | runtime | T88 落地后第一件事 | **待（T88 之后）** |
| **T95** | 第一批：**字符串 + 值格式化 + 解析 + PRNG**（≈纯计算） | runtime | stdlib 依赖图给出这批的实际边界 | **待（T94 之后）** |
| **T96** | 第二批：**slab 分配器 + 空闲链 + 地址索引** | runtime | **需要位运算**，那是 T104 | **待（T95 之后）** |
| **T97** | 第三批：**GC 标记清扫 + 保守栈扫描** | runtime | **约 130 行必须留平台 shim**，见 §一 | **待（T96 之后）** |
| **T104** | **位运算符 `& \| ^ << >>`** | frontend | slab 位图与地址索引的前提。需先有 T100 | **待（T88 之后）** |
| **T105** | **顶层 `let`（全局变量）+ 运行时扫描全局区** | frontend+runtime | 收集器根集的前提。今天契约明写全局不保命 | **待（T104 之后）** |
| **T98** | `src/**/*.cpp` 归档判定 | toolchain | release 已不依赖（本轮实测：包内三代自举成立） | **待** |

### 第三优先级 —— 自举流水线

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T91** | **release 包内自举的正式门禁** | toolchain | 本轮实测：包内三代收敛 `b21bb24d9ef2fb12`，但**没有任何门禁在守** | **本轮：开发中** |
| **T102** | **发布编译器读不到自己的版本** —— `install()` 装 `BUILDINFO`，而 `build_info_field` 的候选表里没有这个名字；且 `--version` 依赖 cwd，`package-check` 用仓库 cwd 跑包内二进制 | toolchain | **✅ 完成 `2dea907`**。撞出 **T102b**（`--version` 不该依赖 cwd）与 **T102c**（`buildinfo.ps1` 同依赖，今天只是碰巧对） | **已发布** |
| **T91b** | `miko-link.bat` 在**不完整 SDK 布局**上把"选错版本"报成"没有 C 编译器" | toolchain | 实测：`Include\10.0.28000.0` 缺 `ucrt/`，clang 按目录名取最新 | **待** |
| **T101** | **链接脚本应优先选它能满足的 target** | toolchain | 实测：同一 `.ll` 用 GNU target 在裸 shell 成功且收敛到同一哈希 | **待（T91b 之后）** |
| **T91c** | 发布说明没说需要 Windows SDK | toolchain | 成本一行，但不解决任何人的实际问题 | **待（T91b 之后）** |
| **T99** | release 包内**一键自建** `miko bootstrap` 子命令 | toolchain | 现在要人工敲 3 条命令 | **待（T91 之后）** |

### 第四优先级 —— 标准库与运行时边界

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T92** | stdlib 依赖图 + 「纯 Miko 可实现边界」 | stdlib | **18/62 传递性无 C；stdlib 撑不起 Miko 版运行时，运行时必须在它下面** | **本轮：验收通过，待提交** |
| **H3/H4/H5/H7** | 空格集合 / 大小写 / 逐字节分类 / `split` 留 `\r` | stdlib | 生态 | **待** |
| **T16b** | `vec` 缓冲区永不回收 | stdlib+runtime | 需 T89 | **待** |
### 第五优先级 —— 正确性欠账（已登记，未清）

| # | 任务 | 团队 | 状态 |
|---|---|---|---|
| **T55** | 声明返回类型不被强制 | frontend | **待** |
| **T78** | self 窄化通路不存在（已修 `5749987`，判决已落地） | frontend | **完成 2026-12-13** |
| **T79** | 静态范围检查只覆盖正数半边 | frontend | **待** |
| **T77** | `let sum = 0` 推断 i32 → 裁定 C：不改默认，写规格 + 给出口 | frontend | **文档已完成；用例待** |
| **T73** | self 不拒绝同块 `let` 重名 | frontend | **待** |
| **T4c** | `commonType` 同类型短路先于非数值拒绝 —— **已咬过两次**：第一次 `enum`，第二次 `ptr`（T89 S1 的 cpp 列把 `ptr == ptr` 判成 `Unknown`）。**promoted：T88 之后 frontend 的第一项** | frontend | **下一项** |
| **T19b/c** | 同首段模块体被丢弃 / 模块命名规则（台账 2 条绑在这） | frontend | 待 |
| **T24** | `parser.miko` 的 `parse_program` 无失败通道 | frontend | 待 |
| **T22** | 单行 `struct { x: i64 }` 解析失败 | frontend | 待裁 |
| **T45** | `append_str` 是内建但 C 后端零引用 | frontend | 待 |
| **T5** | 自举 IR 正确性：`alias.Type` / 字符串路径 import | frontend | 待 |
| **T81** | `type-matrix.ps1` 多配置下静默选错编译器 | toolchain | **完成 2026-12-13 `1c9a449`** |
| **T84/85** | 保守 GC 可见性边界（契约已写 `d2bfee5`，用例归属待裁） | runtime | **契约已写；用例待裁** |
| **T82** | `char_at` 跨 TU 不内联（LTO opt-in 已落地 1.19×） | runtime | **完成** |
| **T46** | `MIKO_HEADER_SIZE` 抄成 2294 份字面量 16 | runtime | 待 |
| **T43** | 自举 IR 缺 triple / datalayout | runtime | 待 |
| **T12A** | GC 自适应阈值 `L/T + 1` | runtime | 待 |
| **T13** | fuzz lexer/parser + 崩溃回归库 | toolchain | 待 |
| **T8** | 工具链硬门禁：LLVM 版本失败、macOS 进 gate | toolchain | 待 |
| **T18** | `findStdlibRoot` 按目录名判身份 | toolchain | 待 |
| **BENCH** | 跨语言基准（已完成，`.Count` 修复入库） | toolchain | **完成** |
| **PAD** | `pad_start` 宽度公式 | stdlib | **完成 `a2e9201`** |
| **T14** | LICENSE / 治理 | Lead（需所有者拍板） | **阻塞** |

---

## 四、执行纪律（全员适用）

1. **串行**：一个团队同一时间只跑一个任务，走完【方案评审→开发测试→验收→发布】才领下一个。
2. **证据只对被量的那棵树有效**：出读数前先贴 `rebuild-stage0.ps1 -Check` 的 verdict，并注明 `dist/miko.exe` 是用哪棵树建的。
3. **「exit 0」不是通过**：自举产物必须经 `clang -c` 校验；stdlib 用例必须三列分别判定。
4. **门槛要能红**：任何新判据必须配负对照，证明它在被测对象坏掉时会响。
5. **说不出「好方案最坏值」与「坏方案最好值」两个锚，就是判据没被校准**。
6. **绝对量进台账，结构量进闸门**。
7. **跨后端的缺陷优先于单引擎的缺陷**。
8. **三引擎一致不是正确性证据**，只是一个假设被贯彻了三遍。
9. **不要让一个任务同时承担两件事的判据** —— 会让一条红说错名字。
10. **PowerShell 变量名大小写不敏感**：内部变量不得复用强类型参数名。
11. **推断出的前置条件必须被实测确认**，否则会阻塞一个本来能做的工作（T87 的教训）。
12. **新增用例编号必须落在本团队的区间内**，区间外的一律不受理。

---

## 五、环境事实（新成员必读，本轮实测）

- `dist/miko.exe` 不在版本控制，**每个新 worktree 第一个动作就是 `pwsh -NoProfile -File tools/rebuild-stage0.ps1`**。
- 裸 shell 里 clang 报 `stdio.h not found`。链接要么套 `tools/run-in-vs-env.ps1`，要么走 `bootstrap.ps1` / `rebuild-stage0.ps1` 自带的 `Get-MikoEnv`。
- **`vcvars64` 本机可用**：`C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat`。`Find-Vcvars64` 能找到它，`Read-VcvarsEnvironment` 读回 105 个变量。`bootstrap.ps1`（`-Generations 3`）与 `rebuild-stage0.ps1 -Force` 在 `auto` 模式下**都实际验通、exit 0**。
- **⚠ 不要用相对路径当 `-RepoRoot`**：`Get-MikoEnv` 内部 `Join-Path $RepoRoot 'out/env-probe'` 得到 `.\out\env-probe`，再把它当 `ProcessStartInfo.WorkingDirectory`，相对路径在子进程里解析成别处，`vcvars64` 于是报 `The system cannot find the path specified`，表现为 **`NO_SDK`**。**这个 `NO_SDK` 是仪器假象，不是环境缺陷** —— Lead 本轮先在它上面判错过一次，写进了队列，随后被 `rebuild-stage0 -Force` 的 exit 0 和 `bootstrap.ps1 -Generations 3` 的 exit 0 推翻。**传绝对路径。**
- `run-in-vs-env.ps1` 的 `-Target` 只接受 `.ps1`，不能直接传 `.bat`。要对一个 `.bat` 走它的环境，包一层 `.ps1`，在里面 `Push-Location` 再 `cmd /c xxx.bat`。
- `--opt` 默认 **0**，`miko-link.bat` 默认 **`-O2`**。基准必须显式写 `--opt 2`。
- `miko --self` 用 `--self <prefix>`，不用 `--compile --emit-ir`。两者产出的 IR 不同（后者 3.24 MB，前者 4.62 MB）。
- `miko.toolchain` 缺失时会走回退路径直接 spawn clang，**行为与 `miko-link.bat` 不同，失败点极不可疑**。见 `docs/SELF_BACKEND_KNOWN_ISSUES.md` 第 2 条。
- 对照工具链本机可用：`go 1.25.6` / `rustc 1.98.0` / `gcc 15.2.0` / `clang 22.1.8`。
