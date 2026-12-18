# 全局待办任务队列（Lead 维护）

> 本文件是项目唯一的任务排序来源。Lead 每完成一轮验收与发布后重写本文件。
>
> **排序原则**：编译器核心基础能力 > C/C++ 组件迁移 > 自举流水线 > 自举闭环验证 > 工具链/标准库/稳定性/文档。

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
| **T117c** | `Interpreter::evalExpr` 递归 | frontend | 1000 通过 / 2000 崩溃。**单独任务，不与 T117b 合并** | 待 |
| **T117d** | **一元 `!` 脊柱递归（四层：sema `Sema.cpp:590` + codegen `NativeCompiler.cpp:1677 emitUnary` + interpreiler）**：`!`×80 已崩，天花板 ~60/100 | toolchain | **本轮**：frontend 报告的「sema 四脊柱已修」未落地（无 commit 含 inferUnaryResult，206cff1 只修了 binary） | 进行中 |
| **T117e** | sync index 脊柱递归（sema/codegen）—— 78 过 / 79 崩，500 三模式全崩 | toolchain | 从 T117d 量出，**登记未修** | 待 |
| **T117f** | sync field 脊柱递归（sema/codegen） | toolchain | 同上 | 待 |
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
| **T121** | `Parser::parseTypeName` 递归：**参数位置 bisect 到 3371 过 / 3372 崩**（`--debug-ast`）。队列原记的「254」是**字面量**上限——生成器必须写出 N 深字面量满足 N 深类型，于是测到的是字面量（`a: 7` 变体 N=1200 通过，已分离） | toolchain | **进行中**：扁平化 type-name 递归（后缀栈 + cursor 动作保持源序），3371 → ≥4000，IR 逐字节不变 | 进行中 |
| **T122** | **parser 的真实栈底是 214（`binary_right`）**：九形状×四模式实测，`paren` 259 / `literal` 254 / `binary_right` 214 / `call` ast 356 但 `--compile` 75 / `block` 776 / `typdecl` 类型侧 ≥1300 | frontend | `parsePrimary`→`parseArrayElements`、`parsePrimary "("`、`parseArguments`、`parseBlock`、`parseBinaryExpression` 右操作数。**扁平化会改变 AST 构造顺序，`IR 逐字节相同` 判据在这里难得多**——所以不并入 T121 | 待 |

### 第二优先级 —— 把 C/C++ 组件迁移为 Miko

| # | 任务 | 团队 | 说明 | 状态 |
|---|---|---|---|---|
| **T96** | slab 分配器 + 空闲链 + 地址索引 | runtime | **需位运算**（T104） | 阻塞 |
| **T97** | GC 标记清扫 + 保守栈扫描 | runtime | **约 130 行留平台 shim** | 阻塞 |
| **T104** | **位运算符 `& \| ^ << >>`** | frontend | **完全不存在**。slab 位图与地址索引的前提。需先有 T100 | 待 |
| **T105** | **顶层 `let`（全局变量）+ 运行时扫描全局区** | frontend+runtime | **完全不存在**。收集器根集的前提 | T104 之后 |
| **T98** | `src/**/*.cpp` 归档判定 | toolchain | release 已不依赖；但需先回答「删掉独立实现之后，谁给第二个意见」 | 待 |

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

