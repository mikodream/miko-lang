# T10 方案：错误模型 v0（`struct-flag`）+ 三引擎可用性矩阵的权威性

> 零代码方案。本文件不含实现，不改 `stdlib/**`、`tests/**`、`src/**`、`tools/**`。
> 全部数字来自本轮实测，命令与输出在 §9。

## 0. 范围与前提

Lead 的原始目标：**让用户能区分「空串」与「缺键」**，并让 `docs/STDLIB_API.md` 的矩阵配得上它自己那句"唯一的声明处"。

两条前提先摆明，因为整个方案受它们约束：

1. **`docs/STDLIB_API.md:3` 自declare 为唯一声明处**，§24.1 已经把它写进教程。所以矩阵的每一格都必须有支撑，否则教程在替一份不牢的文档背书。
2. **缺陷与能力边界是两种东西**（`STDLIB_API.md:5-8`）：缺陷进 `tools/known-defects.psd1`、可清除；能力边界进矩阵、永不清除。混放会让台账失去意义。本方案严格分开。

---

## 1. 现状实测

### 1.1 矩阵 14 行，逐行的执行支撑

> **本节读数已过期，保留原样作为记录（2026-11-30 修订）**：下面 §1.1–§1.3 的"`examples/std_*.miko` 不执行、9 / 57"
> 是 T21（`tools/examples-gate.ps1`，提交 `b60d4f2`）**落地之前**的实测。T21 之后 examples 有了 `.expected`
> 并在 **interp** 上运行比对，同一方法重算为 **50 / 57**，剩 7 个无调用。
> **当前权威读数在 `docs/STDLIB_API.md` 的"哪些 ✓ 有执行支撑，以及在哪个引擎上有"一节**，本节不再复述结论。
> 保留原读数是因为"当时为什么数错"本身是记录 —— 见 §1.3 那段自我纠正。

`STDLIB_API.md:22-37` 共 14 行能力。按"是否有**被执行**的用例支撑"分类：

| 矩阵行 | 声称 | 执行支撑 | 状态 |
|---|---|---|---|
| `core.math` 全部函数 | ✓ ✓ ✓ | **无**。只有 `examples/std_math.miko`，它**没有 `.expected`**（difftest 只收 `examples/*_error.miko`） | **空白** |
| `core.string` 标量（20/22） | ✓ ✓ ✓ | 部分：`48_std_string_case`（三引擎）只断言 `upper`/`lower`/`trim`/`reverse` | **部分** |
| `core.string.split`/`join` | ✓ ✓ ✗ | **无**。`48` 的注释特意声明"kept vec-free on purpose"，从未调用它们 | **空白** |
| `vec<T>` 类型声明 | ✓ ✓ ✗ | `tests/stdlib/vec`（`backends=interp,cpp-llvm`）+ `UNEXPECTED-PASS` | **有** |
| `vec_new/push/...` | ✓ ✓ ✗ | 同上 + `43`/`47`（值正确性在 `tests/diff`） | **有** |
| 函数级模块拼接 | — — ✓ | `prune_exprcall`/`prune_lexical`/`prune_mutual`/`prune_transitive`（`symbols=`/`absent=`） | **有** |
| `to_string_char` 0..255 | ✓ ✓ ✓ | `36`/`37` | **有** |
| `to_string_char` 越界 | 报错×3 | `36_to_string_char_range`、`37_to_string_char_negative` | **有** |
| `gc_stat` | ✗ ✓ ✓ | `42_gc_stat_interp_refusal`（`backends=interp`）+ `UNEXPECTED-PASS` | **有** |
| `vec<i64>` 无指针元素 | ✓ ✓ ✗ | 经由 `vec` 用例间接 | **间接** |
| `vec<string>` | ✓ ✓ ✗ | `43_vec_string_across_gc`（cpp,interp）+ `47` | **有** |
| `vec<struct>` 含 string 字段 | ✓ ✗ ✗ | `44`（cpp,self 拒绝）+ `46`（`backends=interp`，断言 interp 正确） | **有**（cpp 侧见 1.2） |
| `vec<[string;N]>` | ✓ ✗ ✗ | `45_vec_string_array_element_rejected`（cpp,self） | **有** |
| `vec<vec<T>>` 嵌套 | ✓ ✗ ✗ | **无专门用例** | **空白** |

### 1.2 三个"空白"之外还有一个结构性缺口：**`core.collections` 整模块不在矩阵里**

`grep collections docs/STDLIB_API.md` → **零命中**。而它是 4 个模块之一、**16 个函数**（57 的 28%）。

原因不是疏忽，是历史：矩阵写于 collections 之前。后果很实在：

* `StringMap` 内部是 `vec<string>`、`IntMap` 内部是 `vec<string>` + `vec<i64>`（`stdlib/core/collections.miko:8-17`），
  所以**整个模块的 16 个函数在 self-llvm 上全部不可用**——不是只有 `map_keys`。
* 实测：`import core.collections as c;` 在 self 上直接失败：
  `codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)`，exit 1，无 IR。
* 教程 §15.1 只写了 `core.collections` 依赖 `vec<string>` 这一句（我第 4 步写的），**指向的矩阵里却没有这一行** —— 指针落空。

### 1.3 57 个函数的真实调用覆盖：**9 / 57**

脚本（§9.1）只统计**真实调用**（`name(` 且排除注释行）：

```
有真实调用的：9 / 57
  collections.map_get/map_len/map_new/map_set -> 47_stringmap_across_gc
  string.lower / reverse / trim -> 48_std_string_case
  string.upper -> 48, 49
  string.starts_with -> import_string
无真实调用的：48 / 57
```

**一次自我纠正**：第一版脚本按"文件名里出现函数名"统计，得到 13/57 并列出 `string.join`、`string.split`、`string.replace` 有支撑。
检查后发现它们只是**出现在 `48` 的注释里**（"split/join/replace allocate vec<string>"），从未被调用。
**我的探针有"功率不足"的变体：它数得出注释，数不出调用。** 改成只匹配真实调用后是 9/57。

这意味着：矩阵那行"`core.math` 全部函数 ✓ ✓ ✓"背后，**16 个函数没有一行执行中的断言**；
`examples/std_math.miko` 是它们唯一的证据，而那个文件从不运行。

### 1.4 `map_get` 的现状语义（这决定 §2 的破坏面）

`stdlib/core/collections.miko`：

| 函数 | 缺键时返回 | 注释里的约定 |
|---|---|---|
| `map_get(m, key): string` | `""` | `// Returns "" when the key is absent; combine with map_has when that matters.` |
| `int_map_get(m, key): i64` | `0` | 同形注释，`combine with int_map_has` |
| `map_get_or(m, key, fallback): string` | `fallback` | 无注释；**同样无法区分**"缺键"与"值恰好等于 fallback" |
| `map_has(m, key): bool` | — | 存在性判定 |

调用点（全仓，排除 `out/`）：`map_get` **12 处**，跨 3 个文件（`47_stringmap_across_gc.miko`、`collections.miko` 自身、`examples/std_collections.miko`——后者不执行）；
`map_get_or` 2 处、`int_map_get` 2 处。**外加我第 4 步在 `TUTORIAL.md` §15.1 写的示例**（`print(c.map_get(m, "k"))`）。

### 1.5 `struct-flag` 形状的可行性：三引擎都行

实测（§9.2）：`struct Lookup { found: bool, value: string }`，函数返回它，调用方**不写类型名**直接读字段：

```miko
let r = lookup(true);
print(r.found);      // false
print(len(r.value)); // 0
```

三引擎输出一致：`false | 0 | true | x`。

这条很重要：它说明"返回 struct 但不导出类型名"是可用的用法（与 `StringMap` 同构 —— 用户写 `let m = map_new()`，从不写 `StringMap`）。
所以 `struct-flag` 不需要把类型变成 `pub`，也就不需要动可见性规则。

**A2 判据的可表达范围（实测，2026-11-30）**：用当前 API 复现"缺键 vs 空串"：

```miko
let m = c.map_new();
c.map_set(m, "k", "");          // 键存在，值是空串
print(c.map_has(m, "k"));       // interp: true
print(len(c.map_get(m, "k")));  // interp: 0
```

`true | 0` —— **`map_get` 的返回值与缺键时完全相同**，这就是要解决的问题的可执行证据。

但同一个文件在 self 上是：

```
codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)
exit=1
```

**所以 A2 只能是 `[backends=interp,cpp-llvm]` 用例**：`map_lookup` 继承 `core.collections` 已有的 vec 边界（`STDLIB_API.md` 矩阵里整个模块标 self ✗）。
这一点必须写在用例里，否则 self 列会报 `UNEXPECTED-PASS` —— 与 `vec` 用例同一个处理方式。

### 1.6 机器可读输出：`difftest` 有 `-Json`，`stdlib-diff` 没有

* `difftest.ps1:127` 有 `[switch]$Json`，`:243`/`:877` 输出 `ConvertTo-Json`。
* `stdlib-diff.ps1` 只有文本汇总（`:440` `pass=… real-defects=… unexpected-pass=…`）。

而**矩阵的 `less-than-✓` 一侧主要由 `stdlib-diff` 的 `backends=` 语义托管**（§4）。这是 §6 的关键约束。

---

## 2. Q1：`struct-flag` 约定的具体形状

### 2.1 三个候选与实测判定

| 候选 | 形状 | 能否区分「缺键」与「空串」 | 判定 |
|---|---|---|---|
| **(a) `map_has` 先行** | 调用方写 `if map_has(m,k) { ... map_get(m,k) ... }` | **能** | 可行，零改动。代价：两次线性查找（`map_find` 是 O(n) 线性扫描，见 `collections.miko:38-48`）；**靠调用方记得**，忘了就是静默给错数据 |
| **(b) `struct` 带 flag** | 返回 `Lookup { found: bool, value: string }` | **能** | 可行（§1.5 实测三引擎通过）。代价：新类型、surface +2 |
| **(c) sentinel** | 例如缺键返回 `"\x00"` 或 `i64` 的 `-1` | **不能** | **否决**。`"\x00"` 是合法字符串（`char` 域 0..255 包含 0），`-1` 是合法 `i64`。sentinel 只是把"撞上合法值"的概率降低，没有消除；而**不可区分的失败模式比没有还坏**，因为它看起来已经处理了 |

**(c) 的否决理由值得写进文档**：sentinel 与 `map_get` 返回 `""` 是同一类错误的两种写法 ——
它们都把"缺键"编码进**值域**，而值域本来就该被合法值占满。

### 2.2 推荐：**(b)，但以增量形式落地**

```
新增  map_lookup(m, key): Lookup       // Lookup  { found: bool, value: string }
新增  int_map_lookup(m, key): IntLookup // IntLookup { found: bool, value: i64 }
保留  map_get / int_map_get / map_get_or / int_map_get_or 原样
```

**为什么不替换 `map_get`**：

| | 增量式（推荐） | 替换式 |
|---|---|---|
| 破坏调用点 | **0** | 12 处 / 3 文件，含 `47_stringmap_across_gc` |
| 破坏文档 | 0（只需在 §15.1 补一句指向 `map_lookup`） | `TUTORIAL.md` §15.1 示例 + 矩阵新增行的说明 |
| surface 变化 | 57 → **59** 函数（§15.1 的 57/57 需同步） | 57 → 57，但 4 个函数语义被改 |
| 时机 | 随时可做 | 与 T19/T20 抢树，`runtime/`、`dist/miko.exe` 都在动 |

**增量式不是逃避，理由有三条**：

1. **`map_get` 的语义已经被声明过**（`collections.miko:70` 注释 + `STDLIB_API` 的既有措辞）。改它等于让"已声明的语义"悄悄变化 —— 那正是这一轮反复消灭的失真。
2. **两个函数回答两个问题**：`map_get` 答"值是什么（缺就空）"，`map_lookup` 答"在不在，顺便值是什么"。把前者改成后者，是让一个函数承担两个契约。
3. **可证伪性**：新增函数的判据能独立变红（缺键时 `found=false`），而替换式会让 12 个既有调用点同时变成"需要重新判断语义"的现场 —— 那种大面积判断最容易出错。

### 2.3 约定本身（要写进 `STDLIB_API.md` 的一句）

> **需要区分"缺键"与"值为空"时，用 `map_lookup` / `int_map_lookup` 的 `found` 字段。**
> `map_get` / `map_get_or` **不提供这个区分**，它们的返回值在缺键时与合法值不可分辨。
> `map_has` + `map_get` 同样可行，但两次查找；`map_lookup` 是一次。

**这条要同时进两处**：`STDLIB_API.md`（声明处）+ `collections.miko` 里 `map_get` 的注释（指向它）。
**不进教程 §15.1 做解释** —— 那里只列函数名，说明留给声明处（判据 4 的同一条规矩：一个事实一处权威）。

### 2.4 命名与可见性

* 类型名 `Lookup` / `IntLookup` **不导出**（与 `StringMap` 一致）。用户靠推断：`let r = map_lookup(m,k); r.found`。实测可行（§1.5）。
* **不导出不是权宜之计，是既有做法**：`StringMap`/`IntMap` 今天就不导出，`map_new()` 靠返回类型推断。教程 §15.1 已写明"不要写 `let m: StringMap`"。
* 顺带记录一条留给 T9 的问题：**如果一个 API 的正确用法依赖"不要写类型名"，这个 API 的形状值得重新审视**。先记录，不处置（Lead 已认可这条）。

---

## 3. Q2：矩阵的权威性 —— 哪些格子没有支撑，怎么补

### 3.1 无支撑清单（按严重度排序）

| # | 格子 | 今天唯一的"支撑" | 建议 |
|---|---|---|---|
| G1 | **`core.collections` 全模块**（16 函数，三格） | **矩阵里根本没有这一行**；唯一用例 `47` 只覆盖 `map_new/map_set/map_get/map_len` | **已补（本任务随本文提交）**：新增两行，标 self ✗，写明"整个模块建立在 `vec` 上" |
| G2 | `core.math` 全部（16 函数） | 原为 `examples/std_math.miko`（当时不执行）。**T21 后它已执行并在 interp 上比对 stdout** | 剩余缺口变成"cpp/self 没有值断言"：把这些能力移进 `tests/diff`（那里三引擎都跑），而不是给 `examples-gate` 加引擎 |
| G3 | `core.string` 标量 20/22 | 只有 4 个函数（upper/lower/trim/reverse）被真实调用 | 补一个覆盖其余 16 个的 `tests/diff` 用例；**已在该行标注实际覆盖情况** |
| G4 | `split` / `join` ✗ self | **没有任何用例断言"self 上不可用"** | 补一条 `[backends=cpp-llvm,interp]` 的用例；self 的 ✗ 由 `UNEXPECTED-PASS` 保护（同 `vec` 的做法） |
| G5 | `vec<vec<T>>` 嵌套 | 无专门用例 | 补 `tests/diff` 一条（cpp 拒绝 + interp 跑通）；**已在该行标"（暂无执行支撑）"** |
| G6 | `vec<struct>` 的 cpp 拒绝 | `44`/`45` 已在 `tests/diff`（有） | **已修（本任务随本文提交）**：那段"暂存在 `out/t16/pending_cases/`、没进门禁"已改为事实描述 |

**G1 与 G6 已在本任务内改完**（Lead 裁定"现在就能做"，只改文档不碰树）。
**G2–G5 排在 T19 第 6 步与 T21 之后**：T19 会改变 self 列的读数、T21 在 `examples/` 建基础设施，
在那之前加用例会得到"新用例红了，但分不清是新用例的问题还是树在动"。

### 3.2 补法的优先级

1. **G1（collections 缺席）+ G6（过期陈述）** —— 这两条不补，矩阵就是在说假话，且教程 §15.1 已经指向它。
2. **G4（split/join 的 ✗ 无断言）** —— 能力边界的核心作用就是"可证伪"，没有用例的 ✗ 不可证伪。
3. **G2/G3/G5** —— 覆盖缺口，可以分批；但**必须在矩阵里显式标注"暂无执行支撑"**，而不是让它看起来像有。

**标注形式建议**（在说明列加一格）：`（暂无执行支撑）`。
理由：**空白不等于谎言，但假装有支撑等于谎言。** 这与 §24.4/§24.5 的处理同理 —— 讲判据、指向台账，而不是让读者以为已经守住。

---

## 4. Q3：`backends=` 与矩阵，谁是源？

### 4.1 结论：**`backends=` 是源，矩阵是派生物** —— 但不能直接由它生成

理由要分两层，因为这里有个陷阱。

**第一层：`backends=` 表达的是"该用例对这个引擎做了断言"**（`STDLIB_API:98`）。它是可执行的、会被门禁判红的，所以它是事实。

**第二层（陷阱）：`backends=` 会被门禁逼宽。** `STDLIB_API:107-128` 已写明：
`stdlib-diff` 对"未声明却 PASS"的引擎判 `UNEXPECTED-PASS`，而 `tests/stdlib` 的原生列只验证"能编译出 IR"。
两条合起来 → **只要某用例在某原生引擎上能编译成功，它就被迫把该引擎写进 `backends=`**。
所以：

> `backends=interp,cpp-llvm` 里的 `cpp-llvm` **可能是"能编译"，不是"输出正确"**。

**因此矩阵不能由 `backends=` 直接生成** —— 那会把"能编译"高估成"可用"。

### 4.2 那矩阵该由什么派生？

矩阵的每一格真正的支撑是 **(用例, 断言类型)** 这个二元组，而断言类型只有两种：

| 断言类型 | 归哪个目录 | 含义 |
|---|---|---|
| **编译期/模块结构** | `tests/stdlib` | "该引擎能编译、模块裁剪正确"（`symbols=`/`absent=`） |
| **值正确性** | `tests/diff`（**必须**，`STDLIB_API:123`） | "该引擎跑出来的值对" |

**建议的机制（本任务的核心产出，不是文档而是一条规矩）**：

> 矩阵的 ✓ 只有两种合法证明：
> ① `tests/diff` 里一条**真实调用**该能力、且 `backends=` 含该引擎的用例；
> ② 一行**能力边界声明**（`✗` + 编号 + 理由），由 `UNEXPECTED-PASS` 保护。
>
> **`tests/stdlib` 的 `backends=` 不足以支撑一个 ✓** —— 它只说得起"能编译"。

这条规矩与 `STDLIB_API:121-124` 已有的分流规则**一致**，本方案只是把它推到矩阵那一侧：
既然"主张输出正确的用例必须住 `tests/diff`"，那么"矩阵里的 ✓"就必须住 `tests/diff` 的观点。

### 4.3 谁改谁（变更纪律，与 `STDLIB_API:132-136` 衔接）

| 动作 | 必须同时做 |
|---|---|
| 加能力（✗→✓） | 加一条 `tests/diff` 值断言用例 → 改矩阵（**用例先行**，否则 `UNEXPECTED-PASS` 判红） |
| 减能力（✓→✗） | 给编号与理由 + 说明为何是决定而非回归 + 用例的 `backends=` 收窄 |
| 加模块 | 矩阵加行 + 至少一条 `tests/diff` 用例（本次 `core.collections` 就是这种情况） |

---

## 5. Q4：`reverse` 修好（T20 落地）后矩阵怎么变

今天矩阵里**没有 `reverse` 这一行**。T20 落地后要加，且加两行，因为修复的实质是把一个函数拆成两个语义：

| 新行 | interp | cpp-llvm | self-llvm | 说明 |
|---|---|---|---|---|
| `core.string.reverse`（**按码点**反转） | ✓ | ✓ | ✓ | T20 修复项；对多字节 UTF-8 保持合法 |
| `core.string.reverse_bytes`（**按字节**反转） | ✓ | ✓ | ✓ | 显式字节版，`reverse("中文")` 的旧行为被保留为显式选择 |

**同时必须处理的用例变动**：

* `48_std_string_case` 断言 `reverse("miko")` = `okim`、`reverse("ab")` = `ba` —— **纯 ASCII，修复后不变**。
  所以该用例**不需要改**，但它**证明不了** T20 修好了（ASCII 上两种语义同结果）。
* **T20 需要新用例**，且判据必须能区分两个语义。以 `"中文"` 为例：
  * `reverse("中文")`（码点版，修复后的语义）应为 **`"文中"`** —— 交换的是两个字符；
  * `reverse_bytes("中文")`（字节版）应仍产出 `87 96 E6 AD B8 E4` —— 六个字节倒着排，不是合法 UTF-8。
  **两者结果不同，这才是一个能红的判据**。只断言"输出不是坏字节"不够（见 `REVERSE_UTF8_PLAN.md` §5 的 R1–R3）：
  字节反转是**对合**（转两次回到原样），所以 `reverse(reverse(x)) == x` 这种判据在缺陷存在时**也通过**，没有效力。

**矩阵不用等的部分**：T20 未落地期间，`reverse` **不进矩阵**（它今天是缺陷，家在台账）。
若有人问"reverse 在哪"，答案是 `tools/known-defects.psd1` 与 §24.4 —— **这正是 §24.4 存在的用处**。

---

## 6. Q5：矩阵能不能机器校验？

**能，但需要三件东西，且第三件今天缺。**

| # | 需要什么 | 现状 | 归属 |
|---|---|---|---|
| 1 | 用例能声明**它证明的是哪条能力** | **无**。`.expected` 有 `backends=`/`symbols=`/`absent=`，没有 `capability=` | 本任务可定格式；落地需改 harness（工具链） |
| 2 | `tests/diff` 与 `tests/stdlib` 都能出机器可读结果 | `difftest` **有** `-Json`；`stdlib-diff` **无** | 工具链 |
| 3 | 一个"矩阵 ↔ 用例"的比对脚本 | 无 | 可参照 §10.2 的覆盖率脚本（从 `stdlib/core/*.miko` 抽函数名，再逐格找支撑） |

**建议的格式（最小可行）**：在 `.expected` 里加一行

```
capability=core.string.reverse,core.string.reverse_bytes
```

于是脚本可以：
1. 从 `stdlib/core/*.miko` 抽出 57 个导出名（已有脚本，`T11_PLAN.md` §10.2）；
2. 从各用例的 `capability=` + `backends=` 汇总出"谁被谁证明"；
3. 与 `STDLIB_API.md` 的矩阵逐格比对，**两个方向都判红**：
   * 矩阵 ✓ 但无用例 → `UNSUPPORTED-CLAIM`；
   * 有用例声称 ✓ 但矩阵写 ✗ → `UNEXPECTED-PASS` 的文档版 `STALE-MATRIX`。

**在 `capability=` 落地之前，先做一件不需要改 harness 的事**：
用 §9.1 的脚本（只统计真实调用）**定期打印覆盖数字**（T21 之后实测 50/57；T21 之前是 9/57），并按引擎分开报告。
**"interp 50/57、cpp 与 self 远低于此"本身就是一个能红的读数** —— 它今天不会红，但它会被人看见。

---

## 7. 验收判据（每条都能红）

| # | 判据 | 能红的构造 |
|---|---|---|
| A1 | `map_lookup` 在缺键时 `found=false`、有键时 `found=true` 且值正确 | 把 `found` 写成恒 `true` → 用例红 |
| A2 | `map_lookup` 能区分「缺键」与「值为空串」：`map_set(m,"k","")` 后 `found` 必须是 `true` | 若实现把空串当缺键 → 红。**这是本任务的核心判据** |
| A3 | 矩阵每行都能指向至少一条 `tests/diff` 的真实调用 | 删掉某行的支撑用例 → `UNSUPPORTED-CLAIM` 红 |
| A4 | 矩阵的 ✗ 格由 `UNEXPECTED-PASS` 保护 | 把 `split` 在 self 上修好 → 矩阵未改即红 |
| A5 | §15.1 的函数计数与 `stdlib/core/*.miko` 的 `^pub fn` 计数一致（本轮会从 57 → 59） | 加函数不改文档 → 红 |
| A6 | 教程里"引擎差异看 `docs/STDLIB_API.md`"这句话指向的文档，确实包含被提到的能力 | `core.collections` 不在矩阵 → 红（**今天就红**，G1） |

**不接受**：diff 走过、字数增加、"矩阵看起来更全了"。

### 7.1 一条判据纪律：红的名字必须能分开（Lead 本轮新立）

> **一个门禁只有在能区分"哪一种红"时，报告才是可读的。**

本轮实例（`42_gc_stat_interp_refusal`）：

* 它是 **`.error` 用例**（必须编译通过、运行期失败）。所以解释器将来若有了回收器、`gc_stat` 开始返回数字，
  **是这条用例自己判红**（期望落空，`FAIL`）。
* 而 `[backends=interp]` 未声明的两个引擎若**通过**，是 **`UNEXPECTED-PASS`**。
* **两条路都通向"声明过期被看见"，但红的名字不同。** 把 `FAIL` 读成 `UNEXPECTED-PASS`（或反之），
  就会得出相反的结论：前者说"实现变了，去改实现或改用例"，后者说"能力边界过期了，去改声明"。

现有四个名字各自命名一种失败，才使报告可读：`UNEXPECTED-PASS`（未被声明的引擎满足了断言）、
`STALE-LEDGER`（登记的缺陷开始通过）、`IR_INVALID`（产出的 IR 不合法）、`ENV_UNREADY`（环境不够，不是代码错）。
**本任务新增的两个应当延续这个习惯**：`UNSUPPORTED-CLAIM`（矩阵声称 ✓ 却没有值断言）与
`STALE-MATRIX`（有用例声称可用，矩阵仍写 ✗）—— 它们是一对，方向相反，不能合并成一个"矩阵不一致"。

**姊妹纪律（同一族，Lead 要求进纪律）**：**判据必须从外部给期望值，不能用被测实现推算。**
`reverse(reverse(x)) == x` 之所以在缺陷存在时也通过，就是因为它的期望值是用被测实现自己算出来的——
它让测试永远绿，而且看起来有期望值。详见 `docs/REVERSE_UTF8_PLAN.md` §5.2。
（两条纪律的正式条目归 `docs/TASK_QUEUE.md`，由 Lead 维护，本文件只记录出处与理由。）

---

## 8. 风险

| # | 风险 | 应对 |
|---|---|---|
| R1 | **`struct-flag` 增加 surface（57→59），而 surface 越大、矩阵越难保真** | 只加 2 个函数，且它们与 `map_get` 同族；§15.1 的 57/57 判据同步更新（A5） |
| R2 | **`backends=` 被门禁逼宽**，导致"能编译"被读成"可用" | §4 的规矩：矩阵 ✓ 只认 `tests/diff` 的值断言 |
| R3 | 补用例要动 `tests/**`，与 toolchain（T21）、frontend（T19）抢树 | 本任务**先只改文档 + 出方案**；用例补法按 Lead 排序另开任务 |
| R4 | 矩阵新增 `core.collections` 3 行后，`UNEXPECTED-PASS` 可能在 self 上误报 | 先跑 `stdlib-diff` 取基线读数，再改文档 |
| R5 | `Lookup` 类型不导出，用户可能试图写类型名 | 与 `StringMap` 同规矩，§15.1 已写"不要写类型名"；`STDLIB_API` 再写一次（它是声明处） |
| R6 | 我把覆盖数字当成永久值 | 它是**某一刻的读数**；每次改 `tests/`、`stdlib/` 或 `examples/` 后必须重跑（脚本已给）。**本轮已实证**：T21 一落地，同一方法从 9/57 变成 50/57 |

---

## 9. 证据索引（本轮实测）

### 9.1 真实调用覆盖（排除注释）

```powershell
$files = Get-ChildItem tests\diff\*.miko, tests\stdlib\*.miko
$calls = @{}
foreach ($f in $files) {
  foreach ($line in (Get-Content $f.FullName -Encoding UTF8)) {
    if ($line -match '^\s*//') { continue }
    $code = ($line -split '//')[0]
    foreach ($m in [regex]::Matches($code, '\b([a-z_][a-z0-9_]*)\s*\(')) {
      $fn = $m.Groups[1].Value
      if (-not $calls.ContainsKey($fn)) { $calls[$fn] = @() }
      if ($calls[$fn] -notcontains $f.BaseName) { $calls[$fn] += $f.BaseName }
    }
  }
}
# 再从 stdlib/core/*.miko 抽 ^pub fn，逐名比对 → 50 / 57（T21 前为 9 / 57）
```

输出：`有真实调用的：50 / 57`（含 `examples/` 后；仅 `tests/` 时为 9 / 57）。清单见 §1.3 与 `STDLIB_API.md` 对应小节。

### 9.2 `struct-flag` 三引擎实测

```miko
struct Lookup { found: bool, value: string }
fn lookup(missing: bool): Lookup { ... }
let r = lookup(true); print(r.found); print(len(r.value));
```

```
interp: false | 0 | true | x   exit=0
cpp   : false | 0 | true | x   exit=0
self  : false | 0 | true | x   exit=0
```

### 9.3 `core.collections` 在 self 上失败（能力和边界）

```
$ dist/miko.exe --emit-ir coll.miko out/c
codegen_ll: `len` applied to a value of type 'i64', which this backend cannot lower
codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)
exit=1，未产出 IR
```

### 9.4 哪些函数用了 vec

`stdlib/core/string.miko`：只有 `split` 内部 `vec_new`/`vec_push`（`:136-150`）；
`join` 的参数是 `vec<string>`（调用方必须能造 vec）；`replace` **不用 vec**。
`stdlib/core/collections.miko:8-17`：两个 map 的字段就是 `vec<string>` / `vec<i64>`。

### 9.5 行号说明

本文件里的行号是**本轮写作时的读数**（2026-11-30），按新规矩只出现在方案与报告里，不进教程正文。
`stdlib/**` 与 `runtime/**` 在别的席位手上，**引用前请以符号名为准**。
