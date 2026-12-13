# T93 —— self 后端给大程序发出的 DWARF 被 clang 整段丢弃

**状态：根因已定位（Lead 本轮实测），待 runtime 团队出方案。归属：runtime（`compiler/codegen_ll.miko` 的 DWARF pass）。**

---

## 1. 现象

`dist/miko.exe --self out/x` 产出 4,618,035 字节 IR。交给 clang：

```
inlinable function call in a function with debug info must have a !dbg location
  %t117 = call ptr @token__append_token(ptr %t112, ptr %t113, ptr %t115, i64 %t116)
...（共 14 条同样的警告）
warning: ignoring invalid debug info in out/x.ll
```

链接**成功**，编译器**能跑**，三代自举**收敛**（`b21bb24d9ef2fb12`）。所以这不是一个会让门禁变红的缺陷 —— 它是一个让**调试信息整段消失**的缺陷。

## 2. 为什么现有门禁看不见它

`tools/dwarfcheck.ps1` 用小样例程序验 DWARF。小程序的函数恰好都有 body location，所以绿着。**缺陷只在函数数够多、且包含某些形状的函数时才出现**，而那些形状在 12 行探针里不存在。

这与 `docs/TASK_QUEUE.md` 纪律 254 是同一条：**结构判据的覆盖面 = 语料的构形覆盖面，而不是语言的构形覆盖面。**

### 直接后果（本轮实测）

```
$ llvm-dwarfdump --debug-info out/bootstrap/.../gen1.exe
（空）
```

**自举编译出来的编译器本身，一行调试信息都没有。** `DW_TAG_compile_unit` 0 个，`DW_TAG_subprogram` 0 个，`DW_AT_name` 0 个。

`.debug_*` 段里只有 C 运行时（`runtime/miko_runtime.c`）的，没有 Miko 的。

## 3. 根因（实测，不是推断）

### 3.1 计数

```
functions total:                        383
define 行带 !dbg:                       383   ← 每一个都带
body 里 !dbg 数为 0 的函数:              54
body 里 !dbg 数为 0 且含 call 的函数:     34
body 有 !dbg 且含无 !dbg 的 call:         0   ← 一个都没有
被 clang 拒绝的 call 总数:               142
```

**两个集合精确相关**：**142 条无 `!dbg` 的 call 全部落在 34 个「body 里一个 `!dbg` 都没有」的函数里**，而有 `!dbg` 的函数里**一条都没有**。

这不是「某些 call 漏了标注」，是「某些函数整体没有位置信息，而它们的 define 却宣称自己有」。

### 3.2 机制

`compiler/codegen_ll.miko` 的 `dwarf_finish`（`:4391`）做三件事：

1. 每个 `define` 无条件加 `!dbg !<subprogram>`（`:4441`）；
2. 为每条带源码 marker 的指令加 `!dbg !<location>`（`:4468`）；
3. 追加 metadata 尾部。

**第 1 步无条件，第 2 步有条件。** 当一个函数的 body 里一条 marker 都没有时，它就得到「宣称有调试信息、实际一处位置也没有」的形态 —— 而 clang 对 `define` 上的 `!dbg` 的解读是「**这个函数体整体处于调试信息之下**」，于是要求体内每个可内联 call 都必须指名一个位置。

`codegen_ll.miko:4254-4269` 的注释已经写下了这半条因果：

> A `define` that carries !dbg puts its whole body under debug information, and from then on every inlinable call inside it must name a location.

以及漏标注的机制：

> The cause is in the emitter: a function's first statement is lowered while the function header is still closed, and its marker is only emitted once the header opens, so that statement's instructions - including any call it makes - land before the marker.

**但那段注释只处理了「第一条语句」这一个实例（`dwarf_needs_pending` + `;@pend` 占位符）。它没有处理「整个函数只有一条语句」的极端形态**，而那就是这 34 个函数。

### 3.3 34 个函数是什么形状

按 IR 行数排序，两端：

| 函数 | IR 行数 | 无 dbg 的 call |
|---|---|---|
| `codegen_ll__is_builtin_name` | 452 | 38 |
| `main_ll__nr_is_keyword` | 212 | 18 |
| `parser__is_binary_op` | 152 | 13 |
| `main_ll__nr_is_vec_api` | 92 | 8 |
| `main_ll__nr_is_primitive` | 92 | 8 |
| `codegen_ll__st_alloc` | 70 | 3 |
| …（28 个更小的） | | |
| `type__type_string` | 3 | 0 |
| `codegen_ll__sym_block_marker` | 3 | 0 |

源码形状惊人地一致 —— **全是单条 `return` 的长 `||` 链**：

```miko
pub fn is_builtin_name(name: string): bool {
    return name == "print" || name == "len" || name == "input" || "arg_count"
        || name == "arg_at" || ...（约 40 项）
}
```

一个函数体只有一条语句 ⇒ 那条语句就是「第一条语句」⇒ 它的 marker 永远晚于它自己 ⇒ **整个 body 零位置**。

## 4. 修法方向（供 runtime 团队评估，不是裁决）

两个方向，判据不同：

**A. 让 define 的 `!dbg` 与实际内容一致。** `dwarf_finish` 已经能看到整个 body，因此可以在关闭函数时判断「这个函数有没有拿到任何 DILocation」，没有就**不发** define 上的 `!dbg`，也不发它的 DISubprogram。clang 于是不再要求体内 call 标位置，142 条警告消失，其余 349 个函数的调试信息保留。

**B. 给单语句函数补一个位置。** 让 marker 的发放不依赖「header 是否已开」，从根上消除 `;@pend` 这一整套补丁。

两条路不互斥，A 更小、B 更正确。**B 是 A 的上位修法**，而 `;@pend` 占位符机制的存在本身就说明这个问题已经被打过两次补丁。

## 5. 验收判据（Lead 预置，团队可提出更强的）

1. **IR 层**：`--self` 产物里，「define 带 `!dbg` 但 body 零 `!dbg`」的函数数 **== 0**。这是结构判据，不依赖 clang。
2. **产物层**：`llvm-dwarfdump --debug-info <gen1.exe>` 必须出现 `DW_TAG_compile_unit`，且 `DW_AT_name` 指名 `compiler/main_ll.miko`。**本轮实测为 0 个**，所以这条今天红着 —— 它天然是一道能红的门禁。
3. **clang 层**：链接时 `inlinable function call ... must have a !dbg location` 出现次数 **== 0**，且 `ignoring invalid debug info` **不出现**。
4. **反向约束**：`bootstrap.ps1 -Generations 3` 仍收敛；`difftest` 仍 129/2/0；`dwarfcheck.ps1` 仍绿；收敛哈希**必然变化**（IR 变了），台账要新增条目而不是覆盖旧条目。

### 负对照（纪律 256 / 259：新守卫必须两向各证一次）

- **好输入**：修复后 `--self` 产物 → 上面四条全绿；
- **坏输入**：取修复前的产物，断言 1、2 必须红，且消息指名「零位置函数」。**一个拒绝消息与目标缺陷无关的守卫，等于这道守卫没有在守那件事。**

## 6. 与其它任务的关系

- **不与 T89 合并验收。** T89 是 `vec` codegen，T93 是 DWARF pass。同属 `codegen_ll.miko`，但**一条红会说错名字**（纪律 68）。
- T89 的代码生成会新增 call 指令。**如果新 call 落在零位置函数里，T93 的计数会涨** —— 所以 T93 的判据 1 应当是「零位置函数 == 0」这个结构量，不是「警告数 == 0」这个绝对量（纪律 13）。
