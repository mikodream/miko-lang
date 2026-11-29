# 性能观察记录（T7 只测量，不优化）

本文件记录 T7 期间**观察到的性能事实**。按 T7 的边界，这些一律**只记录、不修改代码** ——
性能优化属于 T12（优化管线）。

每条都带可复现的入口，因为"改天再说"的清单如果没有复现方法，等于没有记录。

---

## F1. 单次 GC 停顿约 12 ms（全量 mark+sweep，无分代、无增量）

**观察到的事实**：4 000 000 次小字符串分配的负载上，`pause_max_us` 稳定在
**11 600 – 15 300 µs**（约 12–15 ms），`pause_total_us` 约 330 000 µs，`collections` = 30。

**为什么值得记**：对交互式程序，单次 12 ms 的停顿是肉眼可见的卡顿。当前回收器是
**全量 mark + sweep**：没有分代、没有增量/并发标记，`miko_gc_collect` 一次停顿覆盖
整个回收周期（`runtime/miko_runtime.c` 的 `miko_gc_collect`）。负载翻倍时活集不变
（`peak_live_bytes` = 128 字节），但**堆越大、块表越长，mark 与 sweep 都线性变长**，
所以停顿会随分配总量上升，而不随活集上升。

**复现**：
```
tools\bench.ps1                      # 看 "sweeps" 那行的 pause_max
```
或直接读计数器：`MIKO_GC_VERBOSE=1` 跑 `benchmarks\gc_churn.miko 4000000`。

**可能的优化方向（留给 T12，本次不动）**：增量标记、按块表分片回收、或先按"每次回收
最多处理 N 个块"设上限。

---

## F2. `--run` 没有传递程序参数的通道

**观察到的事实**：`src/main.cpp:164-167` 只接受**一个**位置参数（输入文件），其余位置
参数一律 `unexpected argument`。所以解释器模式下**无法**给被测程序传参数。

**后果**：`bench.ps1` 的 T2（interp/native 比值）只能让两侧都跑工作负载的默认规模
（`n = 500000`），不能像 T1/T3 那样用 `-Large`。这不是 bench 的偷懒，是 CLI 没有能力。

**影响面**：所有"需要规模参数的解释器基准"都受此限。`tests/diff` 里依赖 stdin 的用例
另有已知缺口（见 `docs/TEST_STRATEGY_PLAN.md` 的 stdin 通道死代码）。

**复现**：
```
build-vs-llvm\Release\miko.exe benchmarks\gc_churn.miko --run 500000
# error: unexpected argument: 500000
```

---

## F3. `MIKO_GC_STATS` 这个名字曾经说谎（T7 已修，记录原因）

**观察到的事实**：`MIKO_GC_STATS=1` 的实际语义是 `miko_gc_disabled = 2`，即
**关闭回收器、只保留记账**，与"打印统计"无关。

**T7 的处置**：新增 `MIKO_GC_NO_FREE` 作为正名，`MIKO_GC_STATS` 保留为别名并在代码注释
里写明它其实是"关闭回收"。真实统计开关是 `MIKO_GC_VERBOSE`。

**记在这里的原因**：这是"名字说谎"这一类缺陷的第三个实例（前两个：`dwarfcheck` 跳过断言
却退 0、`SKIP_RETURN_CODE 78`）。它不是性能问题，但它会让**基准测量本身**失真 ——
有人以为开了统计，实际是关掉了回收器。

---

## F4. 保守栈扫描使 `peak_live_bytes` 远小于"真正可达字节"

**观察到的事实**：2M–4M 次分配的负载上，`peak_live_bytes` 只有 **96–128 字节**，
而 `live_bytes` 在回收前可达 8 MB（阈值）。

**含义**：保守扫描把栈上任何"看起来像块地址"的字都当作存活依据，所以回收后仍留下的
极少数块说明该循环的活集确实接近 0；同时也说明 `live_bytes` 在两次回收之间**主要成分是
未回收的垃圾**，不是"可达字节"。`MikoGcStats` 的注释里已写清这一点，避免有人把
`live_bytes` 当成 RSS 或可达内存使用。

**这条不是缺陷**，是语义澄清，记在这里防止将来被误读。
