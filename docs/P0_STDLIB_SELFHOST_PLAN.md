> **状态（2026-11-30）**：已完成，本文仅作历史记录。
> 方案已由 T3 实施，结论见 `docs/STDLIB_API.md`（能力边界的唯一声明处）与 `tools/known-defects.psd1`。
> 正文保留当时的表述，包括 `unknown type 'vec'` 等**已过期**的诊断原文 —— 该措辞已改为能力边界说法
> （`vec<T> is not available in the self-hosted backend`）。不要把正文当作当前行为的断言。

# P0 标准库自举修复设计（P0-STD-001 ~ 004）

**性质**：只做方案，不含实现代码，不 commit。
**基线**：工作树 `06080a1`（feat(runtime): add miko_runtime_fail compatibility-shell renderer），其中 `compiler/codegen_ll.miko` 处于未提交修改状态（R2/R3 批次在飞）。
**证据来源**：`docs/QUALITY_P0_EVIDENCE.md`、`docs/BUILTIN_SPEC_INVENTORY.md`、`docs/RUNTIME_DIAGNOSTICS_EXECUTION_PLAN.md`、`docs/PROPOSAL_STAGE_CONTRACT.md`，以及本轮对源码的逐行复核（行号均为当前工作树实测）。
**状态**：待 Team Lead 审核。本文不申请任何实现许可；§6 的批次表逐批申请。

---

## 0. 一句话结论

四个 P0 里**只有一个是真缺陷**，另外三个是它的放大效应：

- **真缺陷 = P0-STD-004**：`imp_gather` 把被 import 模块的**全部函数**拼进单一 IR 输入串，`generate_ir` 单趟无可达性判断，于是模块里任何一个后端不支持的函数都会杀死整个编译单元。
- **P0-STD-003（vec）是真能力缺口**，但它在 P0 复现集里只通过 `core.string:135/:156`（`split`/`join`，22 个公开函数里的 2 个）进入，且这 2 个函数在 `import_no_use.miko` / `import_string.miko` 里**根本没被调用**。
- **P0-STD-002（`len(i64)`）不是 `len` 缺少 i64 lowering，而是类型擦除导致的误报**：AST 文本把 `vec<string>` 序列化成 `vec < string >`，`ir_type_for` 的兜底 `return "i64"`（`compiler/codegen_ll.miko:356`）把它擦成 `i64`，于是 `len(vec)` 在 `codegen_ll.miko:2158` 被当成 `len(i64)` 报出来。**消息里的 `'i64'` 是后端的兜底值，不是用户写的类型。**

因此推荐路线是：**先做 P0-STD-004 的按需 lowering（只改 `compiler/main_ll.miko`，与 R2/R3 零冲突），vec 走「显式拒绝 + 能力矩阵」（路线 c），明确不补 vec runtime（路线 a）**。按此路径，P0 证据包里三个 import 复现（`import_string` / `import_no_use` / `import_vec`）全部转绿，`core.string` 22 个函数里 20 个在自举后端可用，剩下 2 个（`split`/`join`）成为**有名字、有诊断、有文档的能力缺口**，而不是「整库不可编译」。

---

## 1. 基线复核

### 1.1 三层证据（沿用 `QUALITY_P0_EVIDENCE.md` §2–§3，本轮复核未变）

| 引擎 | `import_stack: import core.string` + 调用 | 结果 |
|---|---|---|
| C++ 解释器 `--run` | `import_string.miko` | 退出 0，stdout `true` |
| C++ LLVM `--compile --emit-ir` | 同上 | 退出 0，产出 `cpp-llvm.ll` |
| 自举 LLVM | 同上 | **退出 1**，stderr 两行 |

自举端 stderr（`out/p0-evidence/import_no_use.stderr` 原文，`main` 未调用任何 `string` 函数）：

```text
codegen_ll: `len` applied to a value of type 'i64', which this backend cannot lower
codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)
```

两行**恒成对出现**，与输入是否真的用 vec 无关——见 §2.1 根因链第 5 步。

### 1.2 本轮新增的关键事实（原证据包未分解，但决定方案走向）

**事实 A：AST 文本把参数化类型按 token 展开空格。**
`out/p0-evidence/vec_only.out.ast` 实测：

```text
Program
  Function main @1
    Let v @2
      Type vec < i64 >
      Call vec_new ( ) @2
```

`out/p0-evidence/vec_only.out.sema` 实测：`DeclaredType vec < i64 > for v @2`。
即类型文本是 **`vec < i64 >`（尖括号两侧带空格）**，不是 `vec<i64>`。这直接决定了 `ir_type_for` 的字符串相等比较永远匹配不上。

**事实 B：`ir_type_for` 的未知类型兜底是 `"i64"`，且无任何告警。**
`compiler/codegen_ll.miko:334-357`，末行 `:356` 为 `return "i64"`。`ir_type_for_table`（`:1349-1354`）只额外识别结构体名，随后委托 `ir_type_for`。因此 `vec < string >`、`vec < i64 >`、`vec < Point >` 全部被**静默**折叠成 `i64`。

**事实 C：被 import 的模块不经过 sema 与静态检查。**
`compiler/main_ll.miko:2504-2538` 的 `compile_file` 只对主树做检查：

- `:2512` `sema.check_program(tree)`
- `:2514` `check_static_rules(tree)`

`:2520` 才 `imp_gather(tree, "")` 取模块文本、`:2521` 拼成一个字符串交给 `generate_ir`。所以模块里的 `vec<T>` 从未被 `main_ll.miko:2202-2208` 的 `unknown type` 检查看到——这就是为什么 `vec_only.miko`（主树）报 `unknown type 'vec'`，而 `import_vec.miko`（模块内）一路走到 codegen。

**事实 D：`--self` 路径不经过 `imp_gather`。**
`compile_self_to`（`main_ll.miko:2540-2553`）用 `combine_modules()`（`:95-110`）直接读 `compiler/<name>.miko` 拼 `Module <name>` 段，然后 `:2550` 调 `generate_ir(tree, "miko-self")`。`tools/bootstrap.ps1:114` 正是走 `--self`。**这条事实决定了 P0-STD-004 的钩子位置（§4）。**

**事实 E：`--emit-ir` 存在，验收可以绕开链接期环境缺陷。**
`main_ll.miko:2605-2614`：`miko --emit-ir <src> <prefix>` → `compile_file(src, prefix, false)`，只写 `.ll` 不链接。这让 N1 的验收不必碰 P0-STD-005（clang 临时文件 permission denied）。

**事实 F：现有 stdlib 测试只跑解释器，从不跑自举后端。**
`CMakeLists.txt:610-632`：`miko_std_string_run` / `miko_std_math_run` / `miko_std_collections_run` 的命令行全部是 `<cpp> <example> --run`，断言是 `PASS_REGULAR_EXPRESSION`。自举编译器一次都没参与。这是 P0-STD-001 逃过门禁的直接原因。

### 1.3 对既有证据/清单文档的三处更正（复核时发现）

本方案以源码实测为准，与既有文档不一致处按实测记录，供 Lead 决定是否回改原文档：

| # | 文档位置 | 原文 | 实测 | 影响 |
|---|---|---|---|---|
| 1 | `QUALITY_P0_EVIDENCE.md:163` | 「`examples/*_error.miko`（负例，29 例）」 | `Get-ChildItem examples -Filter '*_error.miko'` = **11 例** | 无害但与 `MATURITY.md:9` 的「45/45 difftest」才能对上：`tests/diff` 34 + `examples/*_error` 11 = **45**。本文一律按 34 + 11 计 |
| 2 | `BUILTIN_SPEC_INVENTORY.md:35-40` | `vec_*` 行的 ABI 列写 `miko_vec_* aggregate path` | `runtime/` 下 grep `vec` **零命中**；C++ 侧为 lowering 内联展开（`NativeCompiler.cpp:1164-1271`，libc `malloc`/`realloc`） | 影响路线 (a) 的成本判断：**不需要**新增 runtime ABI，只需 2 条 libc 声明（详见 §2.2.1、§3.2） |
| 3 | `QUALITY_P0_EVIDENCE.md:192` | P0-STD-002 描述为「`len` 的 i64 语义在自举后端缺失」 | 方向相反：`len` 的 i64 本就非法（四源一致，§2.1.3）；缺的是 **vec 的 lowering** 与**类型保真** | 若按原文去「补 i64 lowering」，会制造新的三引擎分歧。本文 §2.1.2 将其拆为 002a/002b |

---

## 2. 缺陷逐条根因

### 2.1 P0-STD-002：`len` 报 `i64` —— 类型擦除 + 诊断误标

#### 2.1.1 根因链（逐步可复核）

| # | 位置 | 事实 |
|---|---|---|
| 1 | `stdlib/core/string.miko:156` | `pub fn join(parts: vec<string>, sep: string): string` —— 形参声明为 `vec<string>` |
| 2 | `codegen_ll.miko:3820-3827` | `generate_ir` 读到 `Param parts: vec < string >`，取冒号右侧文本原样交给 `ir_type_for_table` |
| 3 | `codegen_ll.miko:1349-1354` | `ir_type_for_table` → 非结构体 → 委托 `ir_type_for` |
| 4 | `codegen_ll.miko:334-357` | 逐条 `==` 比较全不中（实际文本是 `vec < string >`）→ 落到 `:356` `return "i64"` |
| 5 | `codegen_ll.miko:2158-2161` | `len(parts)` 进 `lower_builtin_call` 的 `len` 分支（`:2144`）；`is_array_type("i64")` 假 → `if first.ty != "ptr"` 真 → `:2159` 打「len applied to … 'i64'」→ `:2160` 无条件再打 vec 那行 → `:2161` `exit(1)` |
| 6 | `codegen_ll.miko:2160` | 这条 `eprint` 与 `:2159` 在**同一个分支内无条件下**，所以任何 `len` 误用都会同时输出两条互不相关的诊断——一行说 `len` 类型不对，一行说 vec 不支持。复现集的「两行成对」由此而来。 |

**所以：`join` 的 `len(parts)` 是被误报成 `len(i64)` 的 `len(vec)`。** `:158` 是 `let count = len(parts);`，`:164` 还有 `parts[i]` 索引。真正的出错源行是 `stdlib/core/string.miko:158`，类型丢失的责任行是 `:156`。

#### 2.1.2 分解：002 其实是两个不同性质的缺陷

- **002a：诊断缺陷（诊断误标 + 类型擦除）**。后端无法区分「用户写了 `len(1)`」与「`len(vec)` 被擦成 i64」，消息一律说 `'i64'`，并附带一条与之无关的 vec 行。属 `miko-runtime` / 自举后端，动 `compiler/codegen_ll.miko`。
- **002b：前端一致性缺口**。自举前端**不做** `len` 实参类型检查：`len_i64.miko` 通过了 `sema.check_program` 与 `check_static_rules`（`out/p0-evidence/len_i64.out.ast` / `.sema` 均已生成，stderr 只剩 codegen 两行），说明 `main_ll.miko` 的静态检查不覆盖 `len` 的实参类型。属 `miko-frontend`，动 `compiler/main_ll.miko`。

`P0-STD-002` 的原始描述（「`len` 的 i64 语义在自举后端缺失」）把方向指反了，需要更正（见下一节）。

#### 2.1.3 `len(i64)` 是语义错误还是实现缺口：**语义错误**，基线在 C++ 侧

四份独立证据一致，`len` 的合法实参类型是 `string | array | vec`，**不含 i64**：

| 源 | 位置 | 行为 |
|---|---|---|
| 契约元数据 | `include/miko/Builtins.h:68` | `{"len", 1, "string\|array\|vec", ..., "length is byte-based for strings"}` |
| 静态检查 | `src/sema/Sema.cpp:558-569` | 非 String/Array/Vec → `report("len expects a string, array, or vec, got '<T>'")` |
| 解释器 | `src/runtime/Interpreter.cpp:93-107` | String/Array/Vec 三分支，否则 `throw "len expects a string, array, or vec"` |
| C++ LLVM | `src/codegen/NativeCompiler.cpp:1509-1525` | String/Vec/Array 三分支，否则 `throw "len expects a string, array, or vec"` |

**判定**：

1. `len(1)` 在三引擎的**契约**里都是非法程序。自举后端的错不在于「没lower i64」，而在于「没有前端拒绝 + 后端用了一条『cannot lower』的错误措辞」。
2. **不要给 `len` 补 i64 lowering。** 那会让自举端接受 C++ 两端都拒绝的程序，制造一条**新的**三引擎分歧（而且是「静默取值」型分歧，比报错更坏）。
3. `len(vec)` 才是真实现缺口，但它属于 P0-STD-003 的范畴，且被 002a 的擦除掩盖了真实类型。

> 结论：002 的正确修法是「补前端拒绝（002b，为 `len` 实参做与 `Sema.cpp:565` 同构的类型判定）」+「让后端诊断能说出真实类型（002a）」。两者都**不产出新的 lowering 能力**。

---

### 2.2 P0-STD-003：`vec<T>` 无自举后端支持

#### 2.2.1 根因（实测：自举后端 vec 覆盖 = 0）

| 面 | 证据 |
|---|---|
| `codegen_ll.miko` 的 vec | 全文件 grep `vec` **只有 2 处命中**：`:2146` 注释、`:2160` 诊断字符串。没有 `vec_new/push/pop/set/clear/reserve` 任何分支，也没有 vec 类型映射。 |
| vec 内建的落点 | `lower_builtin_call`（`:2090` 起）无 vec 分支 → 落入普通命名调用路径 → 生成对不存在符号的 `call`（链接期才炸，且指向 `.ll` 而非源行）。 |
| 运行时 | `runtime/` 下 grep `vec` **零命中**。即不存在 `miko_vec_*` ABI。 |
| 声明块 | `ir_runtime_decls`（`:3108-3160`）44 条声明里没有 vec，也没有 `malloc`/`realloc`。 |
| 前端 | `main_ll.miko:2202-2208` 对主树报 `unknown type 'vec'`（实测 `vec_only.stderr`）；但见 §1.2 事实 C，模块内不检查。 |

**这条同时更正 `BUILTIN_SPEC_INVENTORY.md` 的一处误述**：该表 `vec_*` 行的 ABI 列写 `miko_vec_* aggregate path`。实际 `runtime/miko_runtime.c` 里**没有任何 `miko_vec_*` 符号**；C++ 侧的 vec 是在 lowering 内联展开的（`NativeCompiler.cpp:1164-1271` 直接调 libc `malloc`/`realloc`，见 `:336`、`:339`，头部结构 `{len, cap, data}` 由 `:1123-1130` 定义）。因此路线 (a) **不需要**改 `runtime/miko_runtime.c`，也不需要动 GC——只要在 `ir_runtime_decls` 补 `malloc`/`realloc` 两条 libc 声明。这个更正显著降低 (a) 的表面成本，但不改变其结构性成本（见 §3.2）。

#### 2.2.2 缺口规模（C++ 侧已有什么）

`src/codegen/NativeCompiler.cpp` 中 vec 相关实现约 **200 行**，且全部依赖一个真正的类型系统：

| 组件 | 位置 | 自举端对应物 |
|---|---|---|
| `Type::vecOf` / 元素类型解析 | `:222`、`:237`、`:427-428` | 无（`ir_type_for` 是扁平的 `string → string`，不携带元素类型） |
| 头部结构类型 `miko.vec_header` | `:1123-1130` | 无 `%miko.vec_header` 声明能力 |
| 字段取/存 + 元素字节数 | `:1132-1162` | 无（GEP 需要逐元素 size，`ir_type_for` 给不出） |
| `vec_new` | `:1164-1172` | — |
| `vec_push`（3 基本块 + PHI） | `:1174-1220` | `GenState` 只有 `loops`/`ifs` 栈，无通用基本块/PHI 生成原语 |
| `vec_pop` / `vec_set` / `vec_reserve` | `:1222-1271` | — |
| 索引 `v[i]` | `:706-712`、`:1079-1089` | 数组索引有，vec 索引无 |
| `len(vec)` | `:1518-1519` | 见 §2.1 |
| 6 内建分派 + 表达式类型推断 | `:1682-1748`、`:2265-2283` | 无 |

---

### 2.3 P0-STD-004：模块整体 lowering —— 真正的阻断点

#### 2.3.1 根因

`compiler/main_ll.miko:2476-2500` 的 `imp_gather`：

- 扫描主树的 `ImportPath` 行（`:2483`）；
- 对每个被 import 的模块，`parser.parse_program(lexer.lex(read_file(path)))`（`:2490`）**解析整份模块源**；
- 无条件拼成 `out + "Module " + alias + "\n" + sub`（`:2491`）。

然后 `:2520-2521`：

- `imported = imp_gather(tree, "")`
- `generate_ir(imported + "Module program\n" + tree, source_path)`

`compiler/codegen_ll.miko:3732-…` 的 `generate_ir` 是**单趟文本扫描**（`:3760` 主循环），遇到 `Module `（`:3783`）只切换 `state.module` 做名字修饰，遇到 `Function `（`:3804`）就开一个新函数头——**全程没有任何「这个函数被调用过吗」的判断**。

**结论：编译单元边界 = 模块边界，而不是函数边界。** 只要 import 了 `core.string`，`split` 与 `join` 一定被 lower，`len(parts)` 一定在 `codegen_ll.miko:2158` 触发 `exit(1)`，`main` 是否调用它们完全无关。

#### 2.3.2 两个次生放大因素

1. **诊断聚合**：`lower_builtin_call` 的 `len` 分支靠 `exit(1)` 终止进程（`:2161`），不是收集后统一报告，所以第一处失败就吞掉后续上下文；而 `:2160` 的冗余 eprint 又让「一个根因」看起来像「两个缺陷」。`QUALITY_P0_EVIDENCE.md:91` 已记录这个现象（「单独的 `len(i64)` 输入无法只观察到一条缺陷」）。
2. **模块不检查**：§1.2 事实 C。模块完全绕过 `sema` 与 `check_static_rules`，所以缺陷只能在 codegen 阶段以最粗糙的形式暴露。

---

### 2.4 P0-STD-001：合成结果

`P0-STD-001` 不是独立缺陷，而是 004（编译单元粒度）× 003（vec 缺失）× 002a（类型擦除导致误标）的乘积。**只要修好 004，001 的复现集就整体转绿**（见 §4.4），无需 vec 能力。这是本方案最重要的判断，也是路线选择的依据。

---

## 3. `vec<T>` 三条路线比较

### 3.1 先测定依赖强度：`core.string:135/:156` 到底有多紧

`stdlib/core/string.miko` 共 **223 行、22 个 `pub fn`**（`:6 … :221`）。vec 相关引用**全部集中在 2 个函数**：

| 位置 | 语句 | 依赖形态 |
|---|---|---|
| `:135` | `pub fn split(text: string, sep: string): vec<string>` | 返回 vec |
| `:136` | `let parts: vec<string> = vec_new();` | `vec_new` |
| `:138`、`:147`、`:150` | `vec_push(parts, …)` | `vec_push` ×3 |
| `:156` | `pub fn join(parts: vec<string>, sep: string): string` | 形参 vec |
| `:158` | `let count = len(parts);` | **`len(vec)` = P0-STD-002 的真实触发点** |
| `:164` | `out = out + parts[i];` | vec 索引 |

其余 20 个函数（`starts_with` / `ends_with` / `contains` / `index_of` / `is_space_char` / `is_digit_char` / `is_alpha_char` / `trim_start` / `trim_end` / `trim` / `upper` / `lower` / `replace` / `repeat` / `reverse` / `pad_start` / `pad_end` / `string_len` / `string_eq` / `string_concat`）**零 vec 引用**。

**强度判定：数量上窄（2/22 ≈ 9%），但载荷上是承重的。**

- 窄：`import_string.miko`（调用 `starts_with`）与 `import_no_use.miko`（什么都不调用）所走的路径**完全不接触 vec**。
- 承重：`split`/`join` 是 `core.string` 的公开 API，且被旗舰示例 `examples/std_string.miko:12`（`string.split("a,b,c", ",")`）与 `:15`（`string.join(parts, "-")`）使用，`:31`/`:32` 还有第二对，并被 `CMakeLists.txt:615` 的 `PASS_REGULAR_EXPRESSION` 断言（含 `3\nb\na-b-c`）。删/移它们会同时打破 API、示例与测试断言。
- `core.collections` 则是 100% vec（`collections.miko` 全部 16 个 `pub fn` 经 `vec_new/push/set/pop` 实现），无可拆分性。

### 3.2 路线 (a)：给自举 LLVM 后端补 vec runtime 与 lowering

**需要做的事**

1. 类型侧：在 AST 文本层解析 `vec < T >`（尖括号两侧有空格）得到元素类型；为 `ir_type_for`/`ir_type_for_table` 增加 vec → `ptr`（指向 `%miko.vec_header`）分支，并让元素类型**随表达式流动**（当前 `TokResult` 只带一个扁平 `ty` 字符串，需要携带元素类型）。
2. 声明侧：`ir_runtime_decls` 增加 `%miko.vec_header` 与 `declare ptr @malloc(i64)` / `declare ptr @realloc(ptr, i64)`。
3. 内建侧：6 个 `vec_*` 的 lowering。`vec_push`/`vec_reserve` 需要**钻石形基本块 + PHI**，而 `GenState` 只有 `loops`/`ifs` 栈与 `terminated` 标志，没有通用块/PHI 生成原语——这是结构性新增，不是加分支。
4. 索引侧：`v[i]` 的 vec 分支（含边界检查 + 逐元素 size 的 GEP）。
5. `len(vec)`：读头部第 0 字段。

**代价与风险**

- 规模：参照 C++ 侧 ~200 行 + 自举端缺失的类型流动机制，估 **8–12 人日**。
- IR/不动点：若 `malloc`/`realloc` 声明无条件进 `ir_runtime_decls`，则**每一个**生成的 `.ll` 都会多两行 → 全仓库 golden 与不动点一起漂移，且会破坏本方案唯一的强回归判据「无 import 程序的 `.ll` 逐字节不变」。要做成条件发射才行。
- 语义风险：vec 的引用语义（`vec_basics.miko` 里 `let shared = v; vec_push(shared, 7);` 后 `len(v)` 变大）需要与 C++ 侧完全一致；解释器的 `ValueKind::Vec`（`Interpreter.cpp:103-105`）又是无元素类型的运行时 Vec。这是第三套语义。
- **与既定架构决策冲突**：`docs/PROPOSAL_STAGE_CONTRACT.md` §1.3 明确把「补自举端 6 个 `vec_*`」列为**不做**，理由是其阻塞于 `#12` 泛型；§7.3 第 3 条同判（`vec` 缺口与 `examples/vec_basics` 失败同源，须等泛型机制，不宜以特例补齐）。`ROADMAP.md:103` 亦禁止在统一 IR 之前扩面。

### 3.3 路线 (b)：把 `split`/`join` 等 vec 依赖从 `core.string` 编译单元拆出

**b1（物理搬迁）**：把 `split`/`join` 移到新模块（如 `core.strsplit`）。

- 机械成本极低：22 个函数里搬 2 个。
- 但代价落在别处：
  - **破坏公开 API**：`string.split` / `string.join` 消失，`examples/std_string.miko:12/:15/:31/:32` 必须改写，`CMakeLists.txt:615` 的正则必须改（它硬编码了 `a-b-c` 与 `x!y`）。
  - **不解决能力**：vec 依赖只是**搬家**——新模块在自举后端同样编不过，失败点从 `core.string` 移到 `core.strsplit`。唯一收益是「`core.string` 不再被污染」。
  - 需要 Team Lead 批准公开 API 变更（stdlib 是对外表面）。

**b2（逻辑拆分 / 按函数粒度编译单元）**：不动 stdlib 源，改「编译单元边界」本身——只 lower 被引用到的函数（即 §4 的方案）。它达到 b1 的全部收益（`core.string` 的 vec 函数不再被 lower），**且零 API 变更、零 stdlib 改动**，因为 `std_string.miko` 真调用 `split`/`join` 时它们**会被保留**（并因此仍失败——但这是诚实的失败，指向真正用 vec 的那一行）。

### 3.4 路线 (c)：暂不补，改为显式拒绝 + stdlib 不依赖 vec

- **这已经是仓库的既定政策**，不是新提议。`compiler/main_ll.miko:924-931` 的注释写得很清楚：

  > `vec_*` 在 README 5.8 有文档，但 LLVM 后端没有运行时并如实说明。在这里把它们当未知名字拒绝，会用一条误导性诊断替换那条准确的诊断，所以留给后端。

  即「响亮拒绝」是设计意图；`codegen_ll.miko:2160` 的噪音式 `eprint` + `exit(1)` 是该意图的**失败实现**（拒绝得不准、不指名、不分区）。
- 代价：文档与矩阵更新（`BUILTIN_SPEC_INVENTORY.md` 补「自举可下降性」列 + 修正 `miko_vec_*` 误述）；`std_string.miko` / `std_collections.miko` / `vec_basics.miko` 进 `examples` 隔离清单（`ROADMAP.md:712` 已列后两者）。
- 缺口：`split`/`join` 在自举后端仍不可用——但**在 P0 复现集里它们本来就没被调用**，所以不阻塞 001/004。

> 附带发现：`nr_is_vec_api`（`main_ll.miko:927-931`）列了 8 个名字，其中 `vec_get`、`vec_len` **不是真实内建**（`Builtins.h:85-90` 只有 6 个：`vec_new/push/pop/set/clear/reserve`）。这是「内建契约无单一来源」（`BUILTIN_SPEC_INVENTORY.md` 发现 1、`PROPOSAL_STAGE_CONTRACT.md` §7.3 第 2 条）的一个可验证样本，也是路线 (c) 落地时应当顺手收敛的一处。

### 3.5 比较表与推荐

| 维度 | (a) 补 vec | (b1) 物理搬迁 | (b2) 按函数切编译单元 | (c) 显式拒绝 + 矩阵 |
|---|---|---|---|---|
| 改动文件 | `codegen_ll.miko`（R2/R3 占用）+ 可能 `main_ll.miko` | `stdlib/core/string.miko` + 新模块 + 示例 + CMake | **仅** `compiler/main_ll.miko` | docs（+ 可选）`main_ll.miko` |
| 与 R2/R3 冲突 | **高**（同文件、同函数区域） | 无 | 无 | 无 |
| 解除 P0 复现集 | 是 | 是（代价：失败点搬去新模块，且破坏 API） | **是** | 否（单独不足） |
| `split`/`join` 可用 | 是 | 否（换模块仍失败） | 否（调用时报准确错误） | 否（报准确错误） |
| API 破坏 | 无 | **有** | 无 | 无 |
| stdlib 源码改动 | 无 | **有** | **零** | 零 |
| 不动点影响 | 变（且可能全量 golden 漂移） | 变 | 变（仅编译器自身源增量） | 零（纯 docs） |
| 估计人日 | 8–12 | 1–2 + 审批 | **2–3** | 0.5–1 |
| 与 #12 泛型决策 | **违背** | 不违背 | 不违背 | 不违背 |

**推荐：(c) 为主线，(b2) 作为解除 P0 复现集的手段，(a) 明确不做。**

关键理由：**(c) 单独不足，(b2) 让 (c) 变得可接受。** 若只做 (c) 而不做 (b2)，`import core.string` 仍会因模块整体 lowering 而失败——这正是 (b2) 不可替代的原因。做完 (b2) 后，`core.string` 的 20 个非 vec 函数在自举后端全部可用，(c) 的「显式拒绝」只需对**真正被调用的** vec 函数生效，拒绝面从「整库」收缩到「那一个函数」，诊断也能指名到源行。

`(b1)` 不推荐：它用一次公开 API 破坏换取与 (b2) 相同的收益，且不解决能力。

---

## 4. P0-STD-004 的去重 / 按需 lowering 方案

### 4.1 两个候选钩子

| | **钩子 A：`main_ll.miko::imp_gather`** | **钩子 B：`codegen_ll.miko::generate_ir`** |
|---|---|---|
| 位置 | `:2476-2500`，拼接前过滤模块 AST 文本 | `:3783-3818`，遇 `Function` 时按可达集跳过整块 |
| 文件占用 | **空闲**（不在 R2/R3 批次；`RUNTIME_DIAGNOSTICS_EXECUTION_PLAN.md` §"Files in the implementation batch" 只列 `runtime/*`、`compiler/codegen_ll.miko`、`tools/runtime-diag.ps1`、两个 fixture、三份文档） | **被 R2/R3 占用**（`git status` 实测 `M compiler/codegen_ll.miko`；且 `ir_runtime_decls:3136` 已出现 R2 的 `miko_runtime_fail` 声明） |
| 影响 `--self` | **不影响**：`compile_self_to`（`:2540-2553`）走 `combine_modules`，不经 `imp_gather`（§1.2 事实 D） | **影响**：`--self` 也走 `generate_ir` |
| 不动点跨代稳定性 | **保持**：codegen 行为未变，gen1 与 gen2 用同一套 codegen 编译同一份新源 → 哈希相同 | **破坏**：gen1.ll 由**旧** codegen 产出（不过滤，全函数）；gen1 可执行体（新 codegen）编译同一源时**会过滤** → gen2.ll ≠ gen1.ll |
| 与 `bootstrap.ps1` 断言 | 兼容（`:171-178` 要求各代哈希唯一） | **不兼容**：`-Generations 2` 下 `distinct != 1` → 打印 "IR differs between generations" 并计为失败；`gate.yml:176-180` 用 `-Generations 2`，会**直接红** |
| 与 S1 阶段契约 | 相邻但不冲突 | **冲突**：`PROPOSAL_STAGE_CONTRACT.md` §4.2 计划把 `generate_ir` 签名扩为带 `stage_version`；再塞一个过滤开关会二次改签名 |

**钩子 B 的“滞后一代”是硬约束**：若在 `generate_ir` 内做过滤，`--self` 的 gen1/gen2 必然不等，要么把 bootstrap 提到 3 代并改为比较 gen2 与 gen3（需改 `tools/bootstrap.ps1` 与 `gate.yml`，超出任何已批边界），要么放弃。**因此钩子 A 是唯一能在 R2/R3 收口前独立落地、且不动门禁的选择。**

### 4.2 可达性算法（fail-open，保守）

在 `imp_gather` 内，对每个被 import 的模块文本做**函数级引用闭包**，只保留被引用到的 `Function` 块。

**协议事实（来自 §1.2 事实 A 的实测 AST 文本）**：`Program` 在缩进 0，顶层节点（`Import` / `Function` / `Struct` / `Enum` / `Const`）在缩进 2，子节点在缩进 4；行尾可带 `@<line>` 位置标记。因此「一个 `Function` 块」= 缩进 2 的 `Function <name>` 行起，到下一个缩进 ≤ 2 的行为止。

**算法（不变量优先）**

1. **主树永不过滤**：`imported + "Module program\n" + tree` 里的 `tree` 原样保留。
2. **收集限定引用**：在主树与所有**已保留**的模块函数文本里，扫 `Call <alias> . <name> ( …` 与 `Callee <alias> . <name>` 两种形态（实测形态：`Callee print @3`、`Call string . starts_with ( "miko" , "mi" )`，点号两侧带空格）。
3. **种子集**：模块 m 的 `R_m` = 第 2 步中 `alias_m . n` 命中的函数名集合。
4. **闭包**：对每个已保留函数 f，收集其函数体内**未限定**出现的调用名（`Call <name> ( …`），把同模块内同名函数加入 `R_m`；重复直到不再增长。
5. **发射**：保留模块 m 的所有**非 `Function` 顶层节点**（`Import`/`Struct`/`Enum`/`Const`——结构体与枚举可能被保留函数引用，且它们本来就被 `collect_structs`（`codegen_ll.miko:1105`）/`collect_enums`（`:1045`）全局收集，保留无副作用），加上 `R_m` 中的 `Function` 块。若 `R_m` 为空，整个 `Module <alias>` 段不发射。
6. **fail-open（安全阀）**：若某个已保留函数体内出现一个调用名，既不是 43 个内建之一、也不是本模块函数名、也不是任何模块的限定形态——**则回退为保留该模块全部函数**（等价于今天的行为），不报错、不猜测。方向必须永远是「多保留」，因为少保留的后果是链接期 `undefined value '@x'`，而多保留的后果只是回到现状。
7. **重名前提**：miko 无重载（形参表见 `main_ll.miko:934-966` 的 `name|count` 一函数一行），故「名字 → 函数」在模块内是 1:1，按名字做闭包是安全的。

### 4.3 对不动点与编译时间的代价

**不动点**

- 任何 `compiler/*.miko` 的源码改动都会改变编译器自身 IR → **不动点数值必然变化**，这是既有事实（`PROPOSAL_FRONTEND_REJECTION.md:286` 已记录同一结论）。本方案不试图保持 `FAFD73FC5B317FF3`。
- 但必须保持**跨代稳定性**：`tools/bootstrap.ps1:171-178` 要求各代哈希唯一。钩子 A 满足（codegen 未变，仅编译器源码文本变化 → gen1 与 gen2 用同一 codegen 编译同一源 → 同哈希）。这是钩子 A 相对 B 的决定性优势，也是验收里必须显式检查的一项。
- **本方案最有力的回归判据**：对**不带 import 的程序**，`imp_gather` 返回空串，`generate_ir` 的输入与今天逐字节相同 → **生成的 `.ll` 必须逐字节不变**。这覆盖 `tests/diff` 全部 **34** 个用例与 `examples/*_error.miko` 全部 **11** 个负例（合计 45，与 `MATURITY.md:9` 的 45/45 一致；见 §1.3 更正 1）。若任何一个变了，说明改动越界（例如误动了 `ir_runtime_decls` 或 `generate_ir`），必须回滚重做，不得更新期望值。

**编译时间**

- 增量成本：每个被 import 的模块多一次函数级文本扫描 + 闭包迭代（迭代深度 = 模块内调用链深度；`core.string` 实测链深 2，如 `trim → trim_end → trim_start`）。规模在百行量级，相对 `:2490` 已有的 `lex + parse_program` 是低阶项。
- 减量收益：lowering 面从「22 个函数」降到「1 个」时，`generate_ir` 的主循环（`:3760`）与 `collect_funcs` 的工作量同比下降——**净效果对 import 程序是更快**。
- 最坏情况：一个真实被大量引用的模块（如某 package 的主模块）几乎全保留，成本回到现状 + 一次扫描。

### 4.4 效果预测（可验收）

| 输入 | 今天 | 仅做钩子 A 之后 | 说明 |
|---|---|---|---|
| `import_no_use.miko` | exit 1，两行 stderr | **exit 0**；`.ll` 不含任何 `@string__` 符号 | `R_String` 为空 → 整段不发射 |
| `import_string.miko`（调 `starts_with`） | exit 1 | **exit 0**；`.ll` 含 `@string__starts_with`，不含 `@string__split` / `@string__join` | `starts_with` 无 vec 依赖 |
| `import_vec.miko`（import `core.collections`，不调用） | exit 1 | **exit 0**；不含 `@collections__` 符号 | 空种子 |
| `std_string.miko`（真调 `split`/`join`） | exit 1 | **仍 exit 1**，且**诊断仍是现有两行**（N1 不动 codegen）；要变成「指名 `stdlib/core/string.miko:135/:156` 且只一条」的准确拒绝，需 N3 的拒绝措辞或 L1 | 诚实失败；属 §3 路线 (c) 的记录范围 |

前三行就是 P0-STD-001 的完整复现集 → **004 的修复即为 001 的关闭**。

---

## 5. 推荐方案（汇总）

| 编号 | 缺陷 | 处置 | 落在哪个文件 | 依赖 |
|---|---|---|---|---|
| P0-STD-004 | 模块整体 lowering | **钩子 A**：`imp_gather` 内函数级可达性闭包，fail-open | `compiler/main_ll.miko` | 无（可与 R2/R3 并行） |
| P0-STD-001 | 合成 | 随 004 关闭；补 import 用例进门禁 | `tests/diff/*`（+ 可选新工具） | N1 |
| P0-STD-002b | `len` 前端一致性 | 在 `check_static_rules` 内为 `len` 实参做 `string\|array\|vec` 判定，措辞对齐 `Sema.cpp:565` | `compiler/main_ll.miko` | N1 之后（同文件串行） |
| P0-STD-002a | 诊断误标 / 类型擦除 | `len` 分支按**真实类型文本**分区诊断（vec / 标量 / 形状未知各一条），删除 `:2160` 的无条件冗余行 | `compiler/codegen_ll.miko` | **R2 + R3 收口后**（唯一触碰该文件的批次） |
| P0-STD-003 | vec 缺失 | **路线 (c)**：显式拒绝（指名到函数与源行）+ 能力矩阵 + 隔离清单；不做 (a) | docs（+ 拒绝措辞随 002a 或 N3 落地） | N1（使拒绝面收缩到真正被调用的函数） |

**明确不做**：给 `len` 加 i64 lowering（会造成新的三引擎分歧）；补自举 vec runtime（违背 `PROPOSAL_STAGE_CONTRACT.md` §1.3 与 §7.3）；物理搬迁 `split`/`join`（用 API 破坏换同样收益）。

---

## 6. 批次拆分

**约束声明**：`compiler/codegen_ll.miko` 在 R2/R3 收口前不可改。下列 N 批次全部**不碰**该文件；唯一触碰它的是 L1，且 L1 排在 R2 与 R3 之后。

| 批次 | 名称 | 文件 | IR / 不动点 | stdlib 影响 | 依赖 | 回滚 |
|---|---|---|---|---|---|---|
| **N0** | 基线留档 | 无（只采集） | 无 | 无 | 可与 R2/R3 完全并行 | 丢弃报告 |
| **N1** | 004 按需 lowering（钩子 A） | `compiler/main_ll.miko`（`imp_gather` + 新增辅助函数） | 不动点数值变；**跨代仍稳定（gen1==gen2）**；**无 import 程序的 `.ll` 逐字节不变** | **零改动**（这是验收硬项） | 无 R2/R3 依赖。需与 S1（阶段契约，将改 `main_ll.miko:2511/2513/2521/2542`）**协调先后**；建议 N1 先落 | revert 单 commit；`imp_gather` 回到无条件拼接，行为即刻回现状 |
| **N2** | 002b `len` 前端拒绝 | `compiler/main_ll.miko`（`check_static_rules`）+ 新用例 | 不动点再变；跨代稳定；仅影响非法 `len` 输入的**报错时机**（今日也是错，只是更晚） | 零改动 | N1（同文件串行） | revert 单 commit |
| **N3** | 003 路线 (c) 落地 | `docs/BUILTIN_SPEC_INVENTORY.md`（补「自举可下降性」列 + 修正 `miko_vec_*` 误述）、`docs/MATURITY.md`、`ROADMAP.md`、隔离清单 | **无**（纯文档，不动源码） | 零改动 | N1（拒绝面收缩后再定稿）；可与 N2 并行 | revert 单 commit |
| **L1** | 002a 诊断分区 + 类型保真 | `compiler/codegen_ll.miko`（`lower_builtin_call` 的 `len` 分支、`ir_type_for` 调用点的类型文本传递） | 不动点变；**无 import 且无 `len` 误用的程序 `.ll` 应逐字节不变** | 零改动 | **R2 已并、R3 已并**、N1 已并；若 S1 先落，需复核 `generate_ir` 签名与行号 | 分层 revert：先退诊断分区（恢复单行措辞），再退类型传递 |
| **L2** | （不做）vec 自举能力 | — | — | — | 阻塞于 `#12` 泛型 | — |

**N1 与 N2 的顺序**：同处 `compiler/main_ll.miko`，必须串行且 N1 在前——否则 N2 的 `len` 拒绝会在「模块整体 lower」的旧边界下被模块内代码绕过，无法验收。

**L1 的前置条件要现场复核**：R3（`dwarf_finish`）与 R2（`emit_runtime_check`）都改 `codegen_ll.miko`，行号会漂（参照：`PROPOSAL_STAGE_CONTRACT.md:128` 引用的 vec 拒绝行是 `:2148`，当前工作树实测已是 `:2160`，漂移 12 行）。L1 的动工前置动作是**重新定位 `len` 分支与 `ir_runtime_decls` 的当前行号**，不得沿用本文行号直接打补丁。

**N1 的实现边界（明确排除）**：不改 `stdlib/core/*.miko` 任何一个字节；不改 `codegen_ll.miko`；不改 `generate_ir` 签名；不改 `tools/bootstrap.ps1` 与 `.github/workflows/*`；不改 `release.yml` 的不动点钉值。

---

## 7. 验收矩阵

### 7.1 N0 基线采集（无源码改动）

| 项 | 命令 | 通过标准 |
|---|---|---|
| 三引擎基线 | `pwsh -NoProfile -File tools/p0-baseline-snapshot.ps1 -RepoRoot . -Out out/p0-n0/`<br>（手工等价命令见下） | 记录 6 个输入的 exit/stdout/stderr 与 SHA256 |
| 手工等价 | `& build-vs-llvm/Release/miko.exe --run out/p0-evidence/import_string.miko`<br>`& build-vs-llvm/Release/miko.exe out/p0-evidence/import_string.miko --compile --emit-ir -o out/p0-n0/cpp-llvm.ll`<br>`& dist/miko.exe --emit-ir out/p0-evidence/import_string.miko out/p0-n0/self` | 前两条 exit 0；第三条 exit 1（两行 stderr） |
| 不动点基线 | `pwsh -NoProfile -File tools/bootstrap.ps1 -RepoRoot . -Generations 2` | 记录 gen1/gen2 哈希与字节数；预期首个 16 位 ≠ `FAFD73FC5B317FF3`（因 R2 已改 codegen） |

### 7.2 N1 验收（P0-STD-004 / 001）

| # | 项 | 命令 | 通过标准 |
|---|---|---|---|
| A1 | 空引用不阻断 | `& dist/miko.exe --emit-ir out/p0-evidence/import_no_use.miko out/p0-n1/import_no_use` | **exit 0**；`.ll` 中 `@string__` 出现次数 = **0** |
| A2 | 部分引用只 lower 被引用者 | `& dist/miko.exe --emit-ir out/p0-evidence/import_string.miko out/p0-n1/import_string` | **exit 0**；含 `@string__starts_with`；**不含** `@string__split`、`@string__join` |
| A3 | 集合模块空引用 | `& dist/miko.exe --emit-ir out/p0-evidence/import_vec.miko out/p0-n1/import_vec` | **exit 0**；不含 `@collections__` |
| A4 | **无 import 程序零字节漂移** | 对 `tests/diff/*.miko` 逐个分别用改动前/后编译器 `--emit-ir`，比对 `.ll` 的 SHA256 | **全部 34 例逐字节相同**（不符即越界，回滚） |
| A5 | 负例零字节漂移 | 对 `examples/*_error.miko`（**11 例**）同 A4 | 全部一致 |
| A6 | 不动点跨代稳定 | `pwsh -NoProfile -File tools/bootstrap.ps1 -RepoRoot . -Generations 2` | 打印 `IR fixed point holds across 2 generations`；记录新哈希 |
| A7 | 真调用 vec 者诚实失败 | `& dist/miko.exe --emit-ir examples/std_string.miko out/p0-n1/std_string` | **exit 1**（N1 不改变该失败）；仅要求「N1 未使失败面扩大」，不要求措辞改善 |
| A8 | stdlib 零改动 | `git diff --stat -- stdlib/` | 空输出 |
| A9 | 代码位面 | `git diff --stat` | 仅 `compiler/main_ll.miko` + 新增测试/工具/文档 |

### 7.3 N2 验收（P0-STD-002b）

| # | 项 | 命令 | 通过标准 |
|---|---|---|---|
| B1 | `len(1)` 被前端拒绝 | `& dist/miko.exe --emit-ir out/p0-evidence/len_i64.miko out/p0-n2/len_i64` | exit 1；stderr 含 `len expects a string, array, or vec`（与 `Sema.cpp:565` 同构）；**不再**出现 `cannot lower`；**不再**出现 vec 行 |
| B2 | 合法 `len` 不回归 | `& dist/miko.exe --emit-ir out/p0-evidence/len_string.miko out/p0-n2/len_string` | exit 0；`.ll` 与改动前**逐字节相同** |
| B3 | 静态诊断形式 | 新用例进 `tools/static15.ps1` 规则集（若适用） | 携带 `file:line:col` + 插入符 |
| B4 | 三引擎一致 | 新增 `tests/diff/35_len_scalar.miko` + `.reject` | interp / cpp / self **三端一致拒绝** |

### 7.4 N3 验收（P0-STD-003 路线 c）

| # | 项 | 通过标准 |
|---|---|---|
| C1 | 能力矩阵有「自举可下降性」列 | `BUILTIN_SPEC_INVENTORY.md` 中 6 个 `vec_*` 明确标为「自举后端不支持」，且 `len` 行注明「vec 形态不支持」 |
| C2 | 误述修正 | `miko_vec_*` 表述改为「lowering 内联展开，无 runtime 符号（`NativeCompiler.cpp:1164-1271`）」 |
| C3 | 隔离清单 | `std_string.miko`（vec 路径）、`std_collections.miko`、`vec_basics.miko` 显式列入，条目数被断言（沿用 `PROPOSAL_STAGE_CONTRACT.md` §4.5 的计数机制） |
| C4 | 零源码改动 | `git diff --stat -- compiler/ runtime/ stdlib/` 为空 |

### 7.5 L1 验收（P0-STD-002a，R2/R3 之后）

| # | 项 | 通过标准 |
|---|---|---|
| D1 | vec 形态说出 vec | `len(vec)` 的诊断含 `vec`，不含 `'i64'`，且只有**一条** |
| D2 | 标量形态说出标量 | `len(1)` 诊断与 B1 同构（若 B1 已在前端拦截，则 D2 退化为「后端兜底路径措辞正确」单元级验证） |
| D3 | 冗余行消失 | 任何单一输入不再同时产生「len 类型错」与「vec 不支持」两行（含 `import_no_use`） |
| D4 | 无回归 | A4/A5 的字节比对重跑；A6 不动点跨代稳定 |
| D5 | 与 R2/R3 共存 | 运行 `pwsh -File tools/runtime-diag.ps1`（R4 交付后）仍全绿 |

### 7.6 门禁与交付边界

- `tools/difftest.ps1` 需要 **clang 与 gcc 同时在 PATH**（`:75-76`），且 `Run-Self`（`:188-207`）会实际链接。当前 Windows 环境的 clang 临时文件权限问题（P0-STD-005）会让它失败在链接阶段，与本次代码改动无关。**因此 N1/N2 的验收以 `--emit-ir` 的 IR 级判据为准**（§7.2 A1–A7），difftest 全量放在 P0-STD-005 清除后进行；按 `RUNTIME_DIAGNOSTICS_EXECUTION_PLAN.md` §"Exit-code and environment classification"，环境不可用应归 `78`，不得记作缺陷。
- **新增的 import 覆盖**（补 `P1-COV-001` 的零覆盖）：建议 N1 一并加 `tests/diff/35_import_unused.miko`（import `core.string` 但不调用，期望输出与 A1 同构）与 `tests/diff/36_import_string_used.miko`（调用 `starts_with`/`trim`）。**不要**加 `split`/`join` 的 diff 用例——difftest 要求三引擎一致（`:250-273`），而自举端按路线 (c) 不支持，用例会永久失败；vec 的能力缺口应由 N3 的矩阵与隔离清单表达，不由 diff 用例表达。
- 不动点钉值（`release.yml` ≈ `:287-301`，`FAFD73FC5B317FF3`；`docs/MATURITY.md:10`）**不在本方案任何批次内更新**。按 `RUNTIME_DIAGNOSTICS_EXECUTION_PLAN.md` §"Rollback layers" 的既有纪律，钉值只在单独审批的 release/CI 批次里随对应 IR 实现一起移动。

---

## 8. 风险与回滚

### 8.1 风险表

| # | 风险 | 概率 | 影响 | 缓解 |
|---|---|---|---|---|
| 1 | 可达性分析**少保留**函数 → 链接期 `undefined value '@x'` | 低 | 高 | fail-open（§4.2 步骤 6）：任何无法归类的调用名一律回退「保留整模块」。方向只允许「多保留」。A1–A3 三个 import 复现 + A4/A5 字节比对双向兜底 |
| 2 | 文本级匹配误判（点号两侧空格、位置标记 `@N`、字符串字面量里出现 `Call …` 形状） | 中 | 中 | 复用既有 `find_char_outside_quotes`（`main_ll.miko:157`）做引号盲扫；限定位面为「缩进 2 的 `Function` 块」而非全文；fail-open 兜底 |
| 3 | 模块内互相调用导致误删 | 中 | 中 | §4.2 步骤 4 的同模块未限定名闭包；`core.string` 实测链深 2（`trim→trim_end→trim_start`），闭包迭代覆盖 |
| 4 | 不动点数值变化被误判为「语义被改」 | **高（必然）** | 中 | 任何 `compiler/*.miko` 改动都会改自身 IR（`PROPOSAL_FRONTEND_REJECTION.md:286` 同结论）。判据换成更强的一条：**无 import 程序 `.ll` 逐字节不变**（A4/A5）+ **跨代稳定**（A6） |
| 5 | 与 S1（阶段契约）同文件冲突 | 中 | 中 | S1 计划改 `main_ll.miko:2511/2513/2521/2542`，与 N1 的 `:2476-2500` 相邻。N1 先落并保持 commit 粒度小；S1 动工时以 `imp_gather` 新签名为准 |
| 6 | L1 与 R2/R3 行号漂移导致补丁错位 | **高** | 中 | 实测已漂 12 行（`:2148` → `:2160`）。L1 动工第一步是重新 `grep` 定位，不沿用本文行号 |
| 7 | 模块级 sema 缺位（§1.2 事实 C）使模块内静态错误仍不可见 | 高（既存） | 中 | 本方案不扩大该缺口，也不趁机修它（属 S1/前端批次）。N1 只做可达性，不做模块 sema |
| 8 | 用户已有程序依赖「import 即 lower 全部」的隐性行为 | 低 | 低 | 未调用函数的消失不改变可观察语义；若某程序靠副作用函数「被 lower 就算数」，本就不成立（未调用的函数不执行） |
| 9 | 编译时间退化的最坏情形（大模块近全保留） | 中低 | 低 | 成本为一次文本扫描 + 闭包；相对已有 `lex+parse`（`:2490`）是低阶项。可在 A1–A3 顺带记录耗时 |

### 8.2 回滚

**逐层独立，反向回退。**

| 层 | 回滚动作 | 影响面 | 成本 |
|---|---|---|---|
| N1 | revert 单 commit | `imp_gather` 回到无条件拼接；`import core.string` 立即回到 exit 1。不动点回退到 N0 记录值 | 近零 |
| N2 | revert 单 commit | `len(1)` 重新变成「codegen 期报 cannot lower」 | 近零 |
| N3 | revert 单 commit | 矩阵/文档回到无「自举可下降性」列；无源码影响 | 零 |
| L1 | 分两小步 revert：①先退诊断分区（恢复单行措辞）②再退类型文本传递 | 回到 R3 收口时的诊断行为 | 低 |

**紧急回滚判据**（任一成立即回滚 N1，不带病前进）：

1. A4 或 A5 出现任何一例 `.ll` 字节漂移且 30 分钟内无法定位；
2. A6 报告跨代哈希不等；
3. 出现任何链接期 `undefined value '@…'`，且 fail-open 未能兜住；
4. `git diff --stat -- stdlib/` 非空（说明越界改了库）。

**不可回滚项**：无。本方案不改磁盘格式、不改 ABI、不改 runtime、不改公开 API、不迁移数据。

---

## 9. 待 Team Lead 决策

1. **是否接受「按函数粒度编译单元」作为 P0-STD-004 的修复方式**（钩子 A，仅 `compiler/main_ll.miko`），而不是在 `generate_ir`（R2/R3 占用且破坏不动点跨代稳定）内做。
2. **是否接受 vec 走路线 (c)**：`split`/`join` 在自举后端保持不支持，以「指名到函数的准确诊断 + 能力矩阵 + 隔离清单」表达，不补 vec runtime，等待 `#12` 泛型。若要求 `std_string.miko` 必须通过，则必须转入路线 (a)（8–12 人日，且违背 `PROPOSAL_STAGE_CONTRACT.md` §1.3）。
3. **是否接受不动点数值变化**：N1 起 `FAFD73FC5B317FF3` 必然改变（R2 已使其改变）。本方案不更新 `release.yml` 钉值，需明确「钉值更新」留给单独的 release/CI 批次。
4. **是否接受把 `len(1)` 判为语义错误**（即不为 `len` 增加 i64 lowering），与 `Sema.cpp:565`、`Interpreter.cpp:97-106`、`NativeCompiler.cpp:1515-1524`、`Builtins.h:68` 四处基线保持一致。

**建议**：四项全部接受，按 N0 → N1 → (N2 ∥ N3) → L1（R2/R3 后）推进；N1 单独一个 PR（它是唯一解除发布阻断的批次），N2/N3 各自独立 PR，L1 等 R2/R3 收口后另开。
