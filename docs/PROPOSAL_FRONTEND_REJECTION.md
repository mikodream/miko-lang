# 架构改进方案（Team Lead 审核材料）

**提案人**：Miko 编译器前端负责人
**日期**：2026-11-29
**基线**：`publish` @ `d9330f6`（perf: filter gc stack roots before marking）
**方案编号**：P0-β 前端拒绝权
**性质**：只做方案，不含实现代码

---

## 0. 一句话结论

自举编译器（也就是出厂的那个 `miko`）**不具备拒绝语法错误的能力**：词法、语法层没有诊断通道，解析失败只往 stdout 打一行无位置、无文件名的 `parse error`，然后继续生成 IR 并返回 `success` / 退出码 0。实测 7 个畸形程序里 6 个被接受，其中一个是静默误编译（`print(a)` 整句从程序里消失）。

本方案给前端补上"拒绝权"：诊断成为一等数据（带 `file:line:col` 与真实列号）、解析失败即拒绝、失败不产工件、诊断只走 stderr、门禁首次拥有语法负例。

**边界一句话**：不新增语言特性，不改任何合法程序的解析结果与 IR 字节，不动 runtime、不动类型系统规则、不动阶段协议。

---

## 1. 选题理由（为什么是"拒绝权"，而不是 AST/sema/词法其他项）

在词法、语法、AST、语义分析、错误诊断五项里各有一个候选，按下列判据排序。判据不是"哪个更完整"，而是**哪一项现在正在产生错误结果、且能独立验收**。

| 候选 | 现状 | 判据：是否正在产出错误结果 | 结论 |
|---|---|---|---|
| **拒绝权（本方案）** | 畸形程序被接受（实测），诊断无位置（实测） | **是**：编译成功、答案错误，与 `ROADMAP.md` 第 1 项同类 | **选它** |
| 结构化 AST（`ROADMAP.md` #8 本体） | 缩进文本树，后端重新词法/语法 | 否（合法程序结果正确） | 依赖本方案：迁移正确性需要"拒绝集"这一侧测点，现在为零 |
| `sema.miko` 追平 | 230 行，只产出报告文本 | 否（负例口径已在 9.13/9.14 补齐） | `ROADMAP` #9 已收口 |
| 词法性能/健壮性 | 已从 47 s 降到 17 ms | 否 | 8 节已完成 |
| 诊断措辞统一 | 15 条静态规则已带位置与插入符 | 部分 | `ROADMAP` 9.14.1 已定：允许 5 条措辞不同 |

三条支撑判断：

1. **它正在产出错的东西，不是"不够好"。** 缺一个分号，程序照编、照跑、退出码 0，只是少执行了一句。这与 `ROADMAP.md` 第 1 项（静默误编译，P0，已完成）是同一类缺陷，价值已被项目自己认定过。
2. **它阻塞 #8。** 把缩进文本树换成真 AST，靠什么证明迁移没坏？两侧测量：接受集（现有 45 例 difftest）与**拒绝集**。拒绝集现在是 0 例语法负例，且前端根本没有"拒绝"这个动作可供测量。`ROADMAP.md:103` 说"不要在 #8 之前加新特性"，本方案不是特性，是给 #8 铺测量面。
3. **成本最低、兼容性证据最硬。** 实测 93 个仓内 `.miko` 文件（compiler/、stdlib/、examples/、tests/diff/）当前**零 parse error**，说明把解析失败改成致命不会误拒任何现存程序。这是本方案敢动前端的全部依据。

与同期材料的边界见 §9：P0-α（阶段契约）与本方案正交但在 `compile_file` 与 `.ast` 格式上交叠、且**不动点判据互相冲突**；`TEST_STRATEGY_PLAN.md`（测试体系）与本方案在负例集上高度互补，已踩过的"环境失败伪装成结论"陷阱必须共同规避；工作区里已有一份**未接线的 C++ 诊断模块**（`src/diagnostic/`），本方案复用它、不新建。

---

## 2. 现状证据（全部本次实测，不采信仓库文档）

被测对象：`dist/miko.exe`（自举编译器，0.62 MB，2026-11-29 10:49，即 gate 会重建、release 会发布的那个产物）；对照组 `build-vs-llvm/Release/miko.exe`（C++ 前端）。命令形式 `miko --emit-ir <src> <prefix>`，stdout 与 stderr 分开捕获。

### E1. 七个畸形程序的裁决结果

| # | 输入（关键片段） | 自举端 stdout | 自举端退出码 | C++ 端 |
|---|---|---|---|---|
| 1 | `let a: i64 = 1` 缺 `;` | `success` | **0** | `error: expected ';' after let statement, got Identifier` @3:5，退出 1 |
| 2 | 顶层杂散 `= 5;` | 3 行 `parse error: unexpected top-level token ...` + `success` | **0** | `error: expected declaration` @5:1，退出 1 |
| 3 | 函数体未闭合 `}` | `parse error: expected RightBrace, got EndOfFile` + `success` | **0** | `error: expected '}' after block, got EndOfFile` @4:1，退出 1 |
| 4 | 字符串未终止 `print("abc);` | 2 行 `parse error: ...` + `success` | **0** | `error: invalid token at ...:2:11`，退出 1 |
| 5 | 调用缺 `)` `print(1;` | 2 行 `parse error: ...` + `success` | **0** | `error: expected ')' after arguments, got Semicolon` @2:12，退出 1 |
| 6 | `let a: = 1;`（类型缺失） | **无任何输出**，`success` | **0** | `error: expected type name, got Equal` @2:12，退出 1 |
| 7 | `let a: i64 = 1 $ 2;`（非法字节） | `failed` | 1 | `error: invalid token at ...:2:20`，退出 1 |

第 7 例的"失败"是偶然：不是词法报错，而是下游类型检查碰巧命中（消息甚至说 `with 'bool'`，见 E5）。

### E2. 案例 1 是静默误编译，不是"少报一个错"

`nosemi.miko` 的 `.ast`：

```
Program
  Function main @1
    Let a @2
      Type i64
      Expr 1 print ( a ) @2
```

缺分号后，`print(a);` 被吞进 `let` 的初始化表达式文本。生成的 IR 主函数体：

```
%t0 = alloca i64
call void @miko_set_args(...)
store i64 1, ptr %t0
ret i32 0
```

`print` 调用消失。程序退出 0。**编译器没有任何一句话说它丢了语句。**

### E3. 病例 6 的 `.ast`：空类型被当成 i64

```
Let a @2
  Type 
  Expr 1 @2
```

`Type ` 后为空，代码生成退化为 `store i64 1`，退出 0。

### E4. 根因：解析器没有"失败"这个状态

`compiler/parser.miko:83-89`：

```
fn expect_kind(stream: string, index: i64, kind: string): Cursor {
    let cursor: Cursor = read_cursor(stream, index);
    if cursor.kind != kind {
        print("parse error: expected " + kind + ", got " + cursor.kind);
    }
    return cursor;
}
```

打印后**无条件返回 cursor**，调用方继续。计数：

- `expect_kind` 调用点 **33 处**（全仓 `compiler/parser.miko`）；
- `compiler/parser.miko` 中诊断/错误累积相关标识符 **0 处**（无 `errors`、无 `diag_*`、无计数器）；
- `compiler/parser.miko:644-646` 顶层还有一处：未知顶层 token → 打印 → 跳过一个 token 继续；
- `compiler/lexer.miko` 全文 `print(`/`eprint(` **0 处**——词法层完全没有诊断路径。

### E5. 非法字节在词法层就被丢掉

`compiler/token.miko:76-80` 把不认识的字节渲染成固定串 `<char>`：

```
pub fn append_char_token(stream: string, kind: string, value: char, line: i64): string {
    return append_token(stream, kind, "<char>", line);
}
```

于是 `1 $ 2` 的 AST 是 `Expr 1 <char> 2`，坏字节本身的身份不可恢复。未终止字符串/字符（`lexer.miko:206-220`、`:222-236`）则安静地吃到 EOF，产出一个合法 `StringLiteral`——词法层不知道"这个字符串没有收尾"。

### E6. 驱动程序没有可查的解析状态

`compiler/main_ll.miko:2504-2537`：

```
let source = read_file(source_path);
let stream = lexer.lex(source);
let tree   = parser.parse_program(stream);      // 2511 之前无任何状态可查
write_file(output_prefix + ".ast", tree);        // 2511 无论成败都写
let checked = sema.check_program(tree);
write_file(output_prefix + ".sema", checked);    // 2513 同样无条件写
let error = check_static_rules(tree);            // 2514 唯一会拦住编译的检查
if error != "" { report_error(...); print("failed"); return 1; }
let ir = codegen_ll.generate_ir(...);            // 2521 到这一步一定执行
write_file(output_prefix + ".ll", ir);           // 2522 失败也会留下 .ll
```

`parse_program` 的签名是 `string -> string`，返回值里没有"是否失败"。**E1 的 6 个 `success` 都经由此路径。**

HEAD 源码复核：把 `compiler/main_ll.miko` 交给解释器直接执行（`miko --run compiler/main_ll.miko -- <src> <prefix>`，不经过链接），案例 1 仍然无诊断、案例 2 仍然三行 `parse error` 后继续进入代码生成。**不是陈旧二进制，缺陷在源码里。**

### E7. 诊断走 stdout，破坏 CLI 单词契约

`ROADMAP.md:646-668`（9.11）把编译输出定为一个词：成功 `success`，失败 `failed`，诊断走 stderr。实测自举端把 `parse error:` 打在 **stdout**（E1 第 2、3、4、5 例），与 `success` 混在同一流里。`docs/ERROR_MODEL.md:105-112` 已写明"stdout 保持程序输出，诊断写入 stderr"——契约存在，实现没有。

### E8. 列号是"猜"出来的，实测会指错

`compiler/main_ll.miko:1165-1236` 的 `report_error` 拿不到列号（token 只带行号，见 `token.miko:67-74` 的 `Kind|LEN|line|text`），于是**在源码行里搜索消息中被引号包住的第一个名字**，用它的首个出现位置当插入符列。

实测（`print("missing is " + missing);`）：

```
自举端： --> out\fe-probe\caret.miko:2:12            C++ 端： --> ...:2:27
  2 |     print("missing is " + missing);              2 |     print("missing is " + missing);
  |            ^                                       |                           ^
```

插入符落在**字符串字面量内部**。同一行出现两次同类名字时必然指错。

### E9. 一次只报一条

`compiler/main_ll.miko:2323` 的 `check_static_rules` 返回单个 `string`（首个错误），`compile_file:2514` 只接一条。实测三个未定义变量（`a1`/`a2`/`a3`）：自举端报 **1 条**，C++ 端报 **3 条**。

### E10. 门禁完全没有语法负例

- `tests/diff/` 有 14 个 `.reject` 文件，全部是**语义**规则（`15_const_violation`、`21_undefined_variable`、`23_arity_mismatch` … `33_call_non_function`）；
- `tools/static15.ps1` 的 15 个用例全部是**语义**错误；
- `tools/difftest.ps1:231` 判定拒绝只看 `.reject` 文件或 `*_error` 命名，两者都不覆盖语法；
- `tools/static15.ps1:56-70` 只 grep stderr 的文本形状，**从不检查 `$proc.ExitCode`**——即使某天一条诊断是"打完继续成功"，它也不会红。

**这就是 E1 那 6 个洞一直没被发现的直接原因**：门禁从来不问"语法错能不能被拒"。

### E11. 兼容性实测量：仓内 93 个文件零命中

用 `dist/miko.exe --emit-ir` 扫 `compiler/*.miko`、`stdlib/**/*.miko`、`examples/*.miko`、`tests/diff/*.miko`，共 **93 个文件，出现 `parse error` 的文件 0 个**。

即：把解析失败列为致命错误，**今天的仓库里没有任何合法程序会被误拒**。

### E12. 顺带确认的两处邻近缺陷（不在本方案范围，仅登记）

- **字符串形式 import 不解析**：`import "core/math.miko" as math;` → stderr `miko: cannot find module '"core/math.miko"'`（引号被当成路径的一部分），随后 `success` / 退出 0。点号形式 `import core.math as math;` 正常。属于 import 解析，非词法/语法。
- **C++ 端词法诊断质量差**：`error: invalid token at <file>:2:11  Invalid  `"abc);\n}\n`` —— 无插入符、把整个 token 文本倾倒出来。语法路径质量好，词法路径同样弱。

### E13. 同期在飞：C++ 端诊断模块已存在但未接线（须复用，不得另起）

工作区里有一份**未提交**的 `include/miko/diagnostic/Diagnostic.h`（55 行）+ `src/diagnostic/Diagnostic.cpp`（69 行），今日 18:21 落盘。它提供的形状恰好是本方案 S1 想要的：

- `DiagnosticSeverity { Note, Warning, Error }`；
- `DiagnosticCode` 目前**只有词法类**：`LexInvalidCharacter`、`LexUnterminatedString`、`LexUnterminatedChar`、`LexUnterminatedComment`、`LexInvalidEscape`、`LexInvalidNumber`，渲染名 `E_LEX_*`；
- `SourceSpan { start, end }`（真区间，不是单点）；
- `DiagnosticBag`：`add` / `error` / `empty` / `errorCount` / `diagnostics`。

但实测它**尚未生效**：`CMakeLists.txt:35-36` 的 `MIKO_SOURCES` 不含 `src/diagnostic/Diagnostic.cpp`，`src/lexer/Lexer.cpp`、`src/parser/Parser.cpp`、`src/main.cpp` 均无引用。

对本方案的两条硬约束：
1. C++ 侧**复用并扩展**这个模块（补 `E_PARSE_*` 码），不新建第二套诊断类型。
2. 自举侧的诊断记录必须**镜像同一码名与同一语义**（start/end 区间），否则 §7 T10 的"两端首行逐字相同"无法成立。

### E14. C++ 端也在从字符串里回读位置

`src/main.cpp:98` 的 `ParsedDiagnostic` 与 `:222-260` 的 `parseDiagnostic`，做的是把 `"file:line:col: message"` 这个**已渲染的字符串**重新切出文件、行、列——即位置在 C++ 端同样是字符串里的字节，而不是结构化数据。`:262-305` 的 `printDiagnostic` 再从切出来的结果拼 caret。

所以"位置靠文本回读"是**两端的共性问题**（自举侧见 E8），不是自举侧独有。本方案 S1 的"位置进 token"在两端同时成立，E13 的 `SourceSpan` 正是这条的落点。

---

## 3. 缺陷分解与可验收边界

七个缺陷，每条都有独立测试点（§7）与独立判定：

| ID | 缺陷 | 证据 | 修法要点（不含代码） | 致命与否 |
|---|---|---|---|---|
| D1 | 解析错误不阻断 | E1、E3、E4、E6 | 解析器持诊断通道并返回状态；驱动在写 IR 前裁决 | 致命 |
| D2 | 缺少分隔符被吞成一条表达式 | E2 | 表达式收集器加"两个操作数相邻"判定 | 致命 |
| D3 | 诊断无 file/line/col，写 stdout | E1、E7 | 统一渲染器 → stderr；带码、带位置 | —（呈现层） |
| D4 | 词法层零诊断，坏字节身份丢失 | E5 | 词法诊断 + 保留原始字节 | 致命（仅"无法产出 token"类） |
| D5 | 列号靠搜索猜测 | E8 | 真列号进 token 与 AST 节点 | —（呈现层） |
| D6 | 一次只报一条 | E9 | 诊断列表 + 上限 | —（呈现层） |
| D7 | 门禁无语法负例，且不查退出码 | E10 | 新负例集 + 新脚本 + 断言退出码 | —（门禁） |

**不对称原则（沿用仓库既有做法，`main_ll.miko:1246-1249`）**：宁可漏拒，不可误拒。凡"无法确定是否错误"的构造一律放行；只有能精确说出"这里缺什么/这里多了什么"的才拒绝。

---

## 4. 文件范围

### 4.1 必改（自举前端 = 出厂编译器）

| 文件 | 行数 | 位置 | 动作 |
|---|---|---|---|
| `compiler/token.miko` | 80 | `:67-74` `append_token`；`:76-80` `append_char_token` | 线格式加列号字段；非法字节保留原始字节值；诊断记录线格式**镜像 E13 的 `DiagnosticCode` 码名与 `start/end` 区间语义** |
| `compiler/lexer.miko` | 389 | `:124-388` `lex` 主循环；`:206-236` 字符串/字符扫描；`:155-204` 数字扫描 | 维护列号；对未终止串/字符、`0x`/`0b`/`0o` 空体、非法字节记诊断并携带字节 |
| `compiler/parser.miko` | 648 | `:83-89` `expect_kind`（33 调用点）；`:644-646` 顶层；`:207-234` `collect_expr`；`:268-314` `dump_expr_at` | 诊断通道 + 返回状态；表达式操作数相邻判定；恢复点与上限；不再 `print` |
| `compiler/ast.miko` | 75 | `:34-56` `line_pos`；`:58-75` `strip_pos` | 位置后缀由 `@line` 升级为 `@line:col`（或 `@line:col:len`）；`strip_pos` 必须保证后端看到的节点字节不变 |
| `compiler/main_ll.miko` | 2624 | `:2504-2537` `compile_file`；`:1165-1236` `report_error`；`:2323` `check_static_rules`；`:2476-2500` `imp_gather` | 写 IR 前裁决；诊断渲染器改为接受具名位置与列表；失败不写 `.ll`/`.sema`；模块诊断带模块路径 |
| `docs/DIAGNOSTICS.md` | 新建 | — | 诊断码表与措辞表（`docs/ERROR_MODEL.md:92-112` 的编译期落地细则） |

### 4.2 并列修改（C++ 前端，复用已有模块而非新建）

| 文件 | 位置 | 动作 |
|---|---|---|
| `include/miko/diagnostic/Diagnostic.h` | `:16-23` `DiagnosticCode` | **扩展**已有枚举，补 `E_PARSE_*` 码（不是新建类型） |
| `src/diagnostic/Diagnostic.cpp` | `:7-24` `diagnosticCodeName` | 同步补码名 |
| `src/lexer/Lexer.cpp` | `:336-337` `lexInvalid`；`:289-334` | 改用 `DiagnosticBag`；`Invalid` 不再靠 `<char>` 式倾倒，改为码 + span |
| `src/main.cpp` | `:98`、`:222-260` `parseDiagnostic`、`:262-305` `printDiagnostic`、`:319-356` | 位置改走结构化 `SourceSpan`，不再从渲染串回读（E14） |
| `CMakeLists.txt` | `:35-36` `MIKO_SOURCES` | 把 `src/diagnostic/Diagnostic.cpp` 纳入构建（当前缺失，E13） |

C++ 端的**语法**路径已达标（E1 对照组），不做重建。

**协调前提**：E13 那个模块是同期他人未提交的工作。本方案 S1 动 C++ 侧前，须先确认它已落盘为基线；若对方仍在改，本方案的 C++ 部分应让行，只做自举侧 + 自举侧镜像码名（§9 第 4 条）。

### 4.3 门禁与测试

| 路径 | 用途 |
|---|---|
| `tests/syntax/*.miko`（新目录，≥20 例） | 语法/词法负例集 |
| `tools/syntax-reject.ps1`（新） | 断言：退出码 = 1、stderr 有 `error:`、`--> file:line:col`、插入符、stdout 无诊断、无 `.ll` 产物 |
| `.github/workflows/gate.yml` | `:154-180` 之间插入 syntax-reject step |
| `.github/workflows/release.yml` | 同步插入；`:303` 不动点钉值按 §5 更新 |
| `tools/static15.ps1` | 补 `$proc.ExitCode -eq 1` 断言（当前缺，E10） |

### 4.4 只读依赖（作为验收基准，不改）

`tools/difftest.ps1`、`tools/bootstrap.ps1`、`tools/dwarfcheck.ps1`、`tools/type-matrix.ps1`、`tests/diff/*`、`examples/*`、`stdlib/*`、`compiler/codegen_ll.miko`。

`codegen_ll.miko` 明确不动：它消费的是 `strip_pos` 之后的节点文本，位置升级对它是透明的（这正是 §5 C1 要逐字节验证的不变量）。

---

## 5. 兼容性

### C1. 合法程序的解析结果与 IR 必须逐字节不变

- 依据：E11（93 文件零命中）。
- 验证：6 个代表程序（`08_strings`、`12_structs`、`13_enums`、`16_builtins`、`17_floats`、`20_append_str`）改前改后 `.ll` SHA256 全同——这是 `ROADMAP.md:455-463` 已经用过的判据。
- 若不一致：按"位置后缀泄漏进 IR"处理，先定位再决定，不得直接接受。

### C2. 自举不动点**必然改变**，判据须换

`parser.miko`/`lexer.miko`/`token.miko`/`main_ll.miko` 全在自举编译器内部，改它们必定改变编译器自身的 IR，因此 `FAFD73FC5B317FF3`（`release.yml:303`）会变。

- 判据从"哈希等于旧值"改为：**两代相同** + **发布包独立复测得到同一值**（`ROADMAP.md:602-616` 的做法）。
- 分工要说清：`tools/bootstrap.ps1:171-174` 只断言各代哈希**彼此相同**，本身没有钉值；钉值只有 `release.yml:303` 一处。所以每次改动只需更新 `release.yml:303` 并在提交说明里记录新旧值，gate 不受影响。
- **与 P0-α 的冲突**：`docs/PROPOSAL_STAGE_CONTRACT.md:345-348` 把"不动点不变"定为一票否决。两个方案的判据不能同时成立，须定序（见 §9）。

### C3. 诊断措辞：新增的必须两端逐字相同

- 15 条既有静态规则的措辞不动（`ROADMAP.md:735` 明确 5 条允许不同）。
- 新增语法/词法消息以 C++ 端现有措辞为准（E1 已实测可用：`expected ';' after let statement, got Identifier` 等），自举端逐字复用。
- 比对手段：`tools/syntax-reject.ps1` 断言两端**首行逐字相同**。`difftest` 比的是 stdout，管不到诊断。

### C4. stdout 契约

- 拒绝时 stdout 只允许 `failed`（一个词），诊断全部 stderr。
- 已 grep 全部 `tools/*.ps1`：无任何脚本依赖 stdout 里的 `parse error` 文本（`difftest.ps1:257-264` 的 `$mustFail` 分支反而要求诊断必须在 stderr，否则判 `NOMSG`）。
- `difftest.ps1:190-206` 判拒绝的依据是**退出码非 0**，把解析错误变成非 0 会让负例判定更准，不会更松。

### C5. token 线格式变更

- `Kind|LEN|line|text` → `Kind|LEN|line|col|text`（或新增字段版本号）。
- 唯一消费者是 `compiler/parser.miko:49-81` `read_cursor`，同一次提交内一起改；token 流是纯内存交接，不落盘、无外部读者。
- **风险点**：`token.miko:63-66` 把行号放在长度与正文之间正是为了让正文可含 `|`；新增字段必须保持"读取端只按 LEN 取正文"这条不变量，否则含 `|` 的字面量会错位。这是最容易被改坏的一处，测试点见 §7 T4。

### C6. `.ast` 位置后缀变更

- `@line` → `@line:col`。`strip_pos` 是单点，改它即覆盖全部读者（`codegen_ll`、`check_*`、`sema`）。
- `.ast` 是调试中间产物，`ROADMAP` 未承诺格式稳定性；但 `ROADMAP.md:670` 与 `261128.md:110` 都记着"每次编译都在用户目录留 `.ast`/`.sema`"，本方案顺带收敛为仅在显式 flag 下产出。
- **与 P0-α 的冲突**：对方 `:196` 要给 `.ast`/`.sema` 首行加 `#miko-stage 1`，且要求正文逐字节不变。本方案改的是正文的位置后缀。两者都能落地，但"正文逐字节不变"这条断言在两者合并后不再成立，需要在文档里改口径。

### C7. CLI 与脚本

- `--emit-ir` 拒绝时退出 1 且不写 `.ll`。`tools/bootstrap.ps1:115` 的判定是 `ExitCode -ne 0 -or -not (Test-Path "$prefix.ll")`，与"失败无 `.ll`"一致，不需要改。
- 无 ABI 变更、无 runtime 变更、无数据迁移。

### C8. 逃生口

一个环境变量 `MIKO_PARSE_LEGACY=1` 恢复旧的"打印后继续"行为，用于二分与对照实验。默认关闭。它不进门禁。

---

## 6. 实施步骤

每步一个独立提交、独立可验收、独立可回滚。顺序不可颠倒：位置（S1）必须先于裁决（S3），否则诊断只能说"某行"。

### S1（3–4 人日）位置基础设施

1. `token.miko`：线格式加列号；`append_char_token` 携带原始字节。
2. `lexer.miko`：维护列号（制表符计 1 列，与 `Lexer.cpp` 对齐；**必须先核对 C++ 端的 tab 处理**，否则同一条消息两端列号差 1，C3 的逐字比对立刻红）。
3. `ast.miko`：`line_pos`/`strip_pos` 支持 `@line:col`。
4. **守门**：C1 六例 `.ll` 逐字节相同；`difftest` 45/45；`bootstrap` 两代相同。

### S2（2–3 人日）词法诊断

1. `lexer.miko`：未终止字符串、未终止字符、`\` 遇 EOF、`0x`/`0b`/`0o` 空体、非法字节 → 记诊断。
2. `token.miko`：诊断记录线格式（`code|line|col|len|message`）。
3. **守门**：新增 8 个词法负例（T4）先红后绿；C1 不变；93 文件零诊断。

### S3（5–7 人日）语法裁决

1. `parser.miko`：诊断通道 + 返回状态；33 个 `expect_kind` 调用点改为记录并进入 panic-mode 恢复；顶层未知 token 同样。
2. 恢复策略：同步到语句/声明边界（`;`、`}`、`fn`、`struct`、`enum`、`import`、`let`、`const`、`return`、`break`、`continue`），错误上限 20 条，超出即"too many errors"终止。
3. **D2 的核心**：`collect_expr` 在深度 0 维护"上一 token 是否为操作数"，操作数后紧跟操作数且中间无运算符 → `expected operator between expressions`。这样 `1 print ( a )` 变成诊断，而不是被吞。
4. **守门**：E1 第 1、6 例被拒（这是本方案的标志性用例）；C1 不变；93 文件零诊断；`bootstrap` 两代相同。

### S4（2–3 人日）驱动裁决与呈现

1. `compile_file`：解析/词法诊断非空 → 渲染 → `failed` → 退出 1，**在 `generate_ir` 之前**返回。
2. 工件纪律：拒绝时不写 `.ll`、不写 `.sema`；`.ast`/`.sema` 改为显式 flag（`--dump-tree`/`--dump-sema`）下产出。
3. `report_error` 改为具名位置渲染（不再搜索行文本），支持多条、按 `docs/ERROR_MODEL.md:92-112` 的格式（`error[E_*]` 或 `error:` + ` --> file:line:col` + gutter + caret）。
4. `imp_gather`：被 import 模块的解析失败带模块路径；找不到模块从 `eprint` + 继续，改为诊断 + 失败。
5. **守门**：T7（stdout 洁净）、T8（无工件）、T9（模块归因）绿；`difftest` 45/45（证明没把合法程序拒掉）。

### S5（3–4 人日）负例集与门禁接线

1. `tests/syntax/` ≥20 例；`tools/syntax-reject.ps1`。
2. **harness 硬约束**：只用 `--emit-ir`，**不经过链接**。本机实测已踩过——clang 找不到 `stdio.h` 时链接失败会被误判成"程序被正确拒绝"，与 `TEST_STRATEGY_PLAN.md:127-143` 记录的是同一类环境伪装成结论的问题。
3. **退出码语义**沿用 `TEST_STRATEGY_PLAN.md:302-311` 的约定：拒绝 = 1，环境未就绪 = 78。harness 必须能区分两者，否则 78 会被算成"拒绝成功"。
4. `gate.yml` + `release.yml` 接线；`static15.ps1` 补退出码断言（当前缺，E10）。
5. `docs/DIAGNOSTICS.md` 写入码表与措辞表；码名沿用 E13 的 `E_LEX_*` 命名体系。
6. **守门**：故意让一条消息缺插入符 → 门禁必须红（证明检查是活的，不是摆设；照 `PROPOSAL_STAGE_CONTRACT.md:316` 的做法）。

### S6（1–2 人日）文档与交接

1. `ROADMAP.md` 记录本项完成状态与新不动点值。
2. 产出 #8 的拒绝集基线：语法负例集作为"迁移不许放宽"的清单。
3. 登记 E12 两处邻近缺陷，交后续排期。

**合计**：16–23 人日（约 3.5–4.5 周单人）。若砍掉 S2（词法诊断）与码表，只做 S1/S3/S4/S5 核心，约 2.5–3 周，但 E1 第 4 例（未终止字符串）仍只能靠"缺 `;`"间接捕获。

---

## 7. 测试点

| ID | 测什么 | 用例 | 判定 |
|---|---|---|---|
| T1 | 语法负例集 | `tests/syntax/` ≥20 例（缺 `;`、缺 `)`、缺 `}`、多余 `}`、顶层杂散、缺类型、缺参数、缺函数名、`return` 无表达式、`if` 缺条件、数组字面量缺 `]`、结构体字段缺类型…） | 每个：退出 1 + stderr `error:` + `--> f:l:c` + caret + stdout 仅 `failed` + 无 `.ll` |
| T2 | 静默误编译回归 | E1 第 1 例（`nosemi`） | 必须被拒；改前 IR 里丢 `print` 的形态不得复现 |
| T3 | 表达式吞并 | `let a = 1 print(a);`、`a = b c;`、`return 1 2;`、`f(1 2);` | 4 例全部拒绝，消息含 `expected operator` |
| T4 | 词法负例 | 未终止串、未终止字符、`\` 遇 EOF、`0x` 空、`$`、`#`、`@`、控制字节、含 `\|` 的合法字面量（反向用例：必须**接受**） | 前者拒绝且消息含原始字节；含 `\|` 的字面量必须仍被接受（守 C5 不变量） |
| T5 | 列号精度 | ≥8 例"名字在同一行多次出现 / 出现在字符串里" | caret 列 == 真 token 列；以 `caret.miko` 为基线（当前 2:12 vs 真 2:27） |
| T6 | 多诊断 | 3 个独立未定义变量 | 至少 2 条（上限 20）；C++ 端 3 条不被削减 |
| T7 | 流纪律 | 全部拒绝用例 | stdout 匹配 `^(success\|failed)$`，且不含 `parse error` / `error:` |
| T8 | 工件纪律 | 任一拒绝用例 | `<prefix>.ll`、`<prefix>.sema` 不存在；`--dump-tree` 下才写 `.ast` |
| T9 | 模块归因 | 被 import 的模块有语法错 | 诊断路径指向该模块文件；编译失败（当前：找不到模块 + `success`） |
| T10 | 两端一致 | 同一负例集跑 C++ 端与自举端 | 退出码相同、消息首行逐字相同 |
| T11 | 不回归 | `difftest`、`static15`、`type-matrix`、`dwarfcheck`、`bootstrap` | 全绿；两代同哈希 |
| T12 | 字节不变性 | C1 的 6 例 | `.ll` SHA256 改前改后相同 |

---

## 8. 验收标准

全部机器可判定，缺一不验收。

| # | 项 | 判据 | 当前 |
|---|---|---|---|
| A1 | 语法/词法负例集 | ≥20 例全绿（T1/T3/T4） | **0 例**（不存在） |
| A2 | 静默误编译 | E1 第 1/6 例被拒（T2） | 被接受，退出 0 |
| A3 | 退出码 | 所有拒绝用例 = 1 | 6 例中有 6 例为 0 |
| A4 | 定位 | stderr 含 `--> file:line:col` + caret | 0 例（无 file/line/col） |
| A5 | 流纪律 | 拒绝时 stdout ∈ {`failed`} | 诊断在 stdout |
| A6 | 工件纪律 | 拒绝时 0 个 `.ll` | 1 个 `.ll` |
| A7 | 列号精度 | T5 8/8 落在真 token | 1/1 指错（2:12 vs 2:27） |
| A8 | 多诊断 | T6 ≥2 条 | 1 条 |
| A9 | 模块归因 | T9 指向模块文件 | 指向主文件/不报 |
| A10 | 两端一致 | 首行逐字相同 + 同退出码 | 无语法负例可比 |
| A11 | 不回归 | `difftest` 45/45、`static15` 15/15、`type-matrix`、`dwarfcheck`、`bootstrap` 两代相同 | 基线值 |
| A12 | 字节不变性 | 6 例 `.ll` SHA256 相同 | — |
| A13 | 仓内零误拒 | 93 文件 0 诊断 | 0 parse error（已测） |
| A14 | 性能不回退 | 93 文件扫描总耗时增幅 ≤5% | 基线待测（见 R7） |

---

## 9. 与同期三份材料的关系（须由 Lead 统一排期）

同期工作区里另有两份提案与一份在飞实现，本方案与它们的关系必须说清，否则会撞车。

### 9.1 与 P0-α `PROPOSAL_STAGE_CONTRACT.md`（阶段契约收敛）

**边界正交**：P0-α 明文限定"不改诊断措辞"（`:49`）、"不动类型系统"（`:17`），本方案不动阶段协议、不动类型词表、不动 `codegen_c` 归档。两者不重复。

**三处交叠**：

1. **同一个函数**：双方都改 `compile_file`（`main_ll.miko:2504-2537`）。P0-α 在 `:2511`/`:2513` 加版本首行，本方案 S4 改工件纪律（拒绝时不写、`.ast` 改 flag）。建议 P0-α 先落，本方案 S4 rebase 时保留其 `#miko-stage` 头，改为"仅在 dump flag 下写带头的 `.ast`"。
2. **不动点判据冲突**：P0-α `:345-348` 要求"不动点不变，否则一票否决"；本方案 C2 要求"定点必变，判据改为两代相等"。**两者不能同时作为硬门禁**。建议定序：P0-α 先行（其不变性可证、风险最低），落地并记录新基线后，本方案再把钉值推进一格。
3. **`.ast` 正文不变性口径**：P0-α `:234` 断言"首行之后正文逐字节不变"；本方案 C6 改正文的位置后缀。合并后该断言须改为"除位置后缀外正文不变"。

### 9.2 与 `TEST_STRATEGY_PLAN.md`（测试体系）

**同向且互补，有 4 处直接交叠，建议合并推进而不是各写一套**：

| 交叠点 | 对方内容 | 本方案内容 | 建议 |
|---|---|---|---|
| 语法负例 | `:265` H 组"前端一致性"5 例、`:267` J 组"诊断形态"14 例 | S5 的 `tests/syntax/` ≥20 例 + `tools/syntax-reject.ps1` | 负例集归本方案（有前端改动支撑），H/J 组的断言形式沿用对方判定表 |
| `T[]` 分歧 | `:167-180` 实测 C++ 端 13 条 parse 错误级联、自举端 exit 0，处理方式是**把用例改成两边都能解析的写法**，分歧未进任何断言 | E1 同类：自举端接受畸形语法 | 这正是本方案存在的理由：**改完之后这个分歧才有断言可写**。建议把 `T[]` 作为 S5 的正式用例 |
| 不动点哈希单一来源 | `:290` AC10：`.github/miko/ir-hash.txt` | C2：本方案每次改动要更新钉值 | 对方的单一来源先落，则本方案 C2 的"更新钉值"退化为**改一行文件**，两案都受益 |
| 退出码语义 | `:302-311` 定义 78 = 环境未就绪 | T1 要求"拒绝 = 退出 1" | **必须采纳对方的 78**：否则"这台机器没链接器"会被本方案的 harness 误判成"程序被正确拒绝"。本方案实测已踩过一次（首次探针 `dist/miko.exe` 因 clang 无 SDK 而 link failed，看起来像拒绝，实际是环境） |

另外对方 `:143` 与本方案 §6 都遇到同一环境限制：本机 clang 找不到 `stdio.h`，无法完成链接。**本方案的 `syntax-reject.ps1` 因此必须只用 `--emit-ir`，不经过链接**——这条是从对方证据里学到的硬约束，写进 S5 验收。

### 9.3 与在飞实现 `src/diagnostic/`（E13）

C++ 端诊断模块已有人在做（词法 6 个码 + `SourceSpan` + `DiagnosticBag`，未接线）。本方案定位是它的**消费者与自举侧镜像**：

- 不新建 C++ 诊断类型；
- 补 `E_PARSE_*` 码，落进同一个 `DiagnosticCode` 枚举；
- 自举侧的记录格式镜像同一码名与区间语义（T10 才可能逐字一致）。

**排期冲突**：若对方仍在改这两个文件，本方案 S1 的 C++ 部分应让行，先做自举侧（自举侧是该模块覆盖不到的一半，且出厂编译器用的是自举侧）。

---

## 10. 风险与缓解

| # | 风险 | 概率 | 影响 | 缓解 |
|---|---|---|---|---|
| R1 | **误拒合法程序**（最重） | 中 | 高 | E11 已测 93 文件零命中；C1 六例字节比对；T4 含反向用例（含 `\|` 字面量）；S3 前再扫一遍全仓；`MIKO_PARSE_LEGACY=1` 逃生口 |
| R2 | token 线格式改坏，含 `\|` 字面量错位 | 中 | 高 | C5 的"按 LEN 取正文"不变量；T4 反向用例；`tests/diff/08_strings`、`09_escapes`、`19_embedded_nul` 三重覆盖 |
| R3 | tab 列号与 C++ 端差 1，T10 逐字比对红 | 中 | 中 | S1 第 2 步先核对 `Lexer.cpp:160-172`（其 `advance` 对 tab 只 `++column_` 一步，即 tab 计 1 列）；用 tab 缩进用例显式覆盖 |
| R4 | 诊断风暴（一个错炸出几十条） | 中 | 中 | 恢复点 + 上限 20 + 同位置去重 |
| R5 | 自举编译器编译自身时触发新规则 | 低 | 高 | E11 已测（`compiler/*.miko` 零命中）；S3 守门含 `bootstrap` 两代 |
| R6 | 定点漂移掩盖真回归 | 中 | 高 | 两代相等 + 发布包独立复测（`ROADMAP.md:602-616`）；记录新旧值 |
| R7 | 词法加列号/诊断通道拖慢前端 | 中 | 中 | 诊断通道只在有错时增长（复用 `append_str`）；`ROADMAP.md:384-444` 记过"lex 曾占 85%"的教训，A14 定 ≤5% 门限，超了先优化再合 |
| R8 | `error[E_*]` 码与门禁正则耦合 | **高** | 中 | `static15.ps1:60` 用 `-match "error:"`，格式改成 `error[E_LEX_...]:` 后**不再匹配**，15 条静态诊断会集体假红。且 E13 那个模块已经把 `E_LEX_*` 命名定了下来，格式决定权不在本方案。缓解：码名沿用 E13 的命名；渲染格式由 Lead 一次性定为仓库级契约；若引入括号格式，必须在同一提交改 `static15.ps1`、`type-matrix.ps1`、新 `syntax-reject.ps1` 三处正则 |
| R9 | 与 P0-α 在 `compile_file` 上冲突 | 中 | 中 | §9 定序建议：P0-α 先落，本方案 S4 rebase |

---

## 11. 回滚

**分层，每层独立 revert，均无数据迁移、无 ABI 变更。**

| 层 | 回滚动作 | 恢复到的状态 |
|---|---|---|
| L1 位置（S1） | revert 单提交 | token 回到 `Kind\|LEN\|line\|text`，`@line` 后缀 |
| L2 词法诊断（S2） | revert 单提交 | 词法层重新零诊断（坏字节回到 `<char>`） |
| L3 语法裁决（S3） | revert 单提交 | 解析错误重新静默继续（**回到 E1 现状**） |
| L4 驱动裁决（S4） | revert 单提交 | 诊断回到 stdout、`.ll` 无条件写 |
| L5 门禁（S5） | revert 单提交 | 语法负例退出门禁 |

- **L3 是"病态回退"**：单独回滚 L3 会让诊断存在但不阻断，属中间态；若必须回滚 L3，应连带回滚 L4，或启用 `MIKO_PARSE_LEGACY=1` 保持行为一致。
- **定点回滚**：钉值只在 `release.yml:303`（`bootstrap.ps1:171-174` 只比对两代是否彼此相同）；S1/S3 每次变动更新该值，回滚时同步回上一值，提交说明里逐次记录新旧值便于对照。
- **紧急判据**：若 C1 六例出现任一 `.ll` 字节变化且 30 分钟内无法定位，立刻回滚当前层，不带病前进。
- **不可回滚项**：无。`.ast`/`.sema` 是中间产物，用户目录里的旧文件无需迁移。

---

## 12. 明确不做

- 不做结构化 AST（`ROADMAP` #8 本体），只加位置与裁决。
- 不重写表达式解析为优先级爬升（`Parser.cpp:526-537` 那种）；`collect_expr` 保持现有形状，只加边界判定与诊断。
- 不改 `codegen_ll.miko` 的任何解析逻辑。
- 不改类型规则、不改 15 条静态规则的措辞、不动 `sema.miko` 的报告格式。
- 不修 E12 两处邻近缺陷（字符串 import、C++ 词法消息质量）——登记待排期。
- 不做错误恢复后继续编译（"编译出部分结果"这条路径本方案明确关闭）。

---

## 13. 决策请求（给 Team Lead）

1. **是否接受"解析失败即拒绝编译"**，即关闭"报错后继续出 IR"这条路径。这是本方案的核心，也是唯一会让某些今天"能编过"的程序变成编不过的改动（E11 已证现存 93 文件无一受影响）。
2. **定序裁决**：本方案的"定点必变"（C2）与 P0-α 的"定点不变"（`PROPOSAL_STAGE_CONTRACT.md:345-348`）**不能同时作为硬门禁**，必须定一个先后（§9.1 第 2 条）。
3. **错误码渲染格式由谁定**：E13 的在飞模块已把码名定为 `E_LEX_*`，但渲染成 `error[E_LEX_...]:` 还是 `error: ... [E_LEX_...]` 会直接决定 `static15.ps1:60` 的正则是否失效（R8，概率高）。建议：格式作为仓库级契约一次定死，本方案只消费。
4. **C++ 侧是否让行**：`src/diagnostic/` 是同期他人未接线的工作（E13）。若对方仍在改，本方案 S1 可否只做自举侧与码名镜像、C++ 侧留到对方落盘后再接（§9.3）。
5. **`.ast`/`.sema` 是否改为仅在显式 flag 下产出**（顺带解决 `261128.md:110` 的中间文件污染），还是保留现有"每次编译都写"以不动 `ROADMAP.md:670` 的既有说明。
6. **与 `TEST_STRATEGY_PLAN.md` 的负例集归属**：H/J 组（语法一致性与诊断形态）与本方案 S5 高度重合（§9.2），建议合并为一份 `tests/syntax/`，避免两套用例各自演进。
