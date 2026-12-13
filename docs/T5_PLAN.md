# T5 方案：自举后端的 IR 正确性

> 本文只出判断，不含实现。
> 快照标注见 §8 —— 这份文档描述的是哪个树，必须先回答。

## 0. 一句话结论

自举后端**能**生成代码，但**不是在所有路径上都正确**。四个已实测的缺陷分两类：

* **产出坏 IR，但对用户报 success**：f64 一元负号（`sub i64 0, <double>`）、f64 字面量作**用户函数**实参（`call double @f(f64 1.5)`）。两者都 exit 0，靠 clang 校验才暴露。
* **静默成功，没有任何一层报错**：缺失模块（stdout 打印 `success`、stderr 警告找不到模块、**exit 0**、并写出一份完全合法的 IR）；`Color + Color` 枚举算术（见 T4c）。

比缺陷本身更重要的是**量具的边界**：`tests/stdlib` 的 self 列只验「能编出 IR」，不链接不运行；只有 `tests/diff` 的 `Run-Self` 真的执行产物。所以 `tests/stdlib` 上 self 全绿**不代表** self 跑对了 —— 本轮所有缺陷都是绕过 stdlib 那道口子、直接用 `difftest` 的判据（链接 + 运行 + 比对 stdout）才看见的。

## 1. 逐条回答派发信四问

### 1.1 问一：被排除 self 的用例，哪些是历史原因、哪些真会失败

先把口径钉住：`difftest` 的用例集合 = `tests/diff/*.miko` + `examples/*_error.miko`（`tools/difftest.ps1:588-595`），当前共 **61** 条（50 + 11）。一条用例排除 self 的唯一方式是 `.expected` 里写 `[backends=...]` 且不含 `self-llvm`。

全库只有 **4** 条这样写：

| 用例 | 声明 | 用到 self 不支持的东西 | 判定 |
|---|---|---|---|
| `42_gc_stat_interp_refusal` | `[backends=interp]` | 语义上只有 interp 会**拒绝** `gc_stat`；两个编译后端会返回数字 | **真会失败**（不是历史原因）：这条断言的就是「拒绝」本身，cpp/self 拒不了 |
| `43_vec_string_across_gc` | `[backends=cpp-llvm,interp]` | `vec<string>` | **真会失败**：self 全拒 `vec<T>`（P0-STD-003） |
| `46_vec_struct_interp_runs_it` | `[backends=interp]` | `vec<struct>` | **真会失败**：self 拒 vec；cpp 也拒（T16 的 GC 安全拒绝），只有 interp 能跑 |
| `47_stringmap_across_gc` | `[backends=interp,cpp-llvm]` | `stringmap`（内含 vec）+ import | **真会失败**：self 拒 vec |

**结论：零条属于「只是历史原因没声明」。** 四条都有原则，而且每条都在 `.expected` 的同名 `.miko` 文件里写清了理由（43 的注释直接点名 `codegen_ll.miko:2160` 与 P0-STD-003）。

**这条结论本身是好消息，也是最容易误判的地方**：一个被排除的后端如果是「因为没试过」，那排除就是豁免；这里四条都是「试过并且知道为什么不行」，排除是可证伪的声明。这正是 T3 引入 `UNEXPECTED-PASS` 第四态要保护的语义 —— 若哪天 self 补上了 vec，这四条会变成 `UNEXPECTED-PASS` 并判红，声明不会活过它的理由。

**但要提醒一件事**：`.reject` 用例（16 条）是另一套判据 —— 只要求「前端拒绝」且 stderr 带位置，**不比 stdout**。所以 self 在这 16 条上「通过」的含义很弱。若 self 的某条静态检查比 C++ 前端**更宽**（漏拒就红，这没问题）或**更严**（把 C++ 会接受的东西拒了，也会红，但那是 self 的 bug 表现为 self 的通过），读数需要分开看。见 §1.5。

### 1.2 问二：两份 IR 的语义差异

取材：`tests/diff` 里三个代表性用例，同一份源码分别走 `miko.exe --compile --emit-ir -o <file>`（C++ 后端）与 `dist/miko.exe --emit-ir <src> <prefix>`（自举后端），逐项对比语义要素。

| 用例 | 类型 | cpp IR 行数 | self IR 行数 |
|---|---|---|---|
| `02_arith` | 标量 | 153 | 139 |
| `08_strings` | 字符串 | 126 | 97 |
| `12_structs` | 结构体 | 144 | 108 |

两份 IR **都不非法**，也都能产出与被测用例一致的 stdout（difftest 43 通过即为证）。差异是**结构性**的，下面五条按「语义影响」从大到小排：

| # | 差异 | 证据 | 语义影响 |
|---|---|---|---|
| 1 | **输出路径不同**：cpp 走 `printf`，self 走 `miko_print_i64` / `miko_print_str` / `miko_print_char` | `02_arith`：cpp calls `printf`，self calls `miko_print_i64`/`miko_print_str`/`miko_print_char` | **有**。两条格式化实现未必逐值一致（尤其 f64 的位数、负数、极值）。今天 43 条用例没抓到分叉，但这不等于不会分叉 —— 它是「两个实现碰巧同意」，不是「只有一个实现」 |
| 2 | **运行时致命错误路径不同**：cpp 调 `miko_runtime_error`，self 调 `miko_runtime_fail` | 三个用例的 declare 表 | **有**。越界/空指针这类错误的**消息文本**由不同函数产生，若两函数文案不同，`ErrorInfoMatch` 之外仍会分叉 |
| 3 | **符号名不同**：cpp `sum`，self `program__sum`；`main` 两边都叫 `main` | `12_structs`：cpp defines `sum,main`；self defines `program__sum,main` | **有（跨模块拼接相关）**。self 对顶层函数做模块前缀修饰，`main` 豁免。这是 README:692 描述的机制，本身是设计；但它意味着**任何按符号名对账的手段（`symbols=`/`absent=`）两边口径不同** |
| 4 | **调试信息**：cpp 0 个 `!dbg`，self 13-34 个 | `02_arith` cpp=0 self=34 | **无（对程序行为）**，但**有（对工具链）**。self 无条件发 DWARF，cpp 在这条命令下不发 |
| 5 | **运行时符号面不同**：cpp declare `malloc/realloc/memcpy/printf/fopen/strtoll/strtod/miko_gc_alloc_object/miko_gc_scan_vec`；self declare `sqrt/floor/ceil/round/miko_seed_i64/miko_rand_i64` 等 | 三个用例的 declare 表 | **无**，只要 `runtime/miko_runtime.c` 两者都提供。但 self **不 declare `miko_gc_alloc_object` / `miko_gc_scan_vec`** —— 意味着 self 生成的代码不直接向 GC 申请对象，分配全部藏在 `miko_str_concat` 之类的 runtime 函数内部。这解释了 §1.4 为什么 self 的 vec 边界不只是「没实现」，而是**没有接 GC 的路** |

**这五条里 1、2 是真正的风险**：它们意味着「两个引擎对同一程序给出相同 stdout」是**两条独立实现的一致性**，而不是同一实现的两次调用。43 条用例覆盖到的部分今天一致；覆盖不到的部分没有任何保证。

而本轮的四个缺陷全部落在「覆盖不到的部分」，这正好回答了 §1.6 的核心问题。

### 1.3 问三：`vec<T>` 拒绝的现状性质

派发信的前提是「T16 之后 C++ 后端已支持 `vec<struct>` / `vec<[string;N]>`，44/45 转绿，self 仍全拒」。**这条前提已经过期**，实测与代码都推翻了它：

`44` / `45` 是 **`.reject`** 用例（两个 `.reject` 文件都在），声明 `[backends=cpp-llvm,self-llvm]` —— 它们断言的是 **cpp 和 self 都拒绝**。实测 cpp 确实拒绝：

```
error: vec<Item> is not GC-safe yet: an element that holds managed pointers needs a
per-type scan callback, and only string elements and pointer-free elements are wired
up so far. Use a pointer-free element type, or keep the values outside the vec.
```

`docs/STDLIB_API.md` 的矩阵也已更新为 `vec<struct>` 在 cpp 上是 **✗**，并标注「**T16 新增的 cpp 拒绝**；T16b 第一优先项」。

所以今天有**两个不同性质的 vec 边界**，不能合并叙述：

| 边界 | 引擎 | 性质 | 该不该补 |
|---|---|---|---|
| 全部 `vec<T>` 不支持 | **self** | **刻意的能力边界**（P0-STD-003 路线 c：等泛型 `ROADMAP #12` 再统一做） | **不补**。已在 `docs/STDLIB_API.md` 声明，由 `tests/stdlib/vec.expected` 的 `backends=interp,cpp-llvm` + `UNEXPECTED-PASS` 保护 |
| `vec<T>` 中 T 含托管指针不支持 | **cpp** | **T16 引入的回归**，有 owner（T16b），有明确理由（元素需要 per-type scan callback） | **要补**，但不属于 T5 |

**对 T5 的结论：self 的 vec 边界已经是「诚实的能力声明」，不需要再做任何事。** 需要做的是 cpp 那条回归（T16b），那是 runtime 席位。T5 不该碰 vec。

若将来要给 self 补 vec，前提是「self 生成的代码能向 GC 申请/描述对象」—— 而 §1.2 第 5 条显示 self 目前连 `miko_gc_alloc_object` 都不 declare。所以补齐 vec **不是补一套容器 runtime，先得补 GC 接线**。这个依赖必须在有人动手前写下来。

### 1.4 问四：最小可行增量

**今天 self 侧唯一能「值校验」的通道是 `difftest` 的 `Run-Self`**（`tools/difftest.ps1:398-431`）：它链接并**真的执行**产物、比对 stdout。`tests/stdlib` 的 self 列只验「编出 IR、exit 0」（这条由工具链在 `540c5ef` 里写进了 `BUILD.md` / `docs/MATURITY.md`，措辞是 self 那一列不链接不运行）。

所以最小增量按「花多少力气换多少保证」排：

| 级 | 做法 | 换到什么 | 成本 |
|---|---|---|---|
| **L0（已在）** | `difftest` 里声明 self 的用例真的链接并运行 | self 的**运行期**行为被值校验 | 0 |
| **L1（最小新增）** | 把「self 能编译但从未运行」的用例**逐个转成 difftest 用例**，而不是加到 `tests/stdlib` | 每转一条，就多一条 self 的值断言。`48`/`49` 已经是这么做的，且注释写明了「为什么这条在 tests/diff 而不是 tests/stdlib」 | 低。这是**当前唯一被证明有效的通道** |
| **L2（补关键缺口）** | 对 §1.2 的五条差异各补一条**只在 self 上会红**的用例：富打印（f64 极值/负数/位数）、运行时错误文案、`program__` 前缀下的多函数调用 | 把「两个实现碰巧同意」变成「两个实现被同一组断言钉住」 | 中。每条约 20 行 |
| **L3（量具升级）** | 在 difftest 里加一个可选判据：对声明了 self 的用例，额外要求「self 写出的 IR 通过 clang 校验」 | 把「产出坏 IR 但 exit 0」这一类缺陷挡在门禁上。**这是本轮四个缺陷里三个的直接防线** | 低 —— `tools/ircheck.ps1` 已存在，本轮实测就在用 |

**L3 是性价比最高的一条，建议优先**。理由：`f64 一元负号`、`f64 字面量实参` 两个缺陷都是「编译成功 + 写出坏 IR」，而今天**没有任何门禁检查 IR 是否合法** —— 它们只在被链接时暴露出 clang 的报错，且 difftest 把 clang 的失败报成「差异」而不是「编译器产出了非法 IR」。这两件事的归因完全不同：前者是后端 bug，后者是两个后端不一致。

`tools/ircheck.ps1` 已经把这个断言做出来了（`VALID` / `INVALID` / `IR_INVALID`），本轮所有 `INVALID` 读数都来自它。把它接进门禁不需要新写判据。

## 2. 已实测的缺陷（带代码位置）

| # | 缺陷 | 位置 | 实测 | 严重度 |
|---|---|---|---|---|
| D1 | **f64 一元负号**：对 double 发 `sub i64 0, %t`，且把结果类型硬编码成 `i64` | `compiler/codegen_ll.miko:2674-2678`（`parse_unary` 的 `-` 分支）；根因在 `coerce_i64`（`:1741-1756`）对未知类型走 `:1755` 兜底原样返回 | self exit 0，IR `INVALID`：`'%t1' defined with type 'double' but expected 'i64'`。cpp 正确：`%0 = fneg double %x1` | **高**。台账里 `module_private_error` / `module_alias_error` 两条的 note 都指名它是**把 IR 弄坏的元凶**，也就是说这两条的诊断现在是错的 |
| D2 | **f64 字面量作用户函数实参**：调用点用 Miko 拼写 `f64` 当 LLVM 类型 | 调用发射处（`define` 侧正确映射成 `double`，`call` 侧没有） | `define i64 @program__take(double %v)` 正确，但 `%t2 = call i64 @program__take(f64 1.5)` → `expected type`。**内建函数不受影响**（`17_floats` 传 `sqrt_f64(16.0)` 等全部合法），因为内建签名硬编码为 `double` | **高**。触发条件已钉准：**只有用户定义函数的 f64 参数**会中招 |
| D3 | **缺失模块 = 静默成功** | `imp_resolve`（`:2449-2468`）找不到就返回 `direct`（一个不存在的路径），调用方据此继续 | `import does.not.exist;` → stdout `success`、stderr `miko: cannot find module 'does.not.exist'`、**exit 0**、**写出合法 IR**。cpp exit 1 | **最高**。`success` + exit 0 是「仪器说谎」的最硬形态：CI 会认为构建成功 |
| D4 | **字符串路径 import 从未被解析** | `--self` 模式硬编码模块列表 `module_list()`（`:61`：`"token\nast\nsymbols\ntype\nlexer\nparser\nsema\ncodegen_ll\nmain_ll\n"`）+ `read_file("compiler/" + name + ".miko")`（`:102`）；`--emit-ir` 模式走 `imp_resolve`，只查 stdlib / packages 三处 | `import "helper.miko" as h;` → `miko: cannot find module '"helper.miko"'`（**引号被当成名字的一部分**），exit 0 | **高**。两套解析器**都不处理字符串字面量路径**：`--self` 靠硬编码列表根本不需要解析，`--emit-ir` 把引号原样当 dotted name |
| D5 | **`alias.Type` 类型名被截断成别名** | `tc_declared_type` 按首个空格切分 | `let x: c.StringMap` → `unknown type 'c' for variable 'x'`；`fn pick(f: lib.Fruit)` → `unknown type 'lib'`；`examples/module_enums.miko`、`examples/module_struct_types.miko` 在 self 上全失败、cpp 全通过 | **高**。D4 与 D5 是**同一族**：都是「`--emit-ir` 模式下 import / 别名支持不全」。但根因**不同**：D4 是路径解析，D5 是类型名解析 |
| D6 | **裸名调用未导入符号不解析** | 拼接/闭包按 `alias.fn` 形态解析（`imp_word_in` 家族），未导入模块的裸函数名不进全局签名表 | `import core.math;` + `abs_i64(-5)` → `unknown function 'abs_i64'`；改成 `import core.math as m;` + `m.abs_i64(-5)` → exit 0、IR 合法 | **中**。今天 `tests/stdlib/*.miko` 全部用限定调用，所以是本项目内的既定写法；但它与 C++ 前端的 import 语义**不同**，属 T9 输入。**记录它的直接用途**：D3 修完后做回归时，正例必须用限定形态，否则会拿一条本来就红的用例守回归 |

**D3 与 D4 共享一个更深的病**：`imp_resolve` 解析失败时返回的是一个「猜测路径」而不是「失败」，调用方无法区分「找到了」与「没找到」。这与我在 T3 里发现的 fail-open 阀门是同一类问题（判不准时必须往安全方向倒，但这里的「安全方向」被实现成了「继续」而不是「拒绝」）。

## 3. 修法的形状（不含实现）

按依赖排序，**顺序不能乱**：

1. **D3 先修**。理由：它是唯一一个「错误状态被报成成功」的缺陷，而且 D4/D5 的所有失败表现在外面都套着它的外壳（exit 0）。不先修 D3，后面每修一条都要靠人眼从 stderr 里辨认是否真的成功。
   - 语义：`imp_resolve` 必须能区分「找到」与「没找到」。返回值要么带 found 标志，要么在没找到时**不返回路径**。调用方在没找到时必须 **exit 非 0**，并且 **stdout 不得打印 `success`**。
   - 判据：缺失模块 → exit ≠ 0、stdout 无 `success`、**不写出 IR**。今天三条全违反。

2. **D1 再修**。理由：它是台账两条 `ACCEPTED` 条目的「假诊断」源头，修完之后那两条才会变成真正的可见性缺陷，台账才有资格被重新判读。
   - 语义：`parse_unary` 的 `-` 分支必须先问「操作数是不是浮点」，浮点发 `fneg`（或等价的 `fsub double -0.0, x`），整数才发 `sub i64 0, x`；**返回类型必须是操作数提升后的类型**，不能硬编码 `"i64"`。`!` 分支（`:2680-2685`）已经是对的写法，照它的形状做。
   - 判据：`fn main() { let x: f64 = 1.5; let y: f64 = -x; print(y); }` → IR `VALID`、运行输出 `-1.5`。

3. **D2 再修**。依赖 D1？**不依赖**，但两者都在「f64 值经过调用边界」这条链上，同一轮做完便于一次验完。
   - 语义：调用点发射实参时，类型分词必须**经过与 `define` 侧同一个映射**（`f64` → `double`），不能直接用 Miko 层拼写。定义侧已经对了（`define double @program__give()`），说明映射函数存在，只是调用侧没调用它。
   - 判据：`fn take(v: f64): i64` 被 `take(1.5)` 调用 → IR `VALID`、运行输出正确。

4. **D4 然后修**。依赖 D3（需要 D3 的失败语义才能确定「找不到」该怎么表现）。
   - 语义：字符串字面量路径与 dotted 名称是两种不同的 import 形态，必须分开处理。字面量形态应当**按路径解析**（相对导入文件所在目录，与 C++ 前端的 `findStdlibRoot` 语义对齐），不能退化成 dotted name。
   - **这里有一个必须先定的契约问题**：C++ 前端是「从导入文件自身路径向上找 stdlib」，self 是「只查 cwd 下的 stdlib / packages」。两者语义不同。修 D4 会撞上这个差异 —— 这正是我在 T3 记录为 T9 输入的那件事。**T5 不该顺手统一它**，但必须确认修 D4 时选哪个语义，并且写下来。

5. **D5 最后修**。依赖 D4（同属 import 族，且 D5 的用例都带 import）。
   - 语义：`tc_declared_type` 遇到 `别名.类型` 形态时，返回**别名之后的部分**作为类型名，别名本身用作模块限定（若类型系统不支持限定名，至少要能与模块内声明的同名结构体对上 —— 而 `structs_` 用裸名作键，所以现阶段的正确行为是「取点号后那一段」）。
   - 判据：`examples/module_enums.miko`、`examples/module_struct_types.miko` 在 self 上 exit 0 且运行输出与 cpp 一致。**这两条是现成的判据，不需要新写用例** —— 它们今天就是红的。

## 4. 验收判据（必须能红）

| # | 判据 | 今天 | 修好后 |
|---|---|---|---|
| B1 | `import does.not.exist;` → exit ≠ 0 | **红**：exit 0 + stdout `success` + 写出 IR | exit ≠ 0，stdout 无 `success`，**无 IR 写出** |
| B2 | f64 一元负号：IR `VALID` 且运行输出 `-1.5` | **红**：`IR_INVALID` | `VALID` + 输出正确 |
| B3 | f64 字面量作用户函数实参：IR `VALID` | **红**：`expected type` | `VALID` |
| B4 | `examples/module_enums.miko` 在 self 上 exit 0 且输出与 cpp 一致 | **红**：`unknown type 'lib'` | 一致 |
| B5 | `examples/module_struct_types.miko` 同上 | **红**：`unknown type 'geom'` | 一致 |
| B6 | 字符串路径 import 能解析 | **红**：`cannot find module '"helper.miko"'` | 解析成功 |
| B7 | **不退化**：difftest 43+2+0 不变 | 绿 | 保持绿 |
| B8 | **不退化**：自举三代定点不变（`f976a815`） | 绿 | 保持绿 —— 注意 D1 改的是编译器**被自身编译**的代码，会移动定点，所以这条要求的是「新定点三代一致」，不是「等于旧值」 |
| B9 | **不退化**：`tests/stdlib` 10/10（现在是 9 条 + 计数口径 44） | 绿 | 保持绿 |
| B10 | **新增防线**：difftest 对声明了 self 的用例检查 IR 合法性，且能被 D1/D2 判红 | **红**（判据不存在） | 存在，且手工回退 D1 能让它红 |

B10 是「量具本身要被量」的判据 —— 一条新判据必须证明它能红，否则它只是又一个没人检查的断言。

## 5. 风险与波及面

| 风险 | 说明 | 缓解 |
|---|---|---|
| **D1 会移动定点** | `codegen_ll.miko` 是编译器自身源码，改它必然移动 `convergedHash`。台账要新增条目，旧的 `f976a815` 条目保留为历史 | 按 T3 的教训：**在提交后的树上**跑三代，用 `rebuild-stage0 -Check` 的 verdict 作为前提（纪律第 9 条） |
| **台账两条 `ACCEPTED` 会变形** | `module_private_error` / `module_alias_error` 的 note 说「失败时从 clang 的表面症状是 f64 缺陷」。修 D1 后真实缺陷露出，Kind 会从 `ACCEPTED` 变成别的，`STALE-LEDGER` 逻辑要重对 | 修 D1 的那一轮**同时**重判这两条，不能留到下一轮 |
| **D3 改动可能伤到正常 import** | 失败语义收紧后，若 `imp_resolve` 的「猜路径」逻辑被过紧地否定，正常的 stdlib / packages 解析可能误判为失败 | B7/B9 是防线；另需一条正例。**正例必须写成限定调用**：`import core.math as m;` + `m.abs_i64(-5)` → exit 0、无 stderr、写出 IR（已实测成立）。**注意**：裸调用 `import core.math;` + `abs_i64(-5)` 在 self 上**今天就是失败的**（`unknown function 'abs_i64'`），所以不得把它当成正例 —— 否则会拿一条本来就红的用例去守回归。stdlib 在 self 上必须限定调用（`tests/stdlib/*.miko` 全部如此写），这本身是 self 与 C++ 前端的一处 import 语义差异，记入 T9 输入 |
| **D4 会撞上 T9** | C++ 前端「从导入文件路径向上找 stdlib」、self「只查 cwd」。修 D4 必须选一个语义 | 建议**对齐 C++ 前端**（它是 reference），但这是契约变更，需 Lead 裁决。不要在 T5 里顺手改 C++ 侧 |
| **D5 依赖 `structs_` 裸名键** | 取「点号后那一段」的做法在**没有**模块限定类型时可行；将来若引入限定名，这条会变成歧义来源 | 在代码注释里写明这是权宜，并链到 T9 |
| **self 前端与 C++ 前端分叉** | T4c 的 `commonType` 修复会让 C++ 前端更严，而 self 的手写 pass 组（`main_ll.miko:421` 起 7 个 pass）未必跟着严 | T4c 与 T5 若并行，**必须约定谁动 `main_ll.miko`**。两个席位同时改同一文件会互相覆盖 |

## 6. 不做什么

* **不补 `vec<T>`**。self 的拒绝是刻意的能力边界，已诚实声明、已被 `UNEXPECTED-PASS` 保护。补齐它需要先补 GC 接线（§1.2 第 5 条：self 连 `miko_gc_alloc_object` 都不 declare），那是另一个量级的事。
* **不统一 `printf` 与 `miko_print_*`**。§1.2 第 1 条是风险，但合并两条打印实现是重构，不是缺陷修复。正确做法是**补断言**（L2），让它们被钉住。
* **不动 `tests/diff` 的 `backends=` 声明**。§1.1 的结论是「四条都成立」，没有一条需要改。改声明要一个席位动手并重跑门禁，本轮只出表。
* **不碰 cpp 的 vec 回归**（T16b）。
* **不统一两种 stdlib 解析语义**（T9），但 D4 的修法必须显式说明选了哪个。

## 7. 与 T4c 的边界

两者都碰「类型判定」，但**不重叠**：

* T4c 在 `src/sema/Type.cpp` 的 `commonType`（C++ 前端）+ `compiler/main_ll.miko` 的 `check_types`（self 前端）—— 是**类型规则**。
* T5 在 `compiler/codegen_ll.miko`（IR 生成）+ `compiler/main_ll.miko` 的 `imp_resolve` / `tc_declared_type` —— 是**路径解析与 IR 发射**。

唯一的交集是 **`compiler/main_ll.miko` 这一个文件**。若 T4c 与 T5 同时开工，必须约定：T4c 只动 `check_*` / `tc_*` 前缀的检查函数，T5 只动 `imp_*` / 代码发射相关函数，且**串行合并**。

## 8. 快照标注（纪律第 9 条）

本轮所有实测数据取自以下状态，**任何一条读数换了树就不再有效**：

* `HEAD = 04e3db4`（`docs(t12a): the setbuild cost is 2.5 hashes per block, not a slow hash`）
* **工作区不干净**：`runtime/miko_runtime.c`、`runtime/miko_runtime.h`、`CMakeLists.txt`、`dist/miko-link.{bat,sh}`、`tests/runtime_gc_stats.c`、`tools/harness-tests-registered.ps1` 有未提交改动 —— 属 **runtime 与工具链席位在飞**
* **`compiler/codegen_ll.miko` 与 `compiler/main_ll.miko` 在 HEAD 上是干净的**（`git status` 无此两项）。这点很重要：T5 的全部代码位置引用都对得上 HEAD
* 用例计数：`tests/diff/*.miko` = 50（16 个 `.reject`、36 个 `.expected`），`examples/*_error.miko` = 11，difftest 全集 = 61。**派发信里说的「45」是更早的树**（我在 T3 收口时量到的是 45，此后 runtime 席位把 `example_std_string` 移到 `tests/diff` 成为 48/49，并新增 34/36/37 等）
* 实测用的二进制：`build-vs-llvm/Release/miko.exe`（C++ 前端）、`dist/miko.exe`（自举）。**两者都是既有产物；本文未重建任何二进制，未运行 `cmake --build`**
* **未运行任何门禁**（difftest / stdlib-diff / bootstrap / ctest）。本文所有数字都是对**单个源文件**的定点观察：一次调用、一个退出码、一份 IR、一次 `ircheck.ps1`。§1.4 里提到的「43+2+0」是 T3 收口时的读数，**本条警告它不再对应现在这棵树**
