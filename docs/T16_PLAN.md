# T16 方案：给容器接上 GC 根（`vec<string>` 静默读脏数据）

**性质**：正确性缺陷，不是性能问题。优先级高于 T12a、高于 T8 之后的一切。
**依据**：Lead 的独立探针（`out/t16/uaf_probe.miko`，cpp-llvm 读回 `7, 897955, 897956…`）、
本文件的代码读取。
**边界**：本文件只写方案。批准后才动 `NativeCompiler.cpp` / `miko_runtime.c`。

---

## 0. 一句话结论

GC 从来没有过对象图，只有**栈**扫描；容器把托管指针存在 GC 看不见的 `malloc`/`realloc`
内存里，于是跨一次回收后读到已被复用的内存。让容器可见的 API（`miko_gc_alloc_object`
+ `miko_gc_mark`）**已实现但零接线** —— 这是"已实现但没接线"类缺陷的第一个实例。

---

## 1. O(n²) 那一步：**不新增任何结构，删掉一段死代码**

Lead 给了两个选项（块头存 mark 位 / 加哈希索引）。读完代码后，我认为**两个都不需要**，
因为问题不在"怎么标记"，而在"怎么从 payload 找到 block"，而这件事**已经有 O(1) 的答案**。

### 事实一：mark 位早就存在

```c
typedef struct MikoGcBlock {
    struct MikoGcBlock* next;
    struct MikoGcBlock* prev;
    size_t bytes;
    int marked;              /* ← runtime/miko_runtime.c:278，已经在这里 */
    MikoGcScanFn scan;
} MikoGcBlock;
```
所以"块头里存 mark 位（若有空间）"这个选项是针对一个**不存在的问题**。标记从来不是瓶颈。

### 事实二：payload→block 的 O(1) 查找也已经存在

每次收集开始时，mark 阶段把所有块的 payload 地址插进两个哈希集合
（`runtime/miko_runtime.c:856-861`）：对象进 `miko_gc_object_set`，字符串进 `miko_gc_set`。
栈扫描（`:823-826`）就是两次**精确**哈希查表。`miko_gc_set_has_in` 的匹配是
`set->keys[slot] == key`（`:477`），精确指针相等。

### 事实三：`miko_gc_find_object` 在正常路径上是死代码，**但在 OOM 下不是**

```c
static MikoGcBlock* miko_gc_find_object(void* object) {          /* :776 */
    for (MikoGcBlock* block = miko_gc_head.next; ...; block = block->next) {
        if (miko_gc_payload(block) == object) return block;      /* :778 精确相等 */
    }
    return NULL;
}
```
它的谓词（`:778`，精确相等）与集合的谓词（`:477`，精确相等）**完全一样**，而集合里装的是
**同一个** `miko_gc_payload()` 的返回值（`:856-860`）。所以**只要集合是完整的**：
两个集合查不到 ⇒ `find_object` 必然也查不到 ⇒ 它唯一的作用是线性扫一遍块表再返回 NULL。

**但集合不保证完整。** `miko_gc_set_insert_into`（`:455`）在扩容失败时**静默丢弃条目**：

```c
if (set->capacity == 0 || (set->filled + 1) * 4 >= set->capacity * 3) {
    if (!miko_gc_set_grow_into(set)) return;    /* ← OOM：这个键就没了，函数照常返回 */
}
```

所以 `find_object` **不是无条件死代码，而是 OOM 降级时的唯一兜底**。我最初打算"直接删掉"，
那是错的 —— 删掉会把 OOM 下的正确性一起删掉，而这条收集器的原则恰恰是
"泄漏可恢复，误放活对象不可恢复"（`runtime/miko_runtime.c:263-266`）。

**正确的修法：让 fallback 只在集合确实不完整时才跑，而不是每个未命中都跑。**

1. 给 `MikoGcSet` 加一个 `int incomplete;`（或用一个全局 `miko_gc_set_incomplete`），
   在 `miko_gc_set_insert_into` 扩容失败的那条 `return` 前**置位**；
2. `miko_gc_mark` 的第三分支改为：
   ```c
   if (miko_gc_set_incomplete) miko_gc_mark_block(miko_gc_find_object(object));
   ```
3. 收集开始时随 `miko_gc_set_clear()` 一起清零该标志。

- **正常路径开销：零**（一个 int 判断），接线容器后标记仍是 O(1)；
- **OOM 路径：**保留原有正确性兜底，代价仍是 O(块数) —— 但那已经是内存耗尽状态，
  正确性优先；
- **内存代价：**4 字节，且比 Lead 的"块头加字段 / 加哈希索引"方案小得多。

**为什么不选 Lead 的两个选项**：两者都是为"从 payload 找 block"新增结构，
而这件事**已经有 O(1) 的答案**（两个哈希集合），真正的缺陷只是那个 fallback
**在没有必要时也在跑**。修法是给它加一个守卫，不是新建索引。
若将来要支持**内部指针**（指向 payload 中间），那才需要块头 magic 或区间索引；
但那是新特性 —— 今天的 `find_object` 也认不出内部指针（它只比精确相等），所以本缺陷不含这项。

---

## 2. 接线方案

### 2.1 只把头部接进 GC（缓冲区不动）—— 与初版方案不同，已由 Lead 裁定

初版本方案写的是"头部与缓冲区都进 GC + 扩容改成分新块/memcpy/弃旧块"。**T16 收口于"仅头部"**，
`emitVecPush`（`:1205`）与 `emitVecReserve`（`:1278`）的 `realloc` **一行未动**。

改动只有一处分配点（`emitVecNew`）：当元素类型需要扫描时，头部用
`miko_gc_alloc_object(bytes, scan)` 分配，否则仍用原来的 `malloc`。

为什么这样正确，且为什么不再需要 memcpy 那套动作：

- 栈 → 头部（GC 对象，栈扫描命中）→ `miko_gc_scan_vec` 读取 header 里的 `length`/`data`
  → 逐个 `mark(元素)`。**元素是否活着不再依赖缓冲区被不被扫描**，链路在头部就闭合了。
- `realloc` 与 GC 块不兼容的问题（GC 块布局 `[MikoGcBlock][payload]`，`realloc` 移动 payload
  会使块头指针失效）**根本不出现**，因为缓冲区不是 GC 块。
- 缓冲区在增长时仍然泄漏，**与改动前完全一样**（今天 vec 的缓冲区本来永不释放）。所以这不是
  新增泄漏，只是没有顺带修掉。见 §7 与 T16b。

### 2.2 元素分类（哪些需要扫描）—— 实际实现

分类的**唯一标准**：元素类型里是否可能出现指向托管块的指针。实现在
`NativeCompiler::typeNeedsScan`，**先判 `isArray()`、再按 kind 分派**：

| 元素类型 | `typeNeedsScan` | T16 的处理 |
|---|---|---|
| `i64` `i32` `f64` `f32` `bool` `char` `byte` | false | 走原 `malloc`，零开销 |
| `enum` | false | 只有成员下标，无载荷指针 |
| `string` | **true** | 头部进 GC + `miko_gc_scan_vec` |
| `[T; N]` 且 T 无指针（如 `[i64; 4]`） | false | 走原 `malloc`，零开销 |
| `[string; N]` | — | **编译期拒绝**（见下） |
| `struct`（含任何需扫描字段） | — | **编译期拒绝** |
| `vec<T>`（嵌套） | — | **编译期拒绝** |

**`[string; N]` 这个坑，第一版实现是错的。** `Type::arrayOf`（`src/sema/Type.cpp:159`）保留元素
kind、只加 `arrayLength_`，所以 `[string; 4]` 的 `TypeKind` **仍是 `String`**。按 kind 分派会
返回"需要扫描"，而运行时的 `miko_gc_scan_vec` **每元素只 mark 一个指针** —— 于是 4 个字符串里
标记 1 个、释放 3 个：**同一个 UAF 变得更安静，而且因为挂上了 scan 回调，看起来像修好了**。
现在的实现把 `isArray()` 判断放在 kind 分派**之前**，带指针的数组直接拒绝，用例
`45_vec_string_array_element_rejected` 钉住这个分类。

**为什么拒绝而不是支持**：支持需要"每类型一个知道 stride 的 scan 回调"（struct 要按字段偏移、
数组要按 N 展开）。全仓 `vec<struct>`、`vec<vec<>>`、`vec<[string;N]>` **零使用**，stdlib 只用
`vec<string>`，所以拒绝不破坏任何现有代码，而"接受但损坏"是实测存在的（见 §3）。
拒绝的三件配套：`44`/`45` 两条 `.reject` 用例、`docs/STDLIB_API.md` 的能力矩阵行、T16b 队列项。

**这是引擎边界，不是类型组合边界。** interp 没有收集器，`vec<struct>` 与 `vec<[string;4]>`
在它上面**本来就正确**（实测 exit 0，输出正确）。所以矩阵必须按引擎分别写，
`46_vec_struct_interp_runs_it` 把"interp 仍然可以"变成可执行证据。

### 2.3 scan 回调：一个共用函数，不按类型生成

初版方案是"每元素类型生成一个 `MikoGcScanFn`，按类型去重缓存"。**实际没有生成任何 IR**。

理由：`MikoGcScanFn` 的签名是 `void(void* object, MikoGcMarkFn mark)`，**只拿到 payload**。
vec 的元素是"每元素一个指针"这一种形状，无论元素是 string 还是别的单指针类型，标记方式相同。
所以运行时导出一个 `miko_gc_scan_vec`，读 header 的 `length`/`data` 逐个 mark；codegen 只传函数地址。

好处是布局知识集中在一处：**写 header 的代码和读 header 的回调在同一个文件里**，且能从 C 单测
（不需要起编译器）。代价：需要 stride 的类型（struct / 数组）无法共用它 —— 这也正是 T16b 的核心
设计问题（回调拿不到 `length`，见 §7）。

### 2.4 上下文供给类型：`vec_new()` 的元素类型从哪来

Sema 对 `vec_new` 返回 `Type::unknown()`，注释写明"元素类型只能从外层标注得知"。所以 codegen
必须在**知道目标类型的那个位置**分配头部。有四个上下文，全部收在
`emitContextualVecNew(initializer, targetType, out)` 一个助手里：

| 上下文 | 类型来源 |
|---|---|
| `let v: vec<T> = vec_new();` | `explicitType()` |
| `v = vec_new();` | `lookupVariable(name).type`（左值只能是标识符） |
| `S { items: vec_new() }` | `info.fields[...]` —— **`stdlib/core/collections.miko:20`/`:25` 就是这种写法** |
| `return vec_new();` | `currentFunction_->returnType` |

结构体字面量那一处不是假想：`StringMap` / `IntMap` 的构造函数正是 `S { keys: vec_new(), ... }`，
只在 `LetStmt` 特判会让 stdlib 的映射类型全部编译失败 —— 修 UAF 顺手打死标准库。

无上下文的 `vec_new()`（如 `f(vec_new())` 的实参位置）**响亮报错**并说明要写成
`let v: vec<T> = vec_new();`，因为"猜"的那个方向恰好是会崩的方向。

---

## 3. 红用例（先红后绿，永久防线）

Lead 的探针留作证据；我另写一条**小的、跑得快**的：

`tests/diff/43_vec_string_across_gc.{miko,expected}`
- 64 个 `to_string_i64(i)` push 进 `vec<string>`；
- 再分配足够跨过**一次**回收（阈值 8 MB，所以约 150k 次小分配即可，不必 900k）；
- 读回全部 64 个并打印；
- `.expected` 用 **interp 的正确输出**（解释器无 GC，是天然的正确参照）。

**今天红**（cpp-llvm 读到别人的数据），**修完绿**。这条同时防回归：
将来任何人改回 `malloc` 缓冲区，它立刻红。

另加一条 C 级测试进 `tests/runtime_gc_stats.c` 或新文件：直接验证
`miko_gc_alloc_object` + `scan` 的标记确实保住了子对象（不依赖 miko 层）。

---

## 4. 同类排查（Lead 要的表）

### 4.1 全仓裸分配

| 位置 | 分配什么 | 是否持有托管指针 | 处置 |
|---|---|---|---|
| `NativeCompiler.cpp:1177` vec 头部 `malloc` | vec 头 | **是**（`data` 指向元素） | **本任务修** |
| `NativeCompiler.cpp:1205` vec 扩容 `realloc` | 元素缓冲区 | **是** | **本任务修** |
| `NativeCompiler.cpp:1278` vec_reserve `realloc` | 元素缓冲区 | **是** | **本任务修** |
| `miko_runtime.c:59` mutex `calloc` | `MikoMutex` | 否（锁状态） | 不动 |
| `:129` thread `calloc` | `MikoThread` | 否（栈边界/标志） | 不动 |
| `:1297` file `calloc` | `MikoFile` | 否（os handle） | 不动 |
| `:406` GC 集合键数组 | 哈希桶 | 否（键是块地址，不拥有） | 不动 |
| `:804` `miko_gc_alloc_object` | GC 块 | 是（**这是正路**） | 它就是修法 |
| `:971` / `:1026` 字符串分配/扩容 | GC 块 | 是（已 `miko_gc_track`） | 已正确 |

**结论：唯一需要修的就是 vec 的三处。** 运行时自身的分配要么不持指针，要么已经走 GC。

### 4.2 受影响的上层 API

| API / 结构 | 受影响 | 说明 |
|---|---|---|
| `vec<string>` | **是** | 直接 UAF |
| `vec<struct 含 string>` | **是** | 同上 |
| `vec<vec<string>>` | **是**（内层） | 内层 vec 头泄漏；内层 string UAF |
| `vec<i64>` 等 | 否 | 无指针 |
| `StringMap` / `IntMap`（`stdlib/core/collections.miko:110-111` 正是 `vec_push` keys/values） | **是（StringMap）** | `keys: vec<string>` → UAF；`IntMap.values: vec<i64>` 不受影响 |
| `split` / `join`（用 `vec<string>`，`stdlib/core/string.miko:164`） | **是** | 拆出的片段可能被回收 |
| `read_file` / `substring` / `append_str` 返回的 string | 否（本身是托管） | 但一经 push 进 vec 就受本缺陷影响 |

---

## 5. 顺序（不能乱）

1. **给 `find_object` 加 `incomplete` 守卫**（§1）→ 保证接线后标记在正常路径仍是 O(1)，
   同时保留 OOM 兜底。先做，因为它可独立验证且风险低。**已完成。**
2. **写红用例**（§3）并确认今天红（Lead 的探针已独立证明，我这条用于固化）。**已完成**，
   `43_vec_string_across_gc` 读数为 `285/136593/136595/441`（期望 `175/0/7/441`）。
3. **`typeNeedsScan(Type)` 分类函数**：`vec<i64>` → false，`vec<string>` → true，
   `[i64;N]` → false，`[string;N]` / `struct` / 嵌套 `vec` → 拒绝。**已完成。**
4. **接线 `emitVecNew` + 四个上下文点**（§2.4）。**已完成**（codegen 未编译验证）。
   `emitVecPush` / `emitVecReserve` **不动**（§2.1）。
5. 红用例转绿；跑单用例与 `runtime-resource`；**全量门禁等 T8 落地**（Lead 的约束）。

---

## 6. 验收

| 项 | 判据 | 状态 |
|---|---|---|
| 红用例 | 修前红（读到非预期数字）、修后绿 | 修前红**已实测**；绿待编译 |
| `vec<i64>` 无回归 | `vec<i64>` 仍走 `malloc`、不挂 scan、不进 GC 记账 | 代码路径已如此，待实测对比 |
| 无 O(n²) | 接线后 pause 仍随块数线性 | 待 T12a 恢复后 |
| `StringMap` / `IntMap` | `S { keys: vec_new() }` 必须仍能编译 | **待编译验证**（最高优先） |
| 记账 | `alloc_bytes - free_bytes == live_bytes` 仍成立 | 待编译验证（`miko_gc_alloc_object` 已补 `alloc_bytes`） |
| 降级门禁 | 三模式 10/10，正常路径 `degrades == 0` | **已实测 10/10** |
| 拒绝边界 | `vec<struct>` / `vec<[string;N]>` 在 cpp 被拒绝 | 待编译验证（**无永久防线**，见 §8） |
| 内存 | ~~扩容时旧块由 GC 回收~~ → **不适用**：T16 不收口缓冲区，见 §7 | — |

---

## 7. 已知缺陷：vec 的内存永不回收（T16 不新增、也没修掉）

**用户在长期运行的程序里会遇到**：vec 的元素缓冲区（以及除了头部之外的 vec 内存）**永远不会被回收**。
`emitVecPush` / `emitVecReserve` 用 `realloc` 扩缓冲区，而缓冲区不是 GC 块，收集器不认它、
也不释放它。程序反复 push 到很大的容量、然后丢弃这个 vec，那块内存仍然留在进程里。
增长时 `realloc` 会把旧缓冲区释放给系统分配器一次（所以不是每次 push 都泄漏），
但**最后一次的大缓冲区在 vec 被丢弃后没有任何人释放**，也没有任何 API 能释放它。

这不是 T16 引入的：**改动前就是这样**。T16 收口于"仅头部进 GC"（§2.1），
只解决"读脏数据"，不解决"内存不回收"。

为什么 T16 不顺手修：把缓冲区也变成 GC 对象，需要 `scan` 回调知道**元素个数**，
而 `MikoGcScanFn` 的签名 `void(void *object, MikoGcMarkFn mark)` **只拿到 payload**，
拿不到 `length`。要么在缓冲区前缀里存元素个数（改运行时布局），
要么让 header 与 buffer 同块（改 codegen 布局 + 扩容语义），都是独立的布局改动。
Lead 已裁定 T16 不做，立 **T16b**。

---

## 8. T16b（已立，范围由 Lead 裁定）

**第一优先项不是缓冲区回收，而是 `vec<struct>` 支持。** 理由不是泄漏，是
**两个引擎对同一段合法代码给出不同答案**：

| | interp | cpp-llvm |
|---|---|---|
| `vec<struct>` | **正确**（实测 `1/1`、`0/7/441`） | **拒绝**（T16 新增） |

用户会踩：同一段代码在 `--run` 下对、编译后编译不过。这是引擎分歧，不是设计意图。

T16b 要解决的核心设计问题是同一个：**scan 回调拿不到元素个数与布局**。
两条候选（Lead 已认可）：

1. **缓冲区前缀存元素个数**：`[count][elements...]`，回调读前缀得知个数；
   需要 codegen 在 `realloc` 路径维护它。
2. **header 与 buffer 同块**：一次分配 `[header][capacity*elemsize]`，`length`/`capacity`
   都在块内，回调可以用 `capacity` 批量标记（多余槽位是零，`mark(NULL)` 无害）。
   代价：扩容必须"新块 + memcpy + 弃旧块"，不能用 `realloc`（GC 块不能移动）。

配套：struct 元素需要**按布局生成**的 scan 回调（按字段偏移 mark），数组元素需要按 N 展开。
届时 `vec<struct>` 变成正例，§9 的能力边界消失。

---

## 9. 能力边界与两个门禁的规则冲突（给后人看的那一段）

`vec<struct>`、`vec<vec<>>`、`vec<[string;N]>` 在 cpp-llvm 上**编译期拒绝**
（`typeNeedsScan` → `unsupportedVecElement`）。选拒绝不选"接受但损坏"，因为实测后者存在：
64 个含 string 的 struct push 后 churn 200k，读回 `total=376`（应 175）、
`items[1].name=136589`（应 `"7"`），只发生 1 次收集。

### 9.1 冲突是什么

要写"cpp 必须拒绝这个程序"的用例，最自然的形式是 `.reject`。但**两条规则的交集为空**：

- **`difftest`**：`.reject` 用例中，一个被声明排除却判定 PASS 的引擎报 `UNEXPECTED-PASS`
  （`difftest.ps1:753`）。self-llvm 会拒绝这个程序 ⇒ 它的判定是 PASS ⇒ **必须列进声明**。
  而 `[backends=...]` 标记**只从 `.expected` 读**，所以这个用例必须同时拥有
  `.reject` 和 `.expected`。
- **`bootstrap`**（改前）：`:265` 先看 `.expected` 在不在，只有在**缺失**时才检查 `.reject`。
  于是"同时拥有两个文件"的用例落进 `$cases`（正例），`:374` 用自举出的 self 去编译它，
  它是编译期负例 ⇒ 必然失败 ⇒ ladder 红。**错的是 bootstrap 的分类，不是用例。**

### 9.2 四种构造，逐一试过

| 构造 | difftest | bootstrap |
|---|---|---|
| `.reject` + `.expected`=`[cpp,self]` | ✓ 两引擎都须拒绝 | **红**：落进正例，self 编译负例失败 |
| `.reject` 无 `.expected` | **红**：无标记 ⇒ 三引擎都须拒绝，interp 接受 ⇒ ACCEPTED | ✓ 进 `rejectCases` 排除 |
| `.reject` + `.expected`=`[cpp]` | **红**：self 拒绝 ⇒ PASS ⇒ `UNEXPECTED-PASS` | ✓ 跳过 |
| 让程序同时触犯 interp 的限制（加 `gc_stat`）使三引擎都拒绝 | ✓ | ✓ |

**第四种被否决**，虽然它能同时满足两个门禁。让 interp 因 `gc_stat` 不存在而拒绝，
这条 `.reject` 就在 interp 上"通过"了，而它证明的东西与元素类型毫无关系。
那正是 `difftest.ps1:83` 自己点名批评的形状：

> interp 也失败了 … stderr 非空、stdout 匹配，于是 interp"通过"了一个对它毫无意义的用例。
> The run reported UNEXPECTED-PASS and was right to: the declaration claimed a boundary that
> the evidence did not show.

**宁可暂时没有防线，也不要一条说谎的防线。** 一条在错误理由上通过的用例比没有用例更坏：
它把一个未验证的声明伪装成已验证。

### 9.3 怎么解决的（Lead 裁定 + 工具链修复）

Lead 裁定走"修 bootstrap"这条路，理由不是"为 T16 开特例"，而是**那个顺序本身是潜伏 bug**：

> 它是按"哪个文件恰好存在"分类的，不是按"用例是什么"分类的。一个 `.reject` 用例只要多带了
> `.expected` 标记文件（T16 需要它来声明引擎），就会被静默当成正例，拿 self 去编译，然后红
> —— 而且错的是 bootstrap，不是用例。这个顺序今天没出问题，只因为从来没有人给 `.reject`
> 配过 `.expected`。

正确规则：**`.reject` 存在 ⇒ 编译期负例 ⇒ 永远不属于 bootstrap 的 ladder**
（bootstrap 只验证"self 能把正例编出来"），然后再看 `.expected` 的 `backends=`。
这与现状行为完全一致，只是不再依赖"`.expected` 恰好不存在"这个巧合。

**分工**：`tools/` 归工具链席位，我不改 `bootstrap.ps1` / `difftest.ps1`，
修复前只把用例暂存到 `out/t16/pending_cases/`（含恢复核对清单 `README.txt`）。

**结果**：工具链在 `56edf9f` 把 `.reject` 判定移到最前，44/45 已恢复进 `tests/diff`。
激活时逐项核对，全部成立：

1. 两条进 `rejectCases`（不是 `cases`）：bootstrap 报 `16 compile-time negatives excluded`
   （原 14 + 两条），账目 `28 checked + 3 skipped + 16 excluded = 47`（当时 `tests/diff`
   的 `.miko` 总数）闭合。
2. difftest 上按 `[backends=cpp-llvm,self-llvm]` 判定，interp 保持 `n/a`，无 `UNEXPECTED-PASS`。
3. `46` 仍 pass 且进 bootstrap 的 `skippedCases`（声明 `[interp]` 不含 self）。
4. **每条能各自独立红 —— 已由红→绿转变本身证明**：修复前两条对旧编译器报
   `FAIL (ACCEPTED): exited 0 on a case that must be rejected`，修复后两引擎都 `reject`。
   能红能绿，说明它们守着一个真实边界，不是注释。

### 9.4 为什么这不是"类型组合边界"

interp 没有收集器，`vec<struct>` 与 `vec<[string;N]>` 在它上面**本来就正确**
（实测 `1/1`、`b`、`0/7/441`，全部 exit 0）。所以这是**引擎边界**：
同一段合法代码在解释器里对、在 cpp-llvm 上编译不过。用户会踩，因此
**T16b 把"支持 `vec<struct>`"列为第一优先项**，理由不是泄漏而是引擎分歧。

---

## 10. 不做什么

- 不碰 `docs/PROPOSAL_*`、不改 `tools/difftest.ps1` / `tools/bootstrap.ps1`（工具链 T8 的领地）。
- 不在 T8 落地前跑全量门禁。
- 不顺手做性能优化：本任务只修正确性。`vec<i64>` 的开销必须保持不变。
- 不把缓冲区接进 GC（§7、T16b）。
