# miko 前端诊断契约

状态：F0 基础契约。词法诊断接入和渲染格式在后续阶段实现。

## 结构

`Diagnostic` 保存诊断级别、稳定 `DiagnosticCode`、主 `SourceSpan`、人类可读消息和附加 notes。`DiagnosticBag` 按产生顺序保存诊断，提供清空、追加、错误计数和只读访问。

当前 `DiagnosticCode` 只冻结候选名称，不改变 CLI 输出，也不接入自举前端、static15 或 type-matrix。候选词法 code 如下。

| code | 用途 |
| --- | --- |
| `E_LEX_INVALID_CHARACTER` | 源码包含词法器无法识别的字符 |
| `E_LEX_UNTERMINATED_STRING` | 字符串字面量未闭合 |
| `E_LEX_UNTERMINATED_CHAR` | 字符字面量未闭合或缺少有效字符 |
| `E_LEX_UNTERMINATED_COMMENT` | 多行注释未闭合 |
| `E_LEX_INVALID_ESCAPE` | 字符串或字符转义序列无效 |
| `E_LEX_INVALID_NUMBER` | radix、数字分隔符或 exponent 形式无效 |

错误码命名遵循现有 `docs/ERROR_MODEL.md` 的 `E_*` 约定。语义错误码待与 `docs/TYPE_RULES.md`、static15、type-matrix 和未来 syntax-reject 门禁共同评审后冻结。

## SourceLocation 与 SourceSpan

现有 `SourceLocation` 字段保持不变。

- `file` 保存调用方传入的文件名。
- `line` 从 1 开始。
- `column` 从 1 开始。
- `offset` 从 0 开始，表示源码字节偏移。
- LF 使 `line` 加一并将 `column` 重置为 1。CRLF 延续现有逐字节推进与 LF 换行行为。
- embedded NUL 继续作为源码字节参与现有扫描约定。

`SourceSpan` 是附加表示，包含 `start` 和 `end` 两个 `SourceLocation`。它不替换既有 `SourceLocation`，也不改变任何现有 token 或 AST 接口。区间采用半开语义 `[start.offset, end.offset)`。空区间允许用于指向插入点，起止位置相同。

## 兼容边界

- F0 不修改 `main.cpp`，因此现有 `errors()` 字符串接口、`file:line:column` 解析、stderr 人读格式和 stdout 程序输出保持原样。
- F0 不修改 Lexer、Token、Parser、Sema、Interpreter、NativeCompiler、自举源码、CMake 或门禁脚本。
- `DiagnosticCode` 和 `DiagnosticBag` 只作为可复用的结构化基础。现阶段没有调用方依赖其渲染格式。
- 后续 Lexer 接入时应继续保留旧错误访问边界，并以适配层保持现有 CLI/debug-tokens 行为。

## 当前输出基线

使用现有 `build-vs/Release/miko.exe` 采集。

- `examples/hello.miko --debug-tokens` 返回码 0，输出 24 行，首行格式为 `file:line:column  TokenKind`，例如 `...hello.miko:1:1  KwFn             \`fn\``。
- `examples/hello.miko --run` 返回码 0，stdout 为 `30` 加换行，stderr 为空。
- 对 `fn main() { let x = @; }` 使用 `--debug-tokens` 返回码 1，stdout 输出至 `Invalid` token，stderr 为空。该行为属于 F0 前的旧行为，F0 不改变它。

F0 只提交本契约基础。错误码渲染格式、Lexer 诊断接入和门禁断言属于 F1 或后续阶段决策。
