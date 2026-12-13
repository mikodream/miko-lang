# T84 —— `43_vec_string_across_gc` 是**进程启动方式敏感的 use-after-free**

**归属：runtime**。Lead 在合并 stdlib 成果后发现。

状态：**根因已定位，判据已给，待实现**。

---

## 0. 根因（Lead 已实测证明）

`runtime/miko_runtime.c` 有两处把「字符串正文指针反推块头」写成了**指针减法**：

```c
:1812   miko_gc_mark_block((MikoGcBlock*)((char*)object - MIKO_HEADER_SIZE) - 1);
:1900   miko_gc_mark_block((MikoGcBlock*)((char*)candidate - MIKO_HEADER_SIZE) - 1);
```

`- 1` 不是「减一个字节」，是「减一个 `MikoGcBlock`」。而且 `- MIKO_HEADER_SIZE` 发生在**强转之前**，所以它也是按 `MikoGcBlock` 步长的指针减法。

**实测**（`out/t84/probe.c`，本机 `sizeof(MikoGcBlock) = 40`、`sizeof(size_t) = 8`、`MIKO_HEADER_SIZE = 16`）：

```
object（字符串正文）在 block 起址 + 56 处
正确反推  object - 16 - 40                = block + 0     ✅
代码实际  (MikoGcBlock*)(object - 16) - 1 = block - 585   ❌
```

**多退了 585 字节**，指向一个与真实块完全无关的地址。

**对照**：同一个文件里 `miko_gc_payload`（`:1776-1780`）写的是

```c
return (char*)block + sizeof(MikoGcBlock) + MIKO_HEADER_SIZE;
```

—— 那是正确的。所以这不是「布局理解错了」，是**一行类型写错**，而且写错的那行没有对照物。

**为什么它是间歇性的**：`miko_gc_mark_block` 第一件事是 `if (block->marked) return;`。那个错误地址上的 `marked` 字段（offset 24）读到什么取决于内存内容：
- 非 0 ⇒ 直接 return，真实块不被标记 ⇒ 元素被 sweep ⇒ **use-after-free**（观察到的症状）；
- 为 0 ⇒ 继续走，但标记的是**别的块** ⇒ 真实块仍被回收，同时可能把无关块标成存活（泄漏）。

两种结局都错，但哪个发生取决于那个地址上有什么，所以同一二进制时红时绿。

**这解释了本轮全部读数**：

| 观察 | 解释 |
|---|---|
| difftest 下 4/5 失败 | 不同的栈/堆布局让 `block-585` 落在不同内容上 |
| 同一个 exe 直调 5/5 通过 | 同一进程布局下那个地址恰好是 0 或恰好不影响 |
| `MIKO_GC_NO_FREE=1` 下通过 | 不回收就没有 use-after-free |
| `MIKO_GC_STRESS=1` 下通过 | 每次分配都收集，活集≈0，vec 头几乎总在寄存器/栈顶被扫到 |

---

## 1. 修法

两处（`:1812`、`:1900`）改为与 `miko_gc_payload` 对称的写法：

```c
miko_gc_mark_block((MikoGcBlock*)((char*)object - MIKO_HEADER_SIZE - sizeof(MikoGcBlock)));
```

**要求**：不要只改一处。两处是同一个错误的两个实例，只改一处会让另一条路径继续错，而且下次红的时候名字会指错。

**更稳的做法（推荐）**：抽一个函数，让「块头 ↔ 正文」的双向换算只有一份实现：

```c
static MikoGcBlock* miko_gc_block_of_string(const char* text) {
    return (MikoGcBlock*)((char*)text - MIKO_HEADER_SIZE - sizeof(MikoGcBlock));
}
```

理由：`miko_gc_payload` 已经写了正向换算，反向换算散在两处且都错了 —— 这正是「一份契约写在多处」的形态（纪律 58）。抽出来之后，正向与反向并排放，写错一眼可见。

---

## 2. 判据（必须能红）

1. **一条静态断言**：`offsetof`/`sizeof` 关系写成编译期常量断言，让「布局变了但换算没变」无法通过编译。注意纪律 22：断言必须注明「改错了什么会让它失败」，且不能是自我比较。
2. **一条能在修复前稳定红的用例**。当前复现依赖布局，不可靠。建议用 `MIKO_GC_STRESS=1` + **显式大活集**（`hold` 参数，见 T12A 交付 2）：每次分配都收集，`vec` 头的元素必然被 `scan_vec` 走过，而 `mark` 走错地址 ⇒ 元素必被回收 ⇒ 必红。
3. **反向约束**：`47_stringmap_across_gc` 是同一机制的另一个用例（`StringMap` 也是 `vec<string>`），修好后必须仍绿。
4. **`miko_gc_payload` 与反向换算必须由同一条断言绑定**：正向算出的 payload 再反向推回，必须得到原块。这是唯一能防「两边各改一边」的检查。
5. **不许**提高 GC 阈值让它不回收来「修」——那只对 `MIKO_GC_STRESS` 之外的路径继续错。

---

## 3. 这条为什么进过台账又必须尽早清掉

它已经以 `Kind=DIFF` 单后端进了 `tools/known-defects.psd1`，理由是**间歇性失败会让同一次运行里其他读数一起可疑**。但台账的第三条规则是「转绿即 `STALE-LEDGER` 判红」——对这条缺陷，那是正确行为，因为「现在过了」不是证据。

**清除条件写死**：修复 + 上面第 2 条判据在修复前红、修复后绿 + `47` 仍绿，三者齐备才可删台账条目。

---

## 4. 为什么本文档开头写「归属 runtime」

Lead 定位到根因即停手，原因是：**改动 `runtime/miko_runtime.c` 是这个席位之外的写作用域**，而且这条缺陷的判据需要在 runtime 才算得出的活集上构造。交接单给的是「已证明的事实 + 待写的判据」，不是「照抄这个补丁」。

---

## 5. 原始记录（保留：下面是定位过程中的排除项）

**归属：runtime**。Lead 在合并 stdlib 成果后发现。

状态：**现象已钉死，机制未定位**。这是一份给 runtime 的交接单，不是缺陷报告。

---

## 1. 现象

`tests/diff/43_vec_string_across_gc` 的 cpp 列**间歇性失败**：

```
want: 175 / 0 / 7 / 441
got : -6944656592455360536 / <乱码字节> / <乱码字节> / 441
```

`-6944656592455360536` 是典型的**读已释放内存**结果，第三、四行是二进制垃圾（在控制台上显示为乱码）。

同一个可执行文件，两种运行方式给出**相反结果**：

| 运行方式 | 结果 |
|---|---|
| `& $exe`（PowerShell 直接调用，继承句柄） | **5/5 正确** |
| `& $exe 2>&1 \| Out-String`（管道捕获） | 20/20 正确 |
| difftest 的 `Start-Process -RedirectStandardOutput` | **稳定失败** |

**这不是 flaky 测试**，是同一个二进制在不同启动方式下行为不同。

---

## 2. 已排除的原因（都实测过）

| 假设 | 验证 | 结论 |
|---|---|---|
| 我（Lead）在 T47a 引入 | `runtime/miko_runtime.c` 最后改动 **2026-11-30**（`822b680`），T47a 只碰 `NativeCompiler.cpp` | **排除** |
| 编译器版本差异 | 主树 `build-vs-llvm/Release/miko.exe` 重建前后都复现 | **排除** |
| 优化档差异 | difftest 与手工都用 `--compile --emit-ir`（无 `--opt`）= `-O0`；`-O2` 也复现 | **排除** |
| 路径长度 / workdir | 把 exe 放到 `out/difftest/43_vec_string_across_gc.cpp.exe`（difftest 的确切路径）后，`& $exe` 直接调用仍 10/10 通过 | **排除**（路径不是触发条件） |
| GC 开关 | `MIKO_GC_NO_FREE=1` 下输出正确（不回收就不会读已释放） | 提示方向：**是回收问题** |
| 主树是否脏 | `git status` 干净 | **排除** |

**唯一剩下的变量是进程的标准输出句柄形态。**

---

## 3. 为什么这条现在才浮出来

`43` 从 `838865c`（`fix(gc): root container headers so vec elements survive a collection`）就有了，一直是绿的。它现在红，有三个可能：

1. **一直存在，只是 difftest 在此之前不经过 `Start-Process -RedirectStandardOutput`** —— 但这两种调用方式在 difftest 里用了很久；
2. **某个近期改动改变了栈布局**，让原本侥幸不触发的路径触发了。近期改动里**只有 T47a 碰过代码生成**（`NativeCompiler.cpp` 的数组元素 memcpy），而 43 用的是 `vec` 不是 `[T;N]`；
3. **机器状态变化**（ASLR 随机性、内存布局、TFM 版本）。

**三个里 3 最可能**，但它意味着「绿」一直依赖运气——这正是需要查清的理由。

---

## 4. 你要查什么（建议路径，不是指令）

`miko_gc_scan_vec`（`runtime/miko_runtime.c:1826`）与 `miko_gc_mark`（`:1792`）是核心：

```c
void miko_gc_scan_vec(void* object, MikoGcMarkFn mark) {
    long long length = 0;
    memcpy(&length, object, sizeof(length));
    char* data = NULL;
    memcpy(&data, (char*)object + 16, sizeof(data));   // ← 硬编码 16
    ...
    for (long long i = 0; i < length; i++) {
        void* element = NULL;
        memcpy(&element, data + (size_t)i * sizeof(void*), sizeof(element));
        mark(element);
    }
}
```

`mark` 是 `miko_gc_mark`，它对「正文指针」有五种反推块头的路径（`:1795`/`:1799`/`:1803`/`:1807`/`:1811`）。**值得查的三点**：

1. **`+ 16` 这个硬编码**。`MIKO_HEADER_SIZE` 是常量（T46 记着它被抄成 2294 份字面量）。这里若与生成侧布局不一致，读出的 `data` 是错的，`mark` 会标记一个垃圾地址——而 `miko_gc_find_object` 兜底可能什么也找不到，**静默不标记**。
2. **`data` 缓冲区本身是否受管**。`vec` 的 buffer 是普通 `malloc`/`realloc`（F5 记着它**永不回收**）。若 buffer 在 GC 后仍有效，但**里面的元素指针**指向的字符串被回收了，就是本症状。`scan_vec` 标记了元素，但**标记发生在 sweep 之前还是之后**？
3. **保守栈扫描的时机**。`vec` 头在栈上，栈扫描能找到它；但若 `scan_vec` 的回调**没被注册**（`miko_gc_alloc_object(bytes, scan)` 的 `scan` 传了 NULL），这一整条链就断了，而**表现正是 43 的症状**。

**先查第 3 点**：用 `--emit-ir` 看 `vec_new` 生成的 IR 里，`miko_gc_alloc_object` 的第二个参数是不是 `@miko_gc_scan_vec`。如果不是，43 能绿就意味着「靠保守栈扫描侥幸保住了」，而那是运气。

### 4.1 Lead 已经查过第 1、3 点，都**排除**了

**IR 实测**（`out/difftest/43_vec_string_across_gc.cpp.ll`）：
```llvm
declare void @miko_gc_scan_vec(ptr, ptr)
%vec.new.header = call ptr @miko_gc_alloc_object(i64 24, ptr @miko_gc_scan_vec)
```
- **scan callback 确实注册了**（第 3 点排除）；
- **分配大小 24 字节** = `{ i64 length, i64 capacity, ptr data }`，与 `%miko.vec_header = type { i64, i64, ptr }` 一致；
- `miko_gc_scan_vec` 读 `object + 16` 取 `data`，与偏移 16 一致（第 1 点排除）。

**所以链条是完整的**：`vec` 头是 GC 对象 → 栈扫描找得到 → `scan_vec` 会被调 → 它标记每个元素 → `miko_gc_mark` 反推块头。

**剩下的怀疑点只剩两个**：

**A. `mark` 对「已有 block 但未标记」的处理**。`miko_gc_scan_vec` 的元素是 `char*`（字符串**正文**），`miko_gc_mark` 走 `:1803` 的 `object_set` 路径时做 `(char*)object - sizeof(MikoGcBlock)`。**若字符串正文偏移是 16（`MIKO_HEADER_SIZE`）而 `sizeof(MikoGcBlock)` 不是 16，这个减法就错位。** T46 已经记着这个常量被抄成 2294 份字面量——`sizeof(MikoGcBlock)` 与 `MIKO_HEADER_SIZE` 是否相等，值得直接断言。

**B. 标记与回收的顺序**。若 `vec` 头在**本轮 sweep 之后**才被栈扫描找到（例如它在本轮从栈上被换出、或保守扫描漏掉了寄存器里的副本），那么 `scan_vec` 标记的时刻晚于 sweep，元素已被释放。**这解释「进程启动方式敏感」**——不同启动方式的寄存器/栈内容不同，保守扫描的命中率不同。

**B 是最可能的**。查法：在 `miko_gc_mark` 与 `miko_gc_mark_block` 里加计数，跑 43，看 `scan_vec` 被调了几次、每次标记了几个元素、`object_set` 命中几次。若某次 `scan_vec` 标记了元素但那个元素块**已在 free list 上**，就是 B。

---

## 5. 判据

1. **一条能稳定复现的用例或注入**。现在的复现依赖 `Start-Process -RedirectStandardOutput`，这不可靠。你需要让它**在任何调用方式下都失败**（修复前），否则修好后无法证明「修好了」。
   - 建议方向：加大活集、或用 `MIKO_GC_STRESS=1` 强制每次分配都收集（注意：**stress 在活集非零时语义已坏**，见你本轮的另一交付，先修它）。
2. **判据必须是结构量**：不能用「跑 10 次看几次失败」。要么用 `gc_stat("collections")` 断言回收确实发生，要么用 IR 断言 scan callback 被注册。
3. **反向约束**：`47_stringmap_across_gc` 是同一机制的另一个用例（`StringMap` 也是 `vec<string>` 承载），修好后它必须仍绿。
4. **不许**通过「提高 GC 阈值让它不回收」来修——那会让 `MIKO_GC_STRESS` 之外的路径继续错。

---

## 6. 这条与本轮其他任务的关系

**优先级高于 T82（`char_at` 不内联）**。理由：T82 是性能，T84 是正确性，且它是**发布路径上的 cpp 后端**。

**与 T12A 的三条交付不冲突**，但**共享同一个敌人**：`gc_churn` 与 `43` 都因为「活集≈0」或「读已释放」暴露不出问题。你本轮交付 2（`churn()` 加 `hold` 参数）会顺带提供排查工具。

**建议顺序**：先完成 T12A 的交付 1（修 `MIKO_GC_STRESS`），再做 T84——因为 stress 是你排查 T84 最有力的工具，而它现在是坏的。
