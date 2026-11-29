# miko 编译和运行教程

本文说明如何从源码编译 miko 编译器，并使用生成的 `miko.exe` 处理 `.miko` 程序文件。

## 1. 环境要求

需要先安装：

- CMake 3.20 或更高版本
- 支持 C++17 的 C++ 编译器
- Windows 下推荐使用 MinGW、MSVC 或 Clang

可以先在项目根目录检查 CMake 是否可用：

```powershell
cmake --version
```

项目根目录示例：

```powershell
cd C:\Users\Administrator\project\mikolang
```

## 2. 推荐构建方式

当前项目默认不启用 LLVM，适合先快速构建一个可用的 `miko.exe`。

在项目根目录执行：

```powershell
cmake -S . -B build
cmake --build build
```

构建成功后会生成：

```powershell
.\build\miko.exe
```

验证编译器是否能运行：

```powershell
.\build\miko.exe --version
```

如果看到类似输出，说明编译器已经生成成功：

```text
miko 0.1.0 (LLVM disabled)
```

## 3. 运行示例程序

项目自带示例文件在 `examples` 目录下，例如：

```text
examples\hello.miko
examples\control.miko
examples\functions.miko
```

运行 `hello.miko`：

```powershell
.\build\miko.exe examples\hello.miko --run
```

预期输出：

```text
30
```

继续运行其他示例：

```powershell
.\build\miko.exe examples\control.miko --run
.\build\miko.exe examples\functions.miko --run
```

## 4. 运行自己的 .miko 文件

假设你的程序文件是：

```text
my_program.miko
```

可以这样运行：

```powershell
.\build\miko.exe my_program.miko --run
```

如果文件在其他目录，例如：

```text
examples\hello.miko
```

则执行：

```powershell
.\build\miko.exe examples\hello.miko --run
```

## 5. 查看编译器各阶段输出

当前 `miko.exe` 支持查看词法、语法树和类型分析结果。

查看词法 token：

```powershell
.\build\miko.exe examples\hello.miko --debug-tokens
```

查看 AST：

```powershell
.\build\miko.exe examples\hello.miko --debug-ast
```

查看类型分析：

```powershell
.\build\miko.exe examples\hello.miko --debug-types
```

解释执行程序：

```powershell
.\build\miko.exe examples\hello.miko --run
```

## 6. 运行测试

构建完成后可以运行项目测试：

```powershell
ctest --test-dir build --output-on-failure
```

如果所有测试通过，会看到类似：

```text
100% tests passed
```

### 用例的期望怎么声明

`tests/diff/` 和 `examples/` 里的负例用**空标记文件**声明期望，标记文件是权威的：

| 标记 | 含义 |
|---|---|
| `<name>.reject` | 前端必须在**编译期**拒绝（不产出 IR） |
| `<name>.error` | 程序必须**编译通过**，然后在运行期带诊断失败（stderr 有消息、stdout 等于 `.expected`），不允许静默给出错误值 |
| 都没有，但名字以 `_error` 结尾 | 按命名约定当**编译期拒绝**用例 |

**标记覆盖命名约定**，两者同时存在则直接报错停下：

```text
difftest: FAILED vec_type_error declares both .reject and .error; exactly one expectation is allowed
```

这条优先规则不是洁癖。`examples/vec_index_error.miko` 名字以 `_error` 结尾，看起来是"该被拒绝"，但它是个**越界下标**：解释器和 C++ 后端都能编译成功，运行时才失败。加一个 `.error` 标记，它就从"编译期拒绝"改判为"运行期失败"，判定才和程序实际语义一致。

### 门禁矩阵：哪个 job 跑什么

CI 有两个工作流。`gate.yml` 管每次提交，`release.yml` 管打标签发版。

| 检查 | Windows (`gate`) | Linux (`gate`) | 发布矩阵 | 说明 |
|---|:--:|:--:|:--:|---|
| `difftest.ps1`（三引擎差分） | ✅ | ✅ | ✅ | 目标是跨平台结果一致。**只覆盖有用例走到的路径** —— 见下「全绿不覆盖什么」。`.error` 用例只判「stdout 匹配 + stderr 非空」，**不比 stderr 文本**，所以「只有某些引擎该失败」的用例必须把边界留在 stdout 上，否则弱引擎会"顺手满足"并报 `UNEXPECTED-PASS` |
| `static15.ps1`（诊断位置与插入符） | ✅ | ✅ | ✅ | |
| `type-matrix.ps1`（类型规则一致性） | ✅ | ✅ | ✅ | |
| `tests/frontend/run.ps1`（前端拒绝契约） | ✅ | ✅ | — | 直接对编译器的 lexer/parser 断言，不经过程序输出 |
| `dwarfcheck.ps1` | ✅ `-IROnly` | ✅ 全量 | ✅ 全量 | 档位是被**请求**的，不是按平台猜的；Windows 用弱档是因为 runner 的链接器选择尚未被门禁验证（T8），不是因为 Windows 做不到。见下 |
| `bootstrap.ps1 -Generations 3`（收敛） | ✅ | ✅ | ✅ | |
| `ctest -L p0-stdlib`（`miko_stdlib_diff`） | ⏸ 未接入 | ⏸ 未接入 | — | 见下「两个 harness 的分工」 |
| `runtime-resource-test.ps1`（C 运行时直测） | ✅ | ✅ | ✅ | 含 `runtime_gc_stats.c`：回收器记账守恒 `alloc − free == live` |
| `bench.ps1`（性能不变量） | ✅ T1 | ✅ T1 | — | **只跑 T1（确定性不变量）**，不跑绝对耗时。见下「性能门禁」 |

**两个 harness 的分工：一个判"能否编译"，一个判"答案是否相同"。**

这是本表最容易被读错的一条，所以单独写：

| | `stdlib-diff.ps1` | `difftest.ps1` |
|---|---|---|
| `interp` 列 | **真跑**（`--run`），stdout 与 `.expected` 比对 | 真跑，三引擎互相比对 |
| `cpp-llvm` 列 | **只编译**：exit 0 + IR 文件存在；不 link、不 run | **link 成 exe 后真执行**，比对 stdout |
| `self-llvm` 列 | **只编译**：exit 0 + IR 文件存在；不 link、不 run | link 后真执行，比对 stdout |
| 回答的问题 | 能不能编译出来 + 解释器的输出对不对 | 三个引擎的答案是否一致 |

**任何"输出正确性"判据必须挂 `difftest`，不能挂 `stdlib-diff`。** 这不是措辞洁癖：T4 期间 `to_string_char` 的缺陷产出的是**完全合法的 IR**（无头指针），两个 LLVM 后端都编译得干干净净，只在运行时 `len` 去读 `text-16` 才炸。把"输出对不对"挂在 stdlib-diff 上，会在一个坏编译器上报绿。stdlib-diff 每一列到底断言什么，它自己的输出里也逐列打印了。

**`.error` 用例的判据比它看起来弱，写用例时必须知道。** 一个 `.error` 用例通过的条件是：退出码非 0、**stdout 匹配 `.expected`**、stderr 非空。stderr 的**文本从不比对** —— 所以它断言的是"这个程序失败了并说了点什么"，不是"它以这个理由失败"。对"三个引擎都该失败"的用例这是正确且够用的（钉死诊断措辞会让每次改进消息都变成测试失败），但它**表达不了"只有某些引擎该失败"**：弱引擎可能因为完全无关的原因也失败，然后被记成跟其他引擎一致。

实测过一次：`41_gc_stat_unknown_key` 声明 `[backends=cpp-llvm,self-llvm]`（`gc_stat` 是原生专属），而解释器**对任何** `gc_stat` 都报错（它没有回收器），于是它"顺手满足"了一条根本没提到它的用例 —— 退出码非 0、stderr 非空、stdout 匹配。harness 报 `UNEXPECTED-PASS`，报得对：声明主张的边界，证据没显示出来。

**正确做法：把边界留在 stdout 上**，因为 stdout 是这个 harness 唯一比对的通道。先打印一个只有"真的走到了那个特性"的引擎才能打印的事实，让弱引擎根本到不了那一行 —— 该用例的修法就是前置一句 `print(gc_stat("collections") >= 0)`：原生引擎印 `true`，解释器在它之前就死了，stdout 匹配不上，于是报 `DIFF` 而不是假的"一致"。

`UNEXPECTED-PASS` 一旦出现，是**声明与证据在打架**，二者必有一个不对，先判断哪个在说谎再改 —— 把弱引擎补进 `backends=` 也能让警告消失，但那是把真实存在的边界记成不存在。

**全绿不覆盖什么：没有用例走到的路径。** 这条必须写在门禁表旁边，因为它决定了"全绿"这个词能读成什么。`difftest` 的结论严格是「**这些用例，在这些引擎上，答案一致**」，而不是「运行时是对的」。用例没走到的代码路径，它没有意见 —— 而且**沉默地**没有意见，绿色和"检查过并且通过"在输出上长得一模一样。

实例（不是假设）：`vec<string>` 的元素不是 GC 根 —— `emitVecPush` 直接调 `realloc` 分配缓冲区（`src/codegen/NativeCompiler.cpp:1205`）、不经 GC，标记阶段只扫线程栈（`runtime/miko_runtime.c:863-873`），根注册 API `miko_gc_alloc_object`/`miko_gc_mark` **两个 codegen 都不 emit**（实查：`NativeCompiler.cpp`、`compiler/codegen_ll.miko` 均零命中）。后果：

```
interp   : 26888890 → 7, 1007, 2007, 3007, ...        正确
cpp-llvm : 26888890 → 7, 897955, 897956, 897958, ...  读到已释放内存，被 churn 复用
```

而在补出 `43_vec_string_across_gc` 之前，**`difftest` 是 52 pass + 2 known + 0 fail**。全绿，缺陷在里面：没有任何一条用例让 `vec<string>` 跨过一次回收。`stdlib/core/collections.miko` 的 `StringMap`/`IntMap` 用 `vec_push` 存 keys/values，标准库的映射类型也在爆炸半径里，同样没有被任何用例走到。

所以这张表的绿只说明"覆盖到的部分一致"。**"全绿"不是"内存安全"，也不是"可以发布"** —— 发布判据是另外一件事，不由这张表给出。要判断某个缺陷在不在覆盖范围内，唯一的办法是问"有没有一条用例会走到那条路径"，而不是问"门禁是不是绿的"。

**为什么 `ctest -L p0-stdlib` 还没进门禁。** 早先的理由是它**按设计必然失败**（当时 `pass=1/5 real-defects=4`，退出码 `4`），接进门禁会让门禁为一个已登记的原因变红；而在 workflow 里钉一个"期望失败数"常量，是定点哈希常量那个病的复发 —— 底下的数字一动，常量就开始说谎。

T3 之后这条理由已经消失：现在实测 `pass=11/11 real-defects=0`，退出码 `0`。**剩下的唯一原因只是接入本身是一次 workflow 改动**，属门禁维护方的改动，不在本轮范围。接入时应当直接跑它，不要引入"期望失败数"这类常量。

那个"让台账承载期望"的形态（断言「退出码 == 台账里该套件的登记条数」）仍然值得保留为原则：它让"修好一条却不删台账"和"冒出新缺陷"都会红。只是目前没有该套件的登记条目，这条断言暂时退化为"退出码 == 0"。

**性能门禁：只判确定量，不判绝对耗时。**

`bench.ps1` 分三层，这个划分是全部要点：

| 层 | 内容 | 进 CI 吗 | 为什么 |
|---|---|---|---|
| T1 | 确定性不变量：`alloc − free == live`、`alloc >= n*56 + total`、`peak(4M) ≤ 2 × peak(500k)`、`collections > 0` | **进** | 同样的输入必得同样的答案，与机器速度无关。RSS 判据是**比值**而非耗时，慢机器上比值不变 |
| T2 | interp/native 耗时比 | 不进，只报告 | 它描述两个后端的差距，不描述今天的提交有没有退化（两边一起变） |
| T3 | 绝对墙钟，对 `tools/bench-ledger.json` 比 | 不进，只报告 | 见下 |

**T4（`pause/wall`）与那三层的区别：它会抖，所以用三次取中位。** 同一二进制同一输入，本机实测
`0.504 / 0.537 / 0.577` —— 15% 的散布。所以单次读数**无法**区分"达标"和"目标旁边的噪声"。
`bench.ps1` 因此跑三次取中位，中位超出 `0.48` 时**自动重测恰好一次**（重测到好看为止会让阈值失效），
并把**三次原始值 + 中位**都写进 `tools/bench-ledger.json`（键 `<指纹>/<平台>/<workload>/pause-wall`，
另存 `firstAttempt`，因为翻转本身就是信息）。阈值仍留 `0.48`，不下调到实测最好的 `0.364`：
残差没查清，而按历史最佳设阈值会把普通抖动变成失败。

**`ctest` 里的 bench 与 shell 里的 bench 是两个环境，互不代言。** `miko_bench_t1` 注册时带
`-SkipRatio -SkipTiming`，所以 CI 只判 T1（内存形状），**从不测量时间**。而 `bench.ps1` 在裸 shell 里
连编译都跑不通 —— 本机实测 `clang` 找不到 `stdio.h`（`LLVM 官方安装包需要 Windows SDK 在场，llvm-mingw 自带头文件`，
见 `dist/miko-link.bat`），套上 `out\run-in-vs-env.cmd`（`vcvars64` + 仓库内 `TMP`/`TEMP`）后
`clang -c` 才 exit 0。所以"bench 在 CI 是绿的"对"pause/wall 达标"**没有证明力**。
这条记为 `F6` / `BENCH_TIMING_UNVERIFIED`，详见 `docs/PERF_FINDINGS.md`。
`bench.ps1` 现在会在摘要里显式打印"NOT MEASURED"，成功时也打印 —— 因为误读恰好发生在全绿的时候。

**CI 里为什么不钉绝对耗时**：一个会抖的性能门禁会在两周内被人用 `-SkipPerf` 绕过，那比没有门禁更坏 —— 它会让人以为性能被守护着。这是"仪器静默变绿"的第三种形态（前两种：`SKIP_RETURN_CODE 78`、`dwarfcheck` 跳过产物断言却退 0）。所以 CI 只判 T1；绝对耗时留给开发者在安静机器上用 `-Compare` 看。

**基线台账与 `tools/fixedpoint-ledger.json` 同构。** 一个性能数字只在"同样的输入"下可比，所以台账键是 `<源码指纹>/<平台>/<workload>`，指纹覆盖 `runtime/**`、`stdlib/**` 与 workload 源文件本身。三条诚实规则照抄 `tools/known-defects.psd1`：

1. **键不匹配 = `unbaselined`，不判红**，只提示 `-Record`。否则每台新机器、每次运行时改动都红，门禁三天内会被关掉。
2. **键匹配且漂移超容差 = FAIL**，打印新旧值与百分比。
3. **台账里的 workload 已被删除 = `STALE-PERF`，算失败**。否则台账会变成永久的假覆盖。

**判据本身能被判红吗？** 能，而且这是它唯一值得信任的理由。`bench.ps1 -NoFreeInjection` 会关掉回收器跑同一个负载，必须让 T1 变红：

```
rss shape       n=500000     40.8 MB   n=4000000   310.4 MB   ratio 7.61 (limit 2.00)  FAIL
bench: FAILED collections was 0 after n=4000000, so no sweep was exercised and the identity above is untested
```

注意第二条：回收器被关掉时 `alloc − free == live` 反而**平凡成立**（`free` 恒为 0），如果没有 `collections > 0` 这一条，守恒式会在回收器失效的情况下报绿。同理，**一致性检查抓不住"单位错得处处一致"**：若块大小被统一少算 16 字节，三个计数器彼此自洽、守恒式仍成立。所以还有 `alloc >= n*56 + total` 这条下界 —— 它拿计数器跟**现实**比，而不是跟自己比。两条都需要。

**`dwarfcheck` 验到哪一档，以及 78 是什么意思。**

**先说一个容易误会的边界：`dwarfcheck` 默认只验自举编译器。** 它的 `-Compiler` 默认是 `dist/miko<suffix>`，发布任务传 `stage1/miko` —— 两个都是自举产物。所以它**不覆盖 C++ 后端**，尽管名字叫 dwarfcheck、读起来像是把所有后端都验了。两个后端当前的调试信息能力也不一样：

| 后端 | 调试信息 | 谁验 |
|---|---|---|
| 自举（`compiler/codegen_ll.miko`） | **生成**，已验到产物级（编译单元指名源文件、子程序俱在、行表映射到 4 个源码行） | `dwarfcheck` 全量档 |
| C++（`src/backend/NativeCompiler.cpp`） | **完全不生成**：没有调试开关（`--help` 无 `-g`），`--emit-ir` 产物里 DI 元数据全为 0，exe 里连源文件名都没有 | 无人验（立为 **T4f**） |

用 C++ 后端编出的二进制因此**不可调试**。这是能力缺口、不是正确性缺陷（程序能跑），所以排在 T7 之后处理。别把"dwarfcheck 通过"读成"两个后端都带调试信息"。

两个档位，差别在**是否验产物**：

| 档位 | 请求方式 | 断言 |
|---|---|---|
| IR 档 | `-IROnly` | IR 里有 `DICompileUnit`、`DISubprogram`、`DILocation`，没有残留 `;@miko` 标记，`!dbg` 不指向未定义节点，带 `!dbg` 的函数体内每个 `call` 也带 `!dbg` |
| 全量档 | 不给 `-IROnly` | 上面全部，**外加**产物里 `--debug-info` / `--debug-line` 真的指名 `linecheck.miko`，且行表把代码映射到至少 2 个不同源码行 |

档位是**调用方请求的**，不是脚本按平台猜的。脚本会把实际跑过的那一档打印出来，所以事后读日志不需要猜。

**为什么不按平台自动降级。** 早先的说法是"Windows 上 MSVC 链接出的 exe 一个调试段都没有，所以只能查 IR"。前半句是真的，后半句是错的推论 —— 丢调试信息的是 **MSVC 链接器**，不是 Windows。实测（本机，clang 22.1.8 走 `lld-link`）：

```
dwarf-check: IR carries compile unit, subprograms and locations
dwarf-check: compile unit, subprograms and line maps present in the executable (4 distinct source lines)
dwarf-check: artifact assertions read by C:\Users\Administrator\env\llvm\bin\llvm-dwarfdump.exe (LLVM 22.1.6, ...)
```

`lld-link` 会保留 DWARF（它还会警告 `.debug_str` 段名超过 8 字符、走了非标准字符串表 —— 这正说明段真的进去了）。所以 Windows 上能不能验产物取决于**链接器**，而链接器是可以在同一台机器上换的。把它写死成"Windows = IR 档"，等于用一个环境事实永久降低断言强度；**请求**这个档位则把决定留在调用方手里，并且写在日志里。

**CI 里暂时仍请求 IR 档，这是一笔有到期日的债。** Windows gate 现在传 `-IROnly`，理由不是"Windows 做不到"，而是：**runner 上 `dist/miko-link.bat` 到底选哪个链接器，门禁还没验过**。如果那台机器落到 `link.exe`，全量档会退 78 → 红 → 一个与代码无关的红色。所以先按较弱档位跑，等 **T8**（`miko-link.bat` 的 clang/链接器选择校验）落地、确认 runner 的链接器能保留 DWARF 之后，把 Windows gate 升到全量档。这句话记在这里，是为了让"暂时弱一点"保持为一个有到期日的决定，而不是一个没人再看的既成事实。

**78 = 环境未就绪，不是通过。** 和 `difftest` 的三态契约一致：

| 退出码 | 含义 |
|---|---|
| `0` | 这次请求的每一段断言都做了，且都成立 |
| `1` | 断言失败 —— 这是编译器的缺陷 |
| `78` | 一段都没验成（EX_CONFIG）：工具链不可用、找不到 `llvm-dwarfdump`、或 dwarfdump 主版本与产出产物的 clang 不符 |

`78` 存在的理由是这道门原先会**静默变绿**：找不到 `llvm-dwarfdump` 时它跳过产物断言却仍退 `0`，步骤看起来是绿的，实际什么都没验。**没验到的东西不能报绿。**

配套的两件事：

- **工具是搜出来的，不是假设的。** 第一版只查 `PATH`，于是在这台机器上得出"没有 dwarfdump"的结论 —— 而机器上有两份（22.1.6 在配置的 LLVM 目录、22.1.8 在 `C:\llvmtest\xz22`）。"找不到"而不给"找过哪里"，只会让读者去装一个他已有的东西。现在搜索顺序是：显式 `-DwarfDump` → `MIKO_DWARFDUMP` → 配置的 LLVM 目录（`MIKO_LLVM_DIR`、`LLVM_DIR`、CMake cache 的 `LLVM_DIR` 上溯 `bin/`）→ 链接步骤实际用的那个 clang 的目录 → `PATH` → 常见安装根。找不到时逐条打印。
- **版本要匹配。** 用 23.x 的 dwarfdump 读 22.x 产物可能读得出、但读得不对，所以主版本不符即拒（`78`），并说明"另一份 22.x 在哪、怎么指过去"。自动搜索会**优先选版本匹配的那份**，而显式 `-DwarfDump` 指定的那份即使不匹配也不会被偷偷换掉 —— 指名一个工具是"就用这个"的意思。

**环境不再依赖调用者的记忆。** 脚本自己走 `tools/lib/miko-env.ps1`（`Get-MikoEnv`），不再要求调用方记得套 `run-in-vs-env.cmd`。在这之前，直接裸跑会得到：

```
clang: error: unable to make temporary file: permission denied
miko: linking failed with exit status 1
exit=1
```

那是把"环境未就绪"报成"代码错误"。现在同样的裸跑退 `78` 并给出 `ENV_UNREADY(NO_TMP)` 与修复命令。门禁脚本的正确性不能依赖调用者的记忆。

`miko_stdlib_diff` 现在**不再预期失败**：实测 `pass=11/11 real-defects=0`、退出码 `0`，台账里也没有该套件的登记条目（P0-STD-001/003/004 已随 T3 收口，剩下两条 `module_*` 属 `difftest` 那套）。台账始终是唯一事实来源，注释里不重复列清单 —— 两份清单会漂移，然后开始互相矛盾。

### 三态退出与 ctest 的 `SKIP_RETURN_CODE`

所有 harness 与 ctest 共用一套退出码（`tools/lib/miko-outcome.ps1`）：

| 退出码 | 含义 | ctest |
|---|---|---|
| `0` | 全部通过 | Passed |
| `1..N` | 有 N 个用例真的失败 | Failed |
| `78` | 没有失败，但**仪器跑不起来**（`EX_CONFIG`） | **Skipped** |

三个 harness 测试都带 `SKIP_RETURN_CODE 78`。理由很实际：缺 clang、缺 SDK、没有可写的 TMP，都不是语言缺陷；把它们算进失败数，就会得到"负例因为链接失败而通过、正例因为链接失败而失败"这种两个数字同时说谎的结果。跳过是诚实的第三种状态。

## 7. 重新干净构建

如果构建目录状态混乱，可以删除旧的 `build` 目录后重新构建：

```powershell
Remove-Item -Recurse -Force build
cmake -S . -B build
cmake --build build
```

## 8. 启用 LLVM 构建并生成 exe

启用 LLVM 后，`miko.exe` 可以把 `.miko` 文件编译成本地可执行文件。

**不启用 LLVM 的构建不经过版本闸门，也不经过链接探针。** `MIKO_ENABLE_LLVM` 默认 `OFF`，而两道检查都在 `if(MIKO_ENABLE_LLVM)` 里（`find_package(LLVM)` 本身就在这个分支内，不启用时它根本不执行）。这是有意的 —— 纯前端构建（lexer/parser/类型检查/解释器）不需要 LLVM，没有理由为它装一个 —— 但它有个容易踩的后果：

```powershell
# 这样什么都验不到：没有 LLVM 行，exit 0，闸门和探针都没跑
cmake -S . -B build -DLLVM_DIR="C:\llvmtest\xz22\lib\cmake\llvm"

# 要验 LLVM 相关的东西，必须显式打开
cmake -S . -B build -DMIKO_ENABLE_LLVM=ON -DLLVM_DIR="..."
```

前者会安静地成功，日志里一条 LLVM 相关的行都没有。**"configure 通过了"不等于"这台机器的 LLVM 被检查过"** —— 判断办法是看输出里有没有 `Found LLVM <版本>` 和 `LLVM link probe:` 这两行。

当前 Windows 环境里的 LLVM 是 MSVC 工具链构建的，所以要使用 Visual Studio 生成器。不要用默认 Ninja/MinGW 去链接这个 LLVM 包。

示例命令：

```powershell
cmake -S . -B build-vs `
  -G "Visual Studio 18 2026" `
  -A x64 `
  -DMIKO_ENABLE_LLVM=ON `
  -DLLVM_DIR="C:\Users\Administrator\env\llvm\lib\cmake\llvm"

cmake --build build-vs --config Release
```

生成的编译器在：

```powershell
.\build-vs\Release\miko.exe
```

验证：

```powershell
.\build-vs\Release\miko.exe --version
```

如果输出中包含 `LLVM enabled`，说明 LLVM 版本构建成功。

把 `.miko` 编译成 exe：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile -o .\build-vs\Release\hello.exe
.\build-vs\Release\hello.exe
```

预期输出：

```text
30
```

编译你自己的文件：

```powershell
.\build-vs\Release\miko.exe your_file.miko --compile -o your_program.exe
.\your_program.exe
```

输出 LLVM IR、目标文件或汇编：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile --emit-ir -o hello.ll
.\build-vs\Release\miko.exe examples\hello.miko --compile --emit-obj -o hello.obj
.\build-vs\Release\miko.exe examples\hello.miko --compile --emit-asm -o hello.s
```

`--emit-ir`、`--emit-obj`、`--emit-asm` 一次只能选择一个。`--emit-obj` 和 `--emit-asm` 会先生成临时 LLVM IR，再调用 clang 输出目标格式；如果需要保留中间 IR，可以加 `--keep-ir`。

## 9. 当前能力说明

### 安装布局：可执行文件在安装根目录，不在 `bin/`

用 `cmake --install` 或解压发布包之后，`miko`（Windows 上是 `miko.exe`）就在**根目录**，和 `runtime/`、`stdlib/`、`compiler/` 并排：

```
<安装根>/
  miko.exe          ← 在这里
  miko-link.bat
  miko.toolchain
  BUILDINFO
  runtime/miko_runtime.c
  runtime/miko_runtime.h
  stdlib/core/
  compiler/
```

**不是 `bin/miko.exe`。** 这不是风格选择：编译器按**相对自身**的路径去找 `runtime/miko_runtime.c`（链接时要把它编进去）和 `stdlib/core/*.miko`（`import` 时要用）。放进 `bin/` 而让 `runtime/` 留在根上，两样都找不到 —— 包能装干净，然后在第一个程序上失败。

**对 PATH 的后果**：把 `<安装根>/bin` 加进 PATH 是**找不到 miko** 的。要把 `<安装根>` 本身加进去：

```powershell
$env:PATH = "C:\path\to\miko;" + $env:PATH     # 对，根目录
# $env:PATH = "C:\path\to\miko\bin;" + ...     # 错，那里没有 miko.exe
```

`tools/package-check.ps1` 会断言这条布局：二进制不在根上、或者出现在 `bin/` 里，都会报红。

### `miko.toolchain` 由 CMake 生成，不进 git

上面那份清单里的 `miko.toolchain` **不在仓库里**，也没有手写的副本：它在 `cmake` 配置阶段被写出来（`file(WRITE ...)`），`.gitignore` 里一直写着 `dist/` 持有"生成的 toolchain 指针"。

**两处生成的写法故意不同**，因为两个消费者站在不同的位置：

| 位置 | 内容 | 为什么 |
|---|---|---|
| 安装树（与二进制并列） | `miko-link.bat` | 脚本就在二进制旁边 |
| checkout（仓库根运行命令） | `dist/miko-link.bat` | 脚本在 `dist/` 下 |

编译器执行的是它读到的那个名字，且**按当前工作目录解析**。所以两份内容不可互换 —— 用同一份去"顺手统一"，会把另一处留成坏的。

**为什么这很重要**：文件缺失时编译器找不到链接步骤，`--doctor` 报

```
link:     miko.toolchain not found beside this binary
```

随后链接以 `NO_LINKER` 失败。也就是说，缺了它的树不是"少跑一项检查"，而是**一个程序都编不出来**。这套生成步骤此前根本不存在，于是干净 clone 能配置、能构建、然后链不了任何东西 —— 而它在开发机上一直工作，只因为工作区里躺着一份手抄的、未跟踪的副本。诊断"新 clone 链不了东西"时，先看 `miko.toolchain`。

### 包装检查与自测

两条 ctest 标签，CI 两侧都跑：

| 标签 | 内容 |
|---|---|
| `packaging` | `miko_package_install`（装到临时前缀再校验）、`miko_package_check_goes_red`（把前缀破坏三处，每处都必须报红） |
| `harness-selftest` | 链接器名解析、bootstrap 分类、注册计数、`ENV_UNREADY` 不许变成 skip |

两个标签都**不带 `SKIP_RETURN_CODE`**。harness 的 `78`（环境未就绪）经 `tools/ctest-run.ps1` 变成**退出 1**，同时保留 `ENV_UNREADY:` 与 `next:` 两行 —— ctest 默认红，而读者仍能分辨"环境不全"与"语言有错"。

目前 `miko.exe` 已支持：

- 读取 `.miko` 源码文件
- 词法分析：`--debug-tokens`
- 语法分析：`--debug-ast`
- 类型分析：`--debug-types`
- 解释执行：`--run`
- LLVM 构建下生成本地 `.exe`：`--compile -o output.exe`
- LLVM 构建下输出 IR、目标文件、汇编：`--compile --emit-ir/--emit-obj/--emit-asm`
- 固定长度数组、数组下标访问和元素赋值
- 字符串拼接、字符串长度、字符串比较
- 简单标准输入输出：`print`、`input`
- 标准库源码模块、命名空间调用、`import ... as ...` 别名
- `pub fn` 可见性控制
- `packages/<name>/src` 形式的本地包导入
- `struct` 声明、结构体字面量、字段访问、结构体参数和返回值

默认非 LLVM 构建只能解释执行：

```powershell
.\build\miko.exe your_file.miko --run
```

如果直接执行：

```powershell
.\build\miko.exe your_file.miko
```

会看到：

```text
error: no compilation stage selected yet. Try --compile, --run, --debug-tokens, --debug-ast, or --debug-types.
```

这是正常的，因为当前必须显式指定一个阶段。

## 10. 常见问题

### 提示 no compilation stage selected

原因是没有指定执行阶段。

改成：

```powershell
.\build\miko.exe your_file.miko --run
```

或者使用调试阶段：

```powershell
.\build\miko.exe your_file.miko --debug-ast
```

### 找不到 LLVMConfig.cmake

如果只是想先运行当前编译器，不需要启用 LLVM，直接使用默认构建：

```powershell
cmake -S . -B build
cmake --build build
```

如果确实要启用 LLVM，需要指定正确的 `LLVM_DIR`：

```powershell
cmake -S . -B build-llvm `
  -DMIKO_ENABLE_LLVM=ON `
  -DLLVM_DIR="C:\Users\Administrator\env\llvm\lib\cmake\llvm"
```

### LLVM 版本链接失败或 CMake 报 MSVC generator

如果启用 LLVM 后出现链接错误，通常是 LLVM 和当前 C++ 编译器工具链不兼容。当前环境里的 LLVM 是 MSVC 工具链构建的，所以 Windows 下要用 Visual Studio 生成器：

```powershell
cmake -S . -B build-vs `
  -G "Visual Studio 18 2026" `
  -A x64 `
  -DMIKO_ENABLE_LLVM=ON `
  -DLLVM_DIR="C:\Users\Administrator\env\llvm\lib\cmake\llvm"
```

用 Ninja 或 MinGW 生成器去链接这个 LLVM 包，会出现 `crtdbg.h not found`、`could not open 'kernel32.lib'` 这类错误——那是工具链不匹配，不是代码问题。

## 11. 自举链：用 miko 编译 miko

### 三个二进制，各管什么

项目里有三个能跑的工具，别混用：

| 二进制 | 用什么写的 | 能做什么 | 什么时候用 |
|---|---|---|---|
| `build-vs-llvm\Release\miko.exe` | C++（stage0） | 解释执行、调试输出、驱动 miko 程序 | 只用来**引导**和 `--run` |
| `dist\miko.exe` | **miko** | 编译 miko → 可执行文件、自编译 | 日常编译用它 |
| `dist\miko_gen2.exe` | miko（由 miko 自己编译出来） | 同上 | 只在验证不动点时用 |

一句话规则：

- **要跑程序看结果** → `build-vs-llvm\Release\miko.exe prog.miko --run`（只有 C++ 那版带解释器）
- **要把 miko 编译成可执行文件** → `dist\miko.exe prog.miko out\p`
- **要重新构建 `dist\miko.exe`** → 用 `build-vs-llvm\Release\miko.exe` 走一次引导（下面有命令）

C++ 那版只在**第一次**需要：它得先把 miko 写的编译器解释一遍，产出第一份 `.ll`。之后再用 miko 写的 `miko.exe` 就完全不需要它了。

### 构建一个 miko 写的 miko.exe

```powershell
cmake -DMIKO_EXE=build-vs-llvm/Release/miko.exe `
      -DCLANG_EXE="C:/Program Files/LLVM/bin/clang.exe" `
      -DSOURCE_DIR=. `
      -DOUTPUT_DIR=dist `
      -P cmake/BuildMikoExe.cmake
```

它做三代：

```text
gen1: stage0(C++) 解释 compiler/main_ll.miko  → gen1.ll → clang → dist/miko.exe
gen2: dist/miko.exe 编译整个编译器            → gen2.ll
gen3: 用 gen2.ll 重建的 miko.exe 再编译一次   → gen3.ll
断言 gen2.ll == gen3.ll（当前 867382 字节）
```

最后还会验证 `dist\miko.exe --version` 报告 miko 实现、能编译 `examples/arrays_ir.miko`、且输出与解释器逐字节相同。

### dist\miko.exe 的用法

编译是**一步**：给源码，拿到可执行文件。

```powershell
.\dist\miko.exe prog.miko out\p        # → out\p.exe（可直接运行）
.\out\p.exe
```

同时会在旁边留下中间产物 `out\p.ll`（IR）和 `out\p.sema`（语义检查结果），方便排查。输出目录不存在会自动创建。

其他模式：

```powershell
.\dist\miko.exe --version              # 版本
.\dist\miko.exe --help                 # 用法
.\dist\miko.exe --self out\c           # 编译整个编译器 → out\c.ll
.\dist\miko.exe --emit-ir prog.miko out\p   # 只出 .ll，不链接
```

必须在**仓库根目录**执行：编译器模块按 `compiler/<name>.miko` 解析，链接要用到 `runtime/miko_runtime.c`。

### 链接是怎么做的

编译到可执行文件需要 clang，而 clang 需要 C 运行时的头文件和库搜索路径（运行时是 C 写的，`<stdio.h>` 得能找到）。这些路径因机器而异，不属于源码。

构建时会把它们写成一个链接脚本，并记录位置：

```text
dist/miko.toolchain   → 一行，指向 dist/miko-link.bat
dist/miko-link.bat    → 调用时自己解析 clang：MIKO_CC → PATH 上的 clang.exe
                        → 常见安装位置（LLVM / llvm-mingw / Program Files）
```

链接脚本**不写死**任何机器路径，所以发布包和源码树里用的是同一个脚本。代价是它会接受
PATH 上的任意 clang，而不校验版本和能力 —— 也就是说，机器上装的是哪一版 clang，
决定的是运行时行为而不是构建时行为。这一条已登记为 T8（工具链硬门禁）的规格，
在 `pwsh -NoProfile -File tools/env-doctor.ps1` 的输出里会明确写出来。

`miko.exe` 运行时读这个文件，只往脚本传两个路径参数。它**不自己拼命令行**——路径里带空格时拼接极易出错，而且 cmd 对"以引号开头的命令"有自己的剥引号规则，会把参数打散。

查找顺序：当前目录的 `miko.toolchain` → `dist/` → `build/`。当前目录优先，所以可以不重新编译就切换工具链。找不到就退回 `clang`，这在开发者命令提示符里是可用的。

### 环境要求：vcvars64 与 TMP（为什么探针必须跑真实血缘）

在 Windows 上把 `.miko` 编译成 exe 需要两样东西，缺一样都会失败，而失败信息看起来都不像"环境问题"：

| 缺什么 | 症状 |
|---|---|
| Visual Studio 开发者环境（`vcvars64.bat`） | `fatal error: 'stdio.h' file not found` |
| 一个可写的临时目录（TMP） | `clang: error: unable to make temporary file: permission denied` |

为什么不能只装一个 clang 了事：运行时 `runtime/miko_runtime.c` 是 C 写的，`<stdio.h>` 和 CRT 库来自 Windows SDK，路径由 `vcvars64.bat` 提供。

**四个组合的实测结果**（Windows，clang 22.1.8，2026-11-29 本机）：

| vcvars64 | TMP | 结果 |
|---|---|---|
| 无 | 默认 | `fatal error: 'stdio.h' file not found` |
| 有 | 默认 | `clang: error: unable to make temporary file: permission denied` |
| 无 | 仓库内 | `fatal error: 'stdio.h' file not found` |
| 有 | 仓库内 | **success** |

第二行是关键，也是这一节存在的理由：**同一个 clang，在同一个 shell 里直接调用链接成功，经编译器的 `system()` 调用却拿不到临时文件。**

原因在于进程血缘。编译不是 clang 一个人干的：`miko.exe` 通过 `system()`（`runtime/miko_runtime.c` 里就是裸 `system(command)`）拉起 `cmd` → `miko-link.bat` → `clang`。clang 是 shell 的**孙进程**，它继承到的环境、当前目录和临时目录解析路径，都和你在命令行里手敲 `clang` 时不是一回事。

所以：

- **"`clang --version` 能跑"不能证明 harness 能跑。** 任何只检查 clang 在不在的探针都会给出假阳性。
- 探针必须**在同一条血缘里做阳性对照**：用真正要用的编译器编一个已知程序、跑起来、比对输出。

`tools/env-doctor.ps1` 就是这么做的：

```powershell
pwsh -NoProfile -File tools/env-doctor.ps1          # 判定 + 每条缺失的修复命令
pwsh -NoProfile -File tools/env-doctor.ps1 -Json    # 机器可读，CI 用
pwsh -NoProfile -File tools/env-doctor.ps1 -EnvMode off   # 剥离 INCLUDE/LIB/TMP，复现"无环境"
```

它进入 `vcvars64.bat`、把子进程的 `TMP`/`TEMP` 指向仓库内的 `out/tmp-env`（可写性当场验证），然后跑一次真实编译+链接+运行。判定结论只有两种：`READY`（退出 0）或 `ENV_UNREADY`（退出 78，并打印可直接执行的修复命令）。

两个设计约束：

- **不静默改你的环境。** 探针只把找到的变量交给子进程，不改当前 shell；要定位问题就跑 `env-doctor`，它会告诉你它看到了什么。
- **环境不可用不是代码缺陷。** harness 在没有环境时报 `ENV_UNREADY` 并退出 78，不会把链接失败记成"编译器拒绝了这份源码"。这条界线是验收仪器的全部意义所在：以前负例正是因为链接失败而"通过"的。

`vcvars64.bat` 的位置用 `vswhere` 探测，不写死生成器版本（`18\Community` 这种路径换台机器就不存在）。也可以用环境变量 `MIKO_VCVARS` 或 `-Vcvars <path>` 显式指定。


仓库里的编译器本身是用 miko 写的，而且有**两条独立的链**：

| 链 | 后端 | 中间产物 | 汇编/链接 |
|---|---|---|---|
| C 链 | `compiler/codegen_c.miko` | 每个模块一个 `.c` | gcc / clang |
| LLVM 链 | `compiler/codegen_ll.miko` | **一个** `.ll`（整程序） | clang |

两条链共享同一个前端（token / ast / symbols / type / lexer / parser / sema），只是后端不同，各自独立闭环。

### 跑 C 链

```powershell
cd build-vs-llvm
ctest -C Release -R miko_bootstrap_stage0_stage1_stage2_smoke --output-on-failure
```

它做的事：stage0 把 `compiler/*.miko` 逐个译成 C → 链接成 stage1 → stage1 再译一遍得到 stage2 → stage2 再译得到 stage3，然后断言 **stage2 的 C == stage3 的 C**（字节相同）。

### 跑 LLVM 链

```powershell
cd build-vs-llvm
ctest -C Release -R miko_bootstrap_llvm_self_hosting --output-on-failure
```

也可以脱离 ctest 直接跑脚本：

```powershell
cmake -DMIKO_EXE=build-vs-llvm/Release/miko.exe `
      -DCLANG_EXE="C:/Program Files/LLVM/bin/clang.exe" `
      -DSOURCE_DIR=. `
      -DBOOTSTRAP_OUT_DIR=out/llvm-chain `
      -P cmake/BootstrapLLVM.cmake
```

它做的事：stage0 解释 `compiler/main_ll.miko` 产出整程序 `.ll` → clang 汇编 + 链接 `runtime/miko_runtime.c` 得到 `stage1_ll.exe` → 它再编译整个编译器得到 stage2 IR → 再来一次得到 stage3 IR，然后断言 **stage1 IR == stage2 IR == stage3 IR**（三代全部字节相同）。

### 为什么断言字节相同而不是"能跑"

"能跑"只说明这一代产物正确。字节相同说明后端是自己输出的**不动点**：经过 LLVM 往返没有信息损失、没有代际漂移。这才是自举。

### 不动点断言在相邻代之间，以及 stage0 的新鲜度

`dist/miko.exe` 不在版本库里（`.gitignore` 忽略 `dist/*.exe`），所以新克隆没有它，而已有的那个可能来自**更早的源码**。这件事会让不动点检查说谎：

```text
gen1 = ACFAD290B45D1665   (3812034 B)   dist/miko.exe 构建于 10:49
gen2 = C296908356F4C15A   (3810989 B)   源码改于 21:48
gen3 = C296908356F4C15A   (3810989 B)
```

只有 gen2 和 gen3 相同。旧脚本要求"所有代共用一个哈希"，于是在这里报 `IR is not a fixed point` —— 一个关于 (gen1, gen2) 这个**对**成立、关于编译器**不成立**的结论。编译器没问题，起点是旧的。

现在的规则：

| 概念 | 含义 |
|---|---|
| **收敛判据** | `genN == genN+1`。只要有一对相邻代字节相同就算收敛，默认 `-Generations 3` 因此有两对 |
| **bootstrap transient** | 与收敛哈希不同的那些代。它是梯子的落脚点，不是对编译器的断言，报出来但不计为失败 |
| **stage0 新鲜度** | 由 `compiler/*.miko` 的指纹判定（`tools/lib/miko-stage0.ps1`），陈旧就自动重建后再跑 |

```powershell
# 只看新鲜度，不重建（陈旧退 1）
pwsh -NoProfile -File tools/rebuild-stage0.ps1 -Check

# 重建 dist/miko.exe（删了这个二进制之后也可以直接这样恢复）
pwsh -NoProfile -File tools/rebuild-stage0.ps1

# 三代自举：断言相邻代收敛 + 每代跑 20 个用例
pwsh -NoProfile -File tools/bootstrap.ps1 -Generations 3
```

三者共用一个台账 `tools/fixedpoint-ledger.json`，条目键是 **源码指纹 + 平台**，条目内容是**两个互不覆盖的段**：

| 段 | 由谁写 | 内容 |
|---|---|---|
| `stage0Identity` | 只有重建 | `path` / `sha256` / `bytes` / `builtFrom` / **`builtFromFingerprint`** / `builtAt` |
| `convergence` | 只有 bootstrap | `converged` / `convergedHash` / `convergedPair` / `generationHashes` / `generations` / `clang` / `recordedAt`，以及对起点的只读观察 `observedStage0*` |

**段是原子单位，段内不合并。** 这条不是洁癖，是踩出来的：早先按字段合并，于是出现过一条条目里 `stage0Sha256` 来自一次运行、`stage0Bytes` 来自另一次运行 —— 哈希是陈旧二进制的，字节数是新鲜二进制的，读的人无法判断这个产物到底是什么，新鲜度检查随即把一个好二进制判成陈旧。段级替换让"半条记录"根本无法表示。

**新鲜度的判据是 `builtFromFingerprint == 当前源码指纹`，不是二进制哈希。** 同样源码链接两次得到的 exe 哈希不同（PE 头里带时间戳，实测 `799f3c87` / `baf3e028` / `5301e350` 三值），所以哈希相等只能证明"是同一个文件"，永远不能证明"来自这份源码"。哈希的用途只是产出物溯源。**可复现的是 IR，不是 exe。**

`bootstrap` 在起点被判为陈旧时**不写身份段**：那时它对那个二进制的看法是关于梯子落脚点的，不是关于产物来源的；把两者混在一起正是上面那条撕裂记录的成因。

台账是记录，不是前置条件：

```powershell
# 只读检出 / CI 只想验不想记
pwsh -NoProfile -File tools/rebuild-stage0.ps1 -Check -NoLedger
pwsh -NoProfile -File tools/bootstrap.ps1 -Generations 3 -NoLedger
```

写入失败（台账只读、目录不可写）降级为一条警告，不影响退出码 —— 验证成立就是成立，缺的只是一张收据。跨平台比较只看 `sourceFingerprint` + `converged` + `convergedHash`，**不比较** `sha256`。

指纹跨平台可比，这正是发布时能问"同一份源码在 Linux 和 Windows 上是否收敛到同一个 IR"的依据 —— IR 里没有 target triple 和 datalayout，所以这个比较有意义。

### 并发：仪器不能互相踩

所有 harness 的临时目录按**每次调用唯一**创建（`tools/lib/miko-workdir.ps1`，`out/<name>/<pid>-<时间戳>-<随机>`），结束时只删自己创建的那个。规则只有一句：**一个 harness 只能删它自己造出来的目录**。

旧写法是固定目录 + 启动时清空，于是两个并发运行互相删产物、读到对方编译器的 stdout。实测到过：

```text
difftest: FAILED 09_escapes [self] DIFF: want [ABC
3] got [success]                                    exit 1
```

几十秒后同一个用例单跑就 `ok`。`success` 是 miko 编译成功打的那行 —— harness 把别人的编译器输出当成了程序的输出。**这种假失败长得像编译器回归，会让人去改本来没错的代码**，是这台仪器要消灭的头号故障。

临时目录私有化之后，两个全量 difftest 并行跑两次都是 `42 pass + 3 known + 0 fail`，exit 0。

仍然共享的是**构建产物**：`dist/miko.exe`（difftest 读，rebuild/bootstrap 写）和台账（两者写）。并发读没问题，写是一次一个的操作。

### 自己写一个 miko 文件来编译编译器

可以。`compiler/build_compiler.miko` 就是这么干的，它是一段普通 miko 程序，不依赖任何特殊构建钩子：

```powershell
# 1. 用 stage0 解释执行这个 miko 程序，产出整程序 IR
.\build-vs-llvm\Release\miko.exe compiler\build_compiler.miko --run

# 2. 把 IR 链接成编译器可执行文件
clang out\compiler_from_miko.ll runtime\miko_runtime.c -o out\compiler_from_miko.exe

# 3. 用它编译普通程序
.\out\compiler_from_miko.exe examples\arrays_ir.miko out\demo
clang out\demo.ll runtime\miko_runtime.c -o out\demo.exe
.\out\demo.exe
```

它做的四件事和 `main_ll.miko` 完全一样：读全部模块 → lex → parse → 用 `Module <name>` 拼成一个程序 → sema → `codegen_ll.generate_ir` 出 `.ll`。你可以复制它，改模块列表、改输出路径，或者只编译编译器的一个子集来调试。

`cmake/DriverBuildsCompiler.cmake` 把这条路径自动验证：跑这个 miko 程序 → 链接 → 用它编译 `examples/arrays_ir.miko` → 再和解释器的输出逐字节对比。

### 把普通程序编成 IR

`main_ll.miko` 同时是普通 IR 编译器：

```powershell
.\build-vs-llvm\Release\miko.exe compiler/main_ll.miko --run -- examples\structs.miko out\demo
# 生成 out\demo.ll，然后：
clang out\demo.ll runtime\miko_runtime.c -o out\demo.exe
.\out\demo.exe
```

第一个参数是模块子集（逗号分隔，调试用），第二个起才是"源码 + 输出前缀"。不带参数时编译整个编译器。

## 12. 三段式语义一致性

同一个程序在三种执行方式下必须给出相同输出：

```powershell
# 1. 解释执行
.\build-vs-llvm\Release\miko.exe examples\short_circuit.miko --run

# 2. 经 C 链
.\build-vs-llvm\Release\miko.exe compiler/main.miko --run -- examples\short_circuit.miko out\sc_c
clang out\sc_c.c runtime/miko_runtime.c -o out\sc_c.exe; .\out\sc_c.exe

# 3. 经 LLVM IR 链
.\build-vs-llvm\Release\miko.exe compiler/main_ll.miko --run -- examples\short_circuit.miko out\sc
clang out\sc.ll runtime/miko_runtime.c -o out\sc.exe; .\out\sc.exe
```

三者都应输出 `4 4 18 4`。这个例子专门覆盖 `&&` 短路与多行字符串——两处曾经在后端与解释器之间出现语义分歧的地方。

## 13. 两条前端与 IR 后端的支持边界

写代码前需要知道的一件事：项目里有两个前端，能力不完全一样。

- **stage0 前端**：`miko.exe` 自己用 C++ 写的词法/语法/语义分析。`miko xxx.miko --run` 走这里。
- **miko 前端**：`compiler/lexer.miko`、`parser.miko`、`sema.miko`，用 miko 写的。`compiler/main_ll.miko` 走这里。

它们对少数构造的判断不同，所以同一个文件可能在一个前端下能跑、另一个下报语法错。

| 构造 | stage0 前端（解释器） | miko 前端 + IR 后端 |
|---|---|---|
| 函数、if/else、while、for、break/continue | ✅ | ✅ |
| enum | ✅ | ✅ |
| struct 字面量、字段读 | ✅ | ✅ |
| 定长数组字面量、运行时下标读 | ✅ | ✅ |
| 定长数组下标写 `a[i] = v` | ✅ | ✅ |
| `len(数组)` | ✅ | ✅ |
| 字符串、char、`&&` / `\|\|` 短路 | ✅ | ✅ |
| `file_exists` | ✅ | ✅ |
| `run_command` | ✅ | ✅ |
| `else if` | ❌ 语法报错 | ✅ 正确 |
| struct 字段赋值 `p.x = 42` | ❌ 语法报错 | ✅ 正确 |
| `vec<T>` | ✅ | ❌ 明确报错（见下） |

两处"解释器报错但 IR 链正确"的构造属于 **miko 前端比 stage0 前端更宽松**。这意味着你不能拿 `--run` 的结果当成这些语法的判据——它压根解析不了。想验证请直接走 IR 链。

### vec 为什么不行

注意这里说的是**自举 IR 后端**（`compiler/codegen_ll.miko`），不是 C++ 那套。项目里有那条链的两个 IR 后端，`vec` 的能力不同：

| 后端 | vec |
|---|---|
| C++ `src/backend/NativeCompiler.cpp` | ✅ 支持：生成 `miko.vec_header` 结构体，下标读写带 `vec index out of bounds` 运行时检查 |
| 自举 `compiler/codegen_ll.miko` | ❌ 不实现，`sema` 层报 `vec<T> is not available in the self-hosted backend`（P0-STD-003，**能力边界**） |

`runtime/miko_runtime.c` 里确实没有任何 `vec` 支持函数——没有分配、没有扩容、没有按下标存取。C++ 后端把 vec 操作内联展开到 IR 里，自举后端则干脆不实现。

自举后端在这种情况下**明确报错并退出**，而不是生成能跑但算错的代码：

```text
error: vec<T> is not available in the self-hosted backend (P0-STD-003, a documented capability boundary)
```

措辞是有讲究的。它以前说 `unknown type 'vec'`，而 `vec` 是**语言里存在、README 5.8 有文档**的类型（只是这个后端不实现），说"未知类型"会让读者以为语法写错了。现在它说的是"这个后端没有它"，指向的是后端的能力边界，而不是用户的拼写。

**这条不是缺陷，是决定。** 自举后端不补 `vec`（路线 c），所以它永远不会被修好，也就永远不该出现在缺陷台账里——一条永远清不掉的台账条目就是穿着缺陷外衣的永久豁免。它在用例里声明为能力边界（见下一节），而不是登记为缺陷。

### 用例可以声明自己对哪些后端做断言：`backends=`

`.expected` 文件顶部可以放一行元数据，格式与 `tests/stdlib/*.expected` 一致：

```text
[backends=interp,cpp-llvm]
```

三个引擎的规范名是 **`interp`、`cpp-llvm`、`self-llvm`**，与 `docs/STDLIB_API.md` 的引擎表、`tests/stdlib/*.expected` 的写法完全一致。`cpp` 和 `self` 仍被接受为别名（早期写法），但 harness **打印时一律用规范名** —— 容错在解析层，规范在输出层。两个 harness 对同一个引擎用两套拼写，迟早会被读成"对引擎的判断不同"，而其实只是拼写不同。

不写就是三个引擎都断言。写了子集，就是**对被省略的引擎不做任何断言**——那里的格子在报告里显示 `n/a`，既不计失败也不计 known。

这套机制存在的理由，是区分两件长得很像但完全不同的事：

| | 缺陷（defect） | 边界（boundary） |
|---|---|---|
| 是什么 | 打算修的问题 | 决定不做的事 |
| 记在哪 | `tools/known-defects.psd1`，带 owner 和清除任务 | 用例的 `[backends=...]` 声明 |
| 可删除性 | **必须**可删除；修好后不删会被 `STALE-LEDGER` 判红 | 后端的决定变了就该删 |
| 报告里 | `FAIL*`（带星号，表示已登记的失败） | `n/a` |

`vec_index_error` 就是边界的例子：`interp` 和 `cpp` 编译通过、运行期越界失败（这正是 `.error` 标记要求的），自举后端在 `sema` 层就停下。所以它声明 `[backends=interp,cpp]`，自举那一列是 `n/a`。

**但 `n/a` 不是免死金牌。** 如果将来自举后端意外能满足某个被省略的断言，harness 会报 `UNEXPECTED-PASS` 并计为失败：

```text
difftest: FAILED vec_index_error [interp] UNEXPECTED-PASS: the case declares backends=self,
  so it makes no claim about interp, but interp satisfies it - the capability boundary has
  moved and the declaration is out of date
```

这条断言是刻意加的：没有它，`backends=` 就会变成"把不想看的东西藏起来"的工具，声明会悄悄地比它的理由活得更久——那正是台账曾经犯的错。边界移动了，人必须回来看一眼。

### 三条判定原则

改这个后端时守住这三条，否则会出现最难查的 bug：

1. **宁可报错，不要静默降级。** 数组字面量和 `a[i] = v` 曾经都退化成标量 0 而不报错——IR 合法、能汇编、能运行，只是算出来的数是错的。这类 bug 不会出现在任何日志里。
2. **后端与解释器输出必须逐字节相同。** `cmake/DriverBuildsCompiler.cmake` 就是这么做的：编出来的编译器跑出的输出，和解释器的输出做字符串比较。
3. **改完必须重跑自举不动点。** 后端源码一变，IR 就变，三代字节相同这个断言必须重新成立。


## 14. 示例即测试：`examples-gate`

`examples/` 与 `packages/` 里的每一段代码都会被**执行**，或者**写明为什么不能执行**。

```powershell
pwsh -NoProfile -File tools/examples-gate.ps1 -Compiler build-vs-llvm/Release/miko.exe
```

三种标记，四选一，**没有标记 = 失败**：

| 标记 | 含义 |
|---|---|
| `<name>.expected` | 跑，逐字节比对 stdout |
| `<name>.pattern` | 跑，断言输出匹配正则 |
| `<name>.compileonly` | 不跑，首行必须 `reason: <为什么>`，断言能编译 |
| `<name>.stdin` | 可选，给程序喂脚本化输入 |

**为什么要这样**：在这道门存在之前，`examples/*.miko` 不在任何清单里 —— `difftest` 只收 `tests/diff` 和 `examples/*_error.miko`（反例）。于是读者被指去看的"文档代码"，地位和散文一样：存在、看似合理、从未验证。开张首跑就抓到一个从来没编译过的示例（`enum_stage1.miko` 把 `i64` 参数拿去和枚举比较）。

**几条非显然的约束**（`%TEMP%` 不可写、红证第一条必须是绿的基线、`.compileonly` 只准用于结构上不能运行的库模块）写在 `docs/EXAMPLES_GATE.md`，改这个门之前先读那一份。

### 待办：教程代码块还没被管住

`TUTORIAL.md` 里的代码块和 `examples/` 的对应关系**目前靠人手**。标准库席位这一轮是"先跑、再写"——人是可靠的，但**人手不是机制**。

要做的事：在教程里加标记 `<!-- example: examples/strings_builtins.miko -->`，再写一个检查断言每个标记指向的文件**存在**且**有 `.expected`**。

在那之前，教程里的代码和当初那 32 个示例处境相同：存在、看似合理、只有一个想到去运行它的人才被执行过。