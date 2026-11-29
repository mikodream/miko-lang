> **状态（2026-11-30）**：证据已归档，本文仅作历史记录。
> 采集于 2026-11-29 的复现结果，其中引用的 `unknown type 'vec'` 等诊断文本**已过期**（现为能力边界说法）。
> 当前状态见 `docs/STDLIB_API.md` 与 `tools/known-defects.psd1`。
> 正文开头的状态行「S0 阶段证据，待 Team Lead 审核」同样是当时的状态，以本横幅为准；正文其余内容不改，作为历史证据保留。

# P0 质量证据：标准库自举与三引擎差异

状态：S0 阶段证据，待 Team Lead 审核。本文只记录复现与归因，不包含实现方案。采集日期为 2026-11-29。

## 1. 复现环境

- 工作目录：`C:\Users\Administrator\project\miko\mikolang`
- 操作系统：Windows_NT，AMD64
- PowerShell：7.6.10
- CMake：4.3.1，路径 `C:\mingw64\bin\cmake.exe`
- clang：22.1.8，路径 `C:\Program Files\LLVM\bin\clang.exe`
- gcc：MinGW-W64 x86_64 ucrt posix seh 15.2.0
- C++ 编译器：`build-vs-llvm/Release/miko.exe`
- 自举编译器：`dist/miko.exe`
- C++ 端版本：`miko 0.2.0 (LLVM enabled)`
- 自举端版本：`miko 0.2.0 (miko-implemented, LLVM IR backend)`
- 完整环境记录：`out/p0-evidence/environment.txt`

原始 stdout、stderr、退出码和输入文件位于 `out/p0-evidence/`。该目录是采集产物，不属于产品源码、CI 配置或测试 golden。

## 2. 最小标准库复现

输入文件 `out/p0-evidence/import_string.miko`：

```miko
import core.string as string;
fn main() {
    print(string.starts_with("miko", "mi"));
}
```

### C++ 解释器

命令：

```powershell
& build-vs-llvm/Release/miko.exe --run out/p0-evidence/import_string.miko
```

结果：退出码 `0`，stdout 为 `true`，stderr 为空。

证据文件：`interp.status`、`interp.stdout`、`interp.stderr`。

### C++ LLVM 后端

命令：

```powershell
& build-vs-llvm/Release/miko.exe out/p0-evidence/import_string.miko --compile --emit-ir -o out/p0-evidence/cpp-llvm.ll
```

结果：退出码 `0`，生成 `cpp-llvm.ll`，stdout 为空，stderr 为空。此处验证的是 C++ LLVM 前端和 IR 生成阶段。证据文件为 `cpp-llvm.status`、`cpp-llvm.stdout`、`cpp-llvm.stderr`、`cpp-llvm.ll`。

### 自举 LLVM 后端

命令：

```powershell
& dist/miko.exe out/p0-evidence/import_string.miko out/p0-evidence/self-llvm
```

结果：退出码 `1`，stdout 为空，stderr 为：

```text
codegen_ll: `len` applied to a value of type 'i64', which this backend cannot lower
codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)
```

证据文件为 `self-llvm.status`、`self-llvm.stdout`、`self-llvm.stderr`，并生成了 `self-llvm.ast` 与 `self-llvm.sema`。

在 `dist` 目录作为工作目录重复运行，结果仍为退出码 `1`，同样保留在 `self-dist.*`。因此该差异发生在自举 LLVM 后端的编译/lowering 阶段，早于出货程序的运行。

## 3. 分层最小触发输入与归因

### 3.1 `len(i64)` 无法 lower

输入 `out/p0-evidence/len_i64.miko`：

```miko
fn main() {
    print(len(1));
}
```

自举命令：

```powershell
& dist/miko.exe out/p0-evidence/len_i64.miko out/p0-evidence/len_i64.out
```

在当前机器上自举端输出 `codegen_ll: `len` applied to a value of type 'i64', which this backend cannot lower`，同时还输出 vec<T> 后端不支持诊断，退出码为 `1`。这表明当前 lowering 诊断存在模块级聚合，单独的 `len(i64)` 输入无法只观察到一条缺陷。证据为 `len_i64.*`。

本次标准库复现中，C++ 解释器完成了 import 用例运行，C++ LLVM 端生成了 IR。两端的结果与自举端不一致。单独 `len(i64)` 的 C++ 端结果未作为本次证据包的独立结论。

### 3.2 `vec<T>` 缺少自举 LLVM 后端支持

输入 `out/p0-evidence/vec_only.miko`：

```miko
fn main() {
    let v: vec<i64> = vec_new();
    print(1);
}
```

自举命令同上，结果为退出码 `1`。当前自举前端在这个独立输入上先报告 `unknown type 'vec'`，并在 stdout 输出 `failed`。证据为 `vec_only.*`。

标准库路径中的 vec 触发方式为 `import core.collections as collections;`。该输入 `out/p0-evidence/import_vec.miko` 会进入模块整体 lowering，并报告：

```text
codegen_ll: `len` applied to a value of type 'i64', which this backend cannot lower
codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)
```

因此当前证据区分两层。直接语言输入在自举前端缺少 `vec` 类型识别，标准库导入路径在模块 lowering 中明确暴露 vec 后端不支持。

### 3.3 模块整体 lower 导致无关函数也失败

输入 `out/p0-evidence/import_no_use.miko`：

```miko
import core.string as string;
fn main() {
    print(1);
}
```

自举命令同上，结果为退出码 `1`，stdout 为空，stderr 仍同时报告 `len(i64)` 与 `vec<T>` 两条后端诊断。main 没有调用 `string` 模块函数，失败来自导入模块中其他函数的整体编译/lowering。

`out/p0-evidence/import_vec.miko` 也复现同一现象。该层是当前标准库无法被自举编译器编译的直接阻断点。

### 3.4 Windows 环境链接限制

使用出货自举编译器编译最小程序 `trivial.miko`：

```miko
fn main() { print(1); }
```

命令：

```powershell
& dist/miko.exe out/p0-evidence/trivial.miko out/p0-evidence/trivial.out
```

结果：编译器先生成 `trivial.out.ll`，随后 clang 链接阶段退出 `1`，stderr 为：

```text
clang: error: unable to make temporary file: permission denied
clang: error: unable to make temporary file: permission denied
miko: linking failed with exit status 1
miko: the .ll was written; check miko.toolchain for the clang paths
```

`len_string` 与 `vec_call` 在相同环境下也生成 IR 后于链接阶段失败。该现象属于当前 Windows clang 临时文件权限/环境未就绪，不能归因于本轮标准库 lowering 代码回归。证据为 `trivial.*`、`len_string.*`、`vec_call.*`。标准库 import 的 `self-llvm.*` 在到达链接前已因后端诊断退出，属于代码能力缺口与环境限制的独立层次。

## 4. 当前测试覆盖证据

### tests/diff

当前 `tests/diff` 有 34 个 `.miko` 输入。该目录没有 `import core.string`、`import core.collections` 或其他标准库 import 用例，也没有 `vec<T>` 正常路径用例。已有 `16_builtins` 覆盖部分字符串/随机/参数内建，`20_file_handle` 覆盖文件句柄，但不能证明模块导入、标准库整体 lowering 或 vec 标准库路径可用。

`tools/difftest.ps1` 收集 `tests/diff/*.miko` 与 `examples/*_error.miko`。它不会自动收集 `examples/std_string.miko`、`examples/std_collections.miko`、`examples/vec_basics.miko` 这些正常示例，因此当前三引擎差分对标准库 import 与 vec 正常路径的覆盖为零。

### CTest 与 CI 差集

CMakeLists.txt 当前注册 86 个 `add_test(NAME ...)`。这些测试包括 modules、package import、std string/math/collections、vec、bootstrap C-syntax、LLVM 自举和 difftest 等类别。

现有 `gate.yml` 不执行 `ctest`，只执行 runtime-resource、构建、difftest、static15、type-matrix、bootstrap、dwarfcheck。现有 `release.yml` 执行 runtime-resource、stage0/stage1、difftest、dwarfcheck、static15、type-matrix、bootstrap、六目标打包、Windows 真机验证，但同样不执行完整 CTest 集合。

因此 86 个 CTest 用例整体未接入 CI。标准库相关 CTest 即使存在，也不能作为当前 gate/release 的发布证据。原始注册位置在 `CMakeLists.txt:321-1033`，CI 执行入口在 `.github/workflows/gate.yml` 与 `.github/workflows/release.yml`。

## 5. bootstrap C-syntax `@line` 复查

原始日志：`out/metadata-build/bootstrap/stage-chain/stage0_generate_parser.stdout.log`，第 139 行和第 145 行出现：

```c
typedef struct Cursor @3 {
...
} Cursor @3;
```

同一批生成文件中还可见 `long long index @3`、`while (i @3 < @3 5 @3)` 等位置标记。`stage0_generate_parser.stderr.log` 为空。该输出属于 C 转译 bootstrap 生成路径的既有缺陷表现，不是本轮标准库 import/vec 自举 LLVM 复现产生的日志，也没有证据表明它由本轮改动引入。

该问题仍影响 C-syntax bootstrap 的可用性，需作为独立缺陷跟踪，不能与标准库自举 LLVM 阻断合并统计。

## 6. 缺陷清单

| 编号 | 层级 | 复现方式 | 影响面 | 建议 owner | 发布阻断 |
| --- | --- | --- | --- | --- | --- |
| P0-STD-001 | 自举 LLVM / 标准库模块 lowering | 编译 `import_string.miko`，stderr 同时出现 `len(i64)` 与 `vec<T>`，exit 1 | 出货自举编译器无法编译 `core.string`，标准库无法随包自举验证 | miko-runtime 与自举后端协同 | 是 |
| P0-STD-002 | 自举 LLVM builtin lowering | 编译 `len_i64.miko` | `len` 的 i64 语义在自举后端缺失，标准库中 `len` 计数变量路径受影响 | miko-runtime | 是 |
| P0-STD-003 | 自举 LLVM vec 类型/lowering | 编译 `import_vec.miko`，或直接编译 `vec_only.miko` | `core.collections` 与 `core.string` 的 vec 路径无法验证，vec 标准库不可用 | miko-runtime | 是 |
| P0-STD-004 | 编译单元边界 | 编译 `import_no_use.miko`，main 不调用导入模块函数仍 exit 1 | 无关模块函数的后端缺陷阻断任意导入者，标准库最小 smoke 也无法通过 | miko-runtime 与自举后端协同 | 是 |
| P0-STD-005 | 发布环境可复现性 | 在当前 Windows 环境编译 `trivial.miko`，clang 临时文件 permission denied | 无法区分自举 lowering 缺陷与链接环境限制，污染本地回归判定 | Lead/工具链维护 | 是，若环境未先标注 |
| P1-BOOT-001 | C-syntax bootstrap | 查看 `stage0_generate_parser.stdout.log` 的 `Cursor @3` | C 转译 bootstrap 生成 C 无法直接作为合法 C 源，影响旧 C-syntax 测试链 | miko-frontend | 是，若 C-syntax 仍是发布路径 |
| P1-COV-001 | 测试覆盖 | `tests/diff` 无标准库 import/vec 正常用例，difftest 不收集正常 examples | 三引擎 gate 对标准库自举阻断无可执行覆盖 | 质量门禁 owner | 是 |
| P1-COV-002 | CI 覆盖 | CMake 注册 86 tests，gate/release 均不执行 ctest | modules、package import、std library、vec、bootstrap C-syntax 等结果不进入发布判断 | Lead/质量门禁 owner | 是 |

## 7. 结论

当前发布闸门应保持冻结。C++ 解释器和 C++ LLVM 对最小 `core.string` import 可通过，自举 LLVM 退出 1 并报告 `len(i64)` 与 `vec<T>` lowering 缺口。即使 main 不调用导入模块函数，整体模块 lowering 仍失败。当前 Windows clang 临时文件权限问题会使已生成 IR 的普通自举程序在链接阶段失败，必须与代码能力缺陷分层记录。

本阶段未修改产品代码、CI、release 配置或既有 golden。

## 8. P1-COV-001/002 覆盖补齐方案（待审核）

### 8.1 标准库与 vec 的最小差分清单

新增用例应放在独立清单或独立目录，由专用 harness 调用，避免改动现有 `tests/diff` golden。最小集合分为五类：

| 类别 | 最小输入意图 | 必须观察的结果 |
| --- | --- | --- |
| `import core.string` | 导入并调用一个纯字符串函数，例如 `starts_with` | 三引擎的解析、模块加载、编译结果和运行输出一致 |
| 直接 `len(i64)` | 对整数调用 `len` | 三引擎都给出同一拒绝/错误语义，或在契约修复后都接受并得到同一结果 |
| `vec<T>` | `vec_new`、`vec_push`、`len(vec)`、索引和清空的最小路径 | 三引擎对类型、lowering、运行输出一致 |
| 导入但不使用 | 导入 `core.string` 或 `core.collections`，main 只打印常量 | 导入模块整体 lowering 是否阻断必须可见，避免只测调用路径 |
| 正常 examples 收集 | 收集 `examples/std_string.miko`、`std_collections.miko`、`vec_basics.miko` 等带 expected 的正常示例 | 现有正常示例进入三引擎结果表，不改变既有 golden |

每个用例保留源码、期望分类和 expected stdout。错误用例的 expected 应描述结果类别与 stderr 非空要求，不能通过修改既有 golden 隐藏差异。

### 8.2 无链接三引擎执行策略

第一阶段只验证前端、模块加载和 LLVM IR 生成，不链接生成的 IR。三引擎入口应分开记录：

- C++ 解释器使用 `--run`，对应结果是接受后运行或前端拒绝。
- C++ LLVM 使用 `--compile --emit-ir -o <path>`，以退出码、生成的 IR 是否存在和 stderr 判断，不调用 clang 链接。
- 自举 LLVM 使用自举编译器输出 `<prefix>.ll` 的入口，以退出码、IR 文件是否存在和 stderr 判断，不调用出货 `miko.toolchain`。

这种 `-IROnly` 语义避免把 clang 临时目录、MinGW、runtime C 链接器问题混入语言 lowering 结论。IR-only 通过标准为成功退出且 IR 存在，拒绝用例为非零退出且 stderr 非空。禁止把“生成 IR 后链接失败”计为语言失败，必须单独归入环境/链接层。

建议草案 harness 使用退出码 `78` 表示环境未就绪。该状态只适用于工具缺失、链接器不可用、clang 临时文件权限失败、目标架构运行器缺失等前置条件，不能用于编译器明确报告语义错误或 IR lowering 缺陷。草案结果至少记录 `PASS`、`FAIL`、`ENV_UNREADY(78)` 三种状态和原始 stdout/stderr。现阶段只验证脚本草案和本地结果，不改 gate/release 或既有 difftest 判定。

### 8.3 CTest 接入的最小可行点

首次接入应选择已有 CMake 测试注册区的单个聚合测试，在 C++/LLVM 构建完成后调用独立只读 harness。接入顺序为：

1. 先在本地以 `ctest --test-dir <build> -R <新增聚合测试> --output-on-failure` 验证命令、工作目录、工具路径和结果分类。
2. 再在 gate 的构建后阶段加入同一聚合测试，先保持原有 gate 语义不变，不扩大 release 阻断面。
3. 聚合测试稳定后，再按模块拆分 CTest 用例，并明确哪些属于 IR-only、哪些需要链接/运行。
4. 完整 86 个 CTest 接入需单独评审，不能把首次接入失败直接等价为产品回归。

首次执行失败必须分三类：

- **既有缺陷**：在基线提交、同一工具链和可复现实验中稳定失败，且失败发生在编译器/模块/lowering/诊断结果，由缺陷编号承接。当前标准库 import、`len(i64)`、vec、模块整体 lowering 和 C-syntax `@line` 属于此类候选。
- **环境未就绪**：测试前置缺失或平台限制导致无法执行目标断言，例如 clang 临时文件 permission denied、缺少 clang/LLVM、无法在当前架构运行目标二进制。结果必须标为 `ENV_UNREADY(78)` 并保留证据，不能计入通过，也不能伪装成失败修复。
- **新引入**：既有基线通过、变更后首次失败，且环境前置相同，输出/退出码/IR 或运行行为出现回归。此类直接阻断对应门禁并建立回归证据。

### 8.4 P1-COV-001/002 验收条件

- 五类标准库/vec 输入均有独立源码、结果分类和原始日志。
- 三引擎对接受/拒绝决定可比较，IR-only 结果不依赖 linker。
- 环境未就绪统一使用退出码 78 草案语义，且不覆盖产品失败。
- CTest 聚合入口可在本地复现，输出明确区分 PASS、FAIL、ENV_UNREADY。
- 86 个 CTest 与 gate/release 的覆盖差集保持可审计。
- 既有 golden、CI workflow、release 配置和产品实现均不因本方案改变。

## 9. 独立台账：P1-BOOT-001 C-syntax `@line`

P1-BOOT-001 单独维护，不并入 P0 标准库阻断统计。台账证据为 `out/metadata-build/bootstrap/stage-chain/stage0_generate_parser.stdout.log:139,145`，其中生成 C 含 `typedef struct Cursor @3` 与 `} Cursor @3;`，stderr 为空。后续 owner 为 miko-frontend，只有在 C-syntax bootstrap 仍属于支持发布路径时才作为对应发布阻断。标准库三引擎差分和 P0-STD-001~005 不引用该缺陷作为失败计数。
