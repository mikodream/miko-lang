# T94 复核 —— 两条判据的第二意见，不是第三个工具

**状态**：复核完成，零迁移。归属 toolchain（复核 runtime 的分级）
**对象**：`miko-team-runtime/docs/T94_RUNTIME_MIGRATABILITY_GRADING.md`
**方法**：不从文档出发，从源码与目标文件出发。凡是"我同意"的地方都给出独立读数；
凡是"我不同意"的地方给出可复现的命令。

---

## 0. 结论摘要

| 复核对象 | runtime 的判断 | 我的结论 |
|---|---|---|
| `needs-threads` 的 33 个需要预处理 | **"Miko 没有预处理"是主要障碍** | **不成立。** 33 个里 **20 个根本没有 `#ifdef`**，13 个有——而 **13 个全部可以推到一个 C helper 里**，Miko 侧零 `#ifdef` |
| `pure-computation` 里留 3 个在 C | 保留 `str_len`/`str_header`/`str_payload_offset` | **同意保留，但理由要改，而且结论因此不同**（§2） |
| 161 / 92 / 69 三个数 | 实测 | **复核一致**（§3） |
| `needs-ffi` 30 个是"最接近可做的一档" | 判断 | **同意，且有额外证据**（§3.2） |

**最重要的一句**：`needs-threads` 那 33 个的真正代价**不是平台抽象层需要预处理**，
而是**平台抽象层已经存在，只需要让 Miko 能调用它**。这两件事的成本差一个数量级。

---

## 1. `needs-threads` 段落：runtime 明确说这是它自己的不确定项

原文（`T94_RUNTIME_MIGRATABILITY_GRADING.md:175-178`）：

> **迁移这一档的真实代价不是 FFI，是那层抽象本身。** 如果 Miko 只有 `extern fn`，
> 那么每个用线程的 Miko 函数都要自己写 `#ifdef` —— 而 **Miko 没有预处理**。
> 所以这一档真正需要的是**「平台适配层留在 C，Miko 调用它的统一接口」**，
> 而不是"把线程逻辑搬进 Miko"。

**这段话的后半句是对的**（"平台层留 C，Miko 调统一接口"），**前半句的推理是错的**
（"所以每个 Miko 函数都要自己写 `#ifdef`"）。用实测说明。

### 1.1 33 个的 `#ifdef` 分布 —— 20 个没有

我逐函数取大括号区域，数里面的 `#if`：

```
no #ifdef at all (difference already in callees): 20
single-call swap (trivially pushable):             0
real control-flow divergence:                      13
```

**20 个根本没有 `#ifdef`** —— 它们是 `miko_file_read`、`miko_file_write`、
`miko_file_write_all`、`miko_file_close`、`miko_file_open_handle`、`miko_file_resolve`、
`miko_file_retire`、`miko_file_table_*`、`miko_thread_trampoline` 等。
它们的平台差异**已经在它们调用的函数里了**，所以它们自己的函数体是纯共享代码。

**runtime 的分级把它们归进 `needs-threads` 是对的**（传递闭包碰到线程就算），
但**"每个都要自己写 `#ifdef`"对它们不成立** —— 它们一行都不需要。

### 1.2 13 个有 `#ifdef` 的：全部可以推下去，实测

判据：**两个分支的差异是在"调哪个 API"，还是在"调用者之后做什么"。**
前者推得动，后者推不动。

逐个看过 13 个，**没有一个属于后者**：

| 函数 | WIN 分支 | POSIX 分支 | 可推？ |
|---|---|---|---|
| `miko_mutex_lock` | `EnterCriticalSection(&m->lock)` | `pthread_mutex_lock(&m->lock)` | ✅ 同形，只换 callee |
| `miko_mutex_unlock` | `LeaveCriticalSection` | `pthread_mutex_unlock` | ✅ 同上 |
| `miko_mutex_destroy` | `DeleteCriticalSection` | `pthread_mutex_destroy` | ✅ 同上 |
| `miko_mutex_create` | `InitializeCriticalSection` | `pthread_mutex_init != 0 → free+NULL` | ✅ helper 返回 int 即可 |
| `miko_file_lock` | `EnterCriticalSection` | `pthread_mutex_lock` | ✅ |
| `miko_file_unlock` | `LeaveCriticalSection` | `pthread_mutex_unlock` | ✅ |
| `miko_file_destroy_lock` | `DeleteCriticalSection` | `pthread_mutex_destroy` | ✅ |
| `miko_file_open` | `InitializeCriticalSection` | `pthread_mutex_init != 0 → free+NULL` | ✅ |
| `miko_thread_create` | `CreateThread(...)` + NULL 检查 | `pthread_create != 0` | ✅ helper 返回 handle 或 NULL |
| `miko_thread_join` | `WaitForSingleObject != → return 1`，**外加 `CloseHandle` + `handle=NULL`** | `pthread_join != 0 → return 1` | ✅ helper 收 `MikoThread*` 自己清理 |
| `miko_thread_destroy` | `if handle != NULL CloseHandle` | `if !joined pthread_detach` | ✅ helper 收结构体 |
| `miko_gc_is_current` | 一个宏/函数 | 一个宏/函数 | ✅ |
| `miko_gc_learn_stack_bounds` | **大段**走 `VirtualQuery` | **大段**走 `pthread_attr_getstack` | ✅ 两个分支**都只写 `miko_gc_stack_low/high` 并 `return 0/1`** |

**关键在最后一行。** `miko_gc_learn_stack_bounds` 是这一档里最"不像能推"的一个 ——
**89 行**、**四个平台分支**（`#ifdef _WIN32` / `#elif __APPLE__` / `#elif __linux__` / `#else` 兜底），
平台之间毫无相似性。但所有分支的**契约完全相同**：

```
输入：无
输出：int（0 = 失败，1 = 成功），副作用是写两个全局指针 miko_gc_stack_low/high
```

实测确认这个契约描述是准确的：

```
WIN-branch 代码行   : 45
POSIX-branch 代码行 : 24   （另有 __APPLE__ / __linux__ 两个子分支）
两分支都写 miko_gc_stack_low = : True
函数内 'return 0/1' 出现次数   : 10
```

（**更正**：本文初稿写的是"WIN 24 条 / POSIX 19 条"，那是按行数的粗估且漏了注释过滤条件。
准确数字是 45 / 24 代码行。**结论不变，但数字要与代码一致** ——
一个用来支撑"可以推下去"的读数如果本身不准，下一个人复核时就会先怀疑结论。）

所以它可以完整地推成一个 C 函数：

```c
int miko_platform_stack_bounds(char** low, char** high);   /* body has the #ifdef, all branches */
```

Miko 侧变成**一行调用**，零 `#ifdef`。**89 行里只有函数体是平台相关的，
而函数体本来就在 C 里。**

### 1.3 `miko_thread_join` 是唯一值得单独说的一条

它看起来最像"推不动"，因为 WIN 分支比 POSIX 分支多两条语句：

```c
#ifdef _WIN32
    if (WaitForSingleObject(thread->handle, INFINITE) != WAIT_OBJECT_0) return 1;
    CloseHandle(thread->handle);        /* 只有 WIN 有 */
    thread->handle = NULL;              /* 只有 WIN 有 */
#else
    if (pthread_join(thread->handle, NULL) != 0) return 1;
#endif
    thread->joined = 1;
```

**"多两条语句"不等于"控制流不同"。** 那两条语句是对**同一个结构体**的清理，
而 helper 收的正是那个结构体的指针：

```c
int miko_platform_thread_join(MikoThread* t);   /* returns 0/1, cleans up as the platform needs */
```

Miko 侧：

```
fn thread_join(t: ptr) -> i32 {
    if t == 0 { return 0; }
    return plat_thread_join(t);      /* one call, no #ifdef */
}
```

**推得动的判据不是"两个分支一样长"，是"两个分支的契约一样"。**

### 1.4 实测：这个模式真的能编译运行

不是推理。写了一个最小验证（C 里模拟 Miko 的 `extern fn`，因为 `extern fn` 尚未落地）：

```c
static int plat_mutex_lock(MikoMutex* m) {
#ifdef _WIN32
    printf("win-lock(%p)\n", (void*)m); return 0;
#else
    printf("posix-lock(%p)\n", (void*)m); return 0;
#endif
}
int main(void) {                     /* the Miko-shaped caller: ONE line, no #ifdef */
    MikoMutex m;
    if (plat_mutex_lock(&m) != 0) return 1;
    return 0;
}
```

```
clang --target=x86_64-w64-windows-gnu -O0 t.c -o t.exe   -> exit 0
./t.exe                                                  -> win-lock(...)  exit 0
```

（走 GNU target 是因为本机的 MSVC 路径撞上 T91b 的不完整 SDK，**诊断正确触发**，
这顺带证明了 T91b 的修复在有真实用户时是有效的。）

### 1.5 所以结论要改写成什么

runtime 的结论"平台层留 C、Miko 调统一接口"**是对的**，而它给出的**理由是错的**：

| | runtime 的说法 | 实测 |
|---|---|---|
| 障碍 | 每个 Miko 函数要自己写 `#ifdef`，而 Miko 没有预处理 | **20/33 一行 `#ifdef` 都不需要**；其余 13 个的 `#ifdef` 可以推成 C helper，Miko 侧零 `#ifdef` |
| 所以需要 | 一个"平台适配层留在 C"的架构决定 | **那层已经存在了**（`miko_mutex_*`、`miko_thread_*`、`miko_file_lock` 已经是统一接口），需要的是让 Miko 能**调用**它 —— 也就是 `extern fn` |
| 成本 | 高（要预处理） | **中**（要 `extern fn` + 一份 helper 重构） |

**⇒ `needs-threads` 的 33 个和 `needs-ffi` 的 30 个，前置条件是同一个：`extern fn`。**
runtime 在 §5 把两档写成"先 `extern fn`，再 `needs-ffi`"，然后线程档排在 `needs-ffi` 之后
且标注"需要架构决定"。**实测表明它们可以合并到同一批** ——
因为线程档需要的那个"架构决定"（平台层留 C）**已经是既成事实**，不是待做的决定。

这**改变 §5 的路线图**：不是 `5% → 24% → 44%`，而是 `5% → 44% → 44% → 100%`
（第二步同时拿下 `needs-ffi` 30 与 `needs-threads` 33）。**这就是 Lead 要的那个"改变计划的发现"。**

**但要说清一件事**：这不意味着 63 个都能立刻搬。它意味着**没有语言层面的新障碍**；
剩下的工作是 13 个 helper 的重构 + 63 个函数体的逐条翻译，那是**工程量**，不是**能力缺口**。
工程量可以估，能力缺口不能。

---

## 2. `pure-computation` 里留 3 个在 C：同意，但理由要换

runtime 的建议（`§3.1`）：

> **`miko_str_len` / `miko_str_header` / `miko_str_payload_offset`** 读的是
> `MikoStringHeader` 的内存布局。搬到 Miko 里，要么这个布局由一个 Miko 的 struct 表达
> （那就需要和 C 共享布局 —— **这正是 FFI 的用途**），要么这三个函数留在 C。
> **我建议留在 C**：它们三个一共 12 行，而让 Miko 和 C 共享一个 header 布局的代价远大于收益。

**我同意留在 C。但"代价远大于收益"这个论据里，"收益"被数错了**，而改正之后
**结论不变、但重要性变了**。

### 2.1 收益不是 12 行，是一个热点调用

`miko_str_len` **不是**一个可有可无的 helper。它被生成代码直接调用 ——
`compiler/codegen_ll.miko:3095` 发的是：

```
%t = call i64 @miko_str_len(ptr %s)
```

而 `stdlib/core` 里有 **32 处 `len(...)` 调用**。所以：

- 它不是 6 行代码，**每一次 `len()` 都是一次跨 TU 调用**；
- 这正是 **T82 的 `char_at` 发现**（跨 TU 不内联，同一类 tax），runtime 刚做完那个任务。

**所以"留在 C"的代价不是 0，是"每个 len() 一次不可内联的调用"。**

### 2.2 但结论仍然是留下 —— 因为真正的替代方案不是"搬进 Miko"

runtime 的推理是"留 C vs 共享布局"。**漏掉了第三个选项，而那个选项今天已经在用了。**

`miko_str_payload_offset` 的头部注释（`miko_runtime.c:211-220`）说得比 runtime 的分级更清楚：

> The generator lays out string constants itself and writes the header inline, hard-coding that
> distance as 16 (compiler/codegen_ll.miko:1532), while this file derives it from
> sizeof(MikoStringHeader). The two agree today because size_t is eight bytes; nothing checked that,
> and on a target where size_t is four they do not agree. **A generated program can now compare this
> return value against the constant its compiler used, and fail at startup** rather than carry strings
> whose capacity field reads zero.

**这个函数已经是一个跨语言契约探针。** 它的存在理由**不是**"让 Miko 读到布局"，
而是"让 Miko 拿一个数字，与它自己硬编码的 16 比对"。

**⇒ 所以 Miko 侧不需要共享 struct，也不需要 sizeof。它需要的是 `miko_str_payload_offset()`
返回的那个数。** 三者的正确形态是：

| 函数 | 该在哪 | 为什么 |
|---|---|---|
| `miko_str_payload_offset` | **留 C** | 它已经是权威读数的唯一来源（`MIKO_HEADER_SIZE`）。搬走就没有第二方可比对 |
| `miko_str_header` | **留 C** | 它是 `ptr - offset` 的封装；Miko 做不了指针算术 |
| `miko_str_len` | **留 C，但承认 tax** | 它读布局，Miko 读不了；**代价是每次 len() 一次跨 TU 调用** |

**结论与 runtime 相同，但理由变了**：不是"共享布局太贵"，而是"**它们已经是对的形态**——
一个提供权威数字，其余两个读它"。而且这条量化了一个 runtime 没有量的东西：
**留 `str_len` 在 C 的真实代价是 32 处 `len()` 的不可内联调用**，应该与 T82 的 LTO 结论一起看
（`MIKO_LTO=1` 能把这类跨 TU 调用内联，1.19× measured）。

### 2.3 一个 runtime 没提的选项，我认为不该做

`miko_vec_header_bytes` 返回 `16 + sizeof(void*)`。runtime 说它"可以搬，但需要一个内建
（`ptr_size()` 之类）"。

**我不同意加这个内建，理由是 T46 已经是一个活缺陷**：`MIKO_HEADER_SIZE` 被抄成 2294 份
字面量 16，在 32 位上是真错。**再加一个 `ptr_size()` 内建，等于给"布局常数散布在语言里"
再造一条通路。** 正确的方向是让**一个**权威读数（`miko_str_payload_offset` 那样的函数）
存在，而不是让语言提供拼装布局的能力。

---

## 3. 复核 runtime 的三个数（一致）与一个判断（同意）

### 3.1 161 / 92 / 69 —— 复核一致

我独立跑了一遍：

```
clang -c -O0 -w runtime/miko_runtime.c -o rt.o
llvm-nm --defined-only rt.o   -> 161 T/t symbols
```

**161 与 runtime 一致。** 至于 Lead 的 160 与 runtime 的 161 差 1，runtime 诚实地记录了
"我没有找出那一个的名字"。**我也没有** —— 因为我拿不到 Lead 的原始清单，
无法逐个比对。**这一条仍然悬着，应该由 Lead 那边对一次**，而不是让两个团队各自记一笔差异。

### 3.2 `needs-ffi` 是"最接近可做的一档" —— 同意，且我的数据支持

runtime 说这一档"C 库已经在做实事，Miko 只需要能调用它"。复核源码后同意。
额外的证据：**§1 的实测已经证明"Miko 侧一行调用 + C 侧带 `#ifdef` 的函数体"这个形态
今天就能编译运行**（用 C 模拟 `extern fn`）。所以这一档的障碍**只有** `extern fn` 的
codegen，别无其他。

### 3.3 传递闭包的方法 —— 复核同意，并确认 runtime 的自我更正是对的

runtime 在 §2 怀疑过"传递闭包放大过头"，查了 `miko_arg_at` 证明分级是对的。我复核了那条链：

```
miko_arg_at -> miko_str_adopt -> miko_str_alloc -> miko_str_alloc_cap
miko_str_alloc_cap: miko_slab_alloc(sizeof(MikoGcBlock) + ...) + miko_gc_step()
```

**确认。** 造字符串走 slab 且带 `MikoGcBlock` 头，所以任何造字符串的函数传递依赖 GC 内部。
runtime 的怀疑是合理的、查证是对的、保留记录的做法是对的。

---

## 4. 我不同意或要补的，汇总成一张表

| # | runtime 的说法 | 我的意见 | 依据 |
|---|---|---|---|
| 1 | `needs-threads` 的主要障碍是"Miko 没有预处理" | **不成立**。20/33 无 `#ifdef`；13/33 的 `#ifdef` 可推成 C helper，Miko 侧零 | §1.1–1.4 |
| 2 | 线程档需要一个"平台层留 C"的架构决定 | **那个决定已经是既成事实**：`miko_mutex_*`/`miko_thread_*`/`miko_file_lock` 已经是统一接口。需要的是 `extern fn`，与 `needs-ffi` 同一个前置 | §1.5 |
| 3 | 路线图 `5% → 24% → 44%` | **应为 `5% → 44% → 100%`**：`needs-ffi` 30 + `needs-threads` 33 共享前置，可同批 | §1.5 |
| 4 | 留 3 个 header-reader 在 C，因为"共享布局代价大" | **结论同意，理由换成**"它们已是对的形式：一个提供权威数字，两个读它" | §2.2 |
| 5 | `miko_vec_header_bytes` 可以搬，需要 `ptr_size()` 内建 | **不该加**。T46 已经是"布局常数散布"的活缺陷，不应再开一条通路 | §2.3 |
| 6 | 161 vs 160 差 1 未查明 | **两个团队都没查明**，应由 Lead 对一次清单，而不是各记一笔 | §3.1 |

---

## 5. 对 T95/T96/T97 的具体建议（替代 runtime §5）

| 步 | 做什么 | 覆盖 | 前提 |
|---|---|---|---|
| 1 | 搬 8 个纯函数 | 8 / 161 = 5% | 无。**不改变结构，所以不应该是第一步**（runtime 也这么认为） |
| 2 | **`extern fn` codegen + 13 个平台 helper 重构 + 搬 `needs-ffi` 30 与 `needs-threads` 33** | **71 / 161 = 44%** | `extern fn` |
| 3 | 指针算术 + 共享布局 | 161 / 161 | 整个语言的一次扩展 |

**第 2 步的内部顺序建议**：先做 13 个 platform helper（它们是纯重构，**可以在 C 里做，
可单独验证**，不依赖 `extern fn`），再做 `extern fn` codegen，最后搬函数体。
这样 `extern fn` 落地时，helper 已经就位且已被现有测试覆盖。

**理由**：`miko_gc_learn_stack_bounds` 的 89 行 / 4 个平台分支是这一批里最大的单点，
而把它推成 `int miko_platform_stack_bounds(char**, char**)` 是**纯 C 重构**，
今天就能做、今天就能验证，且**不引入任何语言特性**。先做它能在 `extern fn` 之前
就把"平台层留 C"这个架构**变成代码**，而不是留在文档里当决定。

---

## 6. 我不做什么

1. **不做迁移。** 这是分级复核，`needs-ffi`/`needs-threads` 的代码一行未动。
2. **不改 runtime 的文档。** 这是第二意见，不是替代。runtime 有权不同意并保留原文。
3. **不裁 161 vs 160。** 缺 Lead 的清单，无法逐个比对。
4. **不把 `miko_str_len` 的 tax 当成本次任务的结论。** 它是一个**量化**，
   该与 T82 的 LTO 结论合并考虑，不是 T94 的判据。

---

## 7. 证据与复现

```powershell
# 逐函数的 #ifdef 分布
$src = Get-Content runtime/miko_runtime.c
# （脚本见本次会话；按大括号配平取函数体，统计 #if 出现次数与两分支语句数）

# 目标文件符号数
clang -c -O0 -w runtime/miko_runtime.c -o rt.o ; llvm-nm --defined-only rt.o | grep -E ' [Tt] '

# 推送模式的可行性（最小验证，非推理）
clang --target=x86_64-w64-windows-gnu -O0 t.c -o t.exe    # exit 0

# 生成代码是否调用 miko_str_len
Select-String compiler/codegen_ll.miko -Pattern 'miko_str_len'
#   -> line 3095: st_emit(..." = call i64 @miko_str_len(ptr " + ...)
#   -> line 4445: "declare i64 @miko_str_len(ptr)\n"
```

**注**：本机 MSVC 路径撞上 T91b 的不完整 SDK，所以上面的 C 验证走 GNU target。
这不是绕过问题 —— T91b 的讲清诊断在第一次尝试时**正确触发**了。
