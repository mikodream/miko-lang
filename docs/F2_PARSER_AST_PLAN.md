# F2 Parser 与 AST 位置、恢复和诊断方案

状态：待 Lead 审核。本文只提交方案，不修改 Parser、AST 或自举前端。

## 目标

为 C++ Parser 建立可重复的 AST span 和多错误恢复路径，保持现有语法、AST dump、解释器结果、LLVM 输入和 public API 兼容。F1 的六类词法诊断继续由 Lexer 产生，Parser 只消费 token 并避免对同一词法错误制造级联噪声。

F2 不修改 `compiler/parser.miko`。自举 parser 的同步策略另行记录，待架构席位批准后再设计两端对齐。

## 当前边界

当前 `AstNode` 只有 `SourceLocation location()` 和 `setLocation()`，Parser 的 `makeLocatedNode` 只写入起点。Token 在 F1 中增加了半开 `SourceSpan`，旧 `TokenKind`、`lexAll()`、`location` 和 debug dump 保持兼容。

当前 Parser 的主要风险如下。

- `current()`、`peek()` 假定 token 数组至少包含 EOF。
- `consume()` 失败后返回静态空 Token，调用方仍会读取 `lexeme` 或 `location`。
- `parsePrimary()` 在错误后推进 token，再用新的 `current()` 设置占位节点位置，容易把错误位置移到下一个 token。
- `synchronize()` 只有单一恢复策略，顶层和块内错误可能互相吞掉。
- 现有节点 location 只有起点，复合表达式、声明和块无法保留结束位置。

## 文件范围

实施阶段预计修改：

- `include/miko/parser/Parser.h`
- `src/parser/Parser.cpp`
- `include/miko/ast/Ast.h`
- `src/ast/Ast.cpp`
- 新增 parser/AST 回归材料，例如 `tests/frontend/parser/*` 或 `tests/diagnostics/parser/*`
- 必要时新增独立测试脚本，不修改既有 `tests/diff` golden

实施阶段不修改：

- `compiler/*.miko`，尤其是 `compiler/parser.miko`
- `src/sema`、`src/runtime`、`src/codegen`、`src/main.cpp`
- `CMakeLists.txt`、CI/release 和现有门禁配置，除非 Lead 单独批准测试注册

## AST span 设计

### 兼容表示

在 `AstNode` 中增加 additive 的 `SourceSpan span_`、`span()` 和 `setSpan()`。保留既有构造函数、`location()`、`setLocation()` 和所有节点构造函数。`setLocation()` 同步更新 span 起点，旧调用者继续只读取起点。`dump()` 不输出 span，因此现有 AST dump 字节保持不变。

如果需要避免构造函数 ABI 扩大，先使用 Parser 内部的 `setSpan()`，再由 AstNode 保存默认空 span。新 API 只追加声明，不移除或重命名旧 API。

### span 规则

- 所有位置使用 F1 的 0-based byte offset、1-based line/column。
- 所有区间采用半开 `[start, end)`。
- token 节点的 span 直接取对应 token span。
- 一元表达式从操作符开始到 operand 结束。
- 二元表达式从左操作数开始到右操作数结束。
- 调用、索引、字段访问和结构体字面量从 receiver/callee 开始到右括号、右中括号或右大括号结束。
- 括号表达式保留内部表达式 AST 类型，span 扩展为左括号到右括号，dump 不变。
- 数组字面量从左中括号到右中括号。
- 语句从首关键字或首表达式开始到分号结束。无分号错误时结束点使用最后消费 token 的 end。
- BlockStmt 从左大括号到右大括号。缺失右大括号时结束点使用 EOF 插入点。
- FunctionDecl、StructDecl、EnumDecl、ImportDecl 从声明首 token 到主体或分号结束。
- Program 从首个非 EOF token 到 EOF 插入点。空程序使用 EOF 插入点的空 span。
- synthetic `else if` BlockStmt 使用嵌套 IfStmt 的 span，保持现有二叉 AST 形状。
- 错误占位节点使用触发错误 token 的空或单 token span，禁止使用下一个无关 token 的位置。

Parser 内部使用 `spanStart(token)`、`spanEnd(node/token)` 和 `setNodeSpan(node, start, end)` 小工具集中处理边界，避免每个 parse 函数自行复制 offset 计算。

## consume 安全策略

保留 `consume(kind, message)` 的私有职责，改为以下语义。

1. 成功时消费并返回真实 token。
2. 失败时在当前 token 的位置记录一个 parse 诊断，返回 Parser 成员 `errorToken_` 的引用。该 token 的 kind 为 `Invalid`，lexeme 为空，location 复制当前 token 的 location，span 为当前 token 的空或单 token span。
3. `errorToken_` 每次失败前刷新，禁止静态默认 token 使用空文件名和零位置。
4. 失败路径的调用方只能读取安全字段。需要语义区分时通过 `isErrorToken()` 或返回状态处理，不把 `<error>` 当作用户名称登记到正常 AST 绑定中。
5. 如果当前 token 已是 EOF，失败不再推进。非 EOF 的恢复路径必须消费至少一个 token，保证循环单调前进。

`parsePrimary()` 在非法表达式处创建非空 `VariableExpr("<error>")` 占位节点，位置使用原始错误 token，随后交给语句级同步。这样 `BinaryExpr`、`ExprStmt` 和后续 dump 不会解引用空指针。

## 分层同步点

### 声明级

入口为 `parseProgram()` 的顶层循环。顶层声明起点集合为 `KwImport`、`KwStruct`、`KwEnum`、`KwFn`、`KwPub`。发生声明错误后：

- 先消费当前 token，除非当前已经是声明起点或 EOF。
- 扫描到 `Semicolon` 后消费它并返回。
- 遇到声明起点时保留该 token，立即返回顶层循环。
- 遇到 EOF 停止。
- `KwPub` 作为声明起点保留，下一 token 再由 struct/enum/function 分派验证。

这能让同一文件中前一个坏声明之后的函数、结构体和枚举继续被解析。

### 块级

入口为 `parseBlock()`。块同步边界为 `RightBrace`、EOF 和当前块中可识别的语句起点集合 `KwLet`、`KwConst`、`KwIf`、`KwWhile`、`KwFor`、`KwBreak`、`KwContinue`、`KwReturn`。当语句恢复发现下一个语句起点时保留它，遇到 `RightBrace` 保留给块收尾，遇到 `Semicolon` 消费后返回。

缺失 `RightBrace` 时在 EOF 插入点报告一次 `E_PARSE_EXPECTED_TOKEN`，返回已有语句集合构造 BlockStmt，禁止再次尝试消费 EOF。

### 语句级

每个 statement parser 在预期分号、右括号、右中括号或右大括号失败时，先记录主诊断，再按上下文恢复。

- 普通语句优先同步到 `Semicolon`、`RightBrace` 或语句起点。
- 参数和调用参数优先同步到 `Comma`、`RightParen`、`Semicolon` 或 `RightBrace`。
- 数组元素优先同步到 `Comma`、`RightBracket`、`Semicolon` 或 `RightBrace`。
- struct literal 字段优先同步到 `Comma`、`RightBrace`、`Semicolon`。
- for 子句只在当前 `Semicolon`、`RightParen` 和 `LeftBrace` 边界内恢复，避免吞掉循环体。
- 单个恢复调用必须改变 token index，或明确位于 EOF，防止死循环。

同步函数分为 `synchronizeDeclaration()`、`synchronizeBlock()`、`synchronizeStatement(Context)`。不再使用一个无上下文 `synchronize()` 处理所有层级。

## 多错误收集

`parseProgram()` 在 EOF 前持续分派声明。块和语句解析返回非空占位节点或带错误的可恢复节点，父级继续处理后续同步点。诊断按 token offset 递增输出，重复触发同一 token、同一 code 的情况在 Parser 内去重，避免一个缺失分隔符产生级联洪泛。

首轮建议设置单输入诊断上限，例如 100 条。达到上限后追加一次 `E_PARSE_TOO_MANY_ERRORS` 并跳到 EOF，避免恶意输入造成无界输出。该上限只影响错误输入，合法程序路径不增加分支输出。

## F1 词法诊断衔接

F1 六类 code 保持原义：

- `E_LEX_INVALID_CHARACTER`
- `E_LEX_UNTERMINATED_STRING`
- `E_LEX_UNTERMINATED_CHAR`
- `E_LEX_UNTERMINATED_COMMENT`
- `E_LEX_INVALID_ESCAPE`
- `E_LEX_INVALID_NUMBER`

Parser 收到 `TokenKind::Invalid` 时，不重新推断具体词法 code，也不生成替代的词法错误。它消费该 token 并进入最近的语句或声明同步点，避免同一源位置重复报告。Parser 诊断在 Lexer 已产生 Invalid token 的位置只作为恢复标记，不作为对外主诊断。F2 后续接入统一 DiagnosticBag 时，由 Driver 合并 Lexer 与 Parser 诊断并按 offset 排序。

建议 parse code 命名如下，具体稳定格式待与 miko-quality 对齐后冻结：

- `E_PARSE_UNEXPECTED_TOKEN`，当前 token 不适用于当前产生式
- `E_PARSE_EXPECTED_TOKEN`，缺少指定 token
- `E_PARSE_EXPECTED_DECLARATION`，顶层缺少声明
- `E_PARSE_EXPECTED_EXPRESSION`，表达式位置无有效 primary
- `E_PARSE_INVALID_CALL_TARGET`，调用目标不是命名函数
- `E_PARSE_TOO_MANY_ERRORS`，达到单输入诊断上限

这些 code 只属于方案建议，本轮不改变 static15、type-matrix 或 CLI 渲染。

## 自举 parser 差异

`compiler/parser.miko:83-89` 的 `expect_kind` 在 kind 不匹配时打印 parse error 后无条件返回当前 cursor。它没有 C++ Parser 的 token 引用安全占位、层级同步、错误去重、诊断 bag 或多错误边界契约。当前 F2 只改 C++ Parser/AST，保留该差异并记录为自举对齐任务。

自举侧后续若要同步，必须先记录 stage0/stage1/stage2 两代基线，要求合法输入 AST/生成结果固定点稳定，拒绝输入不生成 `.ll`，并经架构席位批准。F2 不修改 `compiler/parser.miko`、自举 token dump 或固定点门禁。

## 测试与验收

### 合法回归

- 现有 `tests/diff` 全部保持结果和 stdout 字节一致。
- `examples/*.miko --debug-ast` 输出逐字节一致。
- 解释器运行结果、LLVM emit-ir 与 self-hosting 固定点保持现状。
- 新增 span-only 检查通过，span 不进入 dump 文本。

### 坏语法

新增独立 lexer/parser 测试材料，不更新既有 golden，覆盖：

- 顶层连续坏声明后仍能诊断后续函数。
- 块内缺分号后仍能诊断后续 let/return。
- 缺失 `)`, `]`, `}`, `;`, `:` 的插入点位置。
- 非法表达式、非法调用目标和空参数项。
- else-if、for 三子句和 struct literal 的局部恢复。
- 单输入至少两个互不相关语法错误，输出稳定且无崩溃、越界、死循环。
- EOF 处缺 token、Lexer Invalid token 与 Parser 恢复组合。

### 验收标准

1. 每个新建 AST 节点拥有正确半开 span，起止 offset 与 token 边界一致，旧 AST dump 无任何变化。
2. `consume` 失败不返回空引用，不读取未初始化位置。所有错误输入都能在有限步数内到达 EOF。
3. 声明级、块级、语句级同步边界按本文执行，单输入可收集多个语法诊断，诊断顺序稳定。
4. F1 六类词法 code 继续由 Lexer 负责，Parser 不重复生成词法主诊断。
5. 合法程序 AST dump、解释器 stdout、LLVM 输出和现有门禁结果保持不变。
6. 自举 parser 与本方案差异已记录，F2 实现不改自举侧。
