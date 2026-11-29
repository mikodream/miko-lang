# Miko 测试体系与发布质量门禁改进方案

状态：待 Team Lead 审核。本文只给方案，不改代码。
基线：分支 `publish`，`d9330f6 perf: filter gc stack roots before marking`，`MIKO_VERSION="0.2.0"`。

---

## 0. 结论摘要

当前门禁的形状是好的：三引擎差分、两代自举、诊断形态、类型矩阵、DWARF 五件事都有人管，且每条规则在脚本里都写清了它要防的失败模式。问题不在思路，在于**覆盖的边界没人量过**，于是边界外的东西一路绿。

本方案的核心结论只有三条：

1. **已存在一个出货级 P0 缺陷，整套门禁看不见它。** 发布包里的自举编译器无法编译发布包里的标准库：任何 `import core.string as s;` 的程序在自举后端直接失败（`vec<T>` 与 `len(i64)` 无法 lower）。C++ 后端正常。原因很直接——`tests/diff/` 里 `^import` 命中数为 0，而唯一碰到标准库的 ctest 用例只跑 `--run`（解释器）。
2. **86 个 ctest 用例从未在 CI 里执行。** 两个 workflow 中 `ctest` 出现次数为 0。`enable_testing()` 注册的 86 个用例里，modules / package / vec / 标准库 / sys_io / clock / C 自举链的覆盖全部只存在于这些从不运行的用例中。
3. **三个门禁脚本会在"环境不满足"时给出与"代码坏了"无法区分的结论。** `runtime-resource-test.ps1` 只看 PATH 里有没有 `clang`（本机复现：该 clang 找不到 `stdio.h`，脚本 throw）；`difftest.ps1` 把 `miko.toolchain` 缺失、链接器不可用、后端真的拒绝三者折叠成同一个 `REJECT` 单元格；`dwarfcheck.ps1` 在缺 `llvm-dwarfdump` 时降级为 skip 并 `exit 0`。

配套目标：用例 34 → 76，ctest 86 → ≥110 且分层进 CI，退出码语义化（环境失败 ≠ 用例失败），性能回归首次进门禁，六个平台共用一份不动点哈希。

---

## 1. 现状证据

全部为本次在本机实际执行或读取所得，附可复现命令。

### 1.1 P0：出货编译器无法编译出货标准库

```
PS> dist\miko.exe --emit-ir out\probe3\only_trim.miko out\probe3\only_trim.self
codegen_ll: `len` applied to a value of type 'i64', which this backend cannot lower
codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)
exit 1
```

同一源码在 C++ LLVM 后端 `--compile --emit-ir` 退出码 0。逐项确认：

| 探针 | 自举后端 | C++ 后端 |
| --- | --- | --- |
| `import core.string` + `s.trim(...)` | **exit 1** | exit 0 |
| `import core.string` + `s.starts_with(...)` | **exit 1** | exit 0 |
| `import core.string` + `s.split(...)` | **exit 1** | exit 0 |
| `print(len("ab"))`（无 import） | exit 0 | exit 0 |
| `examples/std_string.miko` | **exit 1** | exit 0 |
| `examples/std_collections.miko` | **exit 1** | exit 0 |
| `examples/vec_basics.miko` | **exit 1**（`vec<T> is not available in the self-hosted backend`，能力边界） | exit 0 |

即使是不涉及 `vec` 的 `trim` / `starts_with` 也失败：**整个被导入模块都要 lower**，因此 `stdlib/core/string.miko:135` 的 `pub fn split(...): vec<string>` 与 `:156` 的 `join(parts: vec<string>, ...)` 让该模块的每一个函数都不可用。

而这个模块随每个发布包出货：

- `release.yml:324`（Linux/macOS）`cp -r stdlib/core "$root/stdlib/"`
- `release.yml:443`（Windows 交叉编译）同上
- `release.yml:240-253` 出货的自举编译器正是从自举后端链出的 stage1

两个独立的后端缺口：`vec<T>` 完全无 runtime 支持；`len(x)` 在 x 被推断为 `i64` 时无法 lower。

**为什么门禁看不见**：`Select-String -Path tests\diff\*.miko -Pattern '^import'` 命中 0。三引擎差分用例里没有一个 import。唯一覆盖标准库的 ctest 用例（`CMakeLists.txt:610 miko_std_string_run`、`:592 miko_vec_basics_run`、`:626 miko_std_collections_run`）命令是 `miko ... --run`，即**只跑 C++ 解释器**，两个 LLVM 后端一次都没被要求编译过这些程序。

### 1.2 86 个 ctest 用例从未在 CI 执行

```
PS> Select-String -Path .github\workflows\*.yml -Pattern 'ctest'
(无输出)
```

- `CMakeLists.txt:303` `enable_testing()`，共 86 处 `add_test`。
- `gate.yml` 只跑 7 个检查：行尾（34-36）、runtime 资源（93-97）、difftest（154-158）、static15（160-168）、type-matrix（170-174）、bootstrap（176-180）、dwarfcheck（182-197）。
- `release.yml` 在 `build` job 里跑 runtime 资源、difftest、dwarfcheck、static15、type-matrix、bootstrap（212-306），其余是打包与冒烟。

于是这些只存在于 ctest 的覆盖在 CI 中为 0：`miko_modules_run`、`miko_package_import_run`、`miko_module_enums_run`、`miko_std_math_run`、`miko_std_io_run`、`miko_clock_run`、`miko_sys_io_run`、`miko_bootstrap_*_c_e2e`（9 个）、`miko_bootstrap_*_c_syntax`（6 个）、`miko_bootstrap_stage0_stage1_stage2_smoke`、`miko_bootstrap_llvm_self_hosting`、`miko_llvm_driver_builds_compiler`、`miko_llvm_selfhosted_miko_exe`。

`ROADMAP.md:493` 明确写过这些例子"承担门禁职责"——它们在 cmake 里承担，在 CI 里不承担。

### 1.3 ctest 用例本身的断言强度

| 类别 | 数量 | 断言方式 | 强度 |
| --- | --- | --- | --- |
| `*_types` | 15 | 仅退出码 | 弱：AST/类型输出任意变化都不会报错 |
| `*_ast` | 3 | 仅退出码 | 同上 |
| `*_tokens` | 1 | 仅退出码 | 同上 |
| `*_run` | 34 | `PASS_REGULAR_EXPRESSION` 子串 | 中：额外输出不影响通过；且只跑 `--run` |
| `*_error` | 11 | `ExpectFailure.cmake` + `EXPECTED_ERROR` 文本 | 强 |
| `*_c_syntax` / `*_c_e2e` / `*_smoke` | 16 | 生成物 + 编译/运行 | 中 |

19 个用例只断言"进程退出 0"。它们对 `--debug-ast` / `--debug-types` 的输出内容零约束。

### 1.4 差分用例的语言特性覆盖

`tests/diff/` 共 34 个 `.miko`（20 `.expected` + 14 `.reject`），加上 `examples/*_error.miko` 11 个，difftest 实际跑 45 例。特性扫描：

| 特性 | 命中用例 | 结论 |
| --- | --- | --- |
| `import` / `package` | 无 | **0 覆盖** |
| `vec<` | 无 | **0 覆盖** |
| `clock` / `sys_io` | 无 | **0 覆盖** |
| `thread` / `mutex` | 无 | **0 覆盖** |
| `gc_` | 无 | **0 覆盖** |
| `struct` | 12_structs | 单例 |
| `enum` | 13_enums, 32_bad_enum_member | 覆盖 |
| `file_` | 20_file_handle | 单例 |

`examples/` 43 个程序，35 个被 ctest 引用，8 个无人引用（`enum_stage1`、`guess`、`input`、`module_enums_lib`、`module_struct_types_lib`、`modules_input`、`short_circuit`、`stage0_builtins`）。其中 `guess` / `input` / `modules_input` 需要 stdin，而 difftest 的 stdin 通道是**死代码**：`tools/difftest.ps1:101` 声明了 `$stdinFile`，`:115-117` 写标准输入，但 5 处调用（158、169、183、192、204）全部没传该参数。**`input()` / `read_line` 类程序零自动化覆盖**。

### 1.5 环境失败被报成代码失败

**runtime 资源测试**

```
PS> pwsh -NoProfile -File tools\runtime-resource-test.ps1 -RepoRoot .
.\runtime\miko_runtime.c:15:10: fatal error: 'stdio.h' file not found
runtime-resource: compile failed for test 0 with exit code 1
exit=1

PS> clang -std=c11 -O2 -I runtime tests\runtime_resource.c runtime\miko_runtime.c -o out\probe_clang.exe
'stdio.h' file not found                                    # clang 22.1.8，无 SDK 环境

PS> gcc -std=c11 -O2 -I runtime tests\runtime_resource.c runtime\miko_runtime.c -o out\probe_gcc.exe
exit=0
PS> out\probe_gcc.exe
runtime-resource: pass
```

`tools/runtime-resource-test.ps1:18-27` 的选择顺序是 `MIKO_CC` → PATH 上任意 `clang` → `cc`，**不验证选中的编译器能否编译一个 translation unit**。这台机器上 PATH 上的 clang 恰恰是不能用的那个，而这个脚本是 `gate.yml:93` 与 `release.yml:212` 的**第一个**检查项。

讽刺的是仓库已经有正确的解：`cmake/MikoCCFlags.cmake:14-56` 专门为"execute_process 不继承 MSVC/SDK 的 INCLUDE/LIB"注入 include 与 lib 路径，`cmake/BootstrapSyntax.cmake:11-13` 也 include 了它。`runtime-resource-test.ps1` 绕过了这套机制，把同一个问题重新踩了一遍。

**difftest**

```
PS> dist\miko.exe tests\diff\01_hello.miko out\probe_self      # miko.toolchain 不存在
clang: error: unable to make temporary file: permission denied
miko: linking failed with exit status 1
miko: the .ll was written; check miko.toolchain for the clang paths
failed
PS> pwsh -NoProfile -File tools\difftest.ps1 -RepoRoot .
...
difftest: 25 / 45 cases agree with expected output across all backends
（20 个用例 Self 列全为 REJECT / CRASH）
```

`miko.toolchain` 被 `.gitignore` 忽略、由 `gate.yml:147` 现场写入。缺它时 difftest 输出了一个**看起来像后端全线回归**的表格，而脚本里没有任何前置检查会把这种情况判成"环境未就绪"。

**诚实披露**：本机沙箱禁止 clang 在链接期创建临时文件，因此我无法在本机确认"三端一致 45/45"的当前基线。上表 Self 列的 REJECT 属环境限制，不是后端回归。验收阶段必须在能正常链接的机器上重新取基线，本方案不把该数字当既成事实。

### 1.6 静默通过

| 位置 | 行为 | 后果 |
| --- | --- | --- |
| `dwarfcheck.ps1:150-151` | 找不到 `llvm-dwarfdump` 时 `$dwarfSkipped`，后续 `exit 0` | 制品级 DWARF 断言无声消失 |
| `gate.yml:196` | 固定 `-IROnly` | gate 里"制品里有 DWARF"这件事**从不检查**，只在 release 检查 |
| `bootstrap.ps1:97` | 无 `.expected` 的用例直接 `continue` | 用例被静默跳过，不计数、不报错 |
| `bootstrap.ps1:171-179` | `$hashes.Count > 1` 才比较 | 只跑 1 代时不检查不动点，仍 `exit 0` |
| `check-line-endings.ps1:7` | 只查 `git ls-files -- '*.miko'` | `.expected` / `.reject` / `.ps1` / `.yml` / `.c` 不受约束 |
| `difftest.ps1:88` | `Normalize` 吞掉 `CRLF` | 即使 `.expected` 变成 CRLF 也不会被任何检查发现 |

`release.yml:303-306` 把不动点哈希钉成 `FAFD73FC5B317FF3`，但 `gate.yml:176-180` 只比较两代是否彼此相同、**不钉值**。哈希发生漂移时 gate 仍然绿，只有 push 到 main 的 release 才会红。

### 1.7 同一规则有两套实现，且判据不同

`release.yml:635-675` 在 Windows 验证 job 里**重新实现了一遍 difftest 的比较逻辑**，而不是调用 `tools/difftest.ps1`。两套的归一化不一致：

- `difftest.ps1:88-98`：只删除**尾部空行**，保留前导与内部空白。
- `release.yml:643-648`：`$t.Trim()`，前导空白也删。

同一个程序在 gate 里过、在 release 验证里不过（或反之）是可能的。另外 `release.yml:464-465` 跳过 `*_error.miko`，而 `difftest.ps1:231` 把 `*_error` 当拒绝用例跑——两个 harness 对同一批文件的语义不同。

### 1.8 未知即回避：`T[]` 语法分歧被绕过而非记录

C++ 前端与自举前端对 `let a: i64[] = [1, 2, 3];` 的判断不一致：

```
C++ 后端:  exit 1，13 条 parse 错误级联（expected ';' after let statement, got LeftBracket ...）
自举后端:  exit 0
```

`tools/static15.ps1:20-23` 的注释记录了这个分歧，处理方式是**把用例改成两边都能解析的写法**：

> Arrays are declared without a type annotation (`let a = [1, 2, 3];`), which is why the first version of this case - `let a: i64[] = [1, 2]` - made the C++ frontend report a parse error instead of the semantic one.

于是分歧本身没有进入任何断言。这正是"覆盖边界没人量"的典型形态：规则为了保持绿而被缩小。

### 1.9 性能无门禁

`benchmarks/README.md` 记录了两类 30 倍级回归，全部由人工发现：

- `str_scan`：`char_at` 内部重算 `strlen`，20 KB × 20 次从 278 ms 降到 8 ms。
- 编译器 lex 阶段：`token.append_token` 用 `stream = stream + piece`，93 KB 输入 70 375 ms → 320 ms；`compiler/codegen_ll.miko` 67 245 ms（未完成链接）→ 1 780 ms。

CI 中性能断言数量为 0（`sanitize|ASAN|TSAN|UBSAN|valgrind` 在 `tools/`、`CMakeLists.txt`、`cmake/`、workflows 中命中数亦为 0）。`benchmarks/` 有 6 个 `.miko` 与同名 `.go`，无阈值、无基线文件、无回归判定。

### 1.10 平台与文档

- `gate.yml:27` 只有 `windows-latest`。Linux / macOS 上没有 gate，只有 push 到 `main` 时才由 release 跑用例（`release.yml:31-34`）。当前分支是 `publish`，因此这些检查在本分支上按定义不触发。
- `docs/MATURITY.md:9-10` 的 `45/45`、`20/20` 与实际一致（45 = 34 + 11；20 = 有 `.expected` 的用例数），但 `ROADMAP.md:493` 写"12 个拒绝用例"，实际为 11。没有任何门禁校验文档里的数字，漂移只能靠人发现。

  *（2026-11-30 补记：这条审计当时成立的数字已被后续任务改动 —— MATURITY 现为 `44 通过 + 2 登记 / 46 用例`、自举 `21/21`。这次是**正确传导**（T4 新增用例），不是漂移；但它恰好印证了本条的意思：数字会动，而发现"动了、以及为什么动"仍然只能靠人。三处同步改完之后又出现一份文档引用旧值，也是同一个问题的现场演示。）*

- 发布包会带上 `tests/`（`release.yml:327`、`:446`，共 79 个受版本管理的测试文件），但包里没有任何命令能运行它们——`miko` 没有 `--selftest`。用户拿到包后无法自证这个二进制是好的。

---

## 2. 目标与缺陷分级

| 级别 | 定义 | 本次方案产出 |
| --- | --- | --- |
| P0 | 出货物对用户可见地不可用，或门禁对"真实缺陷"完全失明 | 让 1.1 与 1.2 进入门禁并变红；修复 `vec<T>` / `len(i64)` |
| P1 | 门禁会给出错误结论，或关键属性无任何自动断言 | 退出码语义、环境前置检查、skip 政策、性能门禁、DWARF 制品断言、单一哈希来源 |
| P2 | 文档、命名、重复实现、覆盖缺口 | 文档数字校验、harness 去重、行尾范围、用例命名 |

原则：**先让缺陷可见，再补覆盖，再修，最后加固**。任何"先修 bug 再加测试"的顺序都会让我们无法证明修复有效。

---

## 3. 测试分层

六层，每层有明确的运行时机与时间预算。命名用 ctest `LABELS` 落地。

| 层 | 名称 | 内容 | 运行时机 | 预算 | 失败级别 |
| --- | --- | --- | --- | --- | --- |
| L0 | 卫生与前置 | 行尾/编码、`.expected` 完整性、用例名唯一、`miko.toolchain` 与链接器可用性、文档数字、工具链版本 | 每次 push / PR，最先 | ≤ 60 s | P0（环境问题立即停，不再往下跑） |
| L1 | runtime 单元 | `tests/runtime_*.c` 六个用例；Linux 上 ASan+UBSan 一份 | PR（原生）+ nightly（sanitizer） | ≤ 3 min | P0 |
| L2 | 前端一致性 | `static15`（诊断形态）、`type-matrix`（接受/拒绝一致）、语法矩阵（`T[]`、泛型、注解） | PR | ≤ 5 min | P1 |
| L3 | 三引擎差分 | `difftest` 76 例 × 3 引擎（interp / cpp / self），含 stdin 用例、import 用例、runtime 错误矩阵 | PR | ≤ 15 min | P0 |
| L4 | 自举与不动点 | `bootstrap` 2 代 × 全部 `.expected` 用例；IR 哈希与仓库内基线一致 | PR（2 代）+ nightly（3 代） | ≤ 20 min | P0 |
| L5 | 制品与性能 | 包内自包含冒烟、`--selftest`、DWARF 制品断言、六平台交叉验证、性能阈值 | release + nightly | ≤ 45 min | P0 / P1 |

分层依据：L0/L1 便宜且能解释绝大多数"红得莫名其妙"；L3 是唯一能发现"两个实现互相不一致"的层，必须最厚；L4 只能在 L3 绿之后才有意义（差分先证明后端会编译程序，再证明它能编译自己）；L5 需要制品，本地无法替代。

---

## 4. 覆盖范围

### 4.1 现状矩阵

| 语言/运行时特性 | interp | cpp LLVM | self LLVM | 说明 |
| --- | --- | --- | --- | --- |
| 基础表达式/控制流/函数/递归 | ✅ | ✅ | ✅ | difftest 01-09 |
| i64/浮点/字面量/转义/嵌入 NUL | ✅ | ✅ | ✅ | difftest 03/09/14/17/19 |
| struct | ✅ | ✅ | ✅ | 12_structs |
| enum | ✅ | ✅ | ✅ | 13_enums |
| 数组 + 越界/除零 | ✅ | ✅ | ✅ | 10/11 |
| 静态拒绝（14 类） | ✅ | ✅ | ✅ | 21-33 + reject |
| `import` / module / package | ⚠️ 仅 `--run` | ❌ | ❌ | **P0 缺口** |
| `vec<T>` | ⚠️ 仅 `--run` | ❌ | ❌ | **P0 缺口** |
| `stdlib/core/*`（string/math/collections/io） | ⚠️ 仅 `--run` | ❌ | ❌ | **P0 缺口，且已实测失败** |
| `clock` / `sys_io` | ⚠️ 仅 `--run` | ❌ | ❌ | P1 缺口 |
| `input()` / `read_line` | ❌ | ❌ | ❌ | stdin 通道是死代码 |
| file 句柄生命周期 | ⚠️ 半边 | ⚠️ | ⚠️ | 仅 20_file_handle 单例 |
| 线程 / mutex / join 可见性 | ❌ | ❌ | ❌ | 仅 C 层 runtime 测试 |
| GC 对象图 / 循环引用 / 多线程压力 | ❌ | ❌ | ❌ | 仅 C 层 runtime 测试 |
| 诊断形态（位置/caret/错误码） | — | ❌ | ✅ | static15 仅覆盖自举前端 |

✅ 断言内容　⚠️ 只断言退出码或只跑单一引擎　❌ 无覆盖

### 4.2 目标覆盖

`tests/diff` 从 34 例增至 76 例（+42），分组如下。每组都要有正例与反例，且正例必须是 `.expected` 精确比对，不接受子串。

| 组 | 主题 | 新增 | 要点 |
| --- | --- | --- | --- |
| A | 标准库三引擎 | 8 | `core.string`（trim/split/join/case）、`core.math`、`core.collections`、`core.io` 各 2 例（1 正 1 负） |
| B | `vec<T>` | 6 | 创建、push、索引、`len`、迭代、引用语义与扩容 |
| C | 模块/包 | 4 | import、alias、私有可见性、跨模块 struct |
| D | 标准输入 | 3 | 移入 `tests/diff/fixtures/*.stdin`，difftest 传 `-stdinFile` |
| E | 运行时错误矩阵 | 6 | 越界、除零、坏索引、打开不存在的文件、双关闭、重复 destroy |
| F | 并发与资源 | 3 | thread join 后可见性、mutex 计数、并发 file 写串行化 |
| G | GC | 3 | 大量字符串分配后回收、嵌套对象、循环引用只标记一次 |
| H | 前端一致性 | 5 | `T[]`、泛型嵌套、注解省略、多返回值、隐式转换边界 |
| I | 数值/字符串边界 | 4 | i64 极值与溢出、UTF-8、空字符串索引、超长字面量 |
| J | 诊断形态 | 14 | 现有 14 个 `.reject` 全部追加 `file:line:col` + caret + 稳定错误码断言 |

H 组需要先决策：`T[]` 是统一语法还是记为已知限制。若记为已知限制，必须写进 `tests/known-limitations/` 并带到期版本，且 `type-matrix` 要显式断言"两侧都不接受"或"两侧都接受"，不能继续靠回避。

`ctest` 从 86 增至 ≥110：新增 A/B/E 组的 ctest 镜像（`--run` 之外的 `--emit-ir` 路径）、6 个 `*_types` 内容断言、包内 `--selftest` 用例。

---

## 5. 验收标准

每条都可执行、可判定。全部通过才算方案落地。

| # | 验收项 | 判定命令 | 阈值 |
| --- | --- | --- | --- |
| AC1 | 差分覆盖达标 | `pwsh tools/difftest.ps1 -RepoRoot .` | 用例 ≥ 76，三引擎一致率 76/76 |
| AC2 | 标准库在自举后端可用 | 新增 A 组用例 + `dist\miko.exe --emit-ir examples\std_string.miko` | exit 0，且输出与 `.expected` 逐字节一致 |
| AC3 | `vec<T>` 在自举后端可用 | B 组用例 | 6/6 三引擎一致 |
| AC4 | ctest 进入 CI 且分层 | `ctest --test-dir build -L fast` / `-L slow` | fast ≤ 10 min 且用例 ≥ 60；slow ≤ 45 min |
| AC5 | 无退出码-only 用例 | 扫描 `CMakeLists.txt` | `*_ast`/`*_tokens`/`*_types` 中仅断言退出码的用例数 = 0 |
| AC6 | 环境失败不再伪装成用例失败 | 删掉 `miko.toolchain` 后跑 difftest | 退出码 78，stderr 明确写出缺失文件与修复命令；用例失败数 0 |
| AC7 | runtime 测试编译器自证 | 在 `clang` 无 SDK 的机器上跑 `runtime-resource-test.ps1` | 自动跳过不可用编译器并选中可用者；全 6 个用例 pass，或明确 exit 78 |
| AC8 | sanitizer 干净 | Linux job `-fsanitize=address,undefined` 跑 L1 | 0 报告、0 泄漏 |
| AC9 | 性能回归可见 | `tools/gate/perf-gate.ps1` | `str_scan` / `str_build` / 自举编译三基准，连续 3 次取中位数，回归 > 20% 判失败 |
| AC10 | 不动点单一来源 | `gate.yml` 与 `release.yml` 读同一文件 | 两处均读 `.github/miko/ir-hash.txt`，脚本内无硬编码字面量 |
| AC11 | skip 即失败 | `dwarfcheck.ps1` 缺 `llvm-dwarfdump` | 退出码非 0；或 gate 强制非 `-IROnly` 并先断言工具存在 |
| AC12 | 文档数字受校验 | `tools/gate/doc-numbers.ps1` | `MATURITY.md` / `ROADMAP.md` 中用例数、拒绝数、平台数与实际一致 |
| AC13 | 包可自证 | 解包后 `./miko --selftest tests/diff`（或等价子命令） | 全绿；包内 `tests/` 不再是无主资产 |
| AC14 | 双平台 gate | `gate.yml` matrix | Windows + Linux 均跑 L0–L4 |
| AC15 | 单一比较实现 | release 验证 job | 调用 `tools/difftest.ps1`，`release.yml` 内无内联比较逻辑 |
| AC16 | 行尾范围 | `check-line-endings.ps1` | 覆盖 `.miko` `.expected` `.reject` `.error` `.ps1` `.yml` `.c` |

---

## 6. 失败判定

### 6.1 退出码语义（先立规矩，再加用例）

| 码 | 含义 | 处置 |
| --- | --- | --- |
| 0 | 全绿 | 继续 |
| 1 | 至少一个用例真实失败 | 阻断；报告必须列出用例名 × 引擎 |
| 78 | 环境未就绪（缺工具、缺 `miko.toolchain`、链接器不可用） | 阻断但**不计入用例失败**；报告必须给出修复命令 |
| 2 | 配置错误（参数缺失、路径不存在） | 阻断；属脚本缺陷 |

现状问题：`difftest.ps1:298` 直接 `exit $failures`，环境问题被算进失败数；`bootstrap.ps1` 混用 1 与 2；`runtime-resource-test.ps1` 用 `throw`（统一落成 1）。

### 6.2 判定表

| 失败 | 级别 | 阻断合并 | 阻断发布 | 判据 |
| --- | --- | --- | --- | --- |
| 任一 `.expected` 用例在某引擎 REJECT 或输出不符 | P0 | 是 | 是 | 三引擎精确比对 |
| `.reject` 用例被任一引擎接受 | P0 | 是 | 是 | 精确 |
| 两代 IR 哈希不同，或与 `ir-hash.txt` 不符 | P0 | 是 | 是 | SHA256 前 16 位 |
| 自举某代无法编译全部 `.expected` 用例 | P0 | 是 | 是 | 逐例比对 |
| 包内冒烟 或 `--selftest` 失败 | P0 | — | 是 | 解包后执行 |
| L1 runtime 非零退出 / sanitizer 有报告 | P0 | 是 | 是 | 退出码 / 报告 |
| 诊断缺 `file:line:col` 或缺 caret | P1 | 否 | 是 | 正则 |
| `type-matrix` 出现接受/拒绝分歧 | P1 | 是 | 是 | 两侧判定 |
| DWARF 断言被 skip | P1 | 是 | 是 | skip 计数 > 0 |
| 性能中位数回归 > 20% | P1 | 否 | 是 | 三基准 |
| 文档数字漂移 | P2 | 否 | 否 | 脚本比对 |
| 用例命名冲突（如两个 `20_`） | P2 | 否 | 否 | 前缀唯一性 |

### 6.3 不稳定用例（flaky）

1. 同一用例单独重跑 1 次，两次都失败才判失败；一次失败一次通过进 `tests/quarantine/`，并自动开 issue。
2. `tests/quarantine/` 不计入 AC1 的分母，但**必须在 summary 里打印条目数与最早隔离日期**。
3. 隔离超过 14 天未修复，升级为 P0。
4. 禁止用放宽断言换绿：任何对 `.expected` 的修改必须在 PR 描述里说明"为什么新输出是正确的"。

现状风险：`tests/runtime_gc_objects.c:37-42` 依赖保守栈扫描发现根——`first = NULL` 之后仍可能因寄存器/栈残留而把对象判为可达。这类用例应该显式重跑 5 次，否则它会在别人的机器上随机红。

---

## 7. 涉及文件

### 7.1 修改

| 文件 | 改动 | 目的 |
| --- | --- | --- |
| `.github/workflows/gate.yml` | 加 `ctest -L fast`、环境前置检查、Linux matrix、性能 job；DWARF 改非 `-IROnly` | AC4/AC6/AC9/AC11/AC14 |
| `.github/workflows/release.yml` | 哈希改读文件；验证 job 改调 `difftest.ps1`；加 `--selftest` | AC10/AC13/AC15 |
| `CMakeLists.txt` | 新用例、`LABELS`、内容断言替换退出码-only | AC1/AC4/AC5 |
| `tools/difftest.ps1` | 退出码 78、stdin 接线、诊断断言、skip 统计、用例数输出 | AC1/AC6 |
| `tools/bootstrap.ps1` | 无 `.expected` 用例报错而非 `continue`；单代也校验哈希 | AC6/AC10 |
| `tools/runtime-resource-test.ps1` | 编译器探测（先编译探针 TU）、复用 `MikoCCFlags` 等价逻辑、sanitizer 开关 | AC7/AC8 |
| `tools/dwarfcheck.ps1` | skip → 非零退出 | AC11 |
| `tools/check-line-endings.ps1` | 扩展文件类型 | AC16 |
| `tools/static15.ps1` | 注释里的回避记录改为正式用例（H 组） | AC1 |
| `tests/known-limitations/README.md` | 结构化条目 + 到期版本 + 自动校验 | 6.3 |
| `docs/MATURITY.md` / `ROADMAP.md` | 数字由脚本校验；`12 个拒绝用例` 更正为 11 | AC12 |
| `benchmarks/README.md` | 补"阈值与基线在 `perf-gate.ps1`"一节 | AC9 |

### 7.2 新增

| 文件 | 用途 |
| --- | --- |
| `tests/diff/*.miko` + `.expected` / `.reject` / `.error`（+42 组） | A–J 组用例 |
| `tests/diff/fixtures/*.stdin` | D 组标准输入 |
| `tests/quarantine/README.md` + 隔离用例 | 6.3 |
| `tools/gate/env-check.ps1` | L0：`miko.toolchain`、链接器、`clang`/`gcc` 探针、ctest 可用性 |
| `tools/gate/pkg-selftest.ps1` | L5：解包后跑 `--selftest` 或 `difftest -SelfCompiler 包内 miko` |
| `tools/gate/perf-gate.ps1` | L5：三基准、中位数、20% 阈值 |
| `tools/gate/doc-numbers.ps1` | AC12 |
| `benchmarks/baseline.json` | 性能基线（版本化，改动需 PR 说明） |
| `.github/miko/ir-hash.txt` | 不动点哈希单一来源 |
| `.github/workflows/gate-linux.yml` 或 gate matrix 扩展 | AC14 |
| `docs/TEST_STRATEGY.md` | 本方案定稿版：分层、断言强度、退出码语义、隔离规则 |

### 7.3 需要产品决策（不是文件）

`vec<T>` 与 `len(i64)` 的修复归属哪条路线；`T[]` 语法统一还是记为限制；0.2.x 是否允许带已知限制出货。

---

## 8. 实施步骤

每阶段独立 PR，可单独 revert。阶段顺序刻意如此：**S0 让缺陷可见，S1 才修**。

### S0 让缺陷可见（1–2 天）

1. `tools/difftest.ps1` 加退出码 78 与环境前置检查（`miko.toolchain`、链接器探针）。
2. `tests/diff` 加 12 个最小用例：A 组前 4 个（`import core.string` 的 trim/starts_with/split/join）+ B 组 2 + C 组 2 + H 组 2 + E 组 2。
3. `gate.yml` 加一步 `ctest -L fast`，**先以 `continue-on-error: true` 落地**。
4. `runtime-resource-test.ps1` 加编译器探针。

退出标准：S0 合入后，gate 在 `dist\miko.exe` 上**必然变红**，红的原因准确指向 A 组用例与自举后端。这是本方案唯一必须达成的中间状态。

### S1 修 P0（3–5 天，需 Owner 排期）

1. 决定 `core.string` 的 `vec` 依赖：给 LLVM 后端补 `vec<T>` runtime，或先把 `split`/`join` 拆出门禁路径。
2. 修 `len(x)` 在 `i64` 上无法 lower 的 codegen 缺陷。
3. 每修一项，S0 的 12 个用例转绿一组。
4. 重新取三引擎基线（一台能正常链接的机器），把 76 例的分母钉进 `docs/TEST_STRATEGY.md`。

退出标准：AC2、AC3 通过；S0 的红全部转绿。

### S2 补覆盖（3–5 天）

1. A–J 组补齐到 76 例，每组正例走精确比对。
2. `difftest.ps1` 接上 stdin 通道，D 组落地。
3. J 组把 14 个 `.reject` 用例加上诊断形态断言。
4. `CMakeLists.txt` 把 19 个退出码-only 用例改成内容断言。

退出标准：AC1、AC5、AC6 通过。

### S3 门禁结构（2–3 天）

1. `LABELS` 分层：`fast` / `slow` / `sanitizer` / `perf`。
2. `gate.yml` matrix 扩到 Windows + Linux；`ctest -L fast` 转 blocking。
3. `.github/miko/ir-hash.txt` 单一来源，两个 workflow 都读它。
4. `dwarfcheck.ps1` skip → fail；gate 改跑制品断言。
5. `check-line-endings.ps1` 扩类型。
6. release 验证 job 改为调用 `difftest.ps1`，删除内联比较。

退出标准：AC4、AC10、AC11、AC14、AC15、AC16 通过。

### S4 性能与制品（3–5 天）

1. `perf-gate.ps1` + `baseline.json`，三基准，中位数，20% 阈值，nightly 阻断、PR 仅报告。
2. `bootstrap.ps1` 支持 3 代（nightly），pin 哈希。
3. `pkg-selftest.ps1`，接进 release 的两个 job。
4. Linux sanitizer job。

退出标准：AC8、AC9、AC13 通过。

### S5 收尾（1–2 天）

1. `doc-numbers.ps1` 接进 gate。
2. `tests/known-limitations` 结构化 + 到期校验。
3. `docs/TEST_STRATEGY.md` 定稿，写清每层断言强度与"什么算过"。

退出标准：AC12 通过，全部 16 条验收项绿。

---

## 9. 风险与回滚

| 风险 | 触发条件 | 缓解 | 回滚 |
| --- | --- | --- | --- |
| 补覆盖后主分支长期红，团队开始忽略红 | S0 合入后 A 组必然失败 | 隔离目录 + advisory 期 + 明确"红即 P0 待修"标签；S1 优先排期 | revert S0 的 gate 步骤，保留用例（用例本身无害） |
| `ctest` 接入后 gate 时长失控 | L4 自举链单测 timeout 已到 900 s（`CMakeLists.txt:972`） | 按 label 分层：PR 只跑 fast，slow 进 merge queue / nightly | 把 `-L slow` 整步 revert，其余不动 |
| 性能门禁噪声导致假红 | CI 机器负载波动 | 中位数 + 20% 阈值 + 只在 nightly 阻断；PR 仅报告 | 删除 perf job，保留 `baseline.json` |
| 修 `vec<T>` 破坏不动点，哈希漂移 | S1 改动 codegen | 哈希进仓库文件，改值本身成为可评审的一行 diff | 恢复 `ir-hash.txt` 旧值 + revert codegen |
| sanitizer 在 Windows 不可用 | L1 sanitizer 层 | sanitizer 只加在 Linux job | 删除该 job |
| 把 skip 改成 fail 后，缺工具的机器全线红 | 开发者本机无 `llvm-dwarfdump` | 退出码 78 区分环境；L0 先把工具可用性讲清楚 | 恢复 skip + 在 summary 打印警告（降级但不再静默） |
| S1 拖长发布周期 | `vec` 工作量未知 | 允许 0.2.x 带 `known-limitations` 条目发布，但条目必须被 `doc-numbers.ps1` 校验且带到期版本 | 按限制条目发布，不改门禁 |
| 用例数从 34 涨到 76 使 diff 审查变重 | S2 | 用例按组拆 PR（A/B…J 各一个），每组 ≤ 8 例 | 分组 revert |
| 修改 `.expected` 变成"改到绿" | 输出本就随实现变化 | PR 模板强制填写"新输出为何正确"；review checklist 项 | 恢复旧 `.expected`，用例转 quarantine |

通用回滚原则：

1. **新增文件优先**。S3–S5 的新脚本一律新增，不改老脚本，两套并行跑绿两周后再删老的。
2. **门禁开关化**。所有新增阻断项由仓库变量 `MIKO_GATE_STRICT` 控制，关掉即回到今天的行为，不需要 revert 代码。
3. **数据与逻辑分离**。哈希、性能基线、文档数字都放仓库文件里，回滚是改一行值，不是改代码。
4. **不删旧断言**。任何断言替换都先并存，确认新断言能抓住旧断言抓得到的所有失败模式后再删。

---

## 10. 需要 Team Lead 决策

1. **发布节奏**：`import core.string` 在出货编译器上失败属 P0。是先发 0.2.1 带限制条目，还是等 S1 完成后一起发？
2. **`vec<T>` 路线**：给 LLVM 后端补 runtime，还是先把 `split`/`join` 从标准库门禁路径里拆出（后者能立刻解锁 `trim`/`starts_with` 类用法，但标准库形状要动）。
3. **gate 平台范围**：Linux gate 是否进本方案，或只保留 Windows + nightly？
4. **ctest 与脚本的关系**：长期以 ctest 为唯一入口（脚本作为实现细节），还是保持现在双入口？建议前者——86 个用例已经存在，只是没人跑。
5. **S1 的 Owner**：`vec<T>` 与 `len(i64)` 属 codegen，本方案只负责让它可见与可验证，不承担修复排期。
