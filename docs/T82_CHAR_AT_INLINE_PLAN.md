# T82 方案 —— `char_at` 的内联位置：三个候选，一个实测否决两个

**状态：方案阶段，零实现代码。`runtime/`、`src/` 未改动。**

本文回答 Lead 的问题：**内联的正确位置在哪？** 三个候选（`alwaysinline` / 实现搬进头文件 / LTO），
每个的代价不同。

**先说结论：实测把三个候选压成了一个，而且它救不了 Lead 引用的那个基准。**

---

## 0. 先读这一条：**6.7× 这个数没复现出来，而且 LTO 在 `str_scan` 上没有收益**

Lead 给的读数：

```
同样 7200 万次访问
数组 a[j]    19.5 ms    IR: getelementptr + load（内联）
char_at     130.4 ms   IR: call i32 @miko_char_at（跨模块调用）
```

**我按同一形状重测，得到 1.69×，不是 6.7×：**

```
N = 20,000,000，交错 7 轮
  array a[j]  median  47.6 ms
  char_at     median  80.3 ms
  ratio       1.69x
```

（形状差异见 §5：我的对照是固定 64 元素数组，因为本语言数组是声明时定长的，
没有 `array_new`。这个差异必须写清楚，见 §5.3。）

**更要紧的一条**：在 Lead 引用的那个基准 `benchmarks/str_scan.miko` 上，
**LTO 完全没有收益**：

```
str_scan，交错 13 轮（两个二进制输出相同：20000 / 40600000，确认都跑了完整循环）
  baseline median 5.25 ms  min 4.11 ms
  LTO      median 5.09 ms  min 4.53 ms
  ratio    1.03x          ← 没有收益
```

而在我的 `char_at` 热循环探针上，**LTO 有明确收益，而 `always_inline` 没有**：

```
char_at 探针，N=2000 万（已验证时间随 N 线性增长：1M→10.6ms, 20M→36.3ms, 200M→301ms）
交错 9 轮，三个变体在同一进程内交替

  ca_base   (普通链接)          median 36.0 ms   min 34.8 ms
  ai        (always_inline)     median 37.3 ms   min 36.4 ms    ← 无效，略差
  ca_lto    (-O3 -flto -fuse-ld=lld)  median 31.2 ms  min 24.4 ms    ← 有效，1.15x
```

> **同一个内联，两个负载：`char_at` 探针 1.15×，`str_scan` 1.03×。**
> **`always_inline` 单独加在 runtime 上完全无效**（§2.0 实测，§2.1 解释为什么）。
>
> **`str_scan` 没有收益的原因不是"内存受限"，而是这个基准根本没在测 `char_at`**：
> 实测**空程序（只有 `print(1)`）就要 4.64 ms**，而完整的 `str_scan`（含 400000 次
> `char_at`）是 4.95 ms —— **4.6 ms 是进程启动，扫描只占约 0.3 ms**。
> §4.1 展开。
>
> **所以 Lead 那句「toolchain 的跨语言基准把内联定位为 `str_scan` 慢的主因」，
> 实测不支持。** §4.2 把三件事分开。

---

## 1. 现状（代码事实）

### 1.1 语义

```c
// runtime/miko_runtime.c:3181
int miko_char_at(const char* text, long long index) {
    long long n = miko_str_len(text);          // O(1): header 在 text-16
    if (index < 0 || index >= n) {
        fprintf(stderr, "char_at index out of range: index=%lld length=%lld text=[%.40s]\n",
                index, n, text);
        exit(1);
    }
    return (int)(unsigned char)text[index];
}
```

### 1.2 代码生成

```cpp
// src/codegen/NativeCompiler.cpp:2413
ValueInfo emitCharAt(llvm::Value* text, llvm::Value* index) {
    // The runtime performs the bounds check against the header length and
    // reports through miko_runtime_error, so the diagnostic is identical to
    // the self-hosted backend's.
    return {builder_.CreateCall(charAt_, {text, index}, "char_at.char"), Type(TypeKind::Char)};
}
```

`charAt_` 在 `:380-381` 建成 **ExternalLinkage** 的 `declare i32 @miko_char_at(ptr, i64)`。
所以 IR 里是一个**跨编译单元的调用**，没有函数体可供优化器内联。

### 1.3 实测 IR（`str_scan`）

```
declare i32 @miko_char_at(ptr, i64)          ; 第 21 行
...
while.body6:                                  ; 第 134 行
  %char_at.char = call i32 @miko_char_at(ptr %s8, i64 %i9)   ; 第 138 行 —— 热循环内
```

**`call i32 @miko_char_at` 出现 1 次，位于内层循环体。**
循环条件里的 `n` 已在循环外算好（`:124-125`），所以**内联后 `miko_str_len` 的重复计算也会消失**
—— 这是一个比"省一次 call"更实在的收益点。

---

## 2. 三个候选，逐个评

| 候选 | 做法 | 实测/代价 | 裁决 |
|---|---|---|---|
| **A. `alwaysinline`** | 给 `miko_char_at` 加 `__attribute__((always_inline))` | **实测无效**：37.3 ms vs 基线 36.0 ms（略差）。它是另一个 TU 的 ExternalLinkage 符号，`always_inline` 只在**同一 TU** 有意义 | **否决（已实测）** |
| **B. 实现搬进头文件** | 把函数体写成 `static inline` 放进 `miko_runtime.h` | 有效，但**每个包含头文件的 TU 各生成一份**；且 `miko_runtime_error`/`exit(1)` 的诊断路径要跟着搬 | **可行，但代价最大** |
| **C. LTO** | 链接时 `-flto`，让优化器看到 runtime 的函数体 | **实测有效（1.15×），越界检查完好**；但改变整个工具链的链接方式 | **唯一被实测支持** |

### 2.0 A 的实测（不是推断）

给 `runtime/miko_runtime.c` 的 `miko_char_at` 加上 `__attribute__((always_inline))`，
编译成功、链接成功、行为正确（总数 `101500000` 与基线一致），然后测：

```
  ca_base (无属性)      median 36.0 ms
  ai      (always_inline) median 37.3 ms     ← 慢 3.6%
```

**属性被接受，但什么也没发生。** 原因见 §2.1。

### 2.1 为什么 A 必然无效

`always_inline` 是**前端**属性：它要求编译器在**看到函数定义**的地方展开。
`miko_char_at` 的定义在 `runtime/miko_runtime.c`，而调用点在生成的 `.ll` 里 ——
**两个 TU**。前端在编译 `.ll` 时根本不知道有这么个函数体，`always_inline` 无从谈起。

> **`alwaysinline` 解决的是「同一个 TU 里编译器选择不内联」，不是「跨 TU」。**
> 把它加在 runtime 的 `.c` 上，唯一的效果是**在那个 TU 内部**（如果它自己调用自己）
> 强制内联。对 T82 零作用。

**这一条必须写下来**，因为它是三个候选里最容易被"顺手试一下"的那个。

### 2.2 为什么 B 的代价被低估

把实现搬进头文件，`miko_runtime.h` 会被**所有** C 消费方包含：

- `tests/runtime_*.c`（18 个测试）
- 生成的每个 `.ll` 链接的 runtime
- 任何嵌入方

每处都要重编一份 `miko_char_at` 的函数体。**更要紧的是**：`miko_runtime.c` 的
`exit(1)` 诊断路径依赖 `miko_str_len` 与 `stderr`，把它们一起搬进头文件，
就**把 runtime 的实现细节写进了公共头**——而这正是 `runtime/miko_runtime.h` 现在的
风格所避免的（它只暴露 `miko_char_at` 这种原型，见 §1.2）。

**而且**：头文件里 `static inline` 的函数体在 `-O0` 下**仍然是一次调用**。所以 B 的收益
在调试构建里恰好为零，在发布构建里才兑现——**收益依赖优化级别**，这本身就是坏味道。

### 2.3 为什么 C 是唯一被实测支持的

实测（§0）：`clang -O3 -flto -fuse-ld=lld` 在 `char_at` 热循环上 **1.15×**，而

**越界检查完好**（这是关键的安全约束）：

```
baseline:  char_at index out of range: index=99 length=5 text=[hello]   exit=1
LTO:       char_at index out of range: index=99 length=5 text=[hello]   exit=1
```

逐字节相同。LTO 内联了函数体，但 `miko_runtime_error` / `exit` 路径原样保留。

**代价**：LTO 是**工具链级**的改动。它要求：
- 链接器支持（Windows 上需要 `-fuse-ld=lld`；实测不加会报 `LTO requires -fuse-ld=lld`）；
- `dist/miko-link.bat` 的链接行整体改变；
- 所有目标文件都要用 `-flto` 编译，否则混合链接会退化；
- **跨语言基准的读数会整体平移**，所有既有基线失效。

---

## 3. 判据

Lead 给的方向是对的，我把它具体化。**三条，全是结构量，不含墙钟。**

### 3.1 主判据：IR 层 `call @miko_char_at` 出现次数

```
在 benchmarks/str_scan.miko 的 IR 里：
  assert count("call i32 @miko_char_at") == 0     （内联成功）
或
  assert count("call i32 @miko_char_at") == 1 且该调用不在循环体内
```

**为什么这是结构量**：它是 IR 文本里的字符串计数，与机器快慢、缓存、调度无关。
同一份源码在任何机器上给出同一个数。

**实测基线**：现在是 **1**，位于 `while.body6`（§1.3）。

**这一条能红**：只要 `emitCharAt` 还在发 `CreateCall` 且没有内联，它就至少是 1。

### 3.2 反向约束：越界检查不能丢（**这是本方案最关键的一条**）

内联是**唯一**能让越界检查消失的改动——如果实现者把函数体手工展开到 IR 里而漏掉
`index < 0 || index >= n` 那两个比较，程序会**静默读越界内存**，而不是报错。

```
assert 10_array_bounds 仍绿
assert vec_index_error 仍绿
assert char_at(s, 99) 在 5 字符的串上仍打印
       "char_at index out of range: index=99 length=5" 并 exit 1
```

**实测确认这条在 LTO 下成立**（§2.3）。**但它是必须被门禁守住的**，
因为「内联后检查还在」不是一个自动成立的性质，它取决于优化器没有把 `exit(1)` 路径
当作不可达而删掉——而 `exit` 是 `noreturn`，**优化器完全有理由那么做**。

> **这条判据的存在理由**：性能改动最典型的失败形态是「快了，因为少做了一件事」。
> 越界检查就是那个「一件事」。

### 3.3 反向约束：三引擎逐字节一致

```
assert difftest 全绿（interp / cpp-llvm / self-llvm 三方一致）
```

内联只影响 cpp-llvm 后端。若它改变了任何可观察行为，difftest 会红。

---

## 4. 建议：**先不要做内联**

理由是 §0 那个 1.03×。

### 4.1 `str_scan` 上 LTO 没有收益，**但这个基准本身没有在测 `char_at`**

```
str_scan:  baseline 5.25 ms  →  LTO 5.09 ms   (1.03x)
```

我一开始把原因写成「内存受限」。**那是推断，而且错了。** 实测三层空载对照
（各 9 轮取中位）：

```
空程序（只有 print(1)）                median 4.64 ms   min 3.93 ms
只 read_file + print(len)              median 4.62 ms   min 4.04 ms
完整 str_scan（400000 次 char_at）      median 4.95 ms   min 4.46 ms
```

**空程序就要 4.64 ms。** 也就是说 `str_scan` 的时间里，**约 4.6 ms 是进程启动**，
`read_file` 的 I/O 在里面看不出来（4.62 vs 4.64，在噪声内），
而 400000 次 `char_at` 只贡献约 **0.3 ms**。

> **这两个数字本身就是噪声的标尺**：同一台机器、几分钟之内，`str_scan` 的中位数
> 测到过 **5.25 ms**（§0 那组 13 轮）和 **4.95 ms**（这组 9 轮），相差 6%。
> **而 `char_at` 的贡献是 0.3 ms，约为这两次读数差的 1/10。**
> 也就是说：**这个基准要测量的东西，比它自己的测量噪声还小一个量级。**

**所以「LTO 在 `str_scan` 上 1.03×」证明的不是「瓶颈是内存」，
而是「这个基准测不到 `char_at`」：它的信噪比大约是 0.3 / 4.95 ≈ 6%，而测量噪声本身就接近这个量级。**

> **这一条要写在这里，因为它会误导下一个人**：看到「LTO 在 str_scan 上 1.03×」就得出
> 「内联没用」是错的。正确的读法是「str_scan 的分辨率不够，且它的信噪比被进程启动吃掉了」。

**要测 `char_at`，必须把调用次数拉到让扫描时间显著超过进程启动** —— 我的探针
（2000 万次，36 ms 对 1.8 ns/次）就是这样一个负载。**注意这也解释了为什么 `str_scan`
作为回归线是有效的**：它验的是「n 从 10k 到 40k 时间不变」这个**相对性质**，
而不是绝对性能——进程启动在两边都有，差值把它消掉了。

### 4.2 但要区分三件事

| 问题 | 答案 | 依据 |
|---|---|---|
| `char_at` 是否该内联？ | **是**，紧凑循环里值 1.15× | §0 第二个实验，36.0 → 31.2 ms |
| 内联能否让 `str_scan` 变快？ | **不能** | 1.03×，但见 §4.1：这个基准测不到 `char_at` |
| `str_scan` 慢的**真因**是什么？ | **不是 `char_at`**。它 4.95 ms 里 4.64 ms 是进程启动 | §4.1 三层空载对照 |

**Lead 的表述把前两件事合并了**："toolchain 的跨语言基准把它定位为 `str_scan` 慢 4.04–8.25× 的主因"。
**实测不支持这个定位**：`str_scan` 的总时间与「只读文件」无法区分，所以它慢的原因
**不可能是 `char_at`**（一个贡献低于噪声的成分不是主因）。

**在改动任何代码之前，这条必须先纠正**，否则会去优化一个不在关键路径上的东西。

### 4.3 建议的顺序

1. **先重做 `str_scan` 这个基准，让它能分辨 `char_at` 的开销 —— 按「工作量/地板」比算，不按遍数拍。**
   §4.1 已经证明现在的 20 遍信噪比约 0.1。实测扫描遍数与比值的关系（`floor` = 空程序
   4.67 ms，各 9 轮中位）：

   | scans | total ms | work ms | **work/floor** |
   |---|---|---|---|
   | 20 | 5.15 | 0.48 | **0.10** ← 现状 |
   | 200 | 11.73 | 7.06 | **1.51** |
   | 2000 | 79.36 | 74.69 | **15.99** |
   | 4000 | 150.76 | 146.08 | **31.27** |
   | 6000 | 236.69 | 232.02 | **49.66** |

   **门槛取 `work/floor ≥ 10`（toolchain 的 H3 口径）。** 按本机读数，**2000 遍**刚好过线
   （15.99）。**注意这个比值随机器变化**：Lead 在同一任务上测到 2000 遍时 work ≈ 29.93 ms、
   floor 5.39 ms ⇒ 比值 5.6，**未过线**。所以**实现时要就地测这个比值，不要照抄遍数** ——
   这正是本文反复记录的那条纪律：一次读数不能当规则；
2. 新基准上再测内联收益（预期 ~1.15×，但要在新形状上实测）；
3. 若确认值得 → 走 LTO（候选 C），判据 §3；
4. **候选 A 无论如何都不做**（§2.0 已实测无效）；
5. **候选 B 只有在 LTO 不可接受时**才考虑（例如某些平台没有 lld），并且必须接受
   "收益依赖优化级别"这个缺陷。

**注意 §4.3 第 1 步改变的是基准，不是实现。** 它有两个副作用要想到：
- `tools/bench-ledger.json` 里 `str_scan` 的基线会失效，需要重新记录；
- **`benchmarks/` 是 toolchain 的写作用域**，且它那边的跨语言表正在用 `str_scan` 出数字
  （4.04–8.25×）。**若这个基准的信噪比不够，那张表的读数一起有问题。**
  所以重做基准归 toolchain，不归 runtime。

---

## 5. 我的读数与 Lead 的差异，以及它为什么可能是形状差异

### 5.1 数字对照

| | Lead | 我 |
|---|---|---|
| `char_at` vs 数组 | 130.4 / 19.5 = **6.7×** | 80.3 / 47.6 = **1.69×** |
| 迭代数 | 7200 万 | 2000 万 |

### 5.2 可能的差异来源（**未验证，标注为假设**）

1. **迭代数不同**：7200 万 vs 2000 万。若 Lead 的 `char_at` 版本有 O(n²) 成分
   （例如每次 `char_at` 都重新 `miko_str_len` 且未被提出循环），迭代数越大比值越大。
2. **数组形状不同**：我用 64 元素固定数组（本语言数组声明时定长），Lead 可能是更大数组。
3. **字符串来源不同**：我用 `read_file`（堆上的字符串），Lead 可能用字面量。

### 5.3 为什么我不用 Lead 的形状直接复现

本语言的数组是 `[T; N]` 声明时定长，**没有 `array_new`**（实测：`error: unknown function 'array_new'`）。
20000 元素的动态数组写不出来。用字面量写 20000 个元素，clang 会把索引折掉，
**测到的是常量**。所以只能用固定 64 元素做对照。

**这个差异必须写清楚，否则我的 1.69× 会被误读成"Lead 错了"。**
准确的说法是：**在两个不同形状上，比值是 1.69× 和（Lead 报的）6.7×；
它们测量的是不同的事，需要先统一形状才谈得上谁对。**

---

## 6. 不做的事

| 不做 | 为什么 |
|---|---|
| **不给 `miko_char_at` 加 `alwaysinline`** | §2.1：跨 TU，属性无效。加了只会让下一个人以为试过了 |
| **不把实现搬进头文件**（本轮） | §2.2：收益依赖优化级别，且把 runtime 细节写进公共头 |
| **不引入 LTO**（本轮） | §4：`str_scan` 上无收益；且它让所有既有基线失效，是一次工具链级决定 |
| **不为了「让 IR 里没有 call」而手写 IR 展开** | 那样越界检查会丢（§3.2），而这是本方案唯一必须守住的东西 |
| **不改 `miko_str_len`** | 它已经是 O(1)（header 在 `text-16`），不是瓶颈 |

---

## 7. 工作量估计

| 项 | 估计 |
|---|---|
| **A. 重做 `str_scan` 基准**（§4.3 第 1 步：work/floor ≥ 10）—— **归 toolchain，不是 runtime** | **1–2 h** |
| **B. 在新基准上测内联收益**（并重记 `bench-ledger.json` 的基线） | **1–2 h** |
| **C. LTO 接入 `dist/miko-link.bat`**（若 B 确认值得） | **3–4 h**，含跨平台验证 |
| **D. 判据 §3.1（IR 计数）** | **1 h** |
| **E. 判据 §3.2（越界检查 + 2 个既有用例）** | **1.5 h** |
| **F. 重新建立所有性能基线**（LTO 会让既有读数整体平移） | **3 h** |
| **合计（A+B，先弄清值不值得）** | **2–4 h** |
| **合计（A+B+C+D+E+F，真做）** | **≈ 12 h（1.5 人日）** |

**建议先做 A+B。** 最多 4 小时，可以决定后面 8 小时该不该花。

---

## 8. 证据文件（`out/t82probe/`，git-ignored）

| 文件 | 用途 |
|---|---|
| `str_scan.ll` | `str_scan` 的 IR，`call i32 @miko_char_at` 在 `while.body6` 内 |
| `charat.ll` | `char_at` 热循环探针的 IR |
| `ca_base.exe` / `ca_lto.exe` | 同一 IR，普通链接 vs `-O3 -flto -fuse-ld=lld`。**差值 1.15×** |
| `a.exe` / `lto2.exe` | `str_scan` 的两种链接。**差值 1.03×** |
| `oob.ll` / `oob_base.exe` / `oob_lto.exe` | 越界检查在 LTO 下完好（逐字节相同的诊断） |
| `out/t82/probe_charat.miko`、`probe_array.miko` | §0 的 1.69× 对照 |

**复现注意**：

1. 本 worktree 里 `miko --compile --emit-ir` 会报
   `failed to write LLVM IR ...: permission denied`（F6 的子进程环境问题）。
   **输出目录要用主树的 `out/`**，这是我实测绕开的办法。
2. `-flto` 在 Windows 上**必须**配 `-fuse-ld=lld`，否则报 `LTO requires -fuse-ld=lld`。
3. 所有比值都是**交错测量**（同一进程内 A/B/A/B 交替），不是分开跑再比 ——
   跨进程的读数不可比，这一轮已经吃过亏。
