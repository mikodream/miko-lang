# T39 方案：让 C 后端的函数声明从树派生，而不是手写第二份

**零代码。** 每一条都有实测出处。

T39 的本体不是"`append_token` 少一个参数"，而是：**`codegen_c` 用两张手写的声明表去描述别的模块的函数，而真签名在 `compiler/*.miko` 里。** 这是本项目第 5 次"契约只写了一端"（前四次：`--print-cc` / `ir=unvalidated` / `capability=` / `strip_pos` 与 `append_token` 原型）。

---

# 一、先看差额：手写表错到什么程度（不是"少一条"）

机械化差集，不抽样。真签名来源：`compiler/*.miko` 里每一行 `pub fn`。手写表来源：`codegen_c.miko:1142` `compiler_public_prototypes()` 的字符串字面量。

```
真 pub fn        = 29
手写原型         = 26
```

| 类别 | 数量 | 明细 |
|---|---|---|
| **漏写**（真签名有、表里没有） | **3** | `line_pos`(→i64)、`is_builtin_name`(→bool)、`dwarf_finish`(→string) |
| **漂移**（两边都有、形参个数不同） | **3** | `append_token` 真 4 / 表 3；`append_char_token` 真 4 / 表 3；`generate_ir` 真 2 / 表 1 |
| **多余**（表里有、无对应 pub fn） | **0** | — |
| **无法映射**（pub fn 但表里不可能表达） | **0** | — |

**错误率 6/29 = 20.7%。**

## 1.1 一个我必须纠正自己的地方

T32 报给你的是"`append_token` 3 vs 4"。**不完整**：`append_char_token` **也是** 4 参数（`stream, kind, value: char, line: i64`），表里也是 3。

**我当时只看了 `too many arguments` 的数（19 条），没有逐条按函数名归并。** 差异仍在 T39 内部，但它说明"看错误条数"不足以枚举缺陷，"对签名"才行。

## 1.2 这 6 个错误里，只有 2 个今天是可见的

| 错误 | 谁调用 | 那个模块进 C 车道吗 | 今天可见？ |
|---|---|---|---|
| `append_token` 漂移 | `lexer.miko` 36 次 | 是 | **是**（19 条 error） |
| `append_char_token` 漂移 | `lexer.miko:383` | 是 | **是** |
| `generate_ir` 漂移 | `main_ll.miko`、`build_compiler.miko` | **否** | **否（潜伏）** |
| `line_pos` 漏写 | `codegen_ll:3789`、`main_ll:1166/2402` | **否** | **否（潜伏）** |
| `is_builtin_name` 漏写 | `codegen_ll:2617`、`main_ll:728/2843` | **否** | **否（潜伏）** |
| `dwarf_finish` 漏写 | `codegen_ll:4237` | **否** | **否（潜伏）** |

实测依据：`main_ll` 与 `codegen_ll` 在任何 ctest 定义里作为 `BOOTSTRAP_SOURCE` 出现 **0 次**。

**4/6 是潜伏的。** 这与 T35 同一个失效形态：**不是"覆盖不足"，是"在覆盖之外"**。
所以 T39 的完成判据**不能只用测试变绿来衡量** —— 那 4 条永远不会让任何测试变红。

---

# 二、还有第二张手写表，方案必须一起处理

`generate_c` 的头部字面量（`codegen_c.miko:1225`）里嵌着 **7 条手写的 `static` 原型**：

```
static int contains_text(const char* text, const char* needle);
static long long find_plus(const char* expr);
static const char* leading_identifier(const char* text);
static const char* normalize_expr(const char* expr);
static const char* lower_expr(const char* expr, const char* local_symbols);
static const char* split_binary_expr(const char* expr, const char* op_text, const char* local_symbols);
static const char* struct_literal_to_c(const char* expr);
```

**它们只为 `codegen_c.miko` 自己的局部函数服务，而且无论编哪个模块都会被无条件输出。**

后果实测：`parser.miko` 有自己的局部函数 `parse_block`（:443）与 `number_text`（:255），**没有任何前置声明**，于是在 `parser.c` 里被调用时被隐式声明为返回 `int`：

```
error: call to undeclared function 'parse_block'
error: conflicting types for 'parse_block'
error: initializing 'ParseResult' with an expression of incompatible type 'int'
```

**所以 `parser_c_syntax` 红，主因不是 pub 表，而是"局部函数也需要前向声明，而那张表只覆盖了一个模块"。**

**结论：T39 的派生必须是"对树里所有 `Function` 节点"，不是"对所有 `pub fn`"。** pub → 外部链接，非 pub → `static`。这样两张手写表可以一起删掉。

---

# 三、派生的机制（核心问题）

## 3.0 先修一个我写方案时差点搞错的前提（**实测推翻**）

我最初的设想是"树里已经有全部函数签名，派生只是换一种输出方式"。**实测不成立，差别是根本性的：**

```
compiler/main.miko:15  fn compile_sample(source_path, output_prefix) {
    let source = read_file(source_path);
    let stream = lexer.lex(source);          ← 只读这一个文件
    let tree   = parser.parse_program(stream);
    let c_source = codegen_c.generate_c(tree);
```

**C 车道的 `compile_sample` 根本不 resolve import。** 树里只有被指定的那一个源文件的节点。

后果实测（`sema.c`，而 `sema.miko` 的 import 是 `symbols` + `type`）：

| 检查 | 结果 |
|---|---|
| `sema.c` 里有 `type_i32` 的**声明** | 有，`:120`（来自手写表）|
| `sema.c` 里有 `type_i32` 的**函数体** | **没有**（`return "i32"` 出现 0 次）|
| `sema.c` 里有几个 `contains_text` 定义 | 1 个（sema 自己的 `:213`；`type.miko:52` 那个不在）|
| `sema.c` 总行数 | 361 |

**所以：C 后端只输出"本文件的函数体"，所有外部函数只被声明、从不被定义。**

这解释了手写表为什么存在 —— **不是因为懒，是因为后端根本没有外部签名的来源。** 也解释了 `sema_c_syntax` 为什么是绿的：`*_c_syntax` 一族是 `clang -fsyntax-only`，**不链接**，所以"声明了但没定义"永远不会暴露。

**这一条改变了 T39 的形态**：派生不是"把树里的签名换个格式输出"，而是**必须先让后端得到外部签名**。下面三个选项就是这个问题的三种答案。

## 3.1 树里对"本文件函数"已经有全部信息

实测的真实节点形态（`compiler/token.miko` 的 AST）：

```
Pub
Function append_token @67
  Param stream: string @67
  Param kind: string @67
  Param text: string @67
  Param line: i64 @67
  ReturnType string @67
  ...
```

- `Pub`：裸一行，标识导出；
- `Function <name>`：名字；
- `Param <name>: <type>`：每个参数一行，**类型就在这一行里**；
- `ReturnType <type>`：返回类型。

`codegen_c` 已经有对这一族的完整分派（`Function` :1204/:1266、`Param` :451/:1303、`ReturnType` :464/:1310），**所以派生不需要新解析，只需要一次新的前置扫描。**

## 3.2 架构上已有先例，照抄即可

`generate_c` 现在就是"先扫描、再输出"：

```
fn generate_c(tree_input: string): string {
    let enums = collect_enums(tree_input);          ← 前置扫描 1
    let tree = rewrite_enum_types(tree_input, enums); ← 前置扫描 2
    let out = <头部字面量> + runtime_builtin_aliases()
                         + compiler_public_prototypes()   ← 手写表
                         + emit_enum_decls(enums);
    ...
    let function_symbols = collect_function_returns(tree); ← 前置扫描 3（已存在！）
```

**`collect_function_returns(tree)`（:1194）已经在做"遍历树、读 `Function`/`ReturnType`、建符号表"这件事。** 派生原型与它是同一次遍历的两种产物，**既可以合并，也可以并排加一个 `collect_function_prototypes(tree)`。后者更安全（不动已有的符号表逻辑）。**

## 3.3 关键设计：原型必须与定义用同一个格式化函数

**这是整个方案里唯一能保证"不再漂移"的一条。**

派生不能自己再拼一遍 `<ret> <name>(<params>)`，因为那就是第三次手写。必须让**原型**与**函数定义头**走同一段代码。

现状：定义头由 `ensure_function_header(out, current_function, params, return_type, header_open, is_pub)`（:1109）生成，参数串由 `Param` 处理（:451）累积。**把这段拼装抽成一个纯函数 `format_function_signature(name, params, return_type, is_pub)`，定义与原型各调一次。**

**这样"原型与定义不一致"在结构上不可能发生** —— 它们不是两份代码，是同一个函数调了两次。

## 3.4 放置位置：有一个已测量的顺序约束

实测 `parser.c` 的布局：

```
  6..111   runtime 别名（miko_str_concat 等，带函数体）
    113    手写原型区开始（append_token 等 26 条）
    140    typedef struct ParseResult {
    148    typedef struct ...
    153+   真正的函数体
```

**原型在 :113，结构体 typedef 在 :140 —— 原型在结构体之前。**

**今天"恰好"安全，因为 29 个 pub fn 全部返回内建类型**（`string`/`bool`/`i64`），实测确认无一个返回结构体。
**但派生一旦面向"所有 Function"，任何一个返回结构体的函数都会让原型引用未定义的 typedef。** `parser.miko` 的 `parse_block` 返回 `ParseResult` —— **这条约束今天就成立，不是假设。**

**所以派生原型的输出位置必须在结构体/枚举声明之后。** 结构与枚举的现状：
- 枚举：已有前置扫描（`collect_enums` + `emit_enum_decls`），已在头部；
- **结构体：没有前置扫描**，`Struct` 是在主循环里遇到才输出（`:1251`），所以它落在原型之后、函数体之前。

**方案：新增 `collect_struct_decls` 前置扫描（照 `collect_enums` 的形状），头部顺序改为**

```
includes → runtime 别名 → 枚举声明 → 结构体声明 → 【派生的原型】 → 函数体
```

并把主循环里的 `Struct` 分支改成"只记名字、不输出"（否则会重复定义）。

## 3.5 类型映射必须走现有的 `map_type`

`Params` 与 `ReturnType` 里是 miko 类型名，C 侧要 `i32/i64→long long`、`bool→int`、`string→const char*`、`char→char`。
**必须调用 `map_type`（:300），不能另写一份** —— 另写一份就是第三份契约。

**风险并记**：`map_type` 未匹配时 `return ty` 原样透传（:313，fail-open），`infer_c_expr_type` 未匹配时 `return "unknown"`（:109）。**派生之后，这两个 fail-open 会更容易把错误类型名送进原型。** 那是 **T36**（已立项，工具链席位），T39 不修，但 T39 的判据要能暴露它。

## 3.6 `strip_pos` 那个补丁要并进派生

`54686d9` 我手工在**两张表**里各加了 `strip_pos`：

```
compiler_public_prototypes()   + const char* strip_pos(const char* text);
infer_c_expr_type()            + starts_with_at(trimmed, 0, "strip_pos(")
```

**第一处（原型）在 T39 之后必须消失** —— 派生会自动为 `ast.miko` 的 `pub fn strip_pos` 生成声明。
**第二处（类型推断表）不属 T39**：它是"某个调用返回什么类型"，不是"函数签名"，派生机制不覆盖它。**它属于 T36 那一族（fail-open + 手写推断），保留，但在提交消息里注明"这是 T39 之后仍然存在的手写表"。**

---

## 3.7 外部签名从哪来：三个选项，以及我推荐哪个

### 选项 1（窄）：只派生本文件函数，外部声明继续手写

**做**：派生树里所有 `Function`（本文件全部函数），删掉头部那 7 条 `static` 手写原型。
**效果**：`parse_block`/`number_text` 的失败消失（它们就是本文件的 `fn`）。
**代价**：**`append_token` 的漂移仍在** —— 外部声明还是手写。
**判定**：**不满足你的要求**。它把"一张表"变成"半张表"，漂移照旧。**唯一价值是它可以是选项 2 的第一步。**

### 选项 2（全，推荐）：让后端看见模块闭包，然后派生一切

**做**：
1. **C 驱动 resolve import**。`main.miko` 现在不 resolve；但**同一份能力在 `main_ll.miko` 里已经存在**（`imp_gather`/`imp_resolve`/`combine_modules`，T19 我改过的那一段），形状是：每个模块的树外面包一层 `Module <name>`。
2. `generate_c` 接受这个树，派生原型时**按 `Module` 边界决定名字是否要加前缀**：
   - **非 pub**：加模块前缀（`type_contains_text`）—— 它们是私有的，改名不影响语义；
   - **pub**：**不加前缀**（语言层面就是全局可见的名字）。
3. 派生所有 `Function` 的原型，**删掉两张手写表**。

**碰撞实测（决定第 2 步是否真的需要）**：

```
compiler/*.miko 全部 fn = 406
跨模块同名 = 19 组：contains_text(4) find_char(4) starts_with_at(4) trim_indent(3)
                     trim_spaces(3) is_alnum(2) is_alpha(2) is_digit(2) is_space(2)
                     number_to_text(3) line_at(2) find_plus(2) is_array_type(2)
                     collect_enums(2) rewrite_enum_types(2) next_line_index(2)
                     module_at(2) module_count(2) main(3)

29 个 pub fn 的名字：全项目唯一
```

**19 组同名全部是非 pub。** 所以只要非 pub 加前缀，**不会碰撞**；而 pub 名字唯一，不加前缀也安全。
**这不是"看起来安全"，是"按可见性规则必然安全"** —— 而且它顺带把 T31（`check_static_rules` 没有模块作用域）的语义显式化了。

**风险与代价（必须写清楚）**：
- `combine_modules` 用 `Module <name>` 包裹但**不改名**，`generate_c` 现在也没有 `Module` 分支 ⇒ 直接复用会得到平铺树 + 名称碰撞。**必须新写 `Module` 处理 + 前缀规则**，这是本选项的主要工作量。
- 一旦包含所有模块的**函数体**，"只声明不定义"的现状会变成"全部定义"，`-fsyntax-only` 的语义随之改变。**这对 e2e 是好事（多模块终于能链接），但它是一个独立的能力变化，验收要分开。**
- `main_ll.miko` 的 `module_list()` 是**硬编码 9 元素字符串**（T19b 的病）。用它就是引入第三份手写清单。**正确做法是由 import 图遍历得到闭包，而不是读 `module_list`。**

### 选项 3（拒绝）：每个模块生成一份签名清单（manifest）当数据

每个模块额外输出 `pub fn` 签名的字符串常量，后端拼接。
**拒绝理由**：谁来解析源码生成那份清单？**要么再来一个 parser（第二个真相），要么就是选项 2 的前半段。** 它不减少工作，只增加一层。

## 3.8 我的推荐与它的诚实边界

**推荐选项 2**，因为它唯一满足"函数声明只存在一份"。
**但要明确两条边界，不许在验收时含糊**：

1. **选项 2 的第一半（resolve import）本身就能让多模块 C 程序可链接**，这是**能力的增加**，不是 T32/T39 的回归修复。**它的验证要和原型派生分开报**，否则"多模块能链接了"会被算成"原型表修好了"。
2. **`append_str`（§五）与它无关**：即使选项 2 完成，`parser_c_syntax` 仍会因 `append_str` 红。**那是 T40。**

**若你判定选项 2 的爆炸半径太大**，那就选**选项 1 + 一个"漂移判据"**（§四 C4 加强版：拿真实源码解析出的签名与手写表逐条比对，不等就红）。**这条判据能抓住漂移，但抓不住我"又补了一次"这种修补** —— 它的诚实说法是"用检查代替消除"，不是 T39 的原意。



你（Lead）的要求是**判据必须能证明一致性，否则下次再漂移同样重演**。分四层，**每层都必须能红**。

## C1 —— 结构判据：手写表已经不存在

```
断言：compiler/codegen_c.miko 里不存在第二个 "const char* <name>(...);" 的声明字面量
断言：compiler_public_prototypes 这个函数名不再出现
```
**这一条单独很弱**（把表改名就能绕过），它只是排除"改了名还在手写"。

## C2 —— 恒等判据：派生集合 == 树里的集合

**在生成端做，不靠外部脚本**：`collect_function_prototypes` 产出的条目数，必须等于树里 `Function` 节点数（`Pub` 与否都算）。
不相等 ⇒ 打印两个数与第一个不匹配的函数名 ⇒ 生成失败。

**为什么在生成端**：外部脚本只能检查"我这次跑的那个源"，而失败会出现在**任何**用户的程序上。

## C3 —— 变形判据（核心）：改签名，C 必须自动跟上

**这是唯一真正证明"没有第二份契约"的判据。**

```
在探针副本里把某个 pub fn 的签名加一个参数（并同步改调用点）
→ 重新生成 C
→ 断言 clang -fsyntax-only 通过
```

- **派生实现**：自动通过（原型跟着签名变）。
- **手写表**：必然失败（今天 `append_token` 就是这个状态，19 条 error）。
- **一个明确的负对照**：只改**调用点**、不改签名 ⇒ **必须失败**。否则 C3 可能因为"根本没做类型检查"而通过。

**C3 今天必须红，修好后必须绿。** 这是 T39 的验收核心。

## C4 —— 潜伏项判据：那 4 个永不见红的错误

`generate_ir` / `line_pos` / `is_builtin_name` / `dwarf_finish` 不进 C 车道，**任何测试变绿都不能证明它们被修好**。

```
断言：生成的 C（对每个含这些 pub fn 的模块）里，声明形参与 AST 里的 Param 行数相等
```

这条不依赖"有没有人调用"，**所以它能覆盖潜伏项**。用 `codegen_ll.miko` / `main_ll.miko` 作为源直接生成 C 并比对（不需要链接，只要 `-fsyntax-only`）。
**今天它必须红 4 处。**

## 4.1 判据之外的第三样（你要的"绑定集合"写法）

按你纪律 82 的修正，T39 的测试判据写成：

> **`<T39 提交>` 树上 `ctest -N -L '^bootstrap-c$'` 报出的那个集合，逐条归因。**

不写"18 条"或"25 条"。

---

# 五、`append_str` 不在 T39 之内 —— 它是一个独立的缺陷

**这是我在写方案时新测出来的，它改变 `parser_c_syntax` 的归因。**

`parser.c` 里 3 条未声明函数中，`parse_block`/`number_text` 是"局部函数缺前向声明"（属 T39，§二），但**`append_str` 不是**：

| 事实 | 出处 |
|---|---|
| `append_str` 在 miko 源码里**没有定义** | `compiler/*.miko` 里 `fn append_str` 出现 **0** 次 |
| 它是**语言内建** | `include/miko/Builtins.h:104`：`{"append_str", 2, "string,string", … BuiltinLowering::NativeTypedRuntime}` |
| C++ 前端认识它 | `Interpreter.cpp`(2)、`NativeCompiler.cpp`(5)、`Sema.cpp`(3) |
| **C 后端完全不认识它** | `codegen_c.miko` 里 `append_str` 出现 **0** 次 |
| 但它在编译器源码里被大量使用 | `parser.miko` 38 次、`symbols.miko` 4 次、`token.miko` 4 次 |
| 生成的 C 里确实是裸调用 | `parser.c:317` `out = append_str(out, " ");` |

**这是"一个语言内建只在一个后端存在"，属多引擎一致性，不是原型派生。**
**建议立项 T40**（C 后端缺 `append_str` 内建），判据：`tests/diff/20_append_str.miko` 在 C 后端上跑通且与手写期望一致。
（该测试文件自己的注释写明"它的可观察结果必须等于 `+`"，所以映射到 `miko_str_concat` 在语义上成立，代价是失去线性——**这正是应该记进 T40 的权衡，不是 T39 的**。）

**对 T39 判据的影响**：`parser_c_syntax` 在 T39 之后**仍可能红**，原因会是 `append_str`。**归因必须写成"T39 修好了 A 与 B，剩下 C 属 T40"，不能写成"T39 没做完"。**

---

# 六、不能这么做

| 不能做 | 为什么 |
|---|---|
| **把 3 条漏写的补上、2 条漂移的改对** | 那是"再手写一遍"。下一次签名漂移同样重演，而且**没有判据会红**（§四 C3 正是为此存在）|
| 用外部脚本解析 `compiler/*.miko` 生成头文件 | 第二个 parser。`append_str` 这种事已经证明"文本层看起来对、语义层不对" |
| 从一个模块清单派生 | `module_list()` 本身是手写的 9 元素字符串（T19b 的同一个病）|
| 只派生 `pub fn` | `parse_block`/`number_text` 的失败证明局部函数也需要（§二）|
| 把原型留在结构体声明之前 | 返回结构体的函数会让原型引用未定义 typedef（§3.4，今天已有一条：`parse_block` 返回 `ParseResult`）|
| 一次性同时改「枚举/结构体前置扫描 + 原型派生 + 删两张表」 | 三件事的失败证据不同（顺序错 vs 集合不等 vs 语法错），**合成一次就看不出是谁修好的** |
| 用 `strip_pos` 手工补丁继续留着作为例外 | 那正是 T39 要消灭的形态（§3.6）|

---

# 七、分步与归因预期

**按"每步都能单独判定"拆，不按块拆。**

| 步 | 内容 | 应绿 | 应仍红 |
|---|---|---|---|
| **S1** | 抽出 `format_function_signature`，定义与原型共用（**仍用手写表**） | 无变化（纯重构） | 全部现状 |
| **S2** | 加 `collect_struct_decls` 前置扫描，头部顺序改为枚举→结构体→原型 | 无变化 | 全部现状 |
| **S3** | **选项 1**：派生本文件全部 `Function`，删头部 7 条 `static` 手写原型 | 无变化或极小 | `lexer`（`append_token`）、`parser`（`append_str`）仍红 |
| **S4** | **选项 2 前半**：C 驱动 resolve import，`generate_c` 处理 `Module` + 非 pub 前缀 | **多模块 C 程序首次可链接**（能力增加，单独验收） | 原型仍手写 |
| **S5** | **选项 2 后半**：派生全部原型，删 `compiler_public_prototypes()` | **`lexer_c_syntax` 绿**（`append_token`/`append_char_token` 自动正确） | `parser_c_syntax` 若仍红 ⇒ **只应是 `append_str`（T40）** |
| **S6** | 加 C3 变形判据 + C4 潜伏项判据 | 判据自身可红可绿 | — |

**S1/S2/S3 是"无行为变化或极小"的，这很重要**：它们让 S5 的绿可以归因到"派生"而不是"顺手改了别的"。

**S3 与 S4 的失败证据不同**（前者看局部函数前向引用，后者看多模块链接），**所以不能合并**。

**S5 之后的诚实预期**：`bootstrap-c` 集合里**至多 1 条仍红**（`parser_c_syntax`），归因 T40。
**若 S5 之后红的不止 1 条、或红的不是 parser，必须回来改方案，不许"再补两条"糊过去。**

---

# 八、我不知道的（必须先测，不许推断）

1. **`Function` 节点的 `Pub` 标记是否总在 `Function` 之前一行**（我只看了一个样本 `token.miko`）。若非固定，派生需要缓冲。
2. **`Param` 行里类型的边界**：`Param line: i64` 取冒号之后即可，但**默认参数 / 可变参数是否存在**？未测。
3. **`collect_function_returns` 与派生能否合并成一次遍历**：我倾向不合并（少动已工作的代码），但没有测量合并的收益。
4. **同名函数**：T31 说 `check_static_rules` 没有模块作用域。**派生会把同名不同模块的函数都输出成 `static` 定义 ⇒ 重复定义错误**。这是 T39 会**提前暴露**的一个既有缺陷。**必须实测有同名函数时今天与派生后的表现。**
5. **C3 变形判据的探针怎么做最省**：改签名要同步改调用点，探针成本未估。

**这五条都不写进判据，只写进"下一步先测什么"。**

---

# 九、一句话总结

**T39 的目标不是让两条测试变绿，是让"函数声明"这件事只存在一份。**

但**根因比立项时判断的更深**：手写表不是懒惰的产物，而是因为 **C 后端从不 resolve import，所以它没有任何外部签名的来源**。实测证据：`sema.c` 里有 `type_i32` 的声明、没有它的函数体，而 `sema_c_syntax` 因为是 `-fsyntax-only` 不链接所以是绿的。

**所以 T39 = 先让后端看见模块闭包，再派生。** 派生机制本身不难（树里节点齐全、`collect_function_returns` 已是先例、`map_type` 已在），难的是**外部签名从哪来**。

判据的核心是 C3：**改一个签名，如果 C 不自动跟上，就说明还有第二份契约。**
4 个潜伏项（`generate_ir`/`line_pos`/`is_builtin_name`/`dwarf_finish`）靠 C4 而不是靠测试变绿来证明 —— **它们今天不影响任何测试，修好后也不会让任何测试变绿。**
`append_str` 属 T40，不是原型问题；**选项 2 完成它也不会绿。**
