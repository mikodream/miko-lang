# P0-STD-003 方案 —— self 后端的 `vec<T>`：该支持到哪一档，以及为什么

**状态：方案阶段，零实现代码。`compiler/`、`runtime/`、`src/` 未改动。**

本文回答 Lead 的四个问题。**核心结论与 Lead 的倾向一致（缩小范围），但依据和三档边界是我实测出来的，
其中有一条推翻了我自己先前的理解。**

---

## 0. 先读这一条：**self 现在连 `vec<i64>` 都拒绝，而 cpp 支持它**

Lead 的表述是「cpp 侧现在只支持前两类（无指针 / string）」。这句话对 cpp 成立，但**对 self 不成立**：

```
self 后端：
  vec<i64>      → error: vec<T> is not available in the self-hosted backend (P0-STD-003)
  vec<string>   → error: 同上，逐字相同

cpp 后端：
  vec<i64>      → pass，输出 1
  vec<string>   → pass
  vec<f64>      → pass
  vec<bool>     → pass
  vec<Node{name:string,n:i64}>  → error: not GC-safe yet ... only string elements and
                                   pointer-free elements are wired up so far
  vec<vec<i64>> → error: 同上
```

**两个后端的差距不是"一档"，是"全部"。** self 的拒绝在所有元素类型上是同一个分支，
不区分元素类型（`compiler/main_ll.miko:2796` 的 `if want == "vec"`）。

**而且编译器里 `"vec"` 这个字符串只出现在那一处**（我 grep 过 `compiler/*.miko`）。
也就是说 self 后端**没有 vec 的类型表示**——元素类型 `string` 在拒绝之前就已经丢了。

**机制查实了，而且它是"顺带"丢的**（`compiler/main_ll.miko` 的 `tc_declared_type`）：

```miko
fn tc_declared_type(type_text: string): string {
    ...
    let space = find_char_in(t, 0, ' ');
    if space < len(t) {
        return substring(t, 0, space);      // ← 在第一个空格处截断
    }
    return t;
}
```

声明类型在 tree 里是**带空格渲染**的（同文件 `:1542` 的注释：
`The tree renders the declared type as '[ i32 ; 2 ]'`），所以 `vec<string>` 到手是
`vec < string >`，按空格截断就该返回 `vec` —— 于是 `if want == "vec"` 命中，
给出那句诊断，**元素类型 `string` 从这一刻起就不存在了**。

**但文本形态不止一种，而我开工前补测才发现**（这一条修正了本方案初稿的"按空格截断"这个
过窄的描述）：

| 写法 | 实测渲染 | 走到哪条诊断 |
|---|---|---|
| `vec<string>` 变量声明 | `vec < string >` | P0-STD-003（`:2786`） |
| `vec<i64>` 变量声明 | 同上，报成裸 `vec` | P0-STD-003 |
| `vec<string>` 返回类型 | `vec < string >` | P0-STD-003 |
| **`vec<vec<i64>>` 返回类型** | **`vec<vec<i64>>`（无空格）** | **`codegen_ll: unknown type ... cannot lower`** ← 另一条路 |

**所以 A 的分支不能按空格切，要「找到第一个 `<` 再配平到匹配的 `>`」。**
而且 `vec<vec<i64>>` 现在走的是**另一条诊断**（`codegen_ll`，不是 P0-STD-003）——
**同一个"不支持"有两种说法**，这正是 §3.4（诊断逐字一致）要抓的，
也是 E 项要统一的两个入口。

> **这一条决定了方案的性质**：P0-STD-003 不是「补一个 codegen 函数」，
> 而是「让 `tc_declared_type` 不再把一个带参数的复合类型截成一个裸名字，
> 再决定为哪些元素类型生成代码」。
> **前一半是类型表示的事**（`main_ll.miko` 的 `want == "vec"` 那个判断要换成一个能
> 携带元素类型的值），后一半才是 codegen。
>
> 顺带一条：`tc_declared_type` 对数组有专门处理（`[ i32 ; 2 ]` → `i32`），
> **对 `vec<T>` 没有**。两个容器类型走了两条路，一条有元素类型、一条没有。

---

## 1. 四个问题

### 1.1 问题一：`vec<T>` 在 self 上要做到哪一档？

**三档，按「元素里有没有托管指针」分。** 这不是我的分类——它是 cpp 侧已经用诊断写出来的分类：

```
error: vec<Node> is not GC-safe yet: an element that holds managed pointers needs a
per-type scan callback, and only string elements and pointer-free elements are wired
up so far.
```

| 档 | 元素类型 | 需要什么 | cpp 现状 |
|---|---|---|---|
| **A** | 无指针（`i64`/`f64`/`bool`/无指针 struct） | 只要 buffer，不需要 scan | **支持** |
| **B** | `string` | buffer + 一个通用的 `miko_gc_scan_vec` | **支持** |
| **C** | 含指针的 struct / 嵌套 `vec` | **每种类型一个 scan callback** | **明确拒绝，有诊断** |

**self 该做到哪一档：A + B。** 理由见 §2。

### 1.2 问题二：`per-type scan callback` 怎么生成？有没有更小的路？

**有，而且 cpp 已经走过：只做 A + B，C 明确拒绝。**

**为什么 C 是大工程**（不是懒，是量级）：

`vec<T>` 的元素缓冲区是普通 `malloc` 内存，收集器**不扫**（`docs/PERF_FINDINGS.md` F5）。
所以 `vec<string>` 能工作，是因为有一个**与 T 无关**的统一回调：缓冲区里全是 8 字节指针，
走一遍 `mark(each)` 即可（`runtime/miko_runtime.c` 的 `miko_gc_scan_vec`）。

而 `vec<Node>` 要的不是这个。它需要知道 **Node 内部每个指针字段的偏移**：

```
struct Node { name: string, n: i64 }     → 偏移 0 是 string，偏移 8 是 i64
```

**每种含指针的元素类型都要生成一个不同的回调**，且：
- 要处理嵌套（`vec<vec<i64>>` 的元素本身是 vec header，要走另一个回调）；
- 要在 codegen 里维护「类型 → 回调符号」的映射；
- 要对**泛型实例化**做同样的事（`collections.miko` 的 map 是泛型结构）；
- self 后端还要在**自举**中生成这些回调 —— 即"miko 编译 miko 编译用户的 vec"。

**这是一个独立的工程，不该塞进 P0-STD-003。** Lead 的倾向正确。

### 1.3 问题三：能力边界怎么表达？—— 一张表

**关键：边界必须按元素类型分岔，一句"支持/不支持"说不清。** 这与 cpp 侧的既有做法一致。

| 元素类型 | self 目标 | 依据 |
|---|---|---|
| `i64`, `f64`, `bool`, `char`, 无指针 struct | **支持**（档 A） | 不需要 scan |
| `string` | **支持**（档 B） | 有通用 `miko_gc_scan_vec` |
| 含指针的 struct | **明确拒绝 + 诊断**（档 C） | 需 per-type callback |
| `vec<...>` 嵌套 | **明确拒绝 + 诊断**（档 C） | 同上 |
| 泛型 `T`（未实例化） | **明确拒绝 + 诊断** | 无法在泛型体里决定 |

**诊断文本要照抄 cpp 的形状**（`... is not GC-safe yet: ... needs a per-type scan callback`），
因为两个后端对**同一个程序**应当给**同一句话**。这本身是一条判据（§3.4）。

### 1.4 问题四：判据

见 §3。核心三条：`collections.miko` 与 `string.miko` 在 self 上 exit 0 且 IR 合法；
现有 `backends=` 排除 self 的用例逐个判定能恢复还是仍是边界；两个后端的拒绝诊断逐字一致。

---

## 2. 为什么是 A + B，不是 A + B + C

### 2.1 证据：stdlib 实际只用了 A 和 B

我把 `stdlib/**/*.miko` 里所有 `vec<T>` 的元素类型数了一遍：

| 元素类型 | 出现次数 | 档 |
|---|---|---|
| `string` | **8** | B |
| `i64` | **1** | A |
| `T`（泛型） | **1** | — |

**那个 `T` 不是代码**——它是 `collections.miko:1` 的注释：`// collections.miko - map types built on vec<T>`。
唯一的 `i64` 是 `collections.miko:16` 的 struct 字段 `values: vec<i64>`。

> **stdlib 里真实存在的 `vec<T>` 只落在 A 和 B 两档。**
> **做 C 档对"自举编译器编自己的标准库"这个目标收益为零。**

这是"A+B 足够"最硬的依据：**不是"先做简单的"，是"目标要求的全部"**。

### 2.2 证据：C 档的拒绝已经被单独测试过，且是**有意的**

`tests/diff/44_vec_struct_element_rejected.miko` 的记录：

> The refusal is not a claim that the language cannot express this - it is a statement that
> this backend cannot yet make it safe, so it **declines rather than corrupts**.

以及它测到的实际后果（在 cpp 上，未拒绝时会怎样）：

> 64 items pushed, 200k strings churned, then read back gave a total of **376 instead of 175**
> and `xs[1].name` of **136589 instead of "7"`. **One collection was enough.**

**这不是"还没做"，是"做了会坏，所以拒绝"。** 把 C 档塞进本轮，风险是把一个已验证的
"拒绝"变成一个未验证的"支持"。

---

## 3. 判据

### 3.1 主判据：两个 stdlib 模块在 self 上 exit 0 且 IR 合法

```
self 编译 stdlib/core/collections.miko  → exit 0，产出 .ll
self 编译 stdlib/core/string.miko       → exit 0，产出 .ll
```

**现状实测（这一条现在必红）**：

```
collections.miko → error: function returns 'string' but 'return' supplies 'vec < string >'
                   at collections.miko:108
string.miko      → error: vec<T> is not available in the self-hosted backend (P0-STD-003)
                   at string.miko:172
```

**这两条失败原因不同，必须分开修** —— 见 §3.2。

### 3.2 一个必须分开处理的事实：两个模块的失败**不是同一个原因**

`string.miko:172` 是 §0 说的 vec 拒绝。**但 `collections.miko:108` 不是**：

```miko
// collections.miko
pub fn map_get(m: StringMap, key: string): string {
    let index = map_find(m, key);
    if index < 0 { return ""; }
    return m.values[index];          // ← 108 行
}
```

`m.values` 的类型是 `vec<string>`，`m.values[index]` 应当是 `string`。
报错说「返回 `vec<string>` 但声明返回 `string`」⇒ **self 把 `m.values[index]` 推断成了整个 `vec<string>`**，
而不是元素类型。

> **所以 `collections.miko` 缺的不只是 vec codegen，还有一个"索引 vec 得到元素类型"的推断规则。**
> 这条规则即使在 A 档（`vec<i64>`）也需要 —— `collections.miko:16` 就有 `values: vec<i64>`。

**这一条我单独做了最小复现来确认**（`out/tp0/isolate.miko`）：一个 `vec<i64>`，
把 `v[0]` 当作 `i64` 返回：

```miko
fn first(v: vec<i64>): i64 {
    return v[0];
}
```

```
self: error: function returns 'i64' but 'return' supplies 'vec'
                          ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
```

**`v[0]` 被类型化成 `vec`，不是 `i64`。** 与 `collections.miko:108` 的
`vec < string >` 是同一个形态的两个实例。

> **这条与 codegen 完全无关**：它是类型推断的问题，**在任何一档 vec 支持上都会挡住 stdlib**。
> 所以 §4 的 B 项（索引推断）不是"顺手一起做"，它是 `collections.miko` 编过的**必要前提**，
> 而且可以独立于 A/C/D 完成、独立验证。

**判据必须把这两件事分开**，否则修好 vec codegen 之后 `collections.miko` 仍然红，
而报告会写成"vec 支持了但 stdlib 还是编不过"，没人知道第二个原因是什么。

### 3.3 现有 `backends=` 排除 self 的用例：逐个判定

`tests/diff` 里涉及 `vec` 的 6 个用例，全部在注释里写明排除 self（原因都是 P0-STD-003）：

| 用例 | 目标 | 本轮后 |
|---|---|---|
| `43_vec_string_across_gc` | `vec<string>` 跨 GC | **恢复 self**（档 B）。但它现在在 cpp 上是 T84 缺陷，间歇红 |
| `46_vec_struct_interp_runs_it` | `vec<struct>` 只在 interp | **仍是边界**（档 C） |
| `44_vec_struct_element_rejected` | `vec<struct{string}>` 必须被拒 | **保持拒绝**，但理由从"没有 vec"变成"档 C 不支持" |
| `45_vec_string_array_element_rejected` | 同上，数组形状 | 同上 |
| `47_stringmap_across_gc` | `StringMap`（内部 `vec<string>`） | **恢复 self**（档 B） |
| `t4c_53_vec_arith_rejected` | vec 算术被拒 | 保持 |

**`43` 和 `47` 恢复后有一个陷阱**：它们**在 cpp 上现在就是 T84 那个 GC 可见性缺陷的受害者**
（`47` 间歇 `RUN`）。恢复 self 会让它们多一个后端，而**那个后端可能立刻红** ——
这不是本轮引入的问题，但会让本轮的门禁读数变得难读。**必须在报告里预先写清。**

### 3.4 反向约束：两个后端的拒绝诊断必须逐字一致

```
对 vec<Node{string}>，cpp 与 self 的 error 文本必须相同（或至少在语义上指同一件事）
```

**理由**：同一个程序在两个后端给两句不同的话，读的人会以为是两个问题。
cpp 侧已经有正确的诊断形状（`... is not GC-safe yet: ... needs a per-type scan callback`），
self 应当照抄，而不是自己发明一句。

**这条能红**：只要 self 沿用现在那句 `vec<T> is not available ...`，它就与 cpp 不一致。

### 3.5 不许做的事

- **不许为了"编过"而静默降级**（例如把 `vec<string>` 当成 `vec<i64>` 编）——
  那就是 T84 那个缺陷的同类：**快/过了，因为少做了一件事**；
- **不许把 C 档的拒绝放宽成"能编就编"** —— `44` 记录了后果（376 vs 175）；
- **不许改 `runtime/miko_runtime.c` 的 `miko_gc_scan_vec`** —— 它是档 B 的通用回调，
  本轮不需要动它。

---

## 4. 工作量估计

| 项 | 内容 | 估计 | 依赖 |
|---|---|---|---|
| **A. 类型表示：`tc_declared_type` 不再截断** | `vec < string >` 要能留下元素类型，而不是变成裸 `vec` | **3–4 h** | — |
| **B. 索引推断** | `v[i]` 对 `vec<T>` 得到 `T`（§3.2 那个独立缺陷，`out/tp0/isolate.miko` 已复现） | **2–3 h** | **A** |
| **C. 档 A codegen** | 无指针元素：分配、push、grow、index | **3–4 h** | A、B |
| **D. 档 B codegen** | `string` 元素 + `miko_gc_scan_vec` 回调注册 | **2–3 h** | C |
| **E. 档 C 拒绝 + 诊断对齐** | 按 cpp 的形状拒绝含指针 struct 与嵌套 vec | **1–2 h** | A |
| **F. 判据** | §3.1–3.4 四条 | **3 h** | 全部 |
| **合计** | 让 `collections.miko` 与 `string.miko` 编过 | **≈ 14–19 h（2–2.5 人日）** | |

**顺序建议：A → B → E → C → D → F。**

**A 和 B 先做**，因为：
- 它们是 `collections.miko`（`vec<i64>`）的**必要前提**，与 codegen 无关，可以独立验证；
- **E（拒绝）也应该早做** —— 有了 A 之后，档 C 的类型会被正确识别，
  这时必须立刻保证它仍被拒绝，否则会出现「能编但会坏」（`44` 记录了那个后果：376 vs 175）。

**这个估计的不确定性集中在 A，而我数过了，面是可控的。** `tc_declared_type` 在
`compiler/main_ll.miko` 里只有 **5 个真实调用点**：

| 位置 | 用途 |
|---|---|
| `:1551` | 数组元素类型的入口（`[ i32 ; 2 ]` → `i32`） |
| `:1885` | 某条循环里的逐步归约 |
| `:2730` | 取 `ptype` |
| `:2739` | 取函数返回类型 `cur_ret` |
| `:2786` | **`let want = tc_declared_type(type_text);`** —— 就是触发 P0-STD-003 那一处 |

**5 个点，不是 50 个。** 所以 A 的风险不是"牵动面未知"，而是"返回类型
`string` 能不能承载 `vec` + 元素类型"这个表示问题。最省的做法可能是返回两个值
（头名 + 元素类型）或返回 `vec < string >` 这种规范化文本让调用方各自解析 ——
**两条都要先看 `:1885` 那个"逐步归约"是做什么的再定**，那是唯一一个我还没读懂的调用点。

> 这一条是"估计"而不是"读数"：我数了调用点，但**没有读 `:1885` 的语义**，
> 所以 A 的工时仍然是 `3–4 h` 这个带不确定性的区间，不是承诺。

---

## 5. 与既有记录的关系

| 记录 | 关系 |
|---|---|
| `docs/PERF_FINDINGS.md` F5 | `vec` 缓冲区不被收集器扫 —— **档 C 难做的根本原因** |
| `docs/GC_VISIBILITY_CONTRACT.md` | 档 B 靠 `miko_gc_scan_vec` 把元素拉进可见范围；**档 C 需要 per-type 回调**，正是那份契约里"per-type scan callback"那一节的另一面 |
| T84（`43`/`47`） | 恢复 self 支持会让这两个用例多一个后端，而它们**在 cpp 上现在就是红的**。两条线的读数会纠缠，见 §3.3 |
| `tests/diff/44` | 档 C 的拒绝不是缺陷，是记录在案的正确行为，**有实测后果支撑** |

---

## 6. 证据（`out/tp0/`、`out/p0probe/`，git-ignored）

| 文件 | 用途 |
|---|---|
| `out/tp0/vecmin.miko` / `veci64.miko` | self 对 `vec<string>` / `vec<i64>` 的拒绝**逐字相同** |
| `out/tp0/m_*.miko` | cpp 的元素类型矩阵：`i64`/`f64`/`bool`/`string` 过，嵌套 vec 与含指针 struct 拒绝 |
| `out/tp0/m_struct2.miko` | `vec<Node{string}>` 的 cpp 拒绝诊断（档 C 的原文） |

**复现**：

```
self:  dist\miko.exe out\tp0\veci64.miko <out>    → vec<T> is not available ...
cpp:   build\Release\miko.exe out\tp0\veci64.miko --compile -o <out>.exe  → 输出 1
```

**注意**：本 worktree 里 `miko --compile --emit-ir` 会报
`failed to write LLVM IR ...: permission denied`（F6 的子进程环境问题）。
**输出目录要用主树的 `out/`**。
