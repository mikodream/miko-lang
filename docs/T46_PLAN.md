# T46 方案 —— 字符串字面量的头部布局，代码生成器与运行时各持一份

状态：方案（零代码）
作者：miko-runtime
前置读数：全部来自本轮实测，命令与输出见 §7

---

## 0′. 先读这一节：候选 C 会改变哪些读数（放在最前，因为它是范围不是结论）

按 Lead 的要求，影响面放在第一节。**这一节在这里的意义是：在读修法之前先知道它会动到什么。**

### 0′.1 会变的（IR 文本派生的一切）

字面量从"头部内联的常量"变成"裸字节 + 运行时贴头"，每一个字符串常量的 `.ll` 文本都变：

```
现在：  @.str.0 = private unnamed_addr constant [28 x i8]
            c"\0B\00\00\00\00\00\00\00\0B\00\00\00\00\00\00\00hello world\00", align 8

之后：  @.str.0 = private unnamed_addr constant [11 x i8] c"hello world\00", align 1
        %t = call ptr @miko_str_literal(ptr @.str.0, i64 11)
```

⇒ **以下读数全部作废，必须重取**：
```
定点哈希     dd0d1de8d0745d55…（--self 的 .ll 文本哈希）
irBytes      2912556（dist stage0，C++ 引擎）
三代自举     gen1/gen2/gen3 的 .ll 与本代哈希
```
**58 个 difftest 用例里有 39 个含字符串字面量** ⇒ 这 39 个的产物都变，19 个不变。

### 0′.2 不该变的（程序输出）

`difftest` 比的是 stdout。**字面量的 `capacity` 现在是 `len`，改后仍是 `len`，所以输出应当逐字节不变。**
⇒ **39 个用例的 stdout 必须一模一样。这是 C 的验收主判据，比 IR 好看重要。**

### 0′.3 一个我原先没想到、比 IR 更严重的连带影响

**现在：字面量是编译期常量，住在二进制数据段里，运行时不分配、不进 GC。**

**候选 C：每个字面量都要一次运行时分配 ⇒ 进入 GC 的计数。**

`--self` 的那份产物里有 **2294** 个字符串常量。**所以 C 会让编译器程序在启动时多出 2294 次分配。**

⇒ **收集次数会变**。而现有用例对收集次数是**有断言的**：

```
40_gc_collections 前 6 行原文：
  "nothing has been collected at the start of main"
  "a workload that allocates well past the 8 MB threshold has collected at least once"
```
`tests/diff/40_gc_collections.miko` 断言**"main 开始时尚未收集"**。**多出 2294 次分配，可能让它在 main 之前就收集。**

⇒ **`40_gc_collections`、`39_gc_counters`、`41_gc_stat_*`、`38_gc_conservation` 这些以 GC 计数为断言对象的用例，都可能因 C 而变红 —— 而变红的原因不是它们要测的东西坏了，是它们的负载被改了。**

**这是纪律 59 / 纪律 82 的形状：被测物没坏，但"这条用例量的那个环境"变了。**

### 0′.4 由此得到一个必须由 Lead 裁的设计分叉

```
C（运行时贴头）
  优点：任何目标自动正确；生成器不再知道布局
  代价：每个字面量一次分配 ⇒ 改变 GC 计数 ⇒ 一组以计数为断言对象的用例失效
                              ⇒ 定点/irBytes 全部重取

B+（生成器按目标字宽写头）
  优点：字面量仍是常量，零分配，GC 计数不变，用例不动
  代价：生成器必须知道目标的 sizeof(size_t) —— 那正是 T43 缺的东西
        ⇒ B+ 依赖 T43；在 T43 落地前，它只能继续用字面量 16
```

**⇒ 我的判断：B+（依赖 T43）在读数稳定性上远优于 C，在正确性上两者等价。**
**但 B+ 把 T46 的一部分挂到了 T43 后面，而 T43 我们认定它当前不可观测。**

**所以真正的选择是**：
- **要么** 先做 T43（补 triple/datalayout ⇒ 生成器知道目标 ⇒ 再做 B+），**C 永远不做**；
- **要么** 做 C，**接受一组 GC 用例失效 + 全部 IR 读数重取**。

**我倾向第一条，理由：C 的代价（改 GC 计数的可观测性）比它消除的缺陷（一个尚未在任何目标上观测到的契约失效）更贵。**
**但这是方案里唯一一个我认为该由 Lead 裁的分叉，不是我该自己定的。**

---

## 0. 一句话

`compiler/codegen_ll.miko` 在生成每一个字符串字面量时，自己把头部写成 **16 字节**：
一个 `let header = 16` 作为指针偏移，**两次** `u64_le_escapes(...)` 作为写入的两个 8 字节字，
以及一个 `align 8`。它和运行时里 `sizeof(MikoStringHeader)` 一致，只因为 `size_t` 恰好是 8 字节。

**这是同一份契约的两份手写副本，而两份之间没有任何东西在检查它们相等。**

---

## 1. 现场

`compiler/codegen_ll.miko:1524–1543`：

```miko
// String literal, emitted with the same header the runtime allocator writes: a
// length word then a capacity word. Capacity equals length for a literal, ...
fn intern_string(state: GenState, literal: string): NameResult {
    let bytes: StrConst = ir_string_bytes(literal);
    let header = 16;                                            // :1532
    let total = header + bytes.size + 1;
    let name = "@.str." + number_to_text(state.temp);
    let decl = name + " = private unnamed_addr constant [" + number_to_text(total) + " x i8] c\""
        + u64_le_escapes(bytes.size) + u64_le_escapes(bytes.size) + bytes.body + "\\00\", align 8";
    let s = st_add_global(state, decl);
    let t: NameResult = st_new_temp(s);
    let s2: GenState = st_emit(t.state, t.name + " = getelementptr inbounds ["
        + number_to_text(total) + " x i8], ptr " + name + ", i64 0, i64 " + number_to_text(header));
    return NameResult { state: s2, name: t.name };
}
```

`runtime/miko_runtime.c:201–206`：

```c
typedef struct {
    size_t length;
    size_t capacity;   /* bytes available after the header, excluding the NUL */
} MikoStringHeader;

#define MIKO_HEADER_SIZE (sizeof(MikoStringHeader))
```

**`16` 这一份知识被拆成了三处**，一处写偏移，两处写宽度：

| 位置 | 表达 | 假设 |
|---|---|---|
| `let header = 16` | 指针跳过多少字节 | 头 = 16 |
| `u64_le_escapes(...)` × 2 | 写入两个 8 字节字 | 字段宽 = 8 |
| `align 8` | 常量的对齐 | 头至少要 8 对齐 |

三者一致，**因为它们都假设 `size_t == 8`，而这个假设没有任何一处写出来，也没有任何东西检查它。**

### 实测规模

`--self` 产出的 IR 里，这种常量 **2294 个**，每一个都带一份 16 字节的头部副本：

```
$ (gen1.ll) 字面量常量计数
  落在全局常量（unnamed_addr constant）上  2294
  落在指令（load/store/alloca）上              0
  getelementptr ... i64 0, i64 16  出现   2294 次
```

**2294 不是 2294 个缺陷，是同一个缺陷的 2294 个实例。** 修一处，全部消失；错一处，全部同时错。

---

## 2. 为什么这是今天的问题，不是将来的问题

`16 = 2 × sizeof(size_t)`。在 `sizeof(size_t) == 4` 的目标上，`sizeof(MikoStringHeader) == 8`，而字面量的正文仍然从偏移 16 开始。

**而运行时里所有"从正文反推头部"的代码都按 `MIKO_HEADER_SIZE` 减**，例如：

```c
runtime/miko_runtime.c:2154   MikoStringHeader* header = (MikoStringHeader*)(text - MIKO_HEADER_SIZE);
runtime/miko_runtime.c:2130   return (long long)((const MikoStringHeader*)text)[-1].length;
```

**在任何一条这样的路径上，一个来自字面量的指针会被减去 8 而不是 16，于是头部指针落在正文之前 8 字节处 —— 那是字面量头部的后半，即 `capacity` 字。**

### 这里有一个必须写清楚的细节：**32 位上大多数读数仍然是"对"的**

在 32 位布局下，字面量的 16 字节头是 `[len:8][cap:8]`（两个 8 字节字，因为生成器就是这么写的），而 C 侧认为头是 `[length:4][capacity:4]`。

- `((MikoStringHeader*)text)[-1].length` 读 `text-8` 起 4 字节 = `[len:8]` 的低半 = **长度，正确**；
- `.capacity` 读 `text-4` 起 4 字节 = `[len:8]` 的高半 = **0，不是 `len`**。

**所以 `len()` 在 32 位上仍然返回正确答案，`append` 仍然会拷贝（因为读到容量 0）。两条最常被走的路都不报错。**

**这就是为什么"32 位上有活缺陷"必须说得比"读垃圾"更准确：**
- 它不是"每个字符串都坏"；
- 它是 **`capacity` 这个字段在字面量上读到 0 而不是 `len`**，以及 **任何按 `MIKO_HEADER_SIZE` 反推头部的路径落下 8 字节**；
- 而 `capacity` 正是注释里说的那个"告诉 `miko_str_append` 必须拷贝而不是写进只读内存"的字段。

**所以准确的表述是：在 32 位目标上，字面量的 `capacity` 契约失效，且反推头部的路径错位 8 字节。** 前者让"必须拷贝"这个判断退化成巧合，后者是写入型路径上的内存破坏风险。

**我不把这条写成"32 位必然崩" —— 我没有 32 位工具链去验，说崩就是没测过的断言。** 我写的是"契约失效"，这一条可以从代码直接推出。

---

## 3. 修法的三个候选，以及为什么不选前两个

### 候选 A：把 `16` 换成 `sizeof` 的等价表达式

`codegen_ll.miko` 里没有 `sizeof`；即使有，**它算的是 miko 自己的布局，不是 C 的**。它只能换成另一个字面量或另一个推导。**排除**：这只是在同一层里换了个写法，两份副本还是两份。

### 候选 B：运行时导出常量，生成器发一个断言

运行时导出 `miko_str_payload_offset()`，生成的程序在启动时断言"我用的是 16，运行时说 `sizeof` 是 X"。**这能把"静默不一致"变成"启动即失败"**，是真正的改进。

**但它没有消除副本**：生成器仍然要在编译期为那个全局常量布局，而那一刻它必须有具体数字。**它把一个静默错误变成了响亮错误，没有把错误去掉。** 作为**过渡措施**保留，作为**终局**不够。

### 候选 C：**让生成器不再知道头部布局**（推荐）

字面量发成**不带头部的裸字节数组**，由运行时把自己的头部贴上去：

```
生成器：  @.str.0 = private unnamed_addr constant [n x i8] c"...", align 1
          （没有 len 字、没有 cap 字、没有偏移 16、没有 align 8）
运行时：  miko_str_literal(bytes, n) -> string
          （按自己的 sizeof(MikoStringHeader) 分配、写头、拷正文）
```

**这样 `16` 在生成器里彻底消失，三处知识一起消失。**

- **单一来源**：只有 `sizeof(MikoStringHeader)` 一个定义，且它是 C 侧的，跟着目标走；
- **32 位自动正确**：运行时按自己的布局写，生成器不需要知道；
- **`align 8` 也一起消失**（裸字节数组按 1 对齐就够，运行时拷贝出去之后内存是分配来的，天然对齐）。

**代价，必须写清：**
1. **每个字面量多一次运行时调用与一次拷贝**。2300 个字面量在程序启动时（或首次使用时）各分配一次。**这是真实的成本，不是零**；
2. **字面量不再可直接传给 `printf`/`%s`**，因为指针要经过运行时。现有的 `print("...")` 路径要跟着改；
3. 若采用"启动时初始化"，需要一个初始化序列；若采用"首次使用时懒初始化"，需要一个就绪标志（**注意：这正是纪律 124 的形状 —— 一个标志位错了会安静地退化，所以它必须自报状态**）。

**我的建议是 C，但把 A/B 作为第一步先落地**：先把重复暴露成可检测的（B），再做消除（C）。**因为 B 很小、能立刻把静默变成响亮，而 C 要动字面量的整个交付路径，需要单独一轮的回归。**

---

## 4. 判据

### 判据 1：单一来源

- **B 阶段**：`codegen_ll.miko` 里 `16` 只能出现一次，且它必须由**一个具名常量**表达（`str_header_bytes`），三处引用同一常量，**不许有第二次字面量出现**。可用一条 grep 判据：`codegen_ll.miko` 中该函数体内 `16` 出现次数为 1。
- **C 阶段**：`codegen_ll.miko` 中 `16`、`u64_le_escapes` 在字面量路径上出现次数均为 **0**。

### 判据 2：让不一致可执行地变红 —— **本机做不到 32 位，用扰动代替**

**先说做不到的部分（实测）**：本机的 `clang -m32` 无法链接 32 位程序，缺 32 位 CRT：

```
$ clang -m32 m32.c -o m32.exe
  lld-link: error: undefined symbol: _mainCRTStartup
  lld-link: error: undefined symbol: ___acrt_iob_func
  lld-link: error: undefined symbol: ___stdio_common_vsprintf
```

**所以"用一个真 32 位目标跑一遍"在本机不是可执行判据。** 替代判据如下，**两条都不假装是 32 位测试**：

**判据 2a — 扰动结构体，证明检测器可达。**
在运行时加一个只在测试编译时生效的开关，把 `MikoStringHeader` 改成三个字段：

```c
#ifdef MIKO_TEST_HEADER_PERTURB
typedef struct { size_t length; size_t capacity; size_t pad; } MikoStringHeader;   /* 24 字节 */
#endif
```

然后用 `-DMIKO_TEST_HEADER_PERTURB` 编译并运行那条"生成器自报偏移 vs 运行时自报 `sizeof`"的比较用例，**它必须红**。

**这条证明的是"检测器能红"，不是"布局对"。** 两者的区别很重要：一个从来没红过的检测器，与没有检测器，在证据上等价。

**判据 2b — 断言真实的等式，让我在 64 位上也有观测。**
新增一个用例，断言：

```
运行时 sizeof(MikoStringHeader) == 生成器实际使用的偏移
```

生成器把偏移写进产物（一个导出的全局常量或一个启动时调用），运行时用自己的 `sizeof` 比。**64 位上它绿，但绿的是一条真等式，而不是"两边都写着 16"。**

**在拿到 32 位工具链之前，2a + 2b 是这条缺陷能取得的最强证据。** 我不声称它们等价于 32 位验证。

### 判据 3：现有行为不许变

`runtime-resource` 17/17、`difftest` 67 pass / 2 known / 0 fail 在 B 阶段必须全绿。
C 阶段会动字面量交付路径，**那时 `print("字面量")` 的所有用例都是回归面**，要单独列。

---

## 5. 受影响面

| 对象 | 影响 |
|---|---|
| `compiler/codegen_ll.miko` | `intern_string` 一处；C 阶段要动字面量交付 |
| `runtime/miko_runtime.c/.h` | B 阶段加一个导出函数与一个断言入口；C 阶段加 `miko_str_literal` |
| 生成的 `.ll` | 2294 个常量各少 16 字节头（C 阶段），`align 8` 消失 |
| `irBytes` | 会变。**`2912556` 是含 2294 份头部副本的数，改后不可与它同表比较** |
| 定点哈希 | C 阶段必变（IR 文本变了）。**这是"IR 文本哈希"，不是"编译器定点"** |
| 跨平台 | 32 位目标由"契约失效"变为正确 |

---

## 6. 台账措辞（按 Lead 要求附上）

`tools/fixedpoint-ledger.json` 的 `convergence` 字段记的是 **`--self` 产出的 IR 文本哈希**，不是"编译器的定点"。

本轮实测：
```
gen1.ll  3859028 B  dd0d1de8d0745d55…
gen2.ll  3859028 B  dd0d1de8d0745d55…
gen3.ll  3859028 B  dd0d1de8d0745d55…
gen1.exe / gen2.exe / gen3.exe  949760 B
```
**`dd0d1de8…` 是 `.ll` 的哈希。同一个账本里 `dist/miko.exe` 的 `irBytes` 是另一个产物（C++ 引擎为编译器源码产出的 IR），两者不同类。**
**凡 `convergence` 字段都应写明"IR 文本哈希"。一个被叫错名字的数，比一个错的数更难发现。**

---

## 7. 本方案用到的读数与命令

```
2294 / 0 分类：out/t37/boot3/*/gen1.ll
  Get-Content gen1.ll | Where-Object { $_ -match 'align 8' }
  落在 unnamed_addr constant 上 2294，落在指令上 0

GEP 偏移 16：同上文件
  getelementptr inbounds [N x i8], ptr @.str.X, i64 0, i64 16  → 2294 次

C 结构体是否跨边界：同上文件
  MikoStringHeader 0 次，MikoGcBlock 0 次

含字符串的程序才有 align：
  examples/hello.miko（无字符串字面量，print(a+b)）→ align 0
  out/t37/strprobe.miko（两个字面量）            → align 2

sizeof 实测：
  clang -m32 → 链接失败（无 32 位 CRT）
  clang 64位 → sizeof(size_t)=8  sizeof(MikoStringHeader)=16
```

---

## 8. 我不做的

- **不声称 32 位会崩** —— 没有 32 位工具链，那会是没测过的断言。我说的是契约失效，可从代码推出。
- **不声称 B 阶段就等于修好** —— 它把静默变响亮，副本还在。
- **不顺手改 `codegen_ll.miko`** —— 它不在我的写作用域内，这份是方案。
