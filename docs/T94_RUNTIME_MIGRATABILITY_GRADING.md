# T94 —— 160 个 runtime 函数的可迁移性分级

**状态：分级，零迁移。归属 runtime。**
**读数**：全部实测。方法、命令与本轮的自我更正都写在 §1 和 §6。

---

## 0. 结论摘要

| 栏目 | 数量 |
|---|---|
| **runtime 里被定义、且进了目标文件的函数符号** | **161** |
| 其中 external（可被生成代码/其他 TU 调用） | **92** |
| 其中 static（文件私有） | **69** |

**分级的结论比预期更不利：能"不新增任何语言特性就搬进 Miko"的只有 11 个（6 external + 5 static）。**

| 分级 | 合计 | external | static |
|---|---|---|---|
| `needs-collector-internals` | **87** | 44 | 43 |
| `needs-threads` | **33** | 19 | 14 |
| `needs-ffi` | **30** | 23 | 7 |
| **`pure-computation`** | **11** | 6 | 5 |
| **合计** | **161** | **92** | **69** |

**这个数字本身就是 T94 最重要的产出**：它说清了一件事 —— **"把 runtime 改写成 Miko"的瓶颈不是 C 语法，
而是 87 个函数操作的是收集器的内部结构，而 Miko 今天没有表达它们的办法。**

---

## 1. 先更正两个数

### 1.1 Lead 给的 160 / 69 / 91，我实测是 161 / 69 / 92

我把 `runtime/miko_runtime.c` 编译成目标文件，问编译器要符号，而不是数正则：

```
clang -c -O0 runtime/miko_runtime.c -o rt.o
llvm-nm --defined-only rt.o | 只取 T/t 行
```

**为什么不用正则数**（我试过，错了两轮）：

- 第一轮按「行尾是 `{`」数，得 154 —— **漏掉 7 个函数体开在同一行或下一行的情况**。
- 第二轮按名字去重，得 150 —— **平台对（`#ifdef _WIN32` / `#else`）被算成两次又按名字合并**。
  `miko_mkdir`、`miko_thread_trampoline`、`miko_gc_table_acquire/release`、`miko_gc_step`
  各有两份源码，**只有一份进目标文件**。

**编译器给的答案不会犯这两种错**：它看到的是预处理之后、真正定义了的符号。

| | Lead 的数 | 实测 |
|---|---|---|
| 总数 | 160 | **161** |
| static | 69 | **69** ✓ |
| external | 91 | **92** |

**static 完全一致，external 差 1。** 我没有找出那一个的名字（缺少你那边的清单无法逐个比对），
所以我记录「161 = 92 + 69」并注明差异。**这个差异不影响分级的结论**（差 1 个函数不会改变
"87 个需要 GC 内部"这个量级）。

### 1.2 头文件不是完整清单

`runtime/miko_runtime.h` 里出现 **56** 个 `miko_*` 名字，而目标文件有 **92** 个 external。
**36 个 external 函数没有在头文件里声明** —— 包括 `miko_print_i64`、`miko_str_len`、
`miko_to_string_i64` 这些每个程序都在用的。

**这不是缺陷，是设计**：生成代码自己 `declare` 它们（`codegen_ll.ir_runtime_decls`），
头文件只声明 runtime 内部与 C 测试需要的那部分。实测：self 后端 declare 了 **44** 个
`miko_*`（其中 3 个是 T89 新加的 vec 入口），而这 44 个里有 36 个不在头文件里。

但**做迁移清单时必须以目标文件为准，不是头文件** —— 否则会漏掉 36 个最常被调用的函数。

---

## 2. 分级方法：传递依赖，不是直接依赖

**这是本分级唯一需要解释的方法选择，也是它比"看函数体里有没有 `malloc`"更好的地方。**

以 `miko_arg_at` 为例。它的函数体是：

```c
char* miko_arg_at(long long index) {
    if (index < 0 || index >= miko_arg_count()) {
        fprintf(stderr, "arg_at index out of range\n");
        exit(1);
    }
    return miko_str_adopt(miko_argv_storage[index + 1]);
}
```

**函数体里没有 `malloc`、没有 `MikoGcBlock`、没有线程。** 按直接依赖判，它该是 `needs-ffi`
（因为 `fprintf`）。但实测它落进 `needs-collector-internals`，因为：

```
miko_arg_at -> miko_str_adopt -> miko_str_alloc -> miko_str_alloc_cap
miko_str_alloc_cap 里：miko_slab_alloc(sizeof(MikoGcBlock) + ...)  +  miko_gc_step()
```

**字符串分配走的是收集器的 slab，并且带着 `MikoGcBlock` 头。** 所以任何"造一个字符串"的函数
**传递地**依赖 GC 内部。

> **我一开始怀疑这是传递闭包放大过头，去查了，结果证明分级是对的、我的怀疑是错的。**
> 这条留在文档里，因为下一个人会有同样的怀疑。

**分级取传递闭包上最"贵"的一档**，优先级（贵 → 便宜）：

```
G  收集器内部（MikoGcBlock / set / slab / 线程注册表 / 计数器）
T  线程（pthread / CRITICAL_SECTION / INIT_ONCE / trampoline）
W  Win32 API（VirtualQuery / DWORD / LARGE_INTEGER）
S  stdio 与文件系统（FILE* / fopen / _mkdir）
E  getenv
I  输出与进程（printf / fprintf / system / fgets）
A  裸内存（malloc / calloc / realloc / free）
L  时钟
M  libm
C  memcpy / memset / strlen / strcmp（在裸内存上）
```

一个函数只要传递地碰到 G，就是 `needs-collector-internals`，**哪怕它自己也用 stdio** ——
因为迁移它需要先有 GC 内部的表达能力，那是最难的一步。

---

## 3. 四档的定义，以及每一档"还缺什么"

### 3.1 `pure-computation` —— 11 个，**可以立刻搬**

| 函数 | ext | 行数 | 为什么是纯的 |
|---|---|---|---|
| `miko_arg_count` | ✓ | 6 | 读一个 static int，两次比较 |
| `miko_rand_i64` | ✓ | 7 | SplitMix64，纯整数运算 |
| `miko_seed_i64` | ✓ | 3 | 写一个 static |
| `miko_str_len` | ✓ | 6 | 读 `MikoStringHeader.length`，**指针算术** |
| `miko_str_payload_offset` | ✓ | 3 | 返回常数 `MIKO_HEADER_SIZE` |
| `miko_vec_header_bytes` | ✓ | 3 | 返回 `16 + sizeof(void*)` |
| `miko_file_token` | — | 3 | 位运算打包 |
| `miko_file_token_gen` | — | 3 | 位运算解包 |
| `miko_file_token_index` | — | 3 | 位运算解包 |
| `miko_gc_hash` | — | 7 | SplitMix 风格的地址散列 |
| `miko_str_header` | — | 3 | `((MikoStringHeader*)text) - 1` |

**"纯"不等于"能直接搬"。** 三个需要额外说明：

- **`miko_str_len` / `miko_str_header` / `miko_str_payload_offset`** 读的是
  `MikoStringHeader` 的内存布局。搬到 Miko 里，要么这个布局由一个 Miko 的 struct 表达
  （那就需要和 C 共享布局 —— **这正是 FFI 的用途**），要么这三个函数留在 C。
  **我建议留在 C**：它们三个一共 12 行，而让 Miko 和 C 共享一个 header 布局的代价远大于收益。
- **`miko_vec_header_bytes`** 返回 `sizeof(void*)`。Miko 今天**没有** `sizeof`，
  也没有 target 查询。它可以搬，但需要一个内建（`ptr_size()` 之类）。
- **`miko_file_token*`** 是三个 static，只在 `miko_runtime.c` 内部用。**搬它们没有外部收益** ——
  它们不是一个可被调用的 API，是三个位运算 helper。

**⇒ 真正"零成本可搬"的是 8 个，不是 11 个**：`arg_count`、`rand_i64`、`seed_i64`、
`gc_hash`，加上三个 `file_token*`（如果连带把文件表一起搬）。**而且这 8 个里没有一个是热点。**

### 3.2 `needs-ffi` —— 30 个

需要 `extern fn` + `ptr`，Stage 3（extern codegen）尚未落地。分布：

| 子类 | 个数 | 代表 | 还需要什么 |
|---|---|---|---|
| stdio / 文件 | 12 | `miko_read_file`、`miko_file_open` | `extern fn` + `ptr` + `FILE*` 的不透明句柄 |
| 输出 | 9 | `miko_print_i64`、`miko_eprint_str` | `extern fn`（`printf` 家族）|
| 裸内存 | 5 | `miko_gc_alloc_object` 之外的 alloc 路径 | `extern fn` + `ptr` |
| 进程 / 环境 | 4 | `miko_run_command`、`getenv` | `extern fn` |

**这一档的共同点：C 库已经在做实事，Miko 只需要能调用它。** 这是四档里**最接近可做**的一档。

### 3.3 `needs-threads` —— 33 个

需要 `extern fn` + 线程原语的可移植抽象。今天 `miko_runtime.c` 自己用 `#ifdef _WIN32`
做了这层抽象（`miko_mutex_create/lock/unlock`、`miko_thread_create/join`）。

**迁移这一档的真实代价不是 FFI，是那层抽象本身。** 如果 Miko 只有 `extern fn`，
那么每个用线程的 Miko 函数都要自己写 `#ifdef` —— 而 **Miko 没有预处理**。
所以这一档真正需要的是**「平台适配层留在 C，Miko 调用它的统一接口」**，
而不是"把线程逻辑搬进 Miko"。

### 3.4 `needs-collector-internals` —— 87 个，**这是真正的墙**

分布：分配与 slab 27、地址索引与集合 24、mark/sweep 19、统计计数器 17。

**这一档为什么是墙**：它们操作的是 `MikoGcBlock`、`miko_gc_head` 双向链表、
`miko_gc_set_*` 散列表、`miko_slab_*` 页分配器。**这些都是"在 Miko 里无法表达的指针算术与内存布局"。**

要搬它们，至少需要：

1. **`ptr` 类型与指针算术** —— 今天 Miko 有 `ptr`（`ir_type_for` 映射），但没有 `ptr + i64`；
2. **与 C 共享的 struct 布局** —— `MikoGcBlock` 有 5 个字段，其中 `next`/`prev` 是自引用指针；
3. **`extern fn` 的来回调用** —— GC 会被 runtime 调用，也会被生成代码调用；
4. **未定义行为级别的控制** —— `setjmp` spill、`memcpy` 到任意地址。

**⇒ 87 个不是"以后慢慢搬"，是"在语言能表达指针算术与内存布局之前不能搬"。**

---

## 4. `vec` 的三个函数：一个已落地的数据点

T89 刚做完的事正好给这一档一个实测样本：

| 函数 | 分级 | 实际怎么办的 |
|---|---|---|
| `miko_vec_new` | needs-ffi（malloc + memset） | **留在 C**，codegen 调用它 |
| `miko_vec_reserve` | needs-ffi（realloc + memcpy） | **留在 C** |
| `miko_vec_header_bytes` | **pure-computation** | **留在 C**（Miko 没有 `sizeof`）|

**三个都留在 C，而 T89 仍然成功** —— 因为 T89 的目标不是搬走 C，是让**生成代码**能操作 vec。
**这是 T94 该记住的先例：一个函数的"分级"和"该不该搬"是两个问题。**
`miko_vec_header_bytes` 是 11 个纯函数之一，而它留在 C 里是对的。

---

## 5. 这张表决定了 T95/T96/T97 什么

| 如果 T95 是… | 能覆盖 | 依据 |
|---|---|---|
| **搬 8 个纯函数** | 8 / 161 = **5%** | §3.1，且没有热点 |
| **加 `extern fn`（Stage 3）并搬 needs-ffi** | +30 = **38 / 161 = 24%** | §3.2 |
| **加线程适配层的 Miko 侧封装** | +33 = **71 / 161 = 44%** | §3.3，但需要"平台层留 C"的架构决定 |
| **加指针算术 + 共享布局** | +87 = **161 / 161** | §3.4，这是整个语言的一次扩展 |

**⇒ 我的建议顺序：先做 `extern fn`（Stage 3），再做 needs-ffi 的 30 个。**
理由：它把可迁移面从 5% 抬到 24%，而且是**其余三档的共同前提** —— 线程档需要它，
GC 档里的 `memcpy`/`setjmp` 也需要它。**先搬 8 个纯函数只涨 5%，不改变任何结构。**

---

## 6. 本次分级的自我更正（留档）

1. **数函数：正则数错两轮**（154、150），改用编译器要符号得 161。见 §1.1。
2. **头文件当清单**：56 vs 92，差 36 个最常用的函数。见 §1.2。
3. **怀疑传递闭包放大**：查了 `miko_arg_at`，证明分级是对的、怀疑是错的。见 §2。

---

## 7. 证据（`out/t94/`，git-ignored，可重跑）

| 文件 | 内容 |
|---|---|
| `symbols.txt` | `llvm-nm --defined-only rt.o` 的 T/t 行，161 条 |
| `external.txt` / `internal.txt` | 92 / 69 两个清单 |
| `bodies.xml` | 161 个函数体的精确边界（按花括号配对，不是按行）|
| `graph.xml` / `direct.xml` / `trans.xml` | 调用图、直接依赖、传递闭包 |
| `grade.csv` | **最终分级：161 行，每行 Name/External/Tier/Why/Lines** |

**复现**：
```
clang -c -O0 -w runtime/miko_runtime.c -o out/t94/rt.o
llvm-nm --defined-only out/t94/rt.o
```
