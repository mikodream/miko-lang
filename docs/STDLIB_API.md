# 标准库引擎可用性矩阵

Miko 有三个执行引擎，它们对同一个标准库的支持**不相同**。这份文档是唯一的声明处：某条能力在某个引擎上不可用，是一个**决定**，不是缺陷。

- **缺陷**进 `tools/known-defects.psd1`，有 owner、有清除任务、必须能被删除。
- **能力边界**进本文档与用例元数据，必须**可证伪**：断言它在声明的引擎之外永远不通过。

两者都该判红，但语义不同：缺陷转绿是"修好了"，能力边界转绿是"我们的事实陈述过期了"。`tools/stdlib-diff.ps1` 用 `UNEXPECTED-PASS` 表达后者。

---

## 引擎

| 引擎 | 选择方式 | 说明 |
|---|---|---|
| `interp` | `<miko> <src> --run` | C++ 前端的树遍历解释器 |
| `cpp-llvm` | `<miko> <src> --compile --emit-ir -o <file.ll>` | C++ 前端 + LLVM 后端 |
| `self-llvm` | `dist/miko --emit-ir <src> <prefix>` | 自举编译器（miko 写成）+ LLVM 后端 |

## 能力矩阵

| 能力 | interp | cpp-llvm | self-llvm | 说明 |
|---|---|---|---|---|
| `core.math` 全部函数 | ✓ | ✓ | ✓ | |
| `core.string` 标量函数（20/22） | ✓ | ✓ | ✓ | 见下节 |
| `core.string.split` / `join` | ✓ | ✓ | ✗ | 依赖 `vec<T>` |
| `vec<T>` 类型声明 | ✓ | ✓ | ✗ | **P0-STD-003，设计决定不补（路线 c）** |
| `vec_new/push/pop/get/set/len/clear/reserve` | ✓ | ✓ | ✗ | 同上 |
| 函数级模块拼接（只编可达函数） | — | — | ✓ | 自举专属机制，另两引擎整模块编译 |
| `to_string_char`，入参在 `0..255` | ✓ | ✓ | ✓ | 字节语义既定：`char` 是一个字节 |
| `to_string_char`，入参越界 | 报错 | 报错 | 报错 | **已对齐（T4b，随 T6 落地）** |
| `gc_stat(name)` | ✗（无 GC，可读错误） | ✓ | ✓ | 能力边界，非缺陷：解释器没有回收器，见下 |

`to_string_char` 越界那一行**曾经**是一条待修的不一致：解释器抛 `to_string_char code out of range`，两个编译后端按 `(char)value` 静默截断。T4b 已把它对齐 —— 三引擎现在都由 `miko_to_string_char` 报同一条错误（`runtime/miko_runtime.c:1796` 与 `src/runtime/Interpreter.cpp` 的同一守卫），并由 `tests/diff/36_to_string_char_range`、`37_to_string_char_negative` 守护。理由是字节域 `0..255` 之外没有"近似正确"的答案，静默截断会让越界错误变成一个看起来合法的字符。

`gc_stat` 那一行是**能力边界**，不是待修项。解释器的字符串是 `std::string` + RAII，**没有"未回收的垃圾"这个概念**，所以 `live_bytes`/`free_bytes` 在那边没有可对应的量。若给它造一组数字，测到的是"活 Value 持有的字节"，与原生回收器的"未回收块字节"同名而不同义 —— 那比拒绝更坏，因为两个不同的测量会共用一个名字并诱发直接比较。因此解释器**抛可读错误**（`gc_stat: the interpreter has no garbage collector`）而不是返回 0 或 -1：一个数字会被算术静默吞掉。这条边界由 `tests/diff/42_gc_stat_interp_refusal` 守护（该用例断言"拒绝"这件事本身），并由 `[backends=cpp-llvm,self-llvm]` 声明加 `UNEXPECTED-PASS` 保护 —— 将来若解释器有了回收器，声明过期会被判红。

### vec：为什么是能力边界而不是缺陷

`vec<T>` 与 `vec_*` 在 README 5.8 有文档、在 C++ 两引擎可用。自举后端**没有 vec runtime**，这是路线 c 的选择：等泛型（ROADMAP `#12`）落地再统一处理，而不是现在补一套半成品 runtime。

因此：

* `tests/stdlib/vec.expected` 声明 `backends=interp,cpp-llvm`——这条用例只对两个 C++ 引擎做断言。
* `stdlib-diff` 对未声明的引擎**不把失败计入缺陷**，但**把它意外通过计为 `UNEXPECTED-PASS`**。
* 自举前端拒绝 vec 时的诊断是能力边界措辞，不是"未知类型"：

```
error: vec<T> is not available in the self-hosted backend (P0-STD-003, a documented capability boundary)
 --> tests/stdlib/vec.miko:2:5
  |
2 |     let values: vec<i64> = vec_new();
  |     ^
```

这行诊断本身是可执行的声明：它说出限制、给出编号、指向本文档。

---

## 用例元数据

`tests/stdlib/<name>.expected` 支持的键：

| 键 | 含义 |
|---|---|
| `kind=pass` / `kind=fail` | pass：退出 0 且 stdout 匹配；fail：退出非 0 且有诊断 |
| `stdout=<text>` | `kind=pass` 的期望 stdout |
| `backends=<a,b,c>` | 本用例对哪些引擎做断言。省略 = 三个全断言 |
| `symbols=<a,b>` | 自举 IR 里**必须**被定义的模块函数符号（`<module>__<fn>`） |
| `absent=<a,b>` | 自举 IR 里**必须不存在**的模块函数符号 |
| `ir=unvalidated` | 本用例的自举 IR **故意**不合法，不参与 IR 校验 |

`symbols=` / `absent=` 是模块拼接的断言面。没有它们，"按函数粒度拼接"只是关于没人检查的代码的一句话——三条 import 用例能证明编译单元能过，但证明不了选对了函数。

`ir=unvalidated` 目前只有一条用例使用（`prune_failopen`），因为 fail-open 的定义就是"模块调用了编译器放不下的名字"，那种 IR 必然带未定义符号。这是构造上的必然，不是豁免。

---

## 变更这份文档的规矩

1. 把某能力在某个引擎上从 ✗ 改成 ✓，必须同时把对应用例的 `backends=` 改宽——否则 `UNEXPECTED-PASS` 会判红。
2. 把 ✓ 改成 ✗，必须给出编号与理由，并说明为什么这是决定而不是回归。
3. 不要把这里的能力边界搬进 `known-defects.psd1`。台账条目必须可清除，能力边界永不清除，混放会让台账失去意义。
