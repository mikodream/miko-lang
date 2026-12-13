# Miko 全局待办任务队列（Lead 维护）

> 本文件是项目唯一的任务排序来源。Lead 每完成一轮验收与发布后重写本文件。
>
> **排序原则**（按任务规划优先级）：编译器核心基础能力 > C/C++ 组件迁移 > 自举流水线 > 自举闭环验证 > 工具链/标准库/稳定性/文档。

---

## 一、基线（2026-12-14，HEAD `b44a34e`，Lead 本轮实测）

| 维度 | 事实 | 证据 |
|---|---|---|
| difftest | **129 pass / 2 known / 0 fail / 0 stale-ledger / 0 env-unready（131 用例）** | `tools/difftest.ps1` |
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
| 一个字节类型 | `let b: byte` → **`error: unknown type 'byte'`** | 两个前端都拒绝 |
| 取地址 | `&x` → **`error: cannot initialize variable 'p' of type 'i64' with 'bool'`**（`&` 被当成逻辑与） | 两个前端都拒绝 |
| 指针算术 / 下标 | 不存在 | — |
| struct 字段偏移可计算 | 不存在 | — |

**所以 T88（FFI + 裸指针）不是一个「可以排后面」的特性，它是整条迁移路的闸门。**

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
| **T88** | **`extern fn` 声明（两个前端全链路）+ 裸指针类型 `ptr`** | frontend | 写运行时的**唯一闸门**。没有它，`miko_runtime.c` 无论怎么组织都重写不了 | **本轮：方案编写中** |
| **T89** | self 后端 `vec<T>` codegen（P0-STD-003 C 档 A） | runtime | 类型层 A/B/E 已完成、gate 4/4 已建立；缺 codegen。没有任何 `vec` 则 stdlib 在 self 上全废，Miko 版运行时也写不了 | **本轮：方案编写中** |
| **T93** | self 后端对**大程序**发出 clang 拒绝的 DWARF（`inlinable function call ... must have a !dbg location`） | runtime | 本轮实测：`--self` 的 4.6 MB IR 被 clang 报 14 处该警告后 `ignoring invalid debug info`。小程序不触发，所以现有 `dwarfcheck` 绿着 | **待（T89 之后）** |
| **T86b** | `f32` 一元负号发非法 IR（`sub i64 0, %float`），且 `is_float_ty` 只认 f64 | runtime | 与已修的 T86 同源，今天可复现 | **待** |

### 第二优先级 —— 把 C/C++ 组件迁移为 Miko

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T94** | **runtime C API 的可迁移性分级**（160 个函数按「纯计算 / 需 FFI / 需线程 / 需 GC 内部」分档） | runtime | T88 落地后的第一件事：先分级再迁，不然会写出一个「迁不动的一半」 | **待（T88 之后）** |
| **T95** | `runtime/miko_runtime.c` 第一批迁移：**字符串 + 值格式化 + 解析 + PRNG**（≈纯计算，无平台依赖） | runtime | 迁完这一批，runtime 的 C 体积第一次下降 | **待（T94 之后）** |
| **T96** | `runtime/miko_runtime.c` 第二批：**slab 分配器 + 空闲链 + 地址索引**（需要 FFI 拿内存） | runtime | 高风险批，需 T88 | **待（T95 之后）** |
| **T97** | `runtime/miko_runtime.c` 第三批：**GC 标记清扫 + 保守栈扫描**（需要 setjmp 等价物） | runtime | 最难，可能永久需要平台 shim | **待（T96 之后）** |
| **T98** | `src/**/*.cpp` 归档判定：开发流程不再依赖 C++ 前端 | toolchain | release 已不依赖；要把 `rebuild-stage0` 的 host 从 C++ 换成上一代 Miko | **待** |

### 第三优先级 —— 自举流水线

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T91** | **release 包内自举的正式门禁**（`tools/release-self-bootstrap.ps1`） | toolchain | 今天靠 Lead 手工证的那条链要变成常驻门禁 | **本轮：方案编写中** |
| **T99** | release 包内**一键自建**：`miko bootstrap` 子命令，包内无 C++ 也能重建自己 | toolchain | 现在要人工敲 3 条命令 + 1 个 link 脚本调用 | **待（T91 之后）** |

### 第四优先级 —— 标准库与运行时边界

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T92** | **stdlib 对 builtins 的依赖普查 + 「纯 Miko 可实现边界」清单** | stdlib | 逐函数列出它调了哪些内建、那些内建落到哪个 `miko_*` C 函数。这是 T94 分级表的输入，也是「哪些 stdlib 能脱离 C 运行时」的唯一依据 | **本轮：方案编写中** |
| **H3/H4/H5/H7** | 空格集合 / 大小写 / 逐字节分类 / `split` 留 `\r` | stdlib | 生态 | **待（T92 之后）** |
| **T16b** | `vec` 缓冲区永不回收 | stdlib+runtime | 需 T89 | **待** |

### 第五优先级 —— 正确性欠账（已登记，未清）

| # | 任务 | 团队 | 状态 |
|---|---|---|---|
| **T55** | 声明返回类型不被强制 | frontend | **待** |
| **T78** | self 窄化通路不存在（已修 `5749987`，判决已落地） | frontend | **完成 2026-12-13** |
| **T79** | 静态范围检查只覆盖正数半边 | frontend | **待** |
| **T77** | `let sum = 0` 推断 i32 → 裁定 C：不改默认，写规格 + 给出口 | frontend | **文档已完成；用例待** |
| **T73** | self 不拒绝同块 `let` 重名 | frontend | **待** |
| **T4c** | `commonType` 同类型短路先于非数值拒绝 | frontend | 待 |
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
