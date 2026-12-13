# T109 + T110 —— vec API 的三引擎真值表，以及一个没有结果类型的函数

**状态：先表，后决定。表是实测的，决定写在表下面。**
**归属 runtime。T89 S4。**

---

## 1. 真值表（实测，不是读码）

八行是 `nr_is_vec_api`（`main_ll.miko:1074`）里的全部名字。每一行在三个引擎上各跑一次，
程序形状统一为「建一个 `vec<i64>`，用掉这一个名字，打印一个能看出结果的东西」。

| 名字 | interp | cpp | self | 备注 |
|---|---|---|---|---|
| `vec_new` | 运行 → 输出 | 运行 → 输出 | **运行 → 输出** | 一致 |
| `vec_push` | 运行 | 运行 | **运行** | 一致 |
| `vec_pop` | 运行 | 运行 | **运行** | 三引擎都有，**但结果类型各不相同**（§2）|
| `vec_set` | 运行 | 运行 | **运行** | 一致 |
| `vec_clear` | 运行 | 运行 | **运行** | 一致 |
| `vec_reserve` | 运行 | 运行 | **运行** | 一致 |
| **`vec_len`** | **REJECT `unknown function 'vec_len'`** | **REJECT 同句** | **ACCEPT，然后 `use of undefined value '@program__vec_len'`** | **只 self 认，且 self 也编不出可执行文件** |
| **`vec_get`** | **REJECT `unknown function 'vec_get'`** | **REJECT 同句** | **ACCEPT，然后 `use of undefined value '@program__vec_get'`** | 同上 |

### 1.1 self 那一列的实际读数

```
vec_new      : runs -> 1  (exit 0)
vec_push     : runs -> 1  (exit 0)
vec_pop      : runs -> 1  (exit 0)
vec_set      : runs -> 5  (exit 0)
vec_clear    : runs -> 0  (exit 0)
vec_reserve  : runs -> 0  (exit 0)
vec_len      : LINK FAILED      <- 不是"拒绝"，是"接受了但发不出符号"
vec_get      : LINK FAILED
```

**`vec_len`/`vec_get` 在 self 上的状态比"多认识一个名字"更糟**：self **接受**它，
发出 `call ... @program__vec_len(...)`，而那个符号**没有任何定义**，于是链接失败。
这正是 T111 判据要抓的形状 —— 它和 T89 S2 的 bootstrap 失败是同一个洞：

```
T89 S2 : @codegen_ll__tc_vec_elem_type  5 调用 / 0 定义  -> 链接失败
T109   : @program__vec_len              1 调用 / 0 定义  -> 链接失败
```

**所以 `nr_is_vec_api` 那八个名字是照着 README 5.8 抄的，不是照实现了的 API 抄的 ——
这个假设被表证实了。** 六个是真的，两个不是。

## 2. `vec_pop` 的结果类型：三个引擎，两种答案

`vec_pop` 存在处都有，但它**返回什么类型**三引擎不一致。用「绑到一个不可能的类型」来问：

```miko
let v: vec<i32> = vec_new();
vec_push(v, 7);
let s: string = vec_pop(v);
```

| 引擎 | 结果 |
|---|---|
| interp | **REJECT** `cannot initialize variable 's' of type 'string' with 'i32'` |
| cpp | **REJECT** 同句 |
| self | **ACCEPT**，然后发出 `'%t38' defined with type 'i32' but expected 'ptr'` |

**interp 与 cpp 说 `vec_pop` 的结果是 `i32`（元素类型）。self 什么都没说。**

根因（读码确认，`main_ll.miko` 的 `tc_fn_ret`）：它查 `tc_fn_table`，而后者只扫
`Function` 节点；`vec_pop` 是内建，表里没有，于是返回 **`""`（未知）**，而 `""` 与
`tc_compatible` 的每一侧都相容。

**正确的绑定在三引擎上都能跑**（`let n: i32 = vec_pop(v)`），所以这不是"self 编不出
vec_pop"，而是 **self 不给它类型，于是错的程序也能过检查**，一路到 codegen 才炸。

## 3. 决定

### 3.1 `vec_len` / `vec_get`：**从 self 移除**

Lead 的判断我同意，并且表给了它两个独立理由：

1. **它们不是语言 API。** interp 与 cpp 报 `unknown function`，而那是**正确的** ——
   文档拼写是 `len(v)` 与 `v[i]`。一个引擎认一个别的引擎不认的名字，是"程序能在一个引擎上
   跑、换一个就不跑"的来源。
2. **self 认它也没有好处。** 它接受，然后链接失败。也就是说这个"能力"在 self 上
   **既不工作、也不报错** —— 比拒绝更糟。

**做法**：从 `nr_is_vec_api` 里删掉这两行。删掉之后，`nr_check_text` 不再为它们让路，
self 会报 `unknown function 'vec_len'`，**与 interp / cpp 逐字同句**。

**副作用必须说清**：`nr_is_vec_api` 有第二个调用点（`:3824` 附近，`imp_call_token_ok`），
它决定「这个 token 算不算已知名字」。删这两行会让含 `vec_len` 的程序在 import 解析阶段
更早失败 —— 那是想要的，但要在提交信息里写明。

### 3.2 `vec_pop` 的结果类型：**补上**

self 必须让 `vec_pop` 的结果类型是**元素类型**，与另外两个引擎一致。

补法：在 `tc_type_of` 的调用分支里，让内建 `vec_pop` 走一次「取第一个实参的 vec 元素类型」。
不是新机制 —— `tc_atom_type` 对 `v[i]` 已经这么做了（`tc_vec_elem_type(current)`）。

**`vec_get` 不补类型，因为它要被删。** 两者只补/删各一个，不是对称处理，理由在 §3.1。

## 4. 判据

| 判据 | 正向 | 负对照（必须红） |
|---|---|---|
| `vec_len`/`vec_get` 三引擎一致拒绝 | 三条引擎都报 `unknown function` | 保留一行，self 就会再次接受 → 该用例必须红 |
| `vec_pop` 结果类型是元素类型 | `let n: i32 = vec_pop(v_i32)` 三引擎通过 | `let s: string = vec_pop(v_i32)` 三引擎**都拒绝**；self 现在接受 → 补完必须红 |
| T111 | `UNDEFINED == 0` | 保留 `vec_len` 一行，它变成 1 |
| 反向约束 | `len(v)` / `v[i]` 不受影响（250/251） | — |
