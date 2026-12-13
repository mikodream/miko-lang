# needs-threads 的架构选择 —— 一个决定，不是两件事

**状态：写清选择，不做决定。归属 Lead。**
**依据**：T94 分级（`needs-threads` 33 个）与 `runtime/miko_runtime.c` 的现有结构。

---

## 0. 为什么这是个决定而不是任务

`miko_runtime.c` 里有这样一层：

```c
#ifdef _WIN32
static void miko_file_table_acquire(void) {
    InitOnceExecuteOnce(&miko_file_table_once, miko_file_table_init, NULL, NULL);
    EnterCriticalSection(&miko_file_table_lock);
}
#else
static pthread_mutex_t miko_file_table_lock = PTHREAD_MUTEX_INITIALIZER;
static void miko_file_table_acquire(void) {
    pthread_mutex_lock(&miko_file_table_lock);
}
#endif
```

**同一个函数名，两份实现，由预处理选一份。** `miko_mkdir`、`miko_thread_trampoline`、
`miko_gc_step` 的线程协调、`miko_mutex_*`、`miko_thread_*` 都是这个形状。

**Miko 没有预处理器。** 所以"把这 33 个函数搬进 Miko"这件事，**在动手之前必须先回答一个问题**：
这个 `#ifdef` 层去哪里？

**这不是一个实现细节，它决定 Miko 是否需要新增一种语言特性。**

---

## 1. 三条路，不是两条

### 路 A —— 平台层留在 C，Miko 调统一接口

**做法**：`#ifdef` 层原样留在 `runtime/miko_runtime.c`，暴露**已经统一了的**函数
（`miko_file_table_acquire` 名字相同、签名相同）。Miko 侧 `extern fn` 调用它们。

```miko
extern fn miko_file_table_acquire();
extern fn miko_file_table_release();

pub fn with_file_table(f: fn()) {
    miko_file_table_acquire();
    f();
    miko_file_table_release();
}
```

**代价**：

- **能搬的只有"用锁的代码"，不是"锁本身"**。33 个里，本身就实现平台差异的那些
  **实测是 13 个**（函数体内含 `#ifdef`/`#else`/`#endif`）：

  ```
  miko_mutex_create   miko_mutex_destroy   miko_mutex_lock   miko_mutex_unlock
  miko_thread_create  miko_thread_destroy  miko_thread_join
  miko_file_open      miko_file_destroy_lock   miko_file_lock   miko_file_unlock
  miko_gc_is_current  miko_gc_learn_stack_bounds
  ```

  → **实际可搬 20 / 33**，不是 25。
- Miko 侧多一层 `extern fn` 声明，**但这是 T95 已经在做的事**，不是新成本。
- **不新增任何语言特性。**

**收益**：今天就能做，与 `extern fn` 切片同路。

**风险**：**"平台层留 C"会变成一个永久豁免** —— 一旦接受，将来任何"这个得按平台不同"的
理由都可以援引它。需要在文档里写明豁免的边界（只限 `#ifdef` 层本身）。

### 路 B —— 给 Miko 加条件编译

**做法**：Miko 新增某种 `#if` 等价物（例如 `@cfg(target_os == "windows")` 或
`when windows { }`）。整层搬进 Miko。

**代价**（这是选择里最贵的一侧）：

- **一个新语言特性，带完整的设计面**：语法、作用域规则、两个分支的类型检查是否都做、
  未被选中的分支是否参与名字解析、错误信息怎么报、泛型/模块与之如何交互。
- **编译器的 IR 必须知道目标** —— 而 **T43 记录：self 后端今天不产生 triple 也不产生 datalayout**。
  也就是说路 B **依赖 T43 先做**，而 T43 仍未开工。
- **测试面翻倍**：每个 `when` 分支都要在对应平台上被跑到，否则未测分支腐烂。
  本项目已有 3 个平台（Windows/Linux/macOS）× 现有 CI，矩阵成本要算。
- **它会成为用户可见的特性**，不只是 runtime 的内部工具 —— 一旦有语法，用户就会用它，
  支持面随之扩大。

**收益**：33 个**全部**可搬，且"Miko 能写平台相关代码"这个能力本身对自举有意义。

### 路 C —— 只支持一个平台，其余不搬

**做法**：把 `#ifdef` 层固定在当前开发平台，其他平台明确不支持。

**代价**：与项目现状直接冲突 —— 发布包是六平台（`GLOBAL_QUEUE` 记录），
`miko-link.bat` / `miko-link.sh` 是两条路径，`dwarfcheck.ps1` 的注释里写着三种链接器行为。

**⇒ 我不建议路 C，列在这里是为了说清它被考虑过。**

---

## 2. 两侧的真实成本对比（能测的部分我测了）

| 维度 | 路 A（层留 C） | 路 B（Miko 有 cfg） |
|---|---|---|
| 需要的新语言特性 | **0** | **1（条件编译）** |
| 依赖未完成的任务 | 无 | **T43（triple/datalayout）** |
| 可搬的 needs-threads 函数 | **20 / 33**（实测） | 33 / 33 |
| 永久豁免 | **1 层**（`#ifdef` 本身，13 个函数） | 0 |
| 测试矩阵 | 不变 | **× 平台数** |
| 今天能否开工 | **能** | 不能（等 T43） |

**"20 / 33" 是实测的**：按"函数体内含 `#ifdef`/`#else`/`#endif`"判定，13 个命中。
我先前估的是"约 8 个、可搬 25 个"，**实测是 13 个、可搬 20 个** —— 估计偏乐观，已更正。

---

## 3. 我的建议，以及它的理由

**建议路 A，并把路 B 登记为 T43 之后才值得重新评估的问题。**

三条理由，按强度排：

1. **路 B 依赖 T43，而 T43 还没做。** 这不是"路 B 更难"，是**路 B 今天不可开工**。
   一个今天不能开工的方案不该挡住一个今天能开工的方案。
2. **路 A 的豁免面是封闭的。** `#ifdef` 层是**文件顶部的一小段**，不是一个可以无限扩张的
   借口 —— 只要文档写明"豁免只覆盖平台差异本身"，它不会侵蚀"消除 C"这个目标。
3. **"20 / 33"与"33 / 33"的差别，不改变任何里程碑。** 在 161 个函数里，
   **为最后 13 个平台适配函数引入一个语言特性，投入产出比不对。**

---

## 4. 需要 Lead 决定的三件事（我不决定）

1. **路 A 还是路 B。** 我建议 A，但这是语言设计决定。
2. **如果选 A，豁免边界怎么写。** 我提议："`runtime/miko_runtime.c` 里的 `#ifdef` 层
   是把一个平台差异收敛成统一函数名的一段适配代码，它不算'项目自己的 C 源码'，
   也不因此获得增长许可" —— 但这句话要不要写进 `GLOBAL_QUEUE`，你定。
3. **如果选 B，T43 要不要提前。** 路 B 让 T43 从"跨平台正确性"的一个条目变成
   "条件编译的前提"，优先级会变。

---

## 5. 一个我没测、但会影响判断的事实

**那 13 个"搬不走"的函数里，有没有被高频调用的？**

`miko_mutex_lock`/`unlock` 在 `miko_runtime.c` 内部被调用多次（文件表、GC 协调），
但**生成代码不调用它们**（`ir_runtime_decls` 里没有）。所以：

- 从"生成代码能调用的面"看，它们不计入；
- 从"runtime 内部逻辑"看，它们在。

**⇒ 如果目标是"没有 C 源码"，它们必须搬；如果目标是"生成代码不依赖 C"，它们不需要搬。**
**这两个目标不同，本轮的选择取决于你要哪一个。** 我按 T94 的口径（"消除 C/编译器的 C 依赖"）
写这份文档，但如果 Lead 心里是另一个口径，§2 的对比要重算。


