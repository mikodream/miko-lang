# T19 / T4c / T5 施工图

> 三份方案（`T19_PLAN.md`、`T4C_PLAN.md`、`T5_PLAN.md`）的可执行收敛版。
> 每条判据给了：**怎么跑、期望什么、今天红不红**。
> 所有"今天"的读数取自 §0 的快照。**本轮未跑门禁、未重建二进制、未改源码。**

## 0. 快照与前提

* `HEAD = 545c9d2`
* 工作区不干净（runtime / 工具链在飞）；`compiler/**` 与 `src/**` 上是干净的
* 观察用的二进制：`build-vs-llvm/Release/miko.exe`（C++ 前端，缩写 **CPP**）、`dist/miko.exe`（自举，缩写 **SELF**）。**均为既有产物**

### 0.1 被测物身份：`sha256` + `size` + 两个 commit（**mtime 不作依据**）

**身份三项**（缺一不可）：

| 项 | 值 |
|---|---|
| `dist/miko.exe` sha256 | `31BF5D62D2C13EB1E2E11F26713C9757576C8B2168FC30880BC8FD5B8084559A` |
| `dist/miko.exe` size | `990720` |
| `runtime/` HEAD commit | `9c8bad1` |
| `runtime/` dirty 清单 | `M runtime/miko_runtime.c`、`M runtime/miko_runtime.h` |
| `compiler/` HEAD commit | `c92eda2`（dirty: 0） |

**`mtime` 记下来但不作身份依据。** 两条实测理由：

1. **发布动作会搬走 mtime**：`tools/lib/miko-stage0.ps1:473` 是 `Copy-Item $out $Stage0Path -Force`。`Copy-Item` 保留源文件的 `LastWriteTime`，所以 `dist/miko.exe` 的 mtime 是**临时构建产物**的 mtime，不是发布时间。
2. **字节不可复现**：PE 头带时间戳，同一份源码重建三次得到三个不同的 sha256（`2ca22dee` / `bc459c88` / `475e0196`），而 `bytes` 与 `irBytes` 三次完全相同、`convergedHash` 不动（出处：T3 台账提交信息，`out/commit-msg3.txt:29-35`；代码见 `miko-stage0.ps1:321`）。

**推论：判断"是不是同一个被测物"只能靠 sha256；判断"是不是同一个编译能力"要靠 `convergedHash`。两者不可互相替代。**

* IR 合法性检查器：`tools/ircheck.ps1 -Ir <file>`（输出 `VALID` / `INVALID` / `IR_INVALID`）
* 需要在 vcvars 环境里跑的命令，前缀 **`ENV`** = `cmd /c "out\run-in-vs-env.cmd pwsh -NoProfile -File ..."`
* **纪律第 9 条（定点/指纹类证据）**：凡是要贴 `convergedHash` 或台账读数的场合，先贴 `rebuild-stage0 -Check` 的 verdict，再贴证据。证据只对被量的那棵树有效

### 0.2 三个必须分清的词（Lead 第 7 轮裁定，固定用词）

| 词 | 含义 | 正常吗 |
|---|---|---|
| **定点哈希变化** | 与上一个提交相比 `convergedHash` 不同 | **正常且必然**（源码变了，产物当然变） |
| **收敛** | 本次运行 `gen1 == gen2 == gen3` | **要求成立** |
| **不收敛** | 任一相邻对不等 | **停下，先解释** |

**禁止使用"定点移动"这类含糊说法。** 含糊的名词会让人按印象分配严重性。

---

## 1. 执行顺序（Lead 于第 5 轮裁定）

| 序 | 任务 | 为什么在这个位置 |
|---|---|---|
| 1 | **T19** 失败通道 | 一个在失败时宣布成功的编译器，会污染后面每一份读数 |
| 2 | **T4c** `commonType` + `check_types` | `Color + Color` 是**两引擎都静默给出错误答案** |
| 3 | **T5-D1** f64 一元负号 | 至少是非法 IR（接 `ircheck` 后会红） |
| 4 | **T5-D2** f64 字面量实参 | 同族，同一轮做完便于一次验完 |
| 5 | **T5-D5/D6** `alias.Type` / 裸名调用 | 依赖 T19 的 import 语义 |

**顺序理由的一句话**：静默错答案 > 响亮坏产物 > 诊断质量缺陷。

每个任务内部都是 **先见红 → 再改 → 再验绿**。**不许先改后测**（T3 的教训：仪器本身有问题时，改完才发现）。

---

## 2. T19 —— 失败通道

### 2.1 改什么

| 改动 | 位置 | 语义 |
|---|---|---|
| `imp_gather` 返回 struct | `compiler/main_ll.miko:2893` | `fn imp_gather(tree: string, seen: string, base_dir: string): ImpResult`，`ImpResult { text; failed; missing; path }` |
| `imp_resolve` 的失败表达 | `:2449-2468` | 不再 `return direct`（猜路径）；**返回即代表找到**（附录 A.3 的方案 A） |
| 引号分支 | `:2901-2913` | `raw` 以 `"` 开头且以 `"` 结尾 → 是字面路径，剥引号后按**相对 `base_dir`** 解析；否则走 dotted |
| **`imp_stdlib_root` 去 cwd 依赖** | `:2434-2439` | 现在用 `file_exists("stdlib/core/math.miko")` 探 cwd，改成**从导入文件路径向上逐级找**，对齐 C++ 的 `findStdlibRoot`（`src/main.cpp:475-501`）；**不兜底 cwd** |
| `compile_file` 检查点 | `:2938` 之后、`:2939` 之前 | `if gathered.failed { … print("failed"); return 1; }` —— **在生成 IR 之前返回** |
| `compile_self_to` 收尾 | `:2958-2971` | 返回 `i32`，`success` 只在无失败时打印。**防御性，无红判据**（见方案 A.6） |

### 2.2 判据表

| # | 判据 | 怎么跑 | 期望 | 今天 |
|---|---|---|---|---|
| **R0-a** | 失败不报成功 | `SELF --emit-ir out/t19/sub/main.miko out/t19/sub/o`（在 `out/t19/sub/` 下跑） | stdout **不含** `success` | **红**：`success` |
| **R0-b** | 失败退出码非零 | 同上，取 `$LASTEXITCODE` | `≠ 0` | **红**：`0` |
| **R0-c** | 失败不写 IR | `Test-Path out/t19/sub/o.ll` | `False` | **红**：`True` |
| **R0-d** | 错误文本无嵌套引号 | 检查 stderr | 不含 `'"..."'` | **红**：`cannot find module '"../x.miko"'` |
| **R0-d'** | `looked for` 行必须是**真实尝试过的、可读的路径**，且不含用户源码里的引号 | 检查 stderr 第二行 | 形如 `looked for <repo>/x.miko`，**无 `"`** | **红**：`looked for ../stdlib/"///x/miko".miko` |
| **R0-e** | 写出了 IR 就必须合法 | `ENV tools/ircheck.ps1 -Ir out/t19/sub/o.ll` | `VALID` | **红**：`INVALID`，`use of undefined value '@x__x_val'` |
| **R1** | 合法相对路径必须能工作（**防假绿**） | `out/t19/sub/main.miko` 改为指向真实存在的 `../x.miko`，编译后**运行产物** | 输出 `42` | **红**（今天解析不到） |
| **R2** | 目标不存在 → 响亮失败 | `import "../nope.miko"` | 报 `cannot find module ../nope.miko`（无引号）+ `exit≠0` + 无 `success` + 无 `.ll` | **红** |
| **R3** | 路径含点必须按路径解析 | `import "a.b.miko" as x;` 且 `a.b.miko` 真实存在 | 成功；**不**把 `.` 转 `/` | **红** |
| **R4** | 限定调用 stdlib 不退化 | `import core.math as m;` + `m.abs_i64(-5)`，**在仓库根跑** | `exit 0`、无 stderr、`ircheck VALID` | **绿**（守住它） |
| **R5** | dotted 形态不退化 | `import core.math as m;` | 仍走 `imp_resolve`，不因引号分支误判 | **绿**（守住它） |
| **R9** | **cwd 无关性**（附录 B） | 同一份 `import core.math as m;` 的源码，**在 `out/t19/trans/` 下**跑 | 与在仓库根跑**结果一致**（今天根目录成功、子目录失败） | **红**：子目录 `cannot find module 'core.math'` + `success` + `exit 0` + IR `INVALID` `@m__max_i64` |
| **R10** | 整编译入口不留无条件 success | `compile_self_to` 返回码检查 | 无失败时才 `success` | **无法构造红**（方案 A.6，如实标注） |

### 2.3 最容易犯的窄化（实现时自查）

1. **只补引号分支，不动 `imp_stdlib_root`** → R9 仍红，且用户看到的仍是「换个目录就编不过」。
2. **只让 `imp_gather` 返回错误文本，不改 `compile_file`** → R0-a/R0-b 仍红。
3. **用空串哨兵表示失败** → 撞上合法空模块。**禁止**（`src/main.cpp:441-446` 的教训）。
4. **失败时连 `.ast`/`.sema` 都不写** → 现场丢失。`:2929`/`:2931` 不动。
5. **对带引号的形态做 `.` → `/` 转换** → R3 红。

### 2.4 畸形路径的成因（第 3 步之前必须写清，Lead 第 9 轮 §7.3 要求）

失败通道建立后，诊断第二行暴露了路径是如何被搅坏的：

```
miko: cannot find module "../x.miko"
miko: looked for ../stdlib/"///x/miko".miko
                                  ↑↑↑ 引号 + 每个 . 变 /
```

**两处缺陷叠加，缺一不可：**

| # | 缺陷 | 位置 | 做了什么 |
|---|---|---|---|
| 1 | **引号没被剥掉** | `imp_gather:2902` | `dotted` 取的是词的原文 `"../x.miko"`，**首尾引号仍在**。`parser.miko:557` 有意把引号写进树（那是 `isStringPath` 的线格式标记），`:2902` 却当普通标识符消费 |
| 2 | **`.` 被无条件换成 `/`** | `imp_dotted_to_path:2424-2425` | 它对**任何**输入都做 `ch == '.'` → `out = out + "/"`。`../x.miko` 里的两个点、以及 `.miko` 扩展名的那个点，全被换掉 |

叠加结果（逐步）：

```
输入 dotted         = "../x.miko"          ← 含首尾引号
imp_alias_of 取首段 → "../x"               （第一个 . 之前）
imp_dotted_to_path(imp_stdlib_root(), "../x.miko")
  root = "../stdlib"  →  "../stdlib" + "/"
  逐字符：
    "        →  "
    .        →  /
    .        →  /
    /        →  /
    x        →  x
    .        →  /
    m i k o  →  miko
    "        →  "
  + ".miko"
= ../stdlib/"///x/miko".miko               ← 诊断第二行看到的东西
```

**为什么两处都要修**：
* 只剥引号、不挡 `.` → `/`：`../x.miko` → `..//x/miko.miko`，仍然是垃圾；
* 只挡 `.` → `/`、不剥引号：`"../x.miko"` 会被当成相对路径名，引号成为文件名的一部分，`file_exists` 必然为假。

**修法与顺序**：第 2 步（引号分支）剥引号并**让带引号的形态完全不进 `imp_dotted_to_path`**；第 3 步（`imp_stdlib_root` 去 cwd + 哨兵）处理根目录。两处都必须做，R0-d' 才能绿。

### 2.5 `read_file` 的失败**不可能**被通道覆盖（写进方案，防验收误判）

```
runtime/miko_runtime.c:2331-2336
    FILE* file = fopen(path, "rb");
    if (!file) {
        fprintf(stderr, "failed to open file '%s'\n", path);
        exit(1);              ← 进程级中止，不返回
    }
```

`read_file` 失败是**进程级 `exit(1)`**，Miko 语言内**无法捕获**。所以 T19 的通道在设计上就**不能**覆盖这一类。触发窗口也窄：`imp_gather:2908` 在 `file_exists` 为真之后才调用，只有「检查与读取之间文件被删」或「路径指向目录」会撞上。

**但它属于 `combine_modules:102`**（`--self` 路径，读 `compiler/<name>.miko` 时**没有存在性检查**）—— 那才是它真正会咬人的地方，属 T19b / 附录 A.6 的地盘。

**验收时若看到「某类失败仍然静默」，先对照本表确认它是否在通道的设计边界内。** 边界外的静默不是 T19 的漏洞。

### 2.6 通道的设计边界（逐分支，已实测）

| # | 分支 | 位置 | 置 `failed`？ | 理由 |
|---|---|---|---|---|
| B1 | `imp_loaded(marks, alias)` 为真 → 跳过 | `:2904` | **否** | 语义是「已拼接」，正当去重。它在 `core.*` 上的误判是 **T19b**，修法是换去重键，不是报错 |
| B2 | `imp_resolve` 返回猜测路径 | `:2906` | n/a | 本身无失败信号；失败在 B3 显形 |
| **B3** | `file_exists(path)` 为假 | `:2907` | **是** | **唯一真正的「拿不到」** |
| B4 | `read_file` 失败 | `:2908` | **否** | 进程级 `exit(1)`，语言内不可捕获（§2.5） |
| B5 | 模块存在但语法错/缺 `module` 行 | `:2908` | **否** | `parse_program`（`parser.miko:595`）无 eprint/exit/失败返回。**parser 的职责，记为 T24** |
| B6 | `imp_prune_module` 返回 `""` | `:2909` | **否** | 可达性裁剪，正当 |

**T24**：`parser.miko` 解析失败通道（独立任务，不并进 T19）。

### 2.8 两条判据写法纪律（本轮新增，Lead 已批准进纪律）

**纪律 A：验收报告必须写明每条判据用的夹具，以及该夹具在修复后是否仍然失败。**

来源：第 1 步用 `out/t19/sub/main.miko`（`import "../x.miko"`）量 R0-a..e 全绿；第 2 步修好引号分支后，**同一个夹具变成成功了** —— 因为 `out/t19/x.miko` 确实存在，那个 import 本来就合法。

**被修好的缺陷会把它自己的失败用例变成成功用例。** 后人重跑第 1 步的夹具会看到 `success`，然后以为修复被回退了。

因此每条判据必须记三样：

| 项 | 例（R0-a） |
|---|---|
| **夹具** | `out/t19/sub/bad2.miko`：`import "../nope.miko" as n;` |
| **为什么这个夹具会失败** | `../nope.miko` 相对导入文件目录解析后**确实不存在** |
| **修复后是否仍失败** | **是**（目标不存在，与解析规则无关） |

第 1、2 步实测到的反例（**不满足第三行，已弃用**）：

| 夹具 | 第 1 步 | 第 2 步 | 处置 |
|---|---|---|---|
| `out/t19/sub/main.miko`（`import "../x.miko"`，目标存在） | 失败 | **成功** | **弃用**，换成 `bad2.miko` |

**处置原则：夹具失效时换夹具，不改判据。** 判据没变，变的是"用来触发它的输入"。

---

**纪律 B：判据必须指定它检查的是哪个位置的哪一段内容。**

来源：R0-d' 第一次判红，因为我查的是**整个 stderr 是否含 `"`** —— 而诊断第一行 `cannot find module "../nope.miko"` **合法地**含用户写的双引号（那正是诚实的写法）。

```
line1: miko: cannot find module "../nope.miko"      ← 用户字面量，合法含引号
line2: miko: looked for ../nope.miko                ← 判据只该查这一行
```

"整个输出不含 X"这种判据，会被同一输出里另一处合法的 X 触发。**范围含糊的判据会误报，也会漏报**（同一族：`.error` 用例只查 stdout 相等 + stderr 非空，无法表达"哪个引擎该失败"）。

**每条判据都要写清：查哪个输出的第几行 / 哪个字段 / 哪个断言组。**

* 一个提交，只动 `compiler/main_ll.miko`
* **会移动自举定点**。流程：实现 → 提交 → **在提交后的树上**跑 `bootstrap -Generations 3` → 记录新台账条目 → 台账单独提交（T3 的做法）
* 验证命令（实现后由实现席位跑，本轮未跑）：`bootstrap -Generations 3`、`stdlib-diff`、`difftest`、`ctest -L p0-stdlib`

---

## 3. T4c —— `commonType` + `check_types`

### 3.1 改什么

| 改动 | 位置 | 语义 |
|---|---|---|
| 结构性拒绝提前 | `src/sema/Type.cpp:297-315` | 「数组/vec/结构体/枚举/至少一侧非数值 → unknown」提到 `left == right` **之前**；短路降级为数值分支的加速 |
| self 侧新子检查 | `compiler/main_ll.miko` 的 `check_types`（`:2118`）下 | 新增运算符适用性检查，形态照 `tc_check_calls`/`tc_check_members`（`:2298-2310`） |
| `static15` 第 16 条 | `tools/static15.ps1:12-38` | 新增 `16_operator_not_applicable` |

**不动**：`operator==`（它对结构体做的是正确的结构比较）、`canImplicitlyConvert` 里的 `Bool → I32`（`:270`，Lead 裁定保留）。

### 3.2 判据表

| # | 判据 | 怎么跑 | 期望 | 今天 |
|---|---|---|---|---|
| **A1** | 结构体算术被拒且带位置 | `CPP --run <Point + Point>` | 报 `operator '+' cannot be applied to 'Point' and 'Point'`，带 `文件:行:列` + 插入符 | **红**：`value is not integer-compatible`，**无位置无插入符** |
| **A2** | **枚举算术被拒**（本轮最重要发现之一） | `CPP --run <Color + Color>` | 同上形态，**带位置+插入符**（Lead 明确要求） | **红**：`exit 0`，打印 `1`，**静默** |
| **A3** | 字符串乘法被拒 | `CPP --run <"a" * "b">` | 带位置 | **红**：无位置 |
| **A4** | vec 算术被拒 | `CPP --run <vec<i64> + vec<i64>>` | 带位置 | **红**：无位置 |
| **A5** | 数组算术被拒 | `CPP --run <[i64;2] - [i64;2]>` | 带位置 | **红**：无位置 |
| **A6** | 拒绝来自编译器，不是 LLVM | `CPP <src> --compile --emit-ir -o o.ll` | `exit≠0` 且 **不写 `o.ll`** | **红**：靠 LLVM 校验失败 |
| **A7** | **`true + true` 仍是 `2`（Lead 裁定保留）** | `CPP --run <print(true + true)>` | 打印 `2` | **绿** —— **必须保持绿** |
| **A8** | **`Color + Color` 报错 且 `true + true` 得 2** —— 两条**同时**成立 | A2 + A7 一起跑 | A2 红转绿、A7 保持绿 | **这条是"机制而非碰巧"的证明**（Lead §4-② 要求） |
| **A9** | 结构体相等仍合法 | `Point{x:1} == Point{x:1}` | 输出 `true` | **绿**（守住它） |
| **A10** | self 侧也拒绝（三引擎一致） | `SELF --emit-ir <Point + Point>` | 拒绝，带位置 | **红** |
| **A11** | `static15` 16/16 | `ENV tools/static15.ps1` | 16 条全过 | **红**（今天 15/15，第 16 条不存在） |
| **A12** | 自举三代定点（新值）三代一致 | `bootstrap -Generations 3` | `gen1 == gen2`，20/20 每代 | 需实现后跑 |
| **A13** | difftest 不退化 | `difftest` | 基线不下降 | 需实现后跑 |

### 3.3 已实测的"不退化"三条（写进提交说明）

1. **比较不受影响**：`Sema.cpp:411` 是 `result.isUnknown() && left != right`；`Point == Point` 改后 commonType 返回 unknown，但 `left != right` 为 false → 不报错。
2. **赋值不受影响**：可赋值性走 `canImplicitlyConvert`（`Type.cpp:241`），另一个函数，不动。6 个 `commonType` 调用点无一是可赋值性判断。
3. **代码库零依赖**：`compiler/*.miko` 零处 bool 算术、零处非数值同型算术；`tests/diff`、`examples` 同为零（命中全是 `tok == "-"` 这类字符串比较）。

### 3.4 已排除的风险

`--emit-ir` **确实跑 Sema**（`let x: i64 = "s";` 在 `--run` 与 `--compile --emit-ir` 两条路径上都 exit 1、同一条诊断、不写 IR）。所以收紧后 Sema 必然先开火，`NativeCompiler.cpp:1529` 的 `throw` 对这些用例不可达。

### 3.5 提交

* 两个文件：`src/sema/Type.cpp` + `compiler/main_ll.miko` + `tools/static15.ps1`（三处，同一提交 —— 分叉比缺陷更坏）
* **会移动定点**（动了 `main_ll.miko`）

---

## 4. T5 —— 四个缺陷

### 4.1 改什么

| # | 缺陷 | 位置 | 语义 |
|---|---|---|---|
| **D1** | f64 一元负号 | `compiler/codegen_ll.miko:2674-2678` | `-` 分支先问操作数是否浮点；浮点发 `fneg`（或 `fsub double -0.0, x`），整数才 `sub i64 0, x`；**返回类型必须是提升后的类型**，不硬编码 `"i64"`。形态照 `!` 分支（`:2680-2685`，它已经是对的） |
| **D2** | f64 字面量作用户函数实参 | `compiler/codegen_ll.miko:2657` | `call_args + coerced.ty + " " + …` 里的 `coerced.ty` 是 Miko 拼写（`f64`），必须**经过与 `define` 侧同一个映射**换成 `double` |
| **D5** | `alias.Type` 截断 | `tc_declared_type` | 遇 `别名.类型` 返回点号后那段作为类型名 |
| **D6** | 裸名调用不解析 | 拼接/闭包解析 | 记录为 T9 输入；**T5 不修**（与 C++ 语义差异，需契约裁决） |

### 4.2 判据表

| # | 判据 | 怎么跑 | 期望 | 今天 |
|---|---|---|---|---|
| **B1** | f64 一元负号产合法 IR 且值对 | `SELF --emit-ir <let y: f64 = -x;>` → `ircheck` → 链接运行 | `VALID` + 输出 `-1.5` | **红**：`INVALID`，`'%t1' defined with type 'double' but expected 'i64'` |
| **B2** | f64 字面量作用户函数实参 | `SELF --emit-ir <fn take(v: f64): i64 … take(1.5)>` | `VALID` | **红**：`expected type`（`call i64 @program__take(f64 1.5)`） |
| **B3** | 内建 f64 实参不退化 | `SELF --emit-ir tests/diff/17_floats.miko` | `VALID` | **绿**（守住它 —— 内建签名硬编码 `double`，本来就对） |
| **B4** | `examples/module_enums.miko` self 通过 | `SELF --emit-ir` + 链接运行 | 与 CPP 输出一致 | **红**：`unknown type 'lib'` |
| **B5** | `examples/module_struct_types.miko` self 通过 | 同上 | 一致 | **红**：`unknown type 'geom'` |
| **B6** | 台账两条 `ACCEPTED` 重判 | 修完 D1 后看 `module_private_error` / `module_alias_error` | 真实缺陷露出，Kind 变化，`STALE-LEDGER` 逻辑重对 | 需实现后做 |
| **B7** | 自举三代定点（新值）一致 | `bootstrap -Generations 3` | `gen1 == gen2` | 需实现后跑 |
| **B8** | **`ircheck` 接门禁能红** | 手工回退 D1 | 门禁判红 | 需工具链接门后做（Lead 已派） |

### 4.3 已实测的触发边界（写进提交说明，防过修）

* **D2 只影响用户定义函数的 f64 参数**。`17_floats.miko` 传 `sqrt_f64(16.0)` / `floor_f64(2.7)` 等**内建**函数全部合法，因为内建签名硬编码为 `double`。定义侧也正确（`define i64 @program__take(double %v)`），**只有调用侧的实参类型分词错了**。
* **D1 的 `!` 分支已经是对的**（`coerce_value(…, "i1")` + `xor i1`），所以修法有现成形态可照，不要新发明。

---

## 5. 三方的共同风险：`compiler/main_ll.miko`

三个任务都动这个文件：

| 任务 | 只碰 |
|---|---|
| T19 | `imp_*`、`imp_stdlib_root`、`compile_file`、`compile_self_to` |
| T4c | `check_*`、`tc_*`、`check_static_rules` |
| T5-D5 | `tc_declared_type` ← **与 T4c 同一个 `tc_*` 前缀族** |

**T4c 与 T5-D5 的写域重叠**。若并行，必须串行合并，或由同一席位连做。T5-D1/D2 在 `codegen_ll.miko`，安全。

每次移动定点后**都要重新记台账**。三次改动 = 三次定点移动 = 三个台账条目。

---

## 6. 本轮未做（如实标注）

* 未跑任何门禁：`difftest` / `stdlib-diff` / `bootstrap` / `ctest`
* 未重建任何二进制（`dist/miko.exe` 仍是 2026-11-29 15:55 的产物）
* 未新增/修改任何用例文件（会让 bootstrap 的 `16 excluded / 4 skipped / 28 checked` 计数变化，污染工具链正在跑的一致性实验）
* 未改任何源码

**所有"今天红不红"的读数都是对单个源文件的定点观察**：一次调用、一个退出码、一份 IR、一次 `ircheck`。**不是门禁读数**，因此不能直接当作"修完之后门禁会绿"的承诺。

---

# 7. T19 执行顺序（Lead 第 6 轮要求：每步之后立刻跑哪条判据）

## 7.1 依赖链（已实测，严格线性）

```
compile_file:2938  ──→  imp_gather:2893  ──→  imp_resolve:2449  ─┬─→ imp_stdlib_root:2434
                          (唯一调用点)        (唯一调用点)         └─→ imp_dotted_to_path:2415
```

每个函数**只有一个调用点**：

| 函数 | 唯一调用点 | 备注 |
|---|---|---|
| `imp_gather` | `:2938` | 无递归 |
| `imp_resolve` | `:2906` | |
| `imp_stdlib_root` | `:2450` | 只被 `imp_resolve` 用 |
| `imp_dotted_to_path` | `:2450, :2458, :2462` | 全在 `imp_resolve` 内 |
| `file_exists` | `:2435`（`imp_stdlib_root`）、`:2451/2459/2463`（`imp_resolve`）、`:2907`（`imp_gather`） | 存在性判断分散在三层 |

**这条链是严格线性的**，所以可以**自底向上**逐步改、逐步验。每一步都有一条只依赖该步的判据，红了就知道是哪一步。

## 7.2 六步执行序

### 第 0 步（改动前，必须先跑）：留档今天的红

| 动作 | 判据 | 期望（今天） |
|---|---|---|
| 跑 R9 | 在仓库根与 `out/t19/trans/` **两个 cwd** 跑同一份 `import core.math as m;` 源码 | 根：`success` + 正确 IR；子目录：`success` + exit 0 + `INVALID` |
| 跑 R0-a..e | `out/t19/sub/main.miko` | 五条全红 |

**留档之后再动手。** 理由：T3 的教训 —— 改完才发现仪器本身有问题。这一步的输出是后面每一步的对照基线。

### 第 1 步：失败通道 —— `imp_gather` 签名 + `compile_file` 检查点

> **Lead 第 8 轮 §4 裁定：先修"能不能说出来"，再修"说什么"。**
> 如果先改触发条件而通道还没建立，你会得到「少了模块但还是 `success`」，**分不清是修法无效还是通道没接上**。

**改（只这两处；不碰引号、不碰 cwd、不碰 `imp_resolve`）**：

1. `imp_gather:2893` 签名 `: string` → `: ImpResult`，加 `base_dir` 参数。在它**现有的** `file_exists` 判断（`:2907`）为假的 `else` 分支里置 `failed = true`，并记录 `missing`（源码原样）与 `path`（尝试过的路径）。
2. `compile_file:2938` 之后、`:2939`（`generate_ir`）之前插入检查：失败则报错 + `print("failed")` + `return 1`。**必须在生成 IR 之前返回。**

**关键：这一步不改 `imp_resolve`。** 它现在的 `return direct` + `file_exists` 二次判断（`:2907`）**足以驱动通道** —— `imp_gather` 只需在 `file_exists` 为假时置 `failed`。把「猜路径」清理掉是第 4 步的事，**不是通道的前提**。

**依赖**：无。

**改完立刻跑**：

| 判据 | 期望 | 说明 |
|---|---|---|
| **R0-a** | 不含 `success` | **转绿** |
| **R0-b** | exit ≠ 0 | **转绿** |
| **R0-c** | 不写 `.ll` | **转绿** |
| **R0-d** | 无嵌套引号 | **仍红** —— 引号剥离在第 2 步 |
| **R0-e** | 写了 IR 就必须 `VALID` | 以 `.ll` 不存在满足 |
| **R2** | 目标不存在 → 响亮失败 | **转绿** |
| **R1** | 合法相对路径能工作 | **仍红** —— 触发条件在第 2 步 |
| **R3** | `a.b.miko` 按路径 | **仍红** —— 第 2 步 |
| **R9** | 两个 cwd 结果相同 | **仍红，但变响**：子目录下现在是 `failed` + `exit 1`，不再是 `success` |
| R4 / R5（守卫） | 仍绿 | 若变红，说明通道误伤了正常解析 |

> **`R0-d` 与 `R1`/`R3` 在第 1 步后仍红是正确状态，不是修法失败。** 这一步的产出只有一件事：**失败能说出来了。**

> **若第 1 步后 `R0-a/b/c` 没转绿** → 最可能是 Lead 警告的那种半吊子修法：检查了返回值、打印了错误、然后照旧往下走。**`R0-c` 专抓这个。**

> **若你在第 1 步就看到 `R0` 转绿而以为是通道本来就在 —— 那是诊断错了的信号**（Lead 第 7 轮 §5：停下来重新判断，不是好消息）。

### 第 2 步：引号分支（触发条件 1）—— `imp_gather:2901-2913`

**改**：`raw` 首尾都是 `"` → 字面路径（剥引号 + 相对 `base_dir` 解析）；否则走现有 dotted 路径。

**依赖**：第 1 步（`ImpResult.missing` 需能存原样文本供诊断）。

**改完立刻跑**：

| 判据 | 期望 |
|---|---|
| **R1** | **转绿**：合法相对路径编译并**运行**，输出 `42`（防假绿） |
| **R3** | **转绿**：`import "a.b.miko"` 按路径解析，**不**把 `.` 转 `/` |
| **R0-d** | **转绿**：错误文本无嵌套引号 |
| R0-a/b/c/e | 保持绿 |
| R9 | 仍红（第 3 步） |
| R4 / R5 | 仍绿 |

> **`R3` 是引号分支最容易写错的地方**：`imp_dotted_to_path` 会把每个 `.` 换成 `/`，带引号的路径**绝不能进这个函数**。

### 第 3 步：`imp_stdlib_root`（`:2434-2439`）去 cwd 依赖（触发条件 2）

**改**：从「探 cwd 下的 `stdlib/core/math.miko`」改成「从导入文件路径向上找 `stdlib`」，对齐 `src/main.cpp:475-501` 的 `findStdlibRoot`。需要 `base_dir` 参数（第 1 步已引入）。

**依赖**：第 1 步（`base_dir` 参数已就位）。

#### 仓库内已有完整先例，照着做即可

`src/main.cpp:475-501` 的 `findStdlibRoot` 就是这件事的正确形状，而且它的注释**恰好写明了为什么不能沿用 self 现在的做法**：

```cpp
std::filesystem::path findStdlibRoot(const std::filesystem::path& start) {
    std::filesystem::path cursor = start;
    if (!std::filesystem::is_directory(cursor)) cursor = cursor.parent_path();
    while (!cursor.empty()) {
        const std::filesystem::path candidate = cursor / "stdlib";
        if (is_directory(candidate) && looksLikeStdlibRoot(candidate)) return candidate;
        const std::filesystem::path parent = cursor.parent_path();
        if (parent == cursor) break;
        cursor = parent;
    }
    // No fallback to current_path() / "stdlib". That guess returns a path that usually
    // does not exist, so the failure surfaced much later as "cannot open <some deep file>"
    // and named a symptom three steps away from the cause. Whoever hit it had to reason
    // backwards from an unrelated path to learn that no stdlib had been found.
    throw std::runtime_error(
        "stdlib not found: miko needs a directory containing core/collections.miko and "
        "core/string.miko (searched upward from " + start.string() + ")");
}
```

**那段注释描述的就是 T19 的病**：一个猜出来的路径让失败推迟发生，并且报出一个离原因三步远的症状。C++ 侧已经吃过这个教训并把结论写进代码，self 侧还没。**这是同一个项目里同一个错误的第二次发生。**

三个可直接照搬的要点：

1. **从 `start` 向上逐级试 `cursor / "stdlib"`**，到根为止（`parent == cursor` 时停）
2. **不兜底到 cwd** —— self 现在正是靠 `return "../stdlib"` 兜底，而这个 `"../stdlib"` 与 cwd 绑定
3. **找不到时抛错并说明"从哪开始搜的"** —— 对应 T19 错误文本的第二行 `miko: looked for <path>`

#### 哨兵强度：**照搬 C++，不是可选提升**（Lead 第 7 轮 §1 裁定）

C++ 用内容哨兵（`core/collections.miko` **且** `core/string.miko` 都必须是 `is_regular_file`，`src/main.cpp:461-473`），不是目录名。**self 必须照搬**，三条理由：

1. **这是 T18 的 self 版本，今天还开着**：self 现在只探 `core/math.miko` **一个**文件，比 C++ 的「任一哨兵」还弱 —— 用户放一个 `stdlib/core/math.miko` 就能让 self 把那个目录当 stdlib 根。（T18 的教训：decoy 会天然满足一个宽哨兵。）
2. **两个引擎对「什么是 stdlib 根」必须同一个定义**，否则同一份源码在两个引擎上可编译性不同。
3. 成本只是一次比较。**能在代码里修掉的，不要留成「已知弱点」。**

**改完立刻跑**：

| 判据 | 期望 |
|---|---|
| **R9** | **转绿**：两个不同 cwd 下结果完全相同 |
| R4 / R5（守卫） | 仍绿 |
| 哨兵反例 | 一个只含 `core/math.miko`（缺 `collections.miko` 或 `string.miko`）的目录**不被当作 stdlib 根** |

> **这一步只让「合法的能编过」。** 第 1 步已让失败变响 —— 所以此刻 `R9` 的正确转绿路径是「子目录下也解析成功」，不是「子目录下报错」。若第 3 步后 `R9` 仍红，检查 `base_dir` 是否真的传成了导入文件所在目录。

### 第 4 步：`imp_resolve`（`:2449-2468`）清理「猜路径」

**改**：不再 `return direct`（猜一个路径后让调用方用 `file_exists` 二次判断）；改为「**返回即代表找到**」（附录 A.3 方案 A）。

**依赖**：第 1、3 步。

**为什么它是第 4 步而不是前提**：第 1 步的通道靠 `imp_gather` 现有的 `file_exists`（`:2907`）就能工作。清理「猜路径」是**诊断质量**的改进 —— 它让错误文本里的 `looked for` 是真实尝试路径，而不是一个猜出来的字符串。**它不影响任何一条 R0/R1/R3/R9 的红绿。**

**改完立刻跑**：

| 判据 | 期望 |
|---|---|
| R0-a..e | 全部保持绿 |
| R1 / R2 / R3 / R9 | 全部保持绿 |
| R4 / R5（守卫） | 仍绿 |
| 错误文本 | `miko: looked for <真实尝试路径>`，不是猜的 |

> **这一步没有任何判据从红转绿。** 若它让某条判据变红，说明改动破坏了正常解析 —— 回退。

### 第 5 步：`compile_self_to`（`:2958-2971`）防御性收尾

**改**：返回 `i32`，`success` 只在无失败时打印。

**依赖**：无（独立）。

**改完立刻跑**：

| 判据 | 期望 |
|---|---|
| `SELF --self out/x` | 仍 `success`、仍产出 `.ll` |
| 全部 T19 判据 | 全绿 |
| **不动点验证** | 见第 6 步 |

**没有红判据**（附录 A.6）。若这一步让任何既有判据变红，说明改错了 —— 它应当是纯增量。

### 第 6 步：收敛与门禁（Lead 第 6、7 轮强制要求）

**在同一提交树上**跑：

| 顺序 | 命令 | 期望 |
|---|---|---|
| 1 | `rebuild-stage0 -Check` | **先贴 verdict**（纪律第 9 条） |
| 2 | `bootstrap -Generations 3` | **`gen1 == gen2 == gen3`**（严格版，见下） |
| 3 | `difftest` | 基线不下降 |
| 4 | `stdlib-diff` | 基线不下降 |
| 5 | `ctest -L p0-stdlib` | 绿 |

#### 收敛判据：**严格版 `gen1 == gen2 == gen3`**（Lead 第 7 轮 §1 裁定）

先把两件事分开，它们严重性差一个量级：

| 现象 | 含义 | 结论 |
|---|---|---|
| **定点哈希变化** | 与上一个提交相比 `convergedHash` 不同 | **正常且必然** —— 源码变了，产物当然变。**不是发现，不需要解释** |
| **不收敛** | 本次运行内 `gen1 != gen2` 或 `gen2 != gen3` | **停下，先解释** |

**为什么 T19 要求 `gen1 == gen2 == gen3`：**

`gen1` 与 `gen2` 编译的是**同一份新源码**，差别只在编译器。而 T19 **没有改 `codegen_ll.miko`** —— 改的是 `imp_*` 与 `compile_file` 的签名和返回值。所以「如何把这段源码翻译成 IR」的能力没变，新旧编译器对同一份源码应当产出相同 IR。

**三种结果的处理：**

* `gen1 == gen2 == gen3` → **通过**。定点哈希会变（必然），记录新值即可。
* `gen1 != gen2` 但 `gen2 == gen3` → **不是通过，是要解释的发现**。停下来找 Lead，看 IR 差异具体在哪。**允许的解释**两种：新签名导致 `main_ll` 自身函数 IR 变化；旧编译器不认新签名的某条路径。**不允许的解释**：「反正 gen2==gen3，看起来收敛了」。
* `gen2 != gen3` → **不收敛**，严重一个量级，立即停。

**为什么不能为了这一次方便放宽成 `gen2==gen3`**：一旦成为规则，下一个改 `codegen_ll.miko` 的人也会用它 —— 而那时 `gen1!=gen2` 恰恰是最有价值的信号（说明新编译器与旧编译器的代码生成不同，定点还没稳定）。**一个为了方便而放宽的判据，会被后来者继承。**

#### 定点哈希必变的证据（已实测，写进提交说明）

`--self` 把 `main_ll.miko` **自己**编了进去：

```
combine_modules():95-110  →  module_list():61 含 "main_ll"
                          →  read_file("compiler/main_ll.miko")
                          →  generate_ir(整个编译器源码)

dist/miko.exe --self  →  67573 行 IR，337 个 define
```

其中 T19 的爆炸半径 = **32 个 define**：

```
define ptr @main_ll__module_list()                    define ptr @main_ll__imp_stdlib_root()
define ptr @main_ll__combine_modules()                define ptr @main_ll__imp_resolve(ptr)
define ptr @main_ll__imp_dotted_to_path(ptr, ptr)     define ptr @main_ll__imp_gather(ptr, ptr)
define i64 @main_ll__compile_file(ptr, ptr, i1)       define void @main_ll__compile_self_to(ptr)
```

**所以「改 `main_ll.miko` ⇒ `convergedHash` 变」是恒等式**，不是需要解释的发现。**需要解释的只有 `gen1 != gen2`。**

## 7.3 每步的"红了就是哪一步"对照表

| 红的判据 | 最可能的步骤 |
|---|---|
| **R0-a/b/c 仍红** | 第 1 步的检查点放晚了（在 `:2939` 之后），或 `failed` 从未被置 true，或**半吊子修法**：报错后照旧往下走 |
| **R0-d 仍红** | 第 2 步没剥引号，或 `ImpResult.missing` 存的不是源码原样 |
| **R1 仍红** | 第 2 步引号剥离写错（例如只剥了一边），或 `base_dir` 不是导入文件所在目录 |
| **R3 红**（`a.b.miko` 被转 `/`） | 第 2 步把带引号的路径错送进了 `imp_dotted_to_path` |
| **R9 仍红** | 第 3 步没改到 `imp_stdlib_root`，或哨兵太宽把非 stdlib 目录认成了根 |
| **R4/R5 变红** | 第 1 或第 3 步误伤了正常 dotted 解析路径 |
| **R2 变红** | 第 1 步的 `failed` 判定条件写反，或第 4 步把「找到」的语义改坏了 |
| **门禁基线下降** | 通道误伤了某条正常编译路径 —— 回退第 1 步重看 |
| **不收敛**（`gen1 != gen2` 或 `gen2 != gen3`） | **停下解释**，见第 6 步 |

## 7.4 提交形态

* **一个提交**，含第 1–5 步的全部改动。**第 1、2 步可以分两个提交**（第 1 步后编译通过，是干净的中间态）—— 推荐分开，这样"通道"与"触发条件"在历史上可分辨
* **第 1 步与 `compile_file` 同改**，因为改签名会立刻要求调用点更新
* 只动 `compiler/main_ll.miko`
* 提交信息须写明：
  * **R9 是本次的一等判据**（Lead 第 7 轮 §2 裁定）
  * `module_list():61` 的硬编码**未修**（T19b/T9）
  * `compile_self_to` 的收尾**无红判据**（R10 如实标注）
  * 引用 `src/main.cpp:495-498` 那段注释作为「失败必须立刻响亮」的出处
* 提交后在**同一树**上跑第 6 步；**定点哈希变化与门禁读数单独报告**（台账若需更新，**单独提交** —— T3 的做法）
