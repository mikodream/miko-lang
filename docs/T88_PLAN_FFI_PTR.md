# T88 方案：`extern fn` 声明与裸指针类型 `ptr`

**状态**：方案，未实现。**本文件不含任何代码改动。**
**基线**：HEAD `b44a34e387ac`，本 worktree 实测。
**探针**：`out/t88probe/`（git-ignored，可重跑）。

---

## 0. 结论摘要

**这个任务的前提里有一半是错的，而且错的方向让任务看起来比实际大。**

三件事必须先说：

1. **`byte` 已经存在。** C++ 前端有 `TypeKind::Byte`（`include/miko/sema/Type.h:11`），`src/sema/Type.cpp:213` 把 `"byte"` 与 `"u8"` 都解析成它，`src/codegen/NativeCompiler.cpp:299-300` 把它降成 `i8`。解释器同样认识它。**任务不需要造 `byte`，只需要让 self 认识它**，且它现在的状态是"有一个类型、没有任何表达式能产出它的非默认值"。实测见 §1.3。

2. **`char` 不是一字节，是四字节。** 两个前端都把 `char` 降成 `i32`：`compiler/codegen_ll.miko:463-464`、`src/codegen/NativeCompiler.cpp:301-302`。实测 `let a: [char; 4]` 两个后端都发 `alloca [4 x i32]`。所以 brief 里"`char` 已经是一字节、`byte` 可能是它的第二个名字"这个二选一，前提不成立——**它们是两个不同宽度的类型，不是一个东西的两种写法**。

3. **`&x` 今天不是"解析成逻辑与所以得到 `bool`"。** 三个引擎的词法分析器对裸 `&` 都发 `Invalid` 记号（`compiler/lexer.miko:383`，`src/lexer/Lexer.cpp` 同构）。interp 与 cpp **拒绝**这个程序。**只有 self 接受**，而它接受的原因是它把 `Invalid` 记号整个静默丢了——这是一个独立的、更严重的缺陷（§2.1，现已立项为 **T100**），不是 `&` 的语义问题。

   **Lead 复核后把这一条说重了，本文采纳**：不是"接受了非法程序"，而是**给出了一个没有诊断的错答案**。`print(a & b)` 在 self 上编译、链接、运行，输出 `false`。根因在 `compiler/token.miko` 的 `append_char_token` 把字符丢了、载荷固定成 `<char>`，而 `<char>` 自带 `<`/`>` 会被重新读成比较链。见 §2.1。

**对任务范围的影响**：`byte` 的增量从"新类型"降到"self 补一条分支"；`ptr` 与 `&x` 的真正难点不在解析，在 **self 丢弃 `Invalid` 记号**这一层地基上。

**以下是本方案最重要的单条结论**（§3.4）：**一个纯 Miko 写的保守 GC 不可能。** 需要补四件语言里根本没有的东西：**全局变量、观测自己的栈、`setjmp`、以及位运算符**。

> 前三件挡的是收集器本体；**第四件（位运算符）挡的是收集器的数据结构**（地址索引、slab 位图都建立在掩码算术上）。
>
> **这一条经 Lead 复核修正**：本文原写"三件"，把位运算只列在 §3.4 的表格里而没算进结论。**计数少一个会让人把工作量少估一整个运算符家族**，所以 §3.4 已改正，且 §5 加了独立的阶段 5。
>
> 依赖链因此是：**`extern`/`ptr` → 位运算符 → slab/地址索引 → 收集器**。T88 只覆盖第一环。

---

## 1. 提议的语言表面

### 1.1 `extern fn`

```miko
extern fn malloc(n: i64): ptr;
extern fn free(p: ptr);
extern fn miko_str_alloc(length: i64): ptr;
```

**可声明什么**：只有函数。没有 `extern let`，没有 `extern struct`。理由：本项目要重写的是 `runtime/miko_runtime.c` 里的 148 个函数定义，不是它的数据布局。要表达 `MikoGcStats*` 这种结构体，用 §1.2 的 `ptr`，由 Miko 侧自己镜像布局——这也是运行时今天对 `vec` 的做法（`{ i64 length, i64 capacity, ptr data }`，`runtime/miko_runtime.h:214`）。

**出现在哪里**：只在模块顶层。与 `fn` 同一层，`parse_program` 里多加一个分支（`compiler/parser.miko:602-655`）。函数体里不许出现 `extern`。

**有没有 `pub extern`**：**有，且语义与 `pub fn` 一致**——决定本模块之外能否调用它。这不是新机制：`parse_program:624-644` 已经在 `KwPub` 后接受 `KwFn`/`KwStruct`/`KwEnum`，加 `KwExtern` 是同一个形状。

**C 层符号名**：**`extern fn malloc` 必须产生字面名为 `malloc` 的符号，不加模块前缀。** 这是本方案里最容易做错、也最容易静默做错的一条。

今天的 mangling 在 `compiler/codegen_ll.miko:992-1006`：

```miko
fn mangle_pair(module: string, name: string): string {
    if name == "main" { return "main"; }
    ...
    if module == "" { return name; }
    return module + "__" + name;
}
```

实测 `fn helper` 在 `program` 模块里发出 `define i64 @program__helper`。如果 `extern fn` 走同一条路，`malloc` 会变成 `program__malloc`，链接期报 `undefined symbol`——**但只有在真正链接时才报，`--emit-ir` 看不出来**。所以判据必须落在 IR 文本上，不能只落在"能编译"上（§5 判据 E1 的负对照就是这一条）。

**模块故事**：`extern fn` 的模块归属只影响 Miko 侧的可见性，不影响 C 侧符号名。两个模块各自 `extern fn malloc` 是合法的，指向同一个 C 符号。这是有意的：头文件可以被多个 C 文件包含，同一个原型被多处声明是正常形态。

### 1.2 类型 `ptr`

**是不是参数化的**：**不是。就是 `ptr`，一个类型。** 没有 `ptr<T>`。

理由不是省事，是**类型系统今天承载不了 `ptr<T>`**。`tc_declared_type`（`compiler/main_ll.miko:2430-2464`）的契约是"回答声明的是什么类型"，而它已经在 `vec<T>` 上被迫破例（注释在 2445-2458），在数组上又有另一处历史矛盾（`docs/SELF_BACKEND_KNOWN_ISSUES.md` §3）。再引入一个带参数的指针类型，会让"`ptr<T>` 与 `ptr<U>` 是不是同一个类型"这个问题出现在这个函数的每一个调用点上——今天有 7 个。**先把非参数化的 `ptr` 做对，参数化是它自己的任务。**

**可与什么互相赋值**：

| 从 | 到 | 允许 | 依据 |
|---|---|---|---|
| `ptr` | `ptr` | 允许 | 同类型 |
| `ptr` | `i64` | **拒绝** | 见下 |
| `i64` | `ptr` | **拒绝** | 见下 |
| `ptr` | `string` | **拒绝** | 两者 IR 宽度都是 `ptr`，但语义不同 |
| `ptr` | `bool` | **拒绝** | |
| 任何数值 | `ptr` | **拒绝** | |

**这是一条要主动抵制的默认行为。** `tc_compatible`（`main_ll.miko:1479-1497`）的当前形状是：同类型放行 → `i64→i32` 窄化拦截 → **`tc_is_numeric(have) && tc_is_numeric(want)` 一律放行**。如果 `ptr` 被加进 `tc_is_numeric`，`ptr` 与 `i64` 就会在所有五个调用点上静默互通，**这个任务就变成了负价值**：每一个地址错误都会长得像算术错误。

所以：**`ptr` 不进 `tc_is_numeric`，不进 `tc_is_primitive` 的数值组，单独一条精确分支。** 判据见 §5 的 N1。

**能不能比较**：`==` 与 `!=` 允许，`< <= > >=` 拒绝。

允许相等比较是因为它有一个必须能写的用法：`if p == null_pointer()`。**没有 `<` 的理由更硬**：两张 `ptr` 的大小关系在 C 里是未定义行为（不同对象），而 Miko 若给出一个确定答案，就是在为一个 C 层面未定义的东西背书。

**`ptr` 的零值**：**不引入 `null` 字面量。** 实测 `let p: i64 = null;` 在三个引擎都是 `undefined variable 'null'`。引入 `null` 会让 `null` 与 `0` 的关系变成一个新问题（`null == 0` 成立吗？`ptr` 能隐式从 `0` 得到吗？），而这个问题对"重写 runtime"这个目标没有贡献。需要空指针时，`extern fn zero(): ptr;` 或一个 Miko 侧的 `fn null_ptr(): ptr`。**这是一条有意的削减，写在 §6。**

**GC 可见性**：见 §3。这是整个方案的重心。

### 1.3 `byte`

**提议：让 self 认识 `byte`，不新增任何类型名，不新增 `u8` 之外的别名。**

理由是一条实测，不是偏好：

```
$ build-vs-llvm\Release\miko.exe h_byte_nolinit.miko --run     → done      (接受)
$ dist\miko.exe --emit-ir h_byte_nolinit.miko hs_byte_nolinit  → error: unknown type 'byte' for variable 'b'
```

**`byte` 在 interp 与 cpp 上是一个真类型，在 self 上不存在。** 这不是"要不要加一个类型"的设计题，是"发布编译器不认识开发编译器认识的类型"的一致性缺陷——与 T78 同族，只是方向相反（T78 是 self 多接受，这里是 self 少接受）。

**它的当前状态比"不存在"更麻烦：它存在，但没有任何表达式能产出非默认值。**

| 写法 | interp / cpp | 结论 |
|---|---|---|
| `let b: byte;` | 接受，`b` 为 0 | 只能得到零值 |
| `let b: byte = 65;` | `cannot initialize variable 'b' of type 'byte' with 'i32'` | 字面量进不去 |
| `let b: byte = 'A';` | `cannot initialize variable 'b' of type 'byte' with 'char'` | `char` 进不去 |
| `b = 65;`（先声明） | `cannot assign 'i32' to variable 'b' of type 'byte'` | 赋值进不去 |
| `to_string_i64(b)` | 输出 `0` | 只能观察零值 |

`src/sema/Type.cpp:270-276` 的转换表里，`Byte` 只出现在**源**侧（`Bool→Byte`、`Byte→I32/I64/F32/F64`），没有任何一条**目的**侧是 `Byte` 的隐式转换。`Builtins.h` 里没有任何内建函数的返回类型是 `Byte`（`char_at` 返回 `Char`）。

**所以 `byte` 今天是一个"可声明、不可赋值、只可能是零"的类型。** 这对 T88 的含义是：**`extern` 接口不需要 `byte`。** 实测 `runtime/miko_runtime.h` 的公开签名里没有任何 `unsigned char` / `uint8_t` / `int8_t` 参数或返回（`grep` 命中 0）。运行时对外用的是 `long long`、`int`、`size_t`、`char*`、`void*`。

**关于 `char` 与 `byte` 是否该合并**：`char` 是四字节（§0），`byte` 按 C++ 前端是一字节（`i8`）。**它们宽度不同，不能合并，也不该合并。** 但——**本任务不需要 `byte` 来达成目标**，所以提议把它从 T88 的范围内移出，单独作为一致性缺陷立项（§6）。

### 1.4 `&x` 与 `*p`

**提议：本任务不实现 `&x`，也不实现 `*p`。**

这不是能力不足，是**理由不足 + 地基有洞**。

**理由不足**：重写 `runtime/miko_runtime.c` 需要的是"调用 C 函数"与"持有不透明地址"，不需要"取 Miko 局部变量的地址"。Miko 的 `vec` 布局由运行时管理，Miko 侧只需要把它当 `ptr` 传来传去。`malloc`/`free`/`memcpy` 这类函数的接口里没有一个需要 `&local`。

**地基有洞**：`&` 的当前状态是三个引擎**都发 `Invalid`** 然后**各自用不同方式失败**：

```
$ miko m_amp1.miko --run
error: invalid token at ...:3:18  Invalid          `&`
$ dist\miko.exe --emit-ir m_amp1.miko ms_m_amp1
error: cannot initialize variable 'p' of type 'i64' with 'bool'
```

self 的这条 `bool` 不是 `&` 的语义，是 **`Invalid` 记号被丢弃后表达式塌缩**的产物。实测 `let x = 1 @ 2;`：

- interp / cpp：`error: invalid token ... Invalid  '@'`
- self：**`success`**，且发出的 IR 是 `%t2 = icmp ne i64 0, 0` —— 常量 `false`

**self 会静默丢弃 `Invalid` 记号，并把塌缩后的表达式当成合法程序编译。** 这是 §2.1 记录的独立缺陷。**在这个缺陷修好之前，任何基于"改动 `&` 之后 self 会怎样"的判断都是不可信的**，因为 self 根本看不见那个记号。

**提议的次序**：先修 `Invalid` 丢弃（独立任务，见 §6），再谈 `&`。若将来实现，消歧规则是明确的——`&` 只在**前缀位置**（表达式开头，或 `( [ , = return` 之后）是取地址，其余位置保持 `Invalid`（因为 `&&` 已经由 `compiler/lexer.miko:266-270` 单独吃掉，裸 `&` 在 Miko 里**从来没有过**逻辑与的含义；逻辑与是 `&&`）。**这条要写进语言规范，因为"`&` 是逻辑与"这个印象已在 brief 里出现过一次。**

### 1.5 指针算术与索引

**提议：都不做。**

`ptr + i64`、`ptr[i]` 都不实现。理由：C 的指针算术单位是**元素**，需要被指类型的宽度；而 `ptr` 按 §1.2 是非参数化的，**它没有宽度**。给一个无宽度指针定义算术，只能是字节算术，而字节算术正是 C 里最容易出错的那一种。

需要偏移时，正确形态是 `extern fn` 一个带类型的辅助函数，或者用 Miko 的 `struct` 镜像布局后走字段访问。这与运行时今天暴露 `miko_gc_slab_chunk_of(int cls)` 而不是让调用者自己算地址是同一个取向。

---

## 2. 爆炸半径（枚举，不是估计）

### 2.1 先记一条新发现的缺陷：self 丢弃 `Invalid` 记号

**这是本方案的前置阻塞项，现已独立立项为 T100（`docs/T100_PLAN_INVALID_TOKEN.md`），排在 T88 之前。**

| | interp | cpp | self |
|---|---|---|---|
| `let x = 1 @ 2;` | REJECT `invalid token` | REJECT `invalid token` | **ACCEPT**，发 `icmp ne i64 0, 0` |
| `let q: i64 = 1 $ 2;` | REJECT | REJECT | REJECT（但理由是 `cannot initialize ... with 'bool'`，不是 `invalid token`） |

`compiler/lexer.miko:383` 发 `Invalid` 记号；`grep Invalid compiler/parser.miko compiler/lexer.miko compiler/main_ll.miko` 只命中那一行——**parser 与 sema 都没有任何一处检查 `Invalid`**。`collect_expr`（`parser.miko:207-234`）把它当普通 token 拼进表达式文本，`tc_*` 拿到拼坏的文本后各分支各自失败或各自通过。

`$` 那一行尤其说明问题：**self 拒绝了，但用的是错名字的理由。** 按纪律"一条红要说对名字"，这比接受更隐蔽。

**根因（T100 查明，比本方案原记录的更深一层）**：`compiler/token.miko` 的 `append_char_token` **把字符本身丢了**，载荷固定写成文本 `<char>`：

```miko
pub fn append_char_token(stream: string, kind: string, value: char, line: i64): string {
    return append_token(stream, kind, "<char>", line);
}
```

`<char>` 自带 `<` 与 `>`，而这两个是 Miko 的比较运算符。于是 `1 <char> 2` 在下游被重新读成比较链——这就是 Lead 复现到的那个 `false`（`print(a & b)` → `false`，IR 里是 `icmp slt` + `icmp sgt`）。**它既不是"拒绝"，也不是"接受"，是一个没有诊断的错答案。** 实测：`# $ & ? @ \ ^ `` ` `` | ~` 十个字符给出**逐字节相同的 IR**，因为载荷都是同一个 `<char>`。

**T88 不能建在这上面。** 一个 `ptr` 实现如果依赖 `&` 的解析，而 `&` 在 self 上根本看不见，那么"实现完成"的判据会在一个假地基上变绿。

#### 2.1.1 第二个实例：T110 —— 失败通道可以在失败之后宣布成功

T100 修的是 `Invalid` 这条路径。**同一层还有第二个入口，Lead 在验收 T100 时撞出，已登记为 T110，本方案不修它，只引用它。**

```miko
fn main() { print("abc); }
```

```
self: parse error: expected Semicolon, got EndOfFile
      parse error: expected RightBrace, got EndOfFile
      success                          ← 退出码 0，.ll 已写出
cpp : error: invalid token ... Invalid  `"abc); }`
```

**为什么 T100 的修复覆盖不到它**：`"` 根本不产生 `Invalid` 记号。它打开一个字符串，字符串永远不闭合，于是词法器把后面整段吞成一个 `StringLiteral`，`Invalid` 路径**一次都没被走到**。`first_invalid(stream)` 扫的是 lexer 判为 `Invalid` 的记号，所以它看不见这一条。**这划出了 T100 修复的边界，而不是留了个洞。**

**为什么这一条比 §2.1 那一条更严重**：`&` 那一条给出的是**错答案**（`false`），至少是一个值；这一条给出的是 `success` + 一份 `.ll` + 退出码 0——**一个坏产物被宣布为成功**。按 `TUTORIAL.md` §24.5 的分类，这是"最危险的一族：失败了却宣布成功"。

**这如何加强 T88 的准入论证**：本方案 §2.1 的论点是"`&x` 不能在今天的 self 上验证，因为它看不见那个记号"。T110 把这个论点推到更强：

> **不只是"看不见记号"，是"失败之后可以宣布成功"。**
> 任何 `ptr` 设计若在这样一个编译器上验证，验的是沙子——判据绿了，可能只是因为它没看见。

所以 §4 的每一条判据都必须满足两件事，缺一不可：
1. **失败时退出码非 0 且不产出 IR**（§4.5 给出这一条的总闸）；
2. **成功时的那个值必须是程序算出来的**，不能是塌缩产物。

**两条实例的归属**：§2.1 的 `Invalid` 路径 → **T100，已发布（`2e31c8f`）**；本条 → **T110，已登记，不修**。两者都是 T24（`parse_program` 无失败通道）的现形，修 T24 是它们共同的清除条件。**T88 不修 T24**（§6）。

### 2.2 词法

| 文件 | 位置 | 改动 |
|---|---|---|
| `compiler/lexer.miko` | 109-110 | `extern` → `KwExtern`，**已存在，不动** |
| `src/lexer/Lexer.cpp` | 599 | 同上，**已存在，不动** |
| `compiler/lexer.miko` | 383 | `Invalid` 的发出点，**T88 不动**，但它是 §2.1 的根 |
| `compiler/token.miko` | `append_char_token` / `first_invalid` | **T100 已改**（`2e31c8f`）。T88 不动。 |

`grep -n Extern compiler/lexer.miko src/lexer/Lexer.cpp src/lexer/Token.cpp include/miko/lexer/Token.h`：4 处，全部是"发记号"，**没有一处是"消费记号"**。词法层对本任务是零改动。

### 2.3 语法

| 文件 | 函数 | 改动 |
|---|---|---|
| `compiler/parser.miko` | `parse_program` (602-655) | 加 `KwExtern` 分支；`KwPub` 分支 (624-644) 加 `KwExtern` |
| `compiler/parser.miko` | `parse_function` (485-510) | 复用，但 `extern` 形态无函数体、以 `;` 结尾 |
| `compiler/parser.miko` | `parse_type_until` (316) / `collect_expr` (207) | `ptr` 无需改动（是一个标识符文本） |
| `src/parser/Parser.cpp` | 74-107 | 加 `KwExtern`；`parseDeclaration` 同层 |
| `src/parser/Parser.cpp` | 438-442 | `pub` 后接受 `fn`，需接受 `extern fn` |
| `include/miko/ast/Ast.h` | — | 需要一个新的声明节点，或给 `FunctionDecl` 加 `isExtern_` |

**`parse_program` 的失败通道是空的**（`expect_kind` 在 `parser.miko:83-89` 只 `print`，不中断；`parse_program:651` 也是 `print` 后继续）。这是已立项的 T24。**`extern fn` 的解析错误会因此变成"打印一行然后继续"**，不会让程序失败。**判据不能依赖解析失败**，必须依赖"最终是否产出正确 IR"。

### 2.4 AST 与 sema（self）

| 文件 | 函数 / 位置 | 改动 |
|---|---|---|
| `compiler/ast.miko` | `line0`/`line1`/`line2` | 新节点文本 `ExternFunction <name>`，无 `Body` |
| `compiler/main_ll.miko` | `tc_fn_table` (1613) | `extern fn` 必须进函数表，否则调用点报 `unknown function` |
| `compiler/main_ll.miko` | `tc_fn_ret` (1765) | 返回类型 `ptr` |
| `compiler/main_ll.miko` | `tc_check_call_args` (2198) | 实参 `ptr` 检查 |
| `compiler/main_ll.miko` | `tc_check_calls` (2795) | 调用点解析 |
| `compiler/main_ll.miko` | `tc_is_primitive` (1418-1429) | **加 `ptr`**，否则 `let p: ptr` 报 `unknown type` |
| `compiler/main_ll.miko` | `tc_compatible` (1479-1497) | **加 `ptr` 精确分支，且在数值分支之前** |
| `compiler/main_ll.miko` | `tc_declared_type` (2430-2464) | **见下，这是陷阱** |
| `compiler/main_ll.miko` | 3086 `unknown type ... for variable` | 诊断措辞 |

**`tc_declared_type` 的陷阱（brief 点名的那一条），实测确认仍然存在：**

```miko
let space = find_char_in(t, 0, ' ');
if space < len(t) {
    return substring(t, 0, space);   // 在第一个空格处截断
}
return t;
```

对 `ptr` 无害——`ptr` 没有空格。**但对 `[ ptr ; 4 ]` 有害**：它在 `char_at(t,0) == '['` 分支里返回元素类型（`main_ll.miko:2435-2443`），这是 `docs/SELF_BACKEND_KNOWN_ISSUES.md` §3 记录的已知契约矛盾。**本任务的第一阶段只加 `ptr` 标量，不碰数组，所以这条暂时不触发**——这也是一条把它排在后面的理由。

### 2.5 类型检查（C++）

| 文件 | 位置 | 改动 |
|---|---|---|
| `include/miko/sema/Type.h` | 11-24 `TypeKind` | 加 `Ptr`（`Byte` 已在） |
| `src/sema/Type.cpp` | 125-135 `name()` | 加 `Ptr → "ptr"` |
| `src/sema/Type.cpp` | 210-234 `parseTypeName` | 加 `"ptr"` |
| `src/sema/Type.cpp` | 73 `isInteger` | **`ptr` 不进** |
| `src/sema/Type.cpp` | 241-290 `canImplicitlyConvert` | 加 `Ptr` 的拒绝分支 |
| `src/sema/Sema.cpp` | 219/223/264/282/300/1179 | 已走 `canImplicitlyConvert`，自动生效 |
| `src/sema/Sema.cpp` | 410 值域检查 | 注释说"只有两个整数目标有值域"，`ptr` 无值域，跳过 |

**`canImplicitlyConvert` 的结构比 `tc_compatible` 好**：它逐方向列举（270-288），`i64→i32` 落到兜底 `return false`。所以 `ptr` 只要不进任何一条显式允许，就默认被拒。**这正是 self 的 `tc_compatible` 需要长成的形状**，但那是 T78 的活，不是 T88 的。

### 2.6 代码生成（两个后端）

| 文件 | 函数 | 改动 |
|---|---|---|
| `compiler/codegen_ll.miko` | `ir_type_for` (397-488) | **`ptr` 已在直通列表第 414 行，见下** |
| `compiler/codegen_ll.miko` | `mangle_pair` (992-1006) | **`extern` 必须绕过 mangling** |
| `compiler/codegen_ll.miko` | `collect_funcs` (1012) | `extern` 进 `funcs` 表但要标记，避免发 `define` |
| `compiler/codegen_ll.miko` | 3897 / 3927 等 `declare` 区 | `extern` 发 `declare` 而非 `define` |
| `compiler/codegen_ll.miko` | 3188 调用发出点 | 调用 `extern` 用裸名 |
| `compiler/codegen_c.miko` | `map_type` (336-350) | `ptr → void*` |
| `compiler/codegen_c.miko` | `is_builtin_type` (75-76) | 加 `ptr` |
| `compiler/codegen_c.miko` | `type_is_emittable` (1204-1210) | 加 `ptr`，否则 `check_unsupported_types` 会拒 |
| `compiler/codegen_c.miko` | `infer_c_expr_type` (134-166) | 现有兜底返回 `char`，需加 `ptr` 分支 |
| `compiler/codegen_c.miko` | `c_storage_type` (1117) | 同上 |

**`ir_type_for` 的 `ptr` 是一个已有名字的碰撞，必须讲清楚：**

`compiler/codegen_ll.miko:414` 今天是：

```miko
if t == "ptr" || t == "i1" || t == "i8" || t == "i16" || t == "i64"
    || t == "double" || t == "float" || t == "void" {
    return t;
}
```

`ptr` 已经在"已经是 IR 类型名，原样返回"这一组里，因为 `string` 降成 `ptr`（第 460-462 行）。**所以 Miko 的 `ptr` 类型和 LLVM 的 `ptr` 类型在这一层是同一个字符串**，恰好都返回 `"ptr"`。

**这既是便利也是陷阱**：便利是 `ptr` 不需要在 `ir_type_for` 里加任何东西就正确。陷阱是**这条直通列表的注释明确写着 `i32` 被刻意排除**（410-413 行），理由是"`i32` 既是 Miko 类型名又是 IR 类型名，直通会改变宽度"。`ptr` 现在正处于 `i32` 被排除的那种境地，却没有人检查过它是否安全。**本方案必须实测确认 `ptr` 的直通是安全的，而不是推断。** 安全的条件是：Miko 的 `ptr` 与 `string` 的 IR 类型相同**且**二者之间没有隐式转换（§1.2 已规定拒绝）。**若哪天允许 `ptr → string`，这条直通就变成静默错值。**

#### 2.6.1 更严重的一处：`ty == "ptr"` 已经在 `codegen_ll` 里表示"字符串"

**这是我按 Lead 要求为阶段 1 找"能红的判据"时量出来的，原方案没有这一条，而它比 `ir_type_for` 那一处危险得多。**

符号表存的是 `ir_type_for()` 的输出（`codegen_ll.miko:2128-2130` 的注释明说："anything read out of the symbol table, which stores ir_type_for() output"）。所以**从变量读出来的 `string`，它的 `.ty` 是 `"ptr"`，不是 `"string"`**。

而 `codegen_ll.miko` 里有 **8 处、4 类语义**在按 `ty == "ptr"` 判断——**它们全部是"这是字符串"的意思**：

| 行 | 判断 | 本意 | 遇到 Miko 的 `ptr` 会怎样 |
|---|---|---|---|
| **2230** | `op == "+" && (left.ty == "ptr" \|\| right.ty == "ptr")` | 字符串拼接 | **`p + q` 会调 `miko_str_concat`** —— 正是 §1.5 明令不做的指针算术，却会"成功" |
| **2274** | `left.ty == "ptr" && right.ty == "ptr"` | 字符串比较 | **`p == q` 会调 `miko_str_cmp`** |
| 2557 | `first.ty == "ptr"` | `print` 的字符串分支 | `print(p)` 走字符串路径 |
| 2617 / 2635 | `first.ty != "ptr"` | `len` / 相关内建的拒绝 | `len(p)` 报错文案错位 |
| 2773 | `first.ty == "ptr"` | 同上 | 同上 |
| 3633 | `ty == "ptr" \|\| ty == "string"` | **零值**：`ptr` 给空串 | `let p: ptr;` 被初始化成**空字符串**而不是 null |
| 4042 | `ret_ty == "ptr"` | 返回 `ret ptr null` | 这个**恰好对**（null 就是空指针） |

**为什么这是最危险的一条**：`miko_str_cmp` 和 `miko_str_len` 都会读指针**前面**的字符串头——

```c
int miko_str_cmp(const char* a, const char* b) {
    long long na = miko_str_len(a);          // 读 a[-1].length
    ...
long long miko_str_len(const char* text) {
    return (long long)((const MikoStringHeader*)text)[-1].length;
```

**拿一个裸指针去调它，读的是指针前面那块内存里的垃圾当长度。** 后果是：

- `p == q` **编译通过**（§4.2 的 `ptrtoint` 判据看不出来，因为根本没做指针比较），
- 运行给出一个由无关内存决定的 `true`/`false`，
- **没有诊断，退出码 0** —— 与 §2.1 和 §2.1.1 同一族。

**所以阶段 1 的实现约束是硬的**：Miko 的 `ptr` **不许**在 codegen 里裸判 `ty == "ptr"`。两条路，选一条并写进实现注释：

1. **引入区分用的标签**：让符号表对 Miko 的 `ptr` 存 `"miko_ptr"`（或任何不与 IR 名冲突的串），在 `ir_type_for` 里映射成 `"ptr"`。8 处判断里只有 4042（返回 null）该同时接受两者，其余 7 处保持只认字符串。
2. **改判据的写法**：把那 8 处从"按 IR 串判断"改成"按源类型判断"，即要求 `.ty` 保留 `"string"` 而只在发射指令时用 `ir_type_for`。**这条影响面大得多**（`coerce_value` 的全部路径），不建议在阶段 1 做。

**本方案选 1。** 代价是 `ir_type_for` 要多一个分支、`ty` 的取值多一个词；收益是**8 处既有判断一处都不用改，且它们的语义保持"字符串"不变**。

**S1-A 就是这条约束的判据**：如果实现走了裸判，`p == q` 会调 `miko_str_cmp`，stdout 不会是 `true`（见 §5 阶段 1 的 S1-A 三种坏法）。

#### 2.6.1.1 补充（实现后修正）：标签保护了那 8 处，**没有保护未知的兜底**

上面这段在实现后被证明**不完整**，两处都要补：

**第一处：标签让 `ptr` 掉进了那 8 处判断后面的通用兜底。** 实测（§9.3）：

```
s1a2exe.ll:58:23: error: '%t2' defined with type 'ptr' but expected 'i64'
    %t4 = icmp eq i64 %t2, %t3
```

`emit_binop` 的比较块在字符串分支后面有一段 `coerce_i64` 兜底。`miko_ptr ∉ {"ptr"}`，所以它跳过字符串分支、**落进兜底**，被强转成 i64，然后用 `icmp eq i64` 比较一个 IR `ptr`。

**第二处（Lead 指出）：`commonType` 是一个没人列过的兜底。** `src/sema/Type.cpp:306` 的非数值守卫先于同类型短路，于是 `commonType(ptr, ptr) → Unknown`，cpp 后端直接拒绝比较。**这是同一个教训在另一层**：新类型必须被问到"你会落进哪个兜底"，而兜底不只在 codegen 里。

**所以 §2.6.1 的正确结论是**：

> **标签保护的是那 8 处已知的 `ty == "ptr"` 判断；它不保护未知的兜底。**
> 每加一个新类型，都要问两件事：**(a) 哪些既有判断会误吃它的名字；(b) 它会掉进哪些"其余所有类型"的分支。**

**(b) 的证据是 `commonType` 里的 `enum` 补丁**：那段代码在 `commonType` 返回错答案之后再把答案改回来，说明**这个兜底以前已经为新类型打过一次补丁**。模式是已知的，**名单不是**——`enum` 那次只补了 enum，没有人去把"新类型落进 `commonType`"整类找出来。

**这是 T4c 的第二个实例**（`enum` 是第一个，`ptr` 是第二个），见 §9.4.1。

### 2.7 `int_literal_digits`（brief 点名的 T79）

**实测：已经修好了，不需要 T88 动它。**

```
$ dist\miko.exe --emit-ir x_t79.miko
error: integer literal -2147483649 does not fit in 'i32' (legal range -2147483648..2147483647)
$ build-vs-llvm\Release\miko.exe x_t79.miko --run
error: integer literal -2147483649 does not fit in 'i32' (legal range -2147483648..2147483647)
```

`compiler/type.miko:58-75` 已经有跳过负号后空格的循环，注释里写明"before this loop every negative literal returned `""` here"。**T79 的 (a) 已在树上。**

但 brief 把它列为 T88 的注意点，实际关系是：**`ptr` 没有值域，`literal_range_error` 对 `ptr` 必须返回 `""`（不判定），`ptr` 也不该进 `int_literal_digits` 的任何路径。** 需要确认的是 `literal_range_error` 拿到 `want == "ptr"` 时不报错、也不静默当整数——§5 判据 N2 覆盖这一点。

### 2.8 搜索过但空的地方（诚实清单）

| 搜什么 | 命令 | 结果 |
|---|---|---|
| `KwExtern` 的消费者 | `Select-String -Path compiler/*.miko,src/**/*.cpp -Pattern 'KwExtern'` | 4 处，全是发记号，**0 处消费** |
| `Invalid` 记号的检查 | `Select-String -Path compiler/{parser,lexer,main_ll}.miko -Pattern 'Invalid'` | **1 处**（发出点），**0 处检查** |
| 全局变量 | `let counter: i64 = 0;` 顶层 | 三引擎全拒绝（`expected declaration` / `unexpected top-level token KwLet`） |
| 位运算符 | `& \| ^ << >>` | **一个都没有**：`&`/`\|`/`^` 发 `Invalid`（且在 self 上被静默编译成错答案，见 §2.1），`<<` 在 interp 报 `expected expression, got Less` |
| 函数指针 | `take(cb)` 传函数名 | interp `undefined variable 'cb'`；self 接受但语义不明 |
| `null` 字面量 | `let p: i64 = null;` | `undefined variable 'null'`，三引擎 |
| 运行时的字节型参数 | `Select-String runtime/miko_runtime.h -Pattern 'unsigned char\|uint8\|int8'` | **0** |
| `ir_type_for` 在 codegen_c | `Select-String codegen_c.miko -Pattern 'ir_type_for'` | **0**（C 后端有自己的 `map_type`） |
| `miko_gc_safepoint` 的调用者 | `Select-String -Recurse -Pattern 'miko_gc_safepoint'` | **定义 1、头声明 2、`tests/runtime_gc_threads.c` 里 2 处调用、两个后端发出的 IR 里 0 处**（Lead 复核，比我的读数更完整） |
| `codegen_c` 是否在 `--self` 里 | `main_ll.miko:62` `module_list` | **不在**（9 个模块：token ast symbols type lexer parser sema codegen_ll main_ll） |
| 测试号段 200-249 | `Get-ChildItem tests/diff -Filter '2[0-4][0-9]*'` | **空，可用** |

**两条要更正 brief 的读数**：

- brief 说 `runtime/miko_runtime.c` 有 "160 个 `miko_*` 函数"。实测：**148 个函数定义**（正则匹配签名行），**268 个不同的 `miko_` 标识符**（含变量、宏、typedef）。"160" 既不是函数数也不是标识符数。
- brief 说 "`src/` hashes the same (`78df3944cd4fa14c`)"。我无法用一条 `git hash-object` 复现这个值（25 个 `src/`+`include/` 文件，逐个 hash 已列出，但没有一个 `.ps1` 汇总脚本读它）。**这个数我没有验证，因此本方案不引用它。**

---

## 3. GC 如何看一个 `ptr`

**这一节是全文最重要的部分。结论先说：纯 Miko 写不成这个收集器，缺的是两件语言里根本没有的东西，不是 `ptr`。**

### 3.1 一个参与回收的 `ptr` 必须长什么样

读 `docs/GC_VISIBILITY_CONTRACT.md` §1.1 与 `runtime/miko_runtime.c:1963-1984` 的 `miko_gc_mark_stack`：

```c
for (size_t i = 0; i < words; i++) {
    void* candidate = cursor[i];
    if (candidate == NULL) continue;
    if (miko_slab_bits_has(candidate, 1, &indexed)) { miko_gc_mark_block(indexed); }
    else if (miko_slab_bits_has(candidate, 0, &indexed)) { ... }
    else if (miko_gc_set_has_in(&miko_gc_object_set, candidate)) { ... }
    else if (miko_gc_set_has_in(&miko_gc_set, candidate)) { ... }
}
```

**它逐个机器字读栈，把每个字当候选指针。** 所以：

- **`ptr` 在栈上必须占满一个机器字**（8 字节）。`i8`/`i32` 的 `ptr` 会被扫描读到"半截地址"，永远不命中。
- **`ptr` 的值必须原样存储，不许做标记位**（tagging）。扫描是"字面相等"匹配，任何低位置位都会让它 miss。
- **`ptr` 必须能从扫描看得见的地方到达**——这正是契约 §2 的三条规则，`ptr` 不比 `string` 多任何豁免。

**注意扫描对 `string` 的真相**：`string` 的 IR 类型就是 `ptr`（`codegen_ll.miko:460-462`），它是 `MIKO_HEADER_SIZE` **之后**的地址（`miko_str_alloc` 返回 `text = raw + sizeof(MikoGcBlock) + MIKO_HEADER_SIZE`，见 `runtime/miko_runtime.c:2304`），所以 `miko_gc_set_has_in` 命中的是"text 指针减 header"。**扫描匹配的是用户可见的那个指针，不是块头。**

**对 T88 的含义**：`extern fn` 返回的 `ptr`（如 `miko_str_alloc` 的返回值）与 `string` 是**同一个数值**。所以把 `miko_str_alloc` 声明成 `extern fn ... : ptr` 之后，持有它跨 safepoint 的 `ptr` 局部变量**与持有 `string` 的局部变量有完全相同的可见性义务**。这不是新负担，是同一负担的第二个入口。

> **但"跨 safepoint"这个说法今天是一个空条件，必须说清楚（Lead 复核，采纳）。**
>
> `miko_gc_safepoint()` 实测**零个调用者**：定义 1 处（`runtime/miko_runtime.c:1713`）、头声明 2 处、`tests/runtime_gc_threads.c` 里 2 处调用、**两个后端发出的 IR 里 0 处**。也就是说**没有任何被编译出来的程序跨过这个边界**。
>
> 结论：`GC_VISIBILITY_CONTRACT.md` 描述的是**代码生成器尚未实现的一条纪律**——契约本身没错，但它描述的那个 safepoint 边界在当前产物里不存在。真正会触发回收的是 `miko_gc_step`（`miko_runtime.c:2309-2322`，每次分配后检查阈值）与 `miko_gc_collect_now`，前者是**隐式**的、不带任何 safepoint 语义。
>
> **对 T88 的要求只有一句**：`ptr` 继承与 `string` **相同**的可见性义务，且**两个后端当前都不发 safepoint**。**不修它、不改契约、不在 `ptr` 设计里把它当活约束。** safepoint 缺口由 Lead 单独登记。

### 3.2 `ptr` 需要在 IR 层与 `i64` 区分吗？

**需要，而且这是 `ptr` 唯一的硬好处。**

如果 `ptr` 只是 `i64` 的别名，那么：

- LLVM 的 `ptrtoint`/`inttoptr` 会被消掉，别名分析（alias analysis）会把一个地址和一个整数当成可能相同的内存——**优化器可以合法地把地址暂存在寄存器里、或者把 `inttoptr(load)` 和 `load` 合并**。
- 更关键：**保守扫描的前提是"栈上有一个看起来像地址的字"**。`i64` 与 `ptr` 在 LLVM 里同宽，扫描都看得见，**所以在可见性上二者没有区别**。

**但有一个区别是必须的**：`ptr` 是真实类型之后，**代码生成器可以保证它落栈**（如果将来做强制 spill，见契约 §4 第二条路）。今天 `string` 是个 `ptr` 型值，编译器仍然可能把它留在寄存器里，这就是 T84。**`ptr` 类型让"这是一个需要扫描可见的引用"这件事在类型层面可判定**——但要用上它，得先有"按类型决定落栈"的代码生成，那是契约 §4 的第一/第二条路，不在本任务。

**诚实的结论**：`ptr` 对 GC 的**今天**的价值是"让 `extern` 接口能表达指针"，不是"让 GC 变好"。**说 `ptr` 会改善 GC 可见性是错的**，因为可见性由"值在哪"决定，不由"值叫什么类型"决定。本方案不声称 `ptr` 修 T84。

### 3.3 手写收集器在 Miko 里需要什么，而 Miko 没有

**三件事，缺一不可。**

**(1) 全局变量 —— Miko 没有。**

用一个全局变量持有堆的根集是收集器最基本的形态。实测：

```
$ build-vs-llvm\Release\miko.exe p_global.miko --run
error: expected declaration          ← `let counter: i64 = 0;` 在顶层
$ dist\miko.exe --emit-ir p_global.miko ps_p_global
parse error: unexpected top-level token KwLet
error: undefined variable 'counter'
```

`parse_program`（`parser.miko:602-655`）只接受 `KwImport`/`KwStruct`/`KwEnum`/`KwPub`/`KwFn`。**顶层 `let` 不存在。**

这一条对 GC 是**致命的**，而且它对契约来说是个双输：`GC_VISIBILITY_CONTRACT.md` §1.2 明说"全局变量不保命"（`block_live_after_first_collect=0`）。所以在 Miko 里，**一个全局根集既不保命、也写不出来**。要写收集器，第一件事是给 Miko 加顶层 `let`，第二件事是把运行时改成扫描全局区——两件都是本任务之外的大工程。

**(2) 观测自己的栈 —— Miko 没有。**

今天的栈范围靠平台 API：`VirtualQuery`（Windows，`miko_runtime.c:1337-1396`）、`pthread_get_stackaddr_np`（macOS，1397+）、`pthread_attr_getstack`（POSIX，1414）。**这三个都不是标准 C，更不是 Miko。**

而且它们需要**取一个局部变量的地址**作为探针：

```c
int here = 0;
char* probe = (char*)&here;      // ← miko_runtime.c:1346
VirtualQuery(probe, &info, sizeof(info));
```

**这正是 `&x`。** 而 `&x` 今天在三个引擎都不存在（§1.4）。**所以"用 Miko 重写 `miko_gc_learn_stack_bounds`"需要 `&x`，而 `&x` 需要先修 `Invalid` 丢弃。**

**(3) 让扫描看见 `setjmp` 的寄存器文件 —— Miko 没有 `setjmp`。**

`miko_gc_collect`（1986-1997）用 `setjmp(registers)` 把寄存器摊到栈上，这是契约 §1.1 第二行。Miko 没有 `setjmp`，也没有表达"把寄存器文件写到栈"的手段。唯一的替代是 `extern fn setjmp(p: ptr): i32;`——**而它需要 `&x` 来提供一个 `jmp_buf`**，且 `jmp_buf` 的大小是平台相关的（Windows x64 是 256 字节，Linux x64 是 200 字节），Miko 侧无法声明。

**所以收集器里的 `miko_gc_collect` 与 `miko_gc_learn_stack_bounds` 这两块，纯 Miko 写不成。**

### 3.4 结论：纯 Miko 收集器不可能，必须承认

**说清楚边界**：

| 运行时的部分 | 纯 Miko 可行性 |
|---|---|
| 字符串分配 / 拼接 / 比较 / 查找 | **可行**（需要 `ptr` 但不需 `&`/`*`，因为全部通过 `extern fn` 交给 C 的分配器） |
| slab 分配器（`miko_slab_alloc` 等 11 个） | **可行**，前提是先从 `extern fn` 拿到一块大内存并当 `ptr` 记着 |
| `vec` 操作 | **可行**，同上 |
| 文件 / 时间 / 进程（33 个 `file_*`） | **可行**，但只是 `extern fn` 转发到 OS，那部分必然留 C |
| **地址索引 / slab 位图** | **需要位运算**，Miko 一个都没有（§2.8 实测） |
| **栈扫描（`mark_stack`）** | **不可行**：需要平台 API + `&x` |
| **栈范围发现（`learn_stack_bounds`）** | **不可行**：需要平台 API + `&x` |
| **寄存器 spill（`setjmp`）** | **不可行**：需要 `setjmp` + `&x` + 平台相关的 buffer 大小 |
| **全局根集** | **不可行**：Miko 没有全局变量，且运行时今天也不扫全局区 |

**因此本方案的裁定是：T88 只在"减少 C 的行数"这个意义上推进目标，不在"消除 C"这个意义上推进它。**

**修正（Lead 复核，采纳）：阻断项是四个，不是三个。** 上一句的"核心三块"漏了一个，而漏掉的这个**会最先咬人**：

> **Miko 没有任何位运算符。** `&`、`|`、`^`、`<<`、`>>` 五个全都不存在。实测：`&`/`|`/`^` 被 lexer 判成 `Invalid`（T100 的十个字符里就有三个）；`<<` 与 `>>` 在 interp 报 `expected expression, got Less` / `got Greater`，在 self 上被静默塌缩。
>
> 而运行时的地址索引与 slab 位图正是建立在掩码算术上的（`miko_slab_bits_has`、`miko_addr_index`、1M 位的 live set）。**在 Miko 里写这些需要五个不存在的运算符。**

所以依赖链比本文原先写的长一整环：

```
extern / ptr  →  位运算符  →  slab / 地址索引  →  收集器
```

**这个顺序必须写对，因为按"三个阻断项"去估算工作量的人会少算一整个运算符家族。**

**修正后的阻断项是四个**：无全局变量、无栈观测、无 `setjmp`、**无位运算**。前三者挡的是收集器本体，第四者挡的是收集器的数据结构。

**留 C 的部分因此分两类**：

| 类别 | 内容 | 估算 |
|---|---|---|
| 平台 shim（三块） | `learn_stack_bounds` 约 90 行、`mark_stack` 约 22 行、`collect` 的 setjmp 段约 15 行 | 约 130 行 |
| **位运算依赖（第四块）** | 地址索引 / slab 位图；**不在 T88 里，也不在 T88 之后的第一件事里** | 需先立项补位运算符 |

**现在说这一条，是为了让计划在正确的尺度上被批准。** 如果 Lead 的目标是"消除 C"，T88 单独达不成，且后面还排着"位运算符"这一整个语言特性；如果目标是"把 160 KB 里可移植的字符串/文件/vec 部分搬进 Miko"，T88 是正确的一步。

> **注**：这一条是 Lead 在审阅本方案时独立复核并加到 §3.4 的，原文把阻断项写成三个、把"地址索引 / slab 位图"只列在表里而未计入结论。**计数错误会直接导致工作量被低估一整环**，所以改正的是结论而非表格——表格原本就是对的。

---

## 4. 负对照（Lead 会最严地看这一节）

原则引用 `docs/GLOBAL_QUEUE.md` §4 纪律 4：「任何新判据必须配负对照，证明它在被测对象坏掉时会响。」

### 4.1 必须**仍然被拒绝**的东西

**P1 — `ptr` 与 `i64` 不许互通（核心）**

```miko
fn main() {
    let n: i64 = 5;
    let p: ptr = n;          // 必须 REJECT
    print("ok");
}
```

判据：**三引擎都 REJECT，且诊断点名 `ptr` 与 `i64`**。

**这条判据的负对照（能红的方向）**：把 `ptr` 加进 `tc_is_numeric`，则 self 会 ACCEPT —— 这条用例变红。这就是 §1.2 警告的那个默认行为。**如果这条用例在实现后是绿的，但实现在 `tc_compatible` 里加了 `ptr` 到数值组，那它是"绿着的假象"**；因此 T88 的验收必须同时提交 `tc_compatible` 的 diff 供审阅，不能只看用例绿。

反方向同理，两条都要：

```miko
let p: ptr = ...;  let n: i64 = p;      // 必须 REJECT
```

**P2 — `ptr` 与 `string` 不许互通**

IR 类型都是 `ptr`，所以这条是**最容易静默通过**的一条。`let s: string = p;` 必须 REJECT。

负对照：注释掉 `tc_compatible` 里的 `ptr` 精确分支、只留"同 IR 宽度放行"，这条会 ACCEPT。

**P3 — `ptr` 的算术与索引仍被拒绝**

```miko
let q: ptr = p + 1;      // REJECT
let c: char = p[0];      // REJECT
print(p < q);            // REJECT（< 不允许）
```

判据：三条都 REJECT。`p == q` / `p != q` 必须 ACCEPT（正对照，证明我没有把整个比较轴关掉）。

**P4 — `extern` 的约束**

```miko
extern fn f(x: i64): i64 { return x; }    // REJECT：extern 不许有函数体
fn main() { extern fn g(): i64; }         // REJECT：extern 只在顶层
extern let g: i64;                        // REJECT：没有 extern let
```

**P5 — 现有的两个台账缺陷必须原样不动**

`module_private_error` 与 `module_alias_error` 必须**仍然 known**，不许转绿。

判据：`tools/difftest.ps1` 报 `129 pass, 2 known, 0 fail`（本方案写作时实测就是这个读数，见 §8 的基线读数）。**若它们转绿，harness 会报 `STALE-LEDGER` 并计为失败**——这是既有的保护，T88 必须让它保持。

**P6 — 现有的拒绝矩阵不许被放宽**

T88 要给 `tc_compatible` 加分支。**加法本身就有风险**：如果新分支放在了 `if have == want` 之前，或者在数值分支之后但用了 `return true` 的宽度判断，可能把 `i64→i32` 的拦截绕过去。

判据：`tools/type-matrix.ps1` 必须保持 **17 / 17**（含 `17_i64_to_i32_narrowing`，本方案实测基线 `type-matrix: 17 / 17 rules meet their expectation and carry positions`），且**实测 self 仍拒绝**：

```
$ dist\miko.exe --emit-ir x_narrow.miko
error: cannot initialize variable 'b' of type 'i32' with 'i64'     ← 本方案实测，必须保持
```

### 4.2 证明 `ptr` 与 `i64` 不是静默可换的——一个两种结果不同的测试

**这是 brief 特别要的那一条。`P1` 只证明"类型检查拒绝"。但类型检查可以被绕过（`x_f64i32` 就是一个绕过：self 接受 `let b: i32 = a;` 而 a 是 f64，实测 `success`）。所以要一条**行为层**的对照。**

提议用例 `22x_ptr_is_not_i64.miko`（判据在 IR 层，不在 stdout）：

```miko
extern fn malloc(n: i64): ptr;
extern fn free(p: ptr);

fn main() {
    let p: ptr = malloc(16);
    free(p);
    print("done");
}
```

判据：**产物 IR 里必须出现 `declare ptr @malloc(i64)` 与 `declare void @free(ptr)`，且 `call` 行的参数类型与声明一致。**

**为什么这条能把两种实现分开**：

| 实现 | IR 结果 | 可观察差异 |
|---|---|---|
| `ptr` 是真类型，`ir_type_for` 直通 | `declare ptr @malloc(i64)` / `call ptr @malloc(i64 %t)` | 干净 |
| `ptr` 被当成 `i64` | `declare i64 @malloc(i64)` + `inttoptr` 往返 | **`inttoptr`/`ptrtoint` 出现次数 > 0** |

**判据写成两条，缺一不可**：

- 正向：`declare ptr @malloc` 必须存在；
- 负向：IR 文本中 `ptrtoint` 与 `inttoptr` 的**出现次数必须为 0**。

**负对照**：如果实现把 `ptr` 当 `i64`，第一条会变成 `declare i64 @malloc`（红），第二条会出现 `inttoptr`（红）。**两条同时红，说明是同一个根因；只有一条红，说明我还不知道自己改的是什么。**

**再加一条符号名判据（对应 §1.1 的 mangling 陷阱）**：

IR 里必须有字面 `@malloc`，**不许有 `@program__malloc`**。

```
Select-String -Path out.ll -Pattern '@malloc' → 必须命中 'declare ... @malloc'
Select-String -Path out.ll -Pattern 'program__malloc' → 必须 0 命中
```

**负对照**：让 `extern` 走 `mangle_pair`（即删掉绕过逻辑），则 `@program__malloc` 出现、`@malloc` 不出现，测试红。**这是一条真正能红的判据，因为它测的是一条今天不存在的行为。**

### 4.3 证明 GC 没有退化

brief 要求"两个台账缺陷保持原样、difftest 保持 129/2/0"。实测基线（§8）：

```
difftest: 129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)
```

**这条基线是 T88 每阶段的准入条件，不是验收条件**——每阶段结束都要重跑，任何一次变成 `128 pass` 或 `3 known` 都要停下来。

**为什么 GC 相关用例会受影响**：`38_gc_conservation`、`39_gc_counters`、`40_gc_collections`、`43_vec_string_across_gc`、`61_struct_array_with_pointer_on_stack` 全部依赖"扫描看见什么"。`ptr` 作为新类型**不该改变任何现有程序的定型**（没有程序写 `ptr`），所以这些用例**原则上不可能变**。若变了，说明改动越界了——**"它们没变"本身就是一条判据**。

**一条要额外加的反向判据**：T88 **不许**声称改变 GC 行为。所以：

- `docs/GC_VISIBILITY_CONTRACT.md` 必须**一字不改**；
- `runtime/` 必须在 T88 的 diff 里**零改动**。

判据：`git diff --stat` 里不出现 `runtime/`。**这比"跑一遍用例还是绿"更强**——它直接禁止了范围外的改动。

### 4.4 `byte` 如果被拉进来，它的负对照

**本方案提议不把 `byte` 拉进来**（§1.3、§6）。但如果 Lead 要求顺手修 self 的 `byte` 一致性，则它必须带自己的一组判据，**不许与 `ptr` 共用**（纪律 68：不要让一个任务同时承担两件事的判据）：

- `let b: byte;` 在 self 上必须 ACCEPT（现在 REJECT `unknown type 'byte'`）；
- `let b: byte = 65;` 在**三引擎都必须 REJECT**（现在 interp/cpp 拒绝、self 拒绝但理由不同）——**注意这条的方向**：修好 `byte` 的一致性之后，这条**仍然应该是拒绝**，因为 `i32 → byte` 不是合法隐式转换。**若它变绿，说明我把自举的一致性和类型的宽松性搞混了**；
- 负对照：如果实现选择让 `i32 → byte` 变合法，上面第二条会 ACCEPT —— 那就是一个**未经裁定的语言变更**，不是一致性修复。

**并且 `byte` 必须回答一个 `ptr` 不需要回答的问题**：它的值域检查（0..255）做不做？`int_literal_digits` 不接受 `"byte"`，`literal_range_error` 也不知道 `byte` 的值域。**今天 `let b: byte = 300;` 的答案是"拒绝，理由是类型不匹配"**，不是"拒绝，理由是越界"。**修 `byte` 必须同时决定这条，否则会制造一个新的静默错值入口。**

### 4.5 总闸：每条判据的"红"必须是**真失败**，不是又一次宣布成功

**Lead 在验收 T100 时提出的第二条，采纳。** §2.1.1 的 T110 证明了：这个编译器**可以在失败之后宣布成功**——两条 `parse error`，然后 `success`，写出 `.ll`，退出码 0。

所以 T88 的**每一条**判据（不论正向还是负向）都必须先满足这个前提，否则它测的东西根本无效：

| 该判据期望 | 必须同时验证 | 若不验证会怎样 |
|---|---|---|
| **拒绝** | 退出码 **非 0**，**且 `.ll` 未写出** | T110 形态：报错但宣布成功，`.reject` 用例会因退出码 0 而"失败"，或因 stdout 出现 `success` 而误导 |
| **接受** | 退出码 **0**，`.ll` 已写出，**且 stdout 里的值必须是程序算出来的** | §2.1 形态：占位文本塌缩成一个看起来像结果的常量 |

**具体到 T88 的判据集**：

- 所有 `.reject` 用例（S1-B、§4.1 的 P1/P2/P3、P4）——**已验证三引擎退出码非 0 且无 IR**（T100 的 201/202/203 就是这么验的，做法可照抄：`exit=$?`、`Test-Path $ll`、`failed` 是否在 stdout）。
- 所有 `.expected` 用例（S1-A、§4.2 的 malloc/free）——**stdout 必须逐字节匹配**，不能只看"编译过了"。S1-A 断言的 `true` 就是在做这件事。

**这一条不是新判据，是准入条件**：任何一条 T88 判据如果没有同时记录退出码与 IR 存在性，**不许计入验收**。

---

## 5. 分阶段实施顺序（每阶段可停）

> **本节已按 Lead 的裁定倒序（采纳）。原方案是「阶段 1 = `extern`，阶段 2 = `ptr`」，现改为「阶段 1 = `ptr`，阶段 2 = `extern`」。**
>
> **理由（Lead 给的，我核对后同意，并补一个反例检验）**：`extern fn` 在没有 `ptr` 的情况下**表达不了运行时里的任何一个函数**。逐个核对 `runtime/miko_runtime.h` 的公开签名：`long long miko_gc_run_count(void)`、`int miko_gc_stat_by_name(const char*, long long*)`、`char* miko_str_alloc(size_t)`、`void miko_gc_mark(void*)` —— 每一个都要么收 `char*`/`void*`（即 `ptr`），要么收一个**在 Miko 里根本没有对应类型的 C 类型**（`size_t`、`int`、`unsigned long long`）。
>
> **反例检验（我按 Lead 要求尝试反驳，失败了）**：我找不到任何一个运行时函数，其签名能在只有 `i32/i64/f64/string/char/bool` 的情况下如实表达。唯一的"看起来可以"的是 `long long miko_gc_stat(const char* name)` → `fn(name: string): i64`——但 `const char*` 与 Miko 的 `string` **不是同一个东西**（后者带 `MIKO_HEADER_SIZE` 的头，`miko_str_alloc` 返回的是 header 之后的地址；把两者混同正是 §1.2 拒绝 `ptr ↔ string` 的理由）。**所以这个反例其实是个陷阱**。
>
> 而 `ptr` 可以完全独立验收：`let p: ptr;` 接受、`let n: i64 = p;` 拒绝、`ptr == ptr` 成立——**一条都不需要 `extern` 存在。**

排序原则：**先做小的、可独立验收的、失败代价低的**，且**先做那个能被独立验收的**。

### 阶段 0：T100（**已立项，独立任务，不再是 T88 的子阶段**）

**内容**：修 self 丢弃 `Invalid` 记号。方案：`docs/T100_PLAN_INVALID_TOKEN.md`。

**Lead 已裁定**：T100 独立编号、独立验收、**排在 T88 之前**。原文把它写成"阶段 0"并请 Lead 决定归属，Lead 采纳了"分开"，并给了编号和三条它自己的判据（三个引擎都拒绝 `1 @ 2`、都拒绝 `a & b`、以及枚举所有 `Invalid` 记号而不是假设）。**T100 的第三条款（枚举）在本方案写作时已经做完**：可打印 ASCII 里正好 10 个（`# $ & ? @ \ ^ ` | ~`），另有 0x00–0x20 被 `is_space` 整个吞掉。见 T100 §2。

**为什么它必须在前**：本方案 §2.1 的实测就是理由——`let x = 1 @ 2;` 在 self 上是 `success`。**在任何 `&x` 或运算符相关的判据能被信任之前，self 必须先能看见那个记号。**

**停点**：T100 的 C1/C2/C3 全绿，difftest 129→132，bootstrap 定点不变。

### 阶段 1：`ptr` 作为类型（**建议的停点**）

**内容**：

- `ptr` 进 `tc_is_primitive`（self）与 `TypeKind::Ptr`（cpp）；
- `tc_compatible` 加 `ptr` 精确分支，**放在数值分支之前**；`ptr` **不进** `tc_is_numeric`；
- `canImplicitlyConvert`（cpp）不动——它逐方向列举，默认拒绝，`ptr` 自动被拒；
- `literal_range_error` 对 `ptr` 返回 `""`（不判定）；
- `ptr == ptr` / `ptr != ptr` 允许，其余比较拒绝；
- §4.1 的 P1/P2/P3 全部转绿。

**为什么这是**第一个**可停点**：`ptr` 作为类型、没有 `&`、没有 `*`、没有算术——**它不引入任何新的地址语义，所以不可能制造地址 bug**。而它已经交付了这件事最核心的一半：一个地址**不再是**一个整数。**P1（`ptr` 与 `i64` 不互通）本身就是本项目最想要的那个保证**：它让此后所有"把地址当整数算"的写法都必须显式做，而不是静默发生。

#### 阶段 1 的判据必须能**红**，而 P1/P2/P3 今天**绿不了也红不了**（Lead 要求，采纳）

**Lead 的指正，本方案原稿没有**：§4.1 的 P1/P2/P3 全是**否定判据**（"不许转换""不许比较"），而 `ptr` 今天不存在，所以**每一条今天都是绿的，而且是因为错的原因绿的**——`unknown type 'ptr'` 让整个程序在类型检查阶段就死掉了，根本没走到"能不能转换"这个问题。

实测（`dist/miko.exe`，T100 之后的树，即提交 `2e31c8f`；按 §4.5 的口径连退出码与 IR 一起记）：

```
A) fn main() { let p: ptr; let n: i64 = p; print(to_string_i64(n)); }
   self: exit=1  IR written=False  error: unknown type 'ptr' for variable 'p'
   cpp : exit=1                    error: unknown type 'ptr' for variable 'p'

B) fn main() { let p: ptr; let q: ptr; print(to_string_bool(p == q)); }
   self: exit=1  IR written=False  error: unknown type 'ptr' for variable 'p'
   cpp : exit=1                    error: unknown type 'ptr' for variable 'p'
```

**两条都在第一行就死了。** 注意 A 与 B 的报文**逐字节相同**——它点名的是 `p` 的声明，而不是任何关于转换或比较的判断。**一条今天绿、改完也绿的判据不是判据。**

所以阶段 1 必须带**至少一条满足两个条件的判据**：**今天的绿是不可能的**（因为它现在红），**且改完之后它可能红**（因为我可能写错）。

##### S1-A（正向，今天不可能绿）：`ptr` 的相等比较必须能编译并跑出 `true`

```miko
fn main() {
    let p: ptr;
    let q: ptr;
    print(to_string_bool(p == q));
}
```

**判据**：三引擎都 ACCEPT，且 stdout 是 `true`。

**为什么它今天绿不了**：实测今天是 `error: unknown type 'ptr' for variable 'p'`，退出码 1，无 IR。

**为什么它改完可能红**（这是"能红"的部分，三个不同的坏法）：

| 实现走错的方式 | S1-A 的表现 |
|---|---|
| `ptr` 只进了 `tc_is_primitive`，没进 codegen 的 `zero_of_type` | `codegen_ll: a declaration without an initialiser needs a zero of type 'ptr', which this backend cannot build`，退出码 1 |
| `ptr ==` 走了 §2.6 警告的那条 `ty == "ptr"` 分支 | 编译通过，但**调 `miko_str_cmp` 读裸指针前的字符串头**，结果是垃圾 → stdout 不是 `true` |
| `ptr` 的零值没被定义成 null | IR 里是未初始化 `alloca`，`p == q` 读到两个不同的栈垃圾 → `false` |

**第二条是重点**：它**编译通过**，所以只看"能不能编"会放过它。必须断言 **stdout 是 `true`**。

**`true` 这个期望值的依据**（不是猜的）：两个未初始化的本地变量在今天就被零初始化——

```
$ dist\miko.exe --emit-ir z1.miko        # fn main() { let a: i64; print(to_string_i64(a)); }
IR: %t0 = alloca i64 ; store i64 0, ptr %t0
$ build-vs-llvm\Release\miko.exe z2.miko --run   # let a: i64; let b: i64; a == b
true
```

所以 `ptr` 只要沿用同一套零值逻辑，两个零指针相等就是 `true`。**若实测是 `false`，说明 `ptr` 的零值路径和 `i64` 的不是同一条**——那本身就是发现。

##### S1-B（否定，但**必须换一个理由**）：报文里必须出现两个类型名

```miko
fn main() {
    let p: ptr;
    let n: i64 = p;
}
```

**判据**：三引擎都 REJECT，且 **self 的报文是**

```
error: cannot initialize variable 'n' of type 'i64' with 'ptr'
```

**不许是**今天这句：

```
error: unknown type 'ptr' for variable 'p'
```

**这是本阶段唯一能区分"实现对了"与"没实现"的字符串判据。** 今天必须命中后者，改完必须命中前者。两句都在，切换就发生了；两句都对不上，说明我改的不是我以为的那一处。

**报文措辞不是编的**：它是 `tc_compatible` 拒绝时既有的模板，实测三种非数值来源都是这个形状——

```
cannot initialize variable 'n' of type 'i64' with 'string'
cannot initialize variable 'n' of type 'i64' with 'bool'
cannot initialize variable 's' of type 'string' with 'i64'
```

`ptr` 走同一条路径，所以 `with 'ptr'` 是它自洽的形态。**若实现产出别的措辞，要么是走了别的分支（可疑），要么模板变了（要一起改 cpp）。**

##### 阶段 1 验收清单（合并上面两条）

| # | 判据 | 今天 | 阶段 1 后 |
|---|---|---|---|
| **S1-A** | `let p: ptr; let q: ptr; print(p == q)` → 三引擎 `true` | **REJECT**（`unknown type`） | **ACCEPT + `true`** |
| **S1-B** | `let n: i64 = p;` → 报文含 `with 'ptr'` | REJECT，但说 `unknown type` | REJECT，说 `with 'ptr'` |
| S1-C | `p < q` 拒绝、`p[0]` 拒绝、`p + 1` 拒绝 | 拒绝（错理由） | 拒绝（对理由） |
| S1-D | `let p: ptr = n;`（n 是 i64）报文含 `with 'i64'` | 拒绝（错理由） | 拒绝（对理由） |

**S1-C / S1-D 是"保持"类判据，不是"新绿"类判据**——它们今天绿且改完仍绿，作用只是**防止我把比较轴和转换轴整个关掉**。**单独拿它们当验收是不行的**，这正是 Lead 指出的那个陷阱。阶段 1 的通过与否由 **S1-A + S1-B** 决定。

**负对照**（能红的方向，逐条对应）：

- 把 `ptr` 加进 `tc_is_numeric` → S1-B 变 ACCEPT（红），且 S1-D 也变 ACCEPT；
- `ptr` 归一化进 codegen 的 `ty == "ptr"` 字符串分支（§2.6） → S1-A 编译通过但 stdout 不是 `true`（红）；
- 只加 `tc_is_primitive` 不加 `zero_of_type` → S1-A 在 codegen 报 `cannot build`（红）。

**三条红的报文互不相同**，所以一条红能说清是哪一处错了。

### 阶段 2：`extern fn` 声明 + 检查，不发 codegen

**内容**：

- 两个 parser 认识 `extern fn`（无体、`;` 结尾），AST 出新节点；
- 进函数表（`tc_fn_table`），使调用点不报 `unknown function`；
- 参数与返回类型走现有检查；这一阶段 `ptr` **已经可用**（阶段 1），所以签名可以是 `extern fn miko_gc_mark(object: ptr);` 这种真实形状；
- **codegen 遇到 `extern fn` 必须显式拒绝**（不是静默忽略）。

**为什么排在 `ptr` 之后**：现在这一步能写的是**真签名**，而不是"用一个没有被指类型、也没有 `char*` 的形式假装表达"。

**验收**：

- `extern fn miko_gc_mark(object: ptr);` 与 `extern fn miko_str_alloc(length: i64): ptr;` 能被解析并进表；
- 调用它们能通过类型检查；
- **codegen 拒绝**，诊断说"extern 的 codegen 不在本阶段"；
- `difftest` 129/2/0 不变（没有现有程序写 `extern`）。

**负对照**：`extern fn f(x: i64): i64 { return x; }`（带体）必须 REJECT。`extern fn f(): ptr;` 后 `let n: i64 = f();` 必须 REJECT（`ptr`→`i64`）。

### 阶段 3：`extern` 的 codegen（两个后端）

**内容**：

- `mangle_pair` 对 `extern` 绕过（裸名）；
- 发 `declare` 而非 `define`；
- 调用点用裸名；
- `codegen_c.map_type` 加 `ptr → void*`，`type_is_emittable` 放行。

**验收**：§4.2 的完整用例，`@malloc` 字样、无 `@program__malloc`、`ptrtoint`/`inttoptr` 计数为 0、真能链接并运行。

**这是第一个"真的能调用 C"的里程碑。**

### 阶段 4（**不建议现在做**）：`&x` / `*p` / 指针算术

**明确推迟**，理由是 §1.4 与 §3.3：`&x` 的价值今天主要体现在"写收集器"，而收集器在 §3.4 已被判定纯 Miko 不可行（且缺四个前置，含位运算符）。**先做 `&x` 会得到一个没有用途、且难以判据的运算符。**

### 阶段 5（**不在 T88，也不在 T88 之后的第一件事**）：位运算符

**`& | ^ << >>` 五个运算符是 Miko 运行时路线上的独立前置**（§3.4 修正）。**不要把它塞进 T88**：它的判据（回绕、符号位、`i32` 与 `i64` 的宽度）与 `ptr` 的任何判据都不同族，混在一起会让一条红说不清名字（纪律 68）。

---

## 6. 不做的事（明确范围围栏）

1. **不实现 `&x` 与 `*p`。** 理由见 §1.4。

2. **不实现指针算术与 `ptr` 索引。** 理由见 §1.5：非参数化 `ptr` 没有宽度，算术只能是字节算术，那是 C 里最危险的一种。

3. **不引入 `null` 字面量。** 实测三引擎都没有。引入它会带来"`null` 与 `0` 的关系"这一整套新问题，而它对重写 runtime 没有贡献。

4. **不做 `ptr<T>`。** 理由见 §1.2：`tc_declared_type` 已经在 `vec<T>` 上破例一次，再加一个参数化类型会把"两个 `ptr<T>` 是否相同"的问题放到 7 个调用点上。参数化是它自己的任务。

5. **不新增 `byte`，不改 `byte` 的语义，不动 `char` 的宽度。** `byte` 已经在 cpp/interp 存在（§1.3），self 的缺失是**一致性缺陷**，按纪律 68 单独立项。**`char` 是四字节，这一条不改**——改成真一字节会改变所有 `char` 数组的布局，是三引擎同时动的语言变更，与 T88 无关。

6. **不修改 `runtime/` 的任何文件。** T88 不许声称改变 GC 行为（§4.3）。`docs/GC_VISIBILITY_CONTRACT.md` 一字不改。

7. **不修 `Invalid` 丢弃本身**——它排在阶段 0，**是 T88 的准入条件而不是 T88 的内容**。如果 Lead 要把它并入，它需要自己的编号和自己的判据。

8. **不修 `tc_declared_type` 的数组/vec 契约矛盾**（`SELF_BACKEND_KNOWN_ISSUES.md` §3）。理由：阶段 1-3 只用标量 `ptr`，不触发它。动它是另一轮的 blast radius。

9. **不修 `tc_compatible` 的 f64 窄化缺口。** 本方案实测发现 self 接受 `let b: i32 = a;`（`a: f64`），interp 拒绝：

   ```
   interp: error: cannot initialize variable 'b' of type 'i32' with 'f64'
   self  : success
   ```

   这是 T78 家族里尚未覆盖的方向（`main_ll.miko:1473` 的注释自己承认："`f64 → f32 / f64 → i32 / f64 → i64 / f32 → i32` narrowing, NOT covered yet"）。**它与 `ptr` 无关，但它是同一条 `tc_compatible` 上的洞，所以我在这里登记，不在这里修。** 修它必须与 T78 一起做，否则 T88 的 diff 会同时改两件事，红的时候说不清名字。

---

## 7. 原待裁定项 —— 三件 Lead 已全部裁定

本节原本列三个待裁定问题。**Lead 已逐条裁定，记录在此以便追溯，不再是开放问题。**

1. **阶段 0 归属** → **裁为独立任务 T100**（`docs/T100_PLAN_INVALID_TOKEN.md`），带自己的三条判据，**排在 T88 之前**。我建议的"先修、独立编号"被采纳；我原方案把它写成"T88 的阶段 0 但请 Lead 决定归属"，**现在它是 T100，不是 T88 的任何阶段**。

2. **`byte` 是否并入** → **裁为不并入**（§1.3、§6 第 5 条）。它与 T88 的判据不同族，且修它必须先决定 0..255 值域检查做不做（§4.4）。

3. **"消除 C" 的目标是否被 §3.4 修正** → **是，且修正比本文原写的更重**。原文明说"收集器核心三块必须留 C"；Lead 指出**阻断项是四个不是三个**，漏掉的是**位运算符整个家族**。见 §3.4 的修正段与 §5 阶段 5。

**Lead 另外裁定、本文已采纳的两条**（原文没有对应待裁项，但影响实施）：

- **阶段倒序**：`ptr` 类型先于 `extern` 声明（§5 开头）。
- **safepoint 不进 `ptr` 设计**：`ptr` 只继承与 `string` 相同的可见性义务，且明确记录两个后端当前都不发 safepoint（§3.1 注）。

---

## 8. 附：本文件所有读数的复现命令

```powershell
$self = "C:\Users\Administrator\project\miko\miko-team-frontend\dist\miko.exe"
$cpp  = "C:\Users\Administrator\project\miko\miko-team-frontend\build-vs-llvm\Release\miko.exe"
Set-Location C:\Users\Administrator\project\miko\miko-team-frontend\out\t88probe

# §0 / §1.3  byte 在 self 上不存在、在 cpp 上存在
& $cpp  h_byte_nolinit.miko --run
& $self --emit-ir h_byte_nolinit.miko hs_byte_nolinit

# §0 / §2.1  self 丢弃 Invalid
& $cpp  n_invalid.miko --run            # invalid token
& $self --emit-ir n_invalid.miko ns_n_invalid    # success, 然后看 .ll 里的 icmp ne i64 0, 0

# §0 / §1.4  &x 的真实行为
& $cpp  m_amp1.miko --run               # invalid token
& $self --emit-ir m_amp1.miko ms_m_amp1 # cannot initialize ... with 'bool'

# §0  char 是四字节
& $self --emit-ir e_chararr.miko o_chararr ; Select-String o_chararr.ll -Pattern 'alloca \[4 x'
& $cpp  e_chararr.miko --compile --emit-ir -o cpp_chararr.ll ; Select-String cpp_chararr.ll -Pattern 'alloca \[4 x'

# §1.1  模块 mangling
& $self --emit-ir k_mangle.miko o_mangle ; Select-String o_mangle.ll -Pattern '^define'

# §1.3  byte 的赋值/参数/字面量全部进不去
& $cpp i_bassign.miko --run ; & $cpp i_b300.miko --run ; & $cpp i_bchar.miko --run

# §2.8  全局变量 / 位运算 都没有
& $cpp p_global.miko --run ; & $self --emit-ir p_global.miko ps_p_global
& $cpp q_shl.miko --run ; & $cpp q_xor.miko --run

# §2.7  T79 已修
& $self --emit-ir x_t79.miko xs_x_t79

# §4.1  P6  窄化仍被拒
& $self --emit-ir x_narrow.miko xs_x_narrow

# §6 第 9 条  f64→i32 在 self 上未被拒
& $cpp x_f64i32.miko --run ; & $self --emit-ir x_f64i32.miko xs_x_f64i32

# §8  基线
pwsh -NoProfile -File tools\difftest.ps1 -RepoRoot "C:\Users\Administrator\project\miko\miko-team-frontend"
pwsh -NoProfile -File tools\type-matrix.ps1 -RepoRoot "C:\Users\Administrator\project\miko\miko-team-frontend"
```

**基线读数（本方案写作时实测）**：

```
difftest: 129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)
type-matrix: 17 / 17 rules meet their expectation and carry positions
```

两个 known 是 `module_alias_error` 与 `module_private_error`，`self` 列为 `ACCEPTED*`，与 brief 所述一致。

---

## 9. 阶段 1 实现记录（2026-12-14）

**状态：已实现，待验收。** 阶段 2（`extern fn`）未开始，按 Lead 要求分次交付。

### 9.1 `miko_ptr` 碰撞检查（Lead 要求）

```
Select-String -Path compiler/*.miko        -Pattern 'miko_ptr'   → 0 hits
Get-ChildItem -Recurse -Include *.cpp,*.h -Path src,include | Select-String 'miko_ptr' → 0 hits
Get-ChildItem -Recurse -Include *.miko,*.c,*.h -Path stdlib,tests,runtime | Select-String 'miko_ptr' → 0 hits
```

**三处全空。** 并且检查了"第九处"的可能来源——有没有别处按原始类型文本分支：`codegen_ll` 里确实还有 `ty == "i64"` / `ty == "char"` / `ty == "i32"` 等比较（2016/2025/2030/2281/2347/2350/2570/3227/3232/3646），但**没有一处会误判 `miko_ptr`**，因为它们是按名字精确匹配的白名单，`miko_ptr` 不在其中，落进各自的兜底。

### 9.2 实际改动（6 个文件，215 行）

| 文件 | 改动 |
|---|---|
| `compiler/main_ll.miko` | `tc_is_primitive` 加 `ptr`；`tc_compatible` 加 `ptr` 精确拒绝分支（在数值分支**之前**）；新增 `tc_check_print_payload` + `tc_is_bare_name` |
| `compiler/codegen_ll.miko` | `ir_type_for` 加 `miko_ptr → "ptr"`；`miko_type_for_table` 把声明类型 `ptr` 打标成 `miko_ptr`；`undefined_default_for` 加 `miko_ptr → null`；`emit_binop` 加 `miko_ptr == miko_ptr → icmp eq ptr` |
| `include/miko/sema/Type.h` | `TypeKind::Ptr` |
| `src/sema/Type.cpp` | `name()` → `"ptr"`；`parseTypeName` 认 `"ptr"` |
| `src/codegen/NativeCompiler.cpp` | `llvmType` → `PointerType`；`defaultValue` → `ConstantPointerNull` |
| `src/sema/Sema.cpp` | `print` 分支拒绝 `Ptr` |

**`runtime/` 零改动**（`git diff --name-only` 无 `runtime/`），符合 §4.3。

### 9.3 一处实现中才发现的缺陷：`ptr` 落进了 i64 比较

按计划做完 `miko_ptr` 标签后，S1-A **红了**，而且红得正是它被设计来抓的那种样子：

```
out/.../s1a2exe.ll:58:23: error: '%t2' defined with type 'ptr' but expected 'i64'
    %t4 = icmp eq i64 %t2, %t3
```

**原因**：`emit_binop` 的比较块在 `ptr`（字符串）分支之后还有一段 `coerce_i64` 兜底。`miko_ptr` 不等于 `"ptr"`，所以它跳过了字符串分支，**落进兜底**，被强转成 i64，然后用 `icmp eq i64` 比较一个 IR `ptr` 操作数。

**修法**：在 `emit_binop` 里、字符串分支**之前**加一条 `miko_ptr && miko_ptr → icmp <pred> ptr`。

**这条值得记下来**，因为它说明"加标签"这个方案并不自动安全：**标签让 8 处字符串判断不再误吃 `ptr`，但也让 `ptr` 掉进了那些判断后面的通用兜底。** 兜底是给"其余所有类型"的，而 `ptr` 现在属于"其余"。**每加一个新类型，都要问它落进哪个兜底。**

### 9.4 判据结果（三引擎，重建后的 `dist/miko.exe` sha256 `95e357c5766125d3`）

> **本节曾报错一次，先说清楚。** 第一版表格里 cpp 那一列 S1-A 写的是 `true / exit 0`，**那是推断出来的，不是测出来的**——我当时只跑了 interp（`--run`）与 self（`--emit-ir`），**没有跑 cpp 的 `--compile`**，因为"另外两个一致"。Lead 一测：cpp 报 `operator '==' cannot be lowered for 'ptr' and 'ptr'`。**推断让表格多了一个假绿格。** 修好之后，下表每个格子都注明获取方式。

| 判据 | interp | cpp | self | 结果 |
|---|---|---|---|---|
| **S1-A** `let p: ptr; let q: ptr; print(p == q)` | `true` exit 0 —— **跑二进制读 stdout** | `true` exit 0 —— **`--compile` 链接后跑 exe 读 stdout** | `true` exit 0 —— **链接后跑 exe 读 stdout** | **通过** |
| **S1-A IR** | — | `store ptr null` ×2 + `%0 = icmp eq ptr %p1, %q2` —— **读 `.ll`** | `store ptr null` ×2 + `icmp eq ptr %t2, %t3` —— **读 `.ll`** | **通过** |
| **S1-B** `let n: i64 = p;` | `cannot initialize variable 'n' of type 'i64' with 'ptr'` exit 1 —— **跑二进制** | 同左，exit 1，**IR 未写出** —— **`--compile --emit-ir` + `Test-Path`** | 同左，exit 1，IR 未写出 —— **`--emit-ir` + `Test-Path`** | **通过** |
| **S1-B 反向** `let p: ptr = n;` | `... of type 'ptr' with 'i64'` —— **跑二进制** | 同左 —— **`--compile --emit-ir`** | 同左 —— **`--emit-ir`** | **通过** |
| **S1-C** `let p: ptr; print(p);` | `cannot print a value of type 'ptr': an address has no defined textual form` exit 1 —— **跑二进制** | 同左，IR 未写出 —— **`--compile --emit-ir`** | 同左，IR 未写出 —— **`--emit-ir`** | **通过** |
| **print 回归** `print(i64/string/char/f64)` | `7 / txt / Z / 1.5` —— **跑二进制读 stdout** | — | 编译通过 + `clang -c` 通过 —— **读 IR 并校验** | **通过** |

**S1-A 的 `true` 在三个引擎上都来自执行，不是来自 IR。** cpp 与 self 都是先链接成 exe 再跑，读 stdout。

**报文三引擎逐字一致**——S1-B（两个方向）与 S1-C 都是。这满足 `docs/TYPE_RULES.md` 的"措辞可不同但决定必须一致"的**更强**要求：这一次连措辞都一致。

### 9.4.1 cpp 上 S1-A 失败的原因，以及为什么修在 `commonType` 之上（T4c 实例）

**症状**（Lead 实测，我复核）：

```
cpp: error: operator '==' cannot be lowered for 'ptr' and 'ptr'
```

**根因在 `src/sema/Type.cpp:306` `commonType`**：它的第一段是一个**非数值拒绝**，而 `left == right` 的短路在这之后：

```cpp
if (left.isArray() || right.isArray() || ... || !left.isNumeric() || !right.isNumeric()) {
    return Type::unknown();
}
if (left == right) { return left; }        // ← 走不到
```

`Ptr` 不是数值 ⇒ `commonType(ptr, ptr) == Unknown` ⇒ `NativeCompiler` 的 `isUnknown()` 守卫抛出。`string` 不受影响，因为它**在 `commonType` 之前就被特例掉了**（`op == "==" && String && String → emitStringCompare`）。

**选了哪条路**：**照 `string` 的特例，不照 `enum` 的补丁**——在 `commonType` **之前**加一条 `(== | !=) && 两侧 Ptr → icmp`。

**为什么选这条**：

1. **`commonType` 是数值提升函数**，它唯一的职责是"选一个更宽的数字类型"。两个地址之间没有"更宽"。让 `ptr` 进这个函数，等于让一个非数值类型去问一个数值问题。
2. **`string` 已经证明了这条路可行**：它之所以从没在这个守卫上出过事，正是因为它被放在 `commonType` 之前。**照一个没有缺陷的先例，比照一个有缺陷先例的补丁好。**
3. **`enum` 的那个补丁本身是 T4c 的症状**，不是范式。它在 `commonType` **返回错答案之后**再把答案改回来——治的是结果不是成因。

**这是 T4c 的第二个实例**（第一个是 `enum`）。T4c 的队列条目写的是"`commonType` 同类型短路先于非数值拒绝"，**这就是它**：一个同类型的东西（`ptr` 与 `ptr`、`enum` 与 `enum`）本来该短路返回自己，却先被非数值守卫拒了。**T88 不修 T4c**（§6），只在提交信息里点名它是 T4c 实例以及位置。

**这条也修正了 §2.6.1 的结论**，见该节末尾的补充。

### 9.5 S1-C 的决定：`print(p)` 拒绝，理由写在这里

Lead 要求这条必须是一个**决定**而不是遗漏。**决定是拒绝。**

**理由：地址没有本语言定义的文本形式。** `string` 打印字节，整数打印数值，而地址打印成数字会给出一个**每次运行都不同**的值（ASLR），读起来像数据、其实不是数据。想把它当数字看的程序，要等一个显式转换存在之后自己写出来。

**实现位置**：self 在 `tc_check_print_payload`，cpp 在 `Sema.cpp` 的 `print` 分支。两处措辞相同。

**只认裸标识符**（`tc_is_bare_name`）：`print(a + b)`、`print(f(x))` 交给已有的表达式规则，不在这里抢——抢了会给一个更好的诊断说错理由。

**这条判据今天红着**（实测改之前 `print(p)` 在 self 上 `success`，且发出 `call void @miko_print_i64(i64 %t1)`，`%t1` 是 `ptr` —— 又一次"编过了但 IR 非法"）。

### 9.6 定点：常量又变了，性质仍成立

```
gen1 == gen2 == gen3 == 7d4aff1974013719   79/79 cases each
```

从 `d61042ee26829969` 移动到 `7d4aff1974013719`，因为 `codegen_ll` 与 `main_ll` 的代码变了。**判据是性质不是常量。**

### 9.7 门禁读数

| 门禁 | 读数 |
|---|---|
| `difftest`（跑三次） | **133 pass / 2 known / 0 fail**（135 用例），三次完全相同 |
| `type-matrix` | **17 / 17** |
| `bootstrap -Generations 3` | 定点成立，79/79 × 3 |
| 台账两条 | 仍 `known`，未转绿 |

**`43` 与 `47` 三次都是 `ok/ok/pass`**，没有出现 Lead 记录的那个 flake。

### 9.8 阶段 2 未开始

按 Lead 指示，`extern fn` 不在本次交付里。阶段 1 的改动全在类型层与 codegen 的类型标签上，**没有动 parser、没有动 AST**，所以阶段 2 的红可以单独命名。

---

## 10. 阶段 2 实现记录（2026-12-14）

**状态：已实现，待验收。** 阶段 3（`extern` 的 codegen）未开始。

### 10.1 碰撞扫描（Lead 要求）

`extern` 这个词在 `compiler/` 里**没有任何节点类型**，也没有任何按裸文本判断函数名/返回类型的地方会被它撞上：

| 搜索 | 结果 |
|---|---|
| `ExternFunction` 在 `compiler/*.miko` | 改动前 **0 命中**（本阶段新增） |
| `imp_starts(line, "Function ")` 的调用点 | 13 处，全部是**前缀精确匹配**，`"ExternFunction "` 不以 `"Function "` 开头，不会误命中 |
| `contains_text` 一类的子串判断 | **0 处** |
| cpp 侧 `FunctionDecl` 是否有 extern 标志 | **没有**，本阶段新增 `isExtern_` |

**为什么用 `ExternFunction` 而不是给 `Function` 加标志**：与 `miko_ptr` 标签同一个理由——**既有 pass 按 `Function ` 前缀判断，一个无体的声明被当成"空函数体"处理，正是 T110 的形态**。换一个名字，没被教过的 pass 就看不见它，需要看见的按名字来问。

### 10.2 一个声明，三张表——每张都要单独教

这是本阶段最值得记的一件事。`extern fn str_len(s: ptr): i64;` 要能被调用，必须同时进三张表，而它们分散在三处、**互不知道对方存在**：

| 表 | 位置 | 用途 | 漏了会怎样 |
|---|---|---|---|
| `globals`（名字解析） | `check_name_resolution` (L1145) | 名字能不能解析 | `unknown function 'str_len'` |
| `nr_param_counts`（arity） | L1092 | 实参个数 | **静默通过**——名字不在表里，arity 就不检查 |
| `tc_fn_table`（类型） | L1650 | 参数/返回类型 | `unknown function`（与第一张表重叠） |

**实测发现的顺序正好暴露了这件事**：先补 `tc_fn_table`，调用报 `unknown function`；再补 `globals`，类型检查通过但 arity 不响；最后补 `nr_param_counts`，arity 才报 `function 'str_len' expects 1 argument(s), got 2`。

**中间那一步是最危险的**：`str_len(p, p)` 对一个单参声明**编译通过**，没有任何诊断。**arity 表的失败方式是静默的，因为它对不认识的名字什么都不做。**

### 10.3 codegen 明确拒绝（Lead 特别要求）

两个后端都在 emit 之前拒绝，且**在 `defineFunctions`/`generate_ir` 的入口**，不是靠"没人调用它"：

| 后端 | 位置 | 报文 |
|---|---|---|
| self | `codegen_ll.generate_ir` 开头，经 `first_extern_name` | `codegen_ll: 'extern fn malloc' is declared but this backend cannot lower extern declarations yet (T88 stage 3)` |
| cpp | `NativeCompiler::defineFunctions` | `'extern fn malloc' is declared but this backend cannot lower extern declarations yet (T88 stage 3)` |

**为什么必须显式拒绝，实测证据**：补拒绝之前，cpp 对一个 `extern fn malloc` 声明**生成了 `define ... @malloc()` 空函数**，链接通过，程序调它拿到空体的返回值——**一个 libc 函数被静默重定义成空函数，无任何诊断**。那正是 T100/T110 的同一族。

### 10.4 判据（三引擎，每格注明获取方式）

| 判据 | interp | cpp | self |
|---|---|---|---|
| **声明被接受并进表**<br>`extern fn malloc(n: i64): ptr;` | `--run` exit 0，无 codegen 可拒 | `--compile --emit-ir` exit 1，**报文是 stage-3 拒绝**（说明解析+类型已通过） | `--emit-ir` exit 1，同左；`.ast` 里是 `ExternFunction malloc @1` |
| **调用按签名检查**<br>`str_len(42)` | exit 1（解释器执行体，见 §10.6） | exit 1，stage-3 拒绝 | `error: argument 1 of 'str_len': expected 'ptr', got 'i32'` |
| **arity 按签名检查**<br>`str_len(p, p)` | — | `function 'str_len' expects 1 argument(s), got 2` | 同左，逐字一致 |
| **必须仍红 1**<br>`extern fn f(x: i64): i64 { }` | exit 1 `expected ';' after extern declaration, got LeftBrace` | 同左 | exit 1 `parse error: an extern declaration has no body` |
| **必须仍红 2**<br>`fn main() { extern fn g(): i64; }` | exit 1 `expected expression, got KwExtern` | 同左 | exit 1 `unknown function 'g'` |

**每一格都记录了退出码与 IR 是否写出**（§4.5）：上面所有 exit=1 的行，`Test-Path <prefix>.ll` 全部为 `False`。

**关于"今天不可能绿"的说明**：`extern` 改动前在**两个前端都是 `expected declaration` / `unexpected top-level token KwExtern`**（实测）。所以"声明被接受"这一条**今天绿不了**，符合 Lead 的准入要求。

### 10.5 一处判据没响，因此改了三张表里的第三张

第一次跑矩阵时 arity 那格 **没响**：`str_len(p, p)` 对单参声明编译通过。原因见 §10.2 的中间一步。**这不是判据写错，是判据抓到了实现缺口**——如果一个判据在实现漏了东西时不响，那它才没用。

### 10.6 已知：解释器对 extern 调用的报文不准（**不属于本阶段**）

```
$ miko e_call.miko --run
error: value is not integer-compatible        exit 1
```

**它拒绝了（exit 1，两种独立方法复核：直接 `&` 调用 与 `Start-Process`）**，没有静默错值，所以符合"宁可拒绝"的底线。但**报文说的是别的事**：解释器试图执行那个空的声明体，于是把"没有返回值"描述成"不是整数兼容"。

**不在阶段 2 修**，理由：阶段 2 的交付是"声明 + 检查"，执行语义属于解释器的活，与 `extern` 的 lowering（阶段 3）不是同一件事。**同时它不影响任何判据**——五条判据里解释器那两格都不是"必须给出正确值"的格子。**登记在此，待阶段 3 或单独立项。**

### 10.7 定点与门禁

| 门禁 | 读数 |
|---|---|
| `difftest` ×3 | **133 pass / 2 known / 0 fail**（135 用例），三次一致 |
| `type-matrix` | **17 / 17** |
| `bootstrap -Generations 3` | `gen1 == gen2 == bcba2d2b525fb004`，79/79 × 3 |
| 台账两条 | 仍 `known` |
| `runtime/` | **零改动** |

**关于 `43_vec_string_across_gc` 的 flake**：本轮在跑的过程中撞到过两次 `DIFF`。**已证明与本阶段无关**，方法不是推断：把阶段 2 的源码 stash 掉、只用阶段 1 的提交重建，**用例 43 的 IR 与阶段 2 逐字节相同**（`9372DE4494B52BF709B71C1E`，14612 字节）。源码里也不含 `extern`。隔离重跑 10 次 **0 次失败**。这与 `docs/T84_2_DIFFTEST_BASELINE_IS_NOT_STABLE.md` 记录的机制一致。

### 10.8 阶段 3 未开始

`extern` 的 codegen（绕过 mangling、发 `declare` 而非 `define`、`codegen_c.map_type` 加 `ptr → void*`）不在本次交付里。**阶段 2 的三张表已经就位**，阶段 3 只需要在 emit 处把 stage-3 的拒绝替换成真正的 lowering，判据的红仍然可单独命名。

---

## 11. 阶段 3 实现记录（2026-12-14）

**状态：已实现，待验收。** `extern fn` 现在真的调用 C 符号。

### 11.1 先修 Lead 指出的洞：带体的 extern 是**硬失败**

Lead 在验收阶段 2 时发现，阶段 3 会移除那个唯一挡住它的东西：

```
parse error: an extern declaration has no body      ← 真的错
parse error: unexpected top-level token KwReturn    ← 体被当顶层垃圾重读
parse error: unexpected top-level token Identifier
parse error: unexpected top-level token Semicolon
parse error: unexpected top-level token RightBrace
```

**而树里仍然有 `ExternFunction f`**，所以声明被发射、体被静默丢弃。停下来的唯一原因是 codegen 拒绝 `extern`——**阶段 3 正是要删掉它。**

**修法**（照 T100 的先例）：体用 `parse_block` 正常消耗掉（花括号配对正确，文本丢弃），并发一个 `ExternBodyError` 节点；`first_parser_error` 扫树时找到它，驱动层硬失败。**检测而不中止不是检测。**

**实测（现在）**：

```
error: an extern declaration has no body: 'f'
 --> e_body.miko:1:8
  |
1 | extern fn f(x: i64): i64 { return x; }
  |        ^
```

**一条诊断、带位置、带插入符、exit 1、无 IR。** 原来那五行噪声没了。

顺带修了同类的一处：`extern fn free(p: ptr);`（缺返回类型）原来留下未消费的 `;`，被重读成 `unexpected top-level token Semicolon`——**一个错误两条诊断**。现在把 `;` 一并吃掉。

### 11.2 lowering：两处必须同时改对，否则 IR 看起来是对的

**第一处——符号名。** 调用点走 `mangle_name` ⇒ `mangle_pair(module, "malloc")` ⇒ `program__malloc`，而 `funcs` 表里我存的是**裸名**，所以 mangled 查不到。**修之前实测**：

```
declare miko_ptr @malloc(i64)          ← 声明看着对
%t0 = call i64 @program__malloc(i32 16) ← 调用指向一个不存在的符号
```

**`--emit-ir` 看不出来**，只有链接才报。加一条裸名回查，`target` 改成 `signature_name(entry)`。

**第二处——`miko_ptr` 漏进 IR。** `emit_extern_decls` 拿 `miko_type_for_table` 的答案直接写，而那个答案在 backend 词汇里是 `"miko_ptr"`。**必须过 `ir_type_for`**：

```
declare miko_ptr @malloc(i64)      ← 修之前（非法 LLVM）
declare ptr @malloc(i64)           ← 修之后
```

**修好之后**：

```
declare ptr @malloc(i64)
declare void @free(ptr)
%t1 = call ptr @malloc(i64 %t0)
call void @free(ptr %t3)
```

**没有 `miko_ptr`、没有 `program__`。**

### 11.3 cpp 侧：重复声明被 LLVM 悄悄改名

cpp 不需要 mangling（`canonicalEntryFunctionName` 对非 `main` 原样返回），所以符号名本来就对。**但 `malloc` 已经在 `declareRuntime` 里声明过了**，再建一个同名函数时 LLVM **不报错，改名为 `malloc.1`**：

```
declare ptr @malloc(i64)
declare ptr @malloc.1(i64)          ← 第二份声明
%0 = call ptr @malloc.1(i64 16)     ← 调用绑到了改名的那份
```

**又是一种"编译通过、产物错、没人说"**。修法是声明时先 `module_->getFunction(name)`，存在且是 extern 就复用。

### 11.4 判据（两后端，每格实测）

| 判据 | cpp | self |
|---|---|---|
| **extern 被接受并降级** | exit 0，IR 写出 | exit 0，IR 写出 |
| **符号字面量 `@malloc`** | `declare ptr @malloc(i64)` + `call ptr @malloc` | 同左 |
| **无 `@program__malloc`** | 0 命中 | 0 命中 |
| **无 `miko_ptr` 进 IR** | 0 命中 | 0 命中 |
| **真链接 + 真运行** | — | `malloc(16)` / `free(p)` → stdout `ok`，exit 0 |
| **带体 extern（硬失败）** | exit 1，IR 未写，`expected ';' ... got LeftBrace` | exit 1，IR 未写，`an extern declaration has no body: 'f'` |
| **函数内 extern（仍红）** | exit 1，`expected expression, got KwExtern` | exit 1，`unknown function 'g'` |
| **`ptr` 参数带标签**（Lead 的探针） | — | `declare i64 @str_len(ptr)` + `call i64 @str_len(ptr %t1)` |

**`extern fn str_len(s: ptr): i64` 那条特别验了**：参数是 IR `ptr`，不是 `miko_ptr`——正是 Lead 要我查的那条路径。

**真链接真运行**是 Lead 要求的，因为"只编译"这一轮已经误导过两次。链接与运行都在 VS 环境里做，stdout 是 `ok`。

**未定义符号的行为也对**：`extern fn str_len` 声明了一个运行时不存在的符号，`clang -c` 通过（IR 合法），链接报 `lld-link: error: undefined symbol: str_len`。**这是正确行为**——声明一个没有实现的符号，就该在链接时报它的名字。

### 11.5 又一张表：C 符号名

Lead 说过"阶段 3 会需要第四张表（C 符号名），下一个人该看见这个模式"。**实测确认它就是第四张，而且缺了它同样是静默的**：

| 表 | 缺了会怎样 | 何时才知道 |
|---|---|---|
| `globals` | `unknown function` | 立刻 |
| `nr_param_counts` | **静默**——arity 不检查 | 判据红了才知道 |
| `tc_fn_table` | `unknown function` | 立刻 |
| **符号名（`mangle_pair` 绕过）** | **静默**——`--emit-ir` 看着正常 | **只有链接时**，且只有真的调用了它 |

**四张表、四个地方、互不知道对方存在，为了一条声明。** 这个数字应该是一。**不修，但记下来**——下一处要加声明形式的人应该先读这一节。

### 11.6 门禁

| 门禁 | 读数 |
|---|---|
| `difftest` ×3 | **133 pass / 2 known / 0 fail**（135 用例），三次一致 |
| `type-matrix` | **17 / 17** |
| `bootstrap -Generations 3` | `gen1 == gen2 == 3c0d3185caa2fed7`，79/79 × 3 |
| 台账两条 | 仍 `known` |
| `runtime/` | **零改动** |

### 11.7 阶段 3 完成后的状态

`extern fn` 从"语法上存在、拒绝降级"变成**真的能调用 C**。按 Lead 的说法，这是 runtime 开始给 148 个运行时函数做可迁移性分档（T94）的最后一道闸——**而那是真正开始移除 C 的第一步，不是准备。**

**仍未做**：`&x`、`*p`、指针算术、位运算符、全局变量。前三个按 §1.4/§1.5/§6 明确出界；后两个是 `docs/SELF_HOSTING_STATUS.md` 记录的独立缺失，位运算符在 §3.4 被列为收集器的第四个阻断项。
