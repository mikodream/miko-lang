# T89 S2 的 bootstrap 失败：一个模块看不见的名字，一路静默到链接期

**状态：已修（`type.miko` 收下 `vec_elem_type`）。归属 runtime。**
**读数**：本文件里的每一条都是本轮实测，命令与输出附在对应小节。

---

## 0. 一句话

**`codegen_ll` 调用了一个它既没有定义、也没有 import 的函数。编译器没有报错。**
名字被 mangle 成模块局部符号，类型检查器给这个调用**默认返回类型 `i64`**，于是发出的 IR 只有一处缺陷：那个 `define` 不存在。`--self` 成功，4.9 MB IR 落盘；**链接期**才发现，而且是在**下一代**。

**这五处调用是 T89 S2 我自己加进去的，不是既有缺陷。** 见 §1。

---

## 1. 这不是历史缺陷 —— 我先说清这件事怎么被记错过一次

Lead 的第一版判断是「`codegen_ll` 自写成就一直在调未定义符号，是 queue 里 T29 那条 fail-open 被暴露」。**那个因果是错的。** Lead 自己复核后更正，我独立复核了同一条：

```
$ git show b44a34e:compiler/codegen_ll.miko | grep -c tc_vec_elem_type
0
$ grep -c tc_vec_elem_type compiler/codegen_ll.miko      # 现在
5
```

**基线 0 处，现在 5 处。** 没有历史缺陷可暴露 —— 是 S2 引入的。

> **方法论**：这是一种值得单独记的错误形状 —— **症状是真的，归因是假的**。
> 症状（链接失败、未定义符号）实测存在；「一直都有」这个因果没被测量。
> 两者混在一起时，读者会去找一个不存在的历史原因，比找不到更费时间。
> Lead 本轮把这类错误列为自己的一次记录，并要求我在报告里指出**我核过且不成立的主张** ——
> 这一条就是。

---

## 2. 失败的形状

```
bootstrap: gen1 link FAILED (exit 1)
  gen1.ll:24055:36: error: '%t14160' defined with type 'ptr' but expected 'i64'
```

五处调用，全部 mangle 到 `codegen_ll` 前缀：

```
compiler/codegen_ll.miko:2911   let elem = tc_vec_elem_type(ty);
compiler/codegen_ll.miko:3332   if dot == "[" && tc_vec_elem_type(ty) != "" {
compiler/codegen_ll.miko:3333   let velem = tc_vec_elem_type(ty);
compiler/codegen_ll.miko:4326   if tc_vec_elem_type(decl) != "" {
compiler/codegen_ll.miko:5198   if ty != "" && tc_vec_elem_type(raw_ty) != "" {
```

`codegen_ll.miko` 只 import `ast.miko` 与 `type.miko`；`tc_vec_elem_type` 当时定义在
`main_ll.miko:2573`。而 `main_ll` import `codegen_ll` —— **反向 import 会成环**。

实测（`out/t89/s2/selfx/miko.ll`）：

```
@codegen_ll__tc_vec_elem_type  调用 5 次，define 0 次
@main_ll__tc_vec_elem_type     define 1 次
```

## 3. 为什么它表现成「ptr 与 i64 比较」

`tc_fn_table` 只收 `Function` 节点，跨模块的未解析名字拿不到签名，于是 `parse_named_call`
的 `ret_ty` 用默认值 **`i64`**：

```llvm
%t14158 = load i64, ptr %t14157            ; tc_vec_elem_type 的实参长度（真的 i64）
%t14160 = getelementptr inbounds [17 x i8], ptr @.str.14159, i64 0, i64 16   ; "" 的地址（ptr）
%t14161 = icmp eq i64 %t14158, %t14160     ; ← i64 与 ptr 比较
```

**它是 `tc_vec_elem_type(...) == ""` 被当成整数与指针比较。** 类型错了，但 IR 结构合法，
所以只有 clang 的 verifier 能拒绝，而 clang 只看下一代。

## 4. 我的三条 S2 判据为什么全绿

这是本轮最值得记的部分 —— **判据都对，覆盖有一个形状恰好是「编译器编译自己」的洞**：

| 判据 | 为什么看不见 |
|---|---|
| `difftest` 131/2/0 | `250`/`251` 是小程序，它们触发的是**用户程序里的 vec**；而 `tc_vec_elem_type` 是 **codegen 在编译 vec 代码时**才被调用 —— 只有**编译器自己**被编译时才发生 |
| `vec-ir-check` 23 条断言 | 断言的是 vec 程序的 IR，那些 IR 是对的 |
| `--self` exit 0 | 4.9 MB 全部发出。失败在**链接**这一步，三条判据都不碰 |

> **结论：`bootstrap` 必须是 S2/S4 的判据，不能只是 S4 的。**
> 「`--self` 成功」不等于「编译器能产出可执行文件」。

## 5. 修法与理由

**选 (b)：把 `tc_vec_elem_type` 移到 `type.miko`，改名 `vec_elem_type`，两处 caller 都通过
已有 import 拿到它。**

| 方案 | 判断 |
|---|---|
| (a) `codegen_ll` import `main_ll` | **错** —— `main_ll` 已 import `codegen_ll`，成环 |
| **(b) 移进 `type.miko`** | **对** —— `codegen_ll` 已 import 它，而且「解析类型的拼写」本来就属于这个模块（`int_literal_digits`、`literal_range_error`、`infer_*` 都在这里）|
| (c) 在 `codegen_ll` 里复制一份 | **错** —— 一个插在「负责发 IR 的模块」里的、第二个带尖括号配平的解析器 |

`tc_declared_type`、`tc_compatible` 等**原地不动**：codegen 不需要它们，搬它们只增加风险。
只有 codegen 真正需要的那一个函数移动。

**没有留下 wrapper。** 第一版我留了一个一行 forwarder 保留 `tc_vec_elem_type` 名字，
实测它自己成了**第 56 个零位置函数**（T93 从 55 涨到 56）。删掉后回到 55。
**一个一行的转发函数是「一件事的两个名字」，代价是它自己的一条 DWARF 缺口。**

## 6. 给下一个人的判断依据

**`codegen_ll` 里出现任何非本模块、非 `ast.`/`types.` 前缀的函数名，就是这一类缺陷。**

可复现的检查（不需要 bootstrap，几十秒）：

```
dist\miko.exe --self <prefix>
# 然后在 <prefix>.ll 里找形如
#   call ... @<module>__<name>(...)
# 而对每个 (module,name)，都要问：
#   define ... @<module>__<name> 存在吗？
```

本轮实测：修复前 `codegen_ll__tc_vec_elem_type` **5 调用 / 0 定义**；修复后 `type__vec_elem_type`
**7 调用 / 1 定义**。

> **这一条值得升级成工具判据**：`--self` 的产物里「被调用但无定义、且不是 `declare`」的符号数
> 必须为 0。它不需要链接、不需要 SDK，比 `bootstrap` 便宜两个数量级，而且能直接命名符号。
> 建议作为 T93 之后的一个小任务（T111）。

## 7. 与既有记录的关系

| 记录 | 关系 |
|---|---|
| `docs/GLOBAL_QUEUE.md` T29 | 「self 对未定义符号 fail-open」。**本条不是它的实例** —— 见 §1，基线 0 处调用。它是**同一个洞的第二个面**：T29 是 `--emit-ir` 就漏，本条是 `--self` 也漏且更晚被发现 |
| T81 | 同一族「仪器选错/看不见」，但 T81 是选错编译器，本条是选错判据覆盖 |
| T78 | 「cpp 拒绝、self 接受」的同类：这里两边都不报，直到链接 |
