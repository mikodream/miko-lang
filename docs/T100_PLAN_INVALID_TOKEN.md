# T100 方案：self 静默丢弃 `Invalid` 记号

**状态**：**已实现，待验收**（2026-12-14）。实现结果见 §9。
**基线**：HEAD `b44a34e387ac`，本 worktree 实测。
**探针**：`out/t88probe/tokprobe/`、`out/t88probe/tokprobe2/`（git-ignored，可重跑）。
**前置**：本任务是 T88 的准入条件（原因见 `docs/T88_PLAN_FFI_PTR.md` §2.1；T88 的 §5 已把本任务写作"阶段 0，独立编号"）。

> **实现与方案的一处偏离，先说**：§3.3 原计划在 `parser.miko` 四处加 `Invalid` 检查。**实际没有动 `parser.miko`**，改为在 `token.miko` 里加 `first_invalid(stream)`，由两个入口各调用一次。理由见 §9.1——这个改法覆盖面更大，且完全避开了 T24 的失败通道问题。C4 的围栏因此收得更紧，不是更松。

---

## 0. 一句话

**`compiler/lexer.miko` 对不认识的字节发一个 `Invalid` 记号，但这个记号把字符本身丢了、换成固定文本 `<char>`；`compiler/parser.miko` 与 `compiler/main_ll.miko` 从不检查 `Invalid`。于是 `let a & b` 在 self 上编译成 `false`，退出码 0，无任何诊断。**

**这比"接受了非法程序"更坏**：它给出了一个看起来正常的错答案。Lead 的独立复现（`print(a & b)` → `false`）与本方案的机制分析在这一点上吻合：那个 `false` 不是 `&` 的语义，是占位文本 `<char>` 被当成尖括号重新解析的产物。

---

## 1. 机制（三段，全部实测）

### 1.1 词法层丢了字符

`compiler/token.miko`：

```miko
pub fn append_char_token(stream: string, kind: string, value: char, line: i64): string {
    // Only reached for characters no grammar rule accepts; the payload carries
    // no meaning past "this byte was rejected", so the rendering is fixed.
    return append_token(stream, kind, "<char>", line);
}
```

注释说"载荷不携带任何超出『这个字节被拒绝』的意义"，**这句话在两个消费方那里都不成立**：

1. **诊断无法点名是哪个字节。** 用户看到的是"这里有个非法记号"，看不到"是 `&`"。
2. **`<char>` 不是惰性文本。** 它自带 `<` 和 `>`，而 `<` 与 `>` 在 Miko 里是**比较运算符**。下游按 token 文本重建表达式时，`1 <char> 2` 会重新词法化成 `1 < char > 2`——一个合法的比较链。

实测（`out/t88probe/tokprobe/showtoks.miko`，用 self 自己的 lexer）：

```
$ build-vs-llvm\Release\miko.exe showtoks.miko --run
KwLet|3|1|let
Identifier|1|1|x
Equal|1|1|=
IntegerLiteral|1|1|1
Invalid|6|1|<char>          ← 原字符是 '#'
IntegerLiteral|1|1|2
Semicolon|1|1|;
EndOfFile|0|1|
```

`&` 的输入给出**逐字节相同**的流。**载荷 `len` 是 6（`<char>` 的长度），不是原字符的长度 1。** 所以连长度也不携带信息。

### 1.2 语法层从不检查

`grep -n 'Invalid' compiler/parser.miko compiler/lexer.miko compiler/main_ll.miko`：

```
compiler/lexer.miko:383:  stream = token.append_char_token(stream, "Invalid", ch, line);
```

**一处，是发出点。零处消费。**

`collect_expr`（`parser.miko:207-234`）把每个 token 的 `token_label` 用空格拼进表达式文本，`token_label`（`194-205`）对 `Invalid` 走最后一个 `return cursor.text`，于是 `<char>` 原样进文本。`parse_program`（`602-655`）的失败通道只有 `print`（`651`），不中断。

### 1.3 代码生成把占位文本当运算符

实测 `let x = 1 # 2;` 的 IR（`out/t88probe/tokprobe2/oi35.ll`）：

```llvm
%t1 = icmp slt i64 %t0, 0
%t4 = icmp sgt i64 %t2, %t3
store i1 %t4, ptr %t5
```

`#`、`@`、`&`、`|`、`^`、`~`、`\`、`` ` ``、`?`、`$` **十个字符给出逐字节相同的 IR**。因为它们的 token 载荷都是同一个 `<char>`。`icmp slt` / `icmp sgt` 就是 `<` 和 `>` 被重新解析的结果。

**这就是那个 `false` 的来源。**

---

## 2. `Invalid` 集合的完整枚举（实测，不是推断）

Lead 要求"列出所有会发 `Invalid` 的记号，枚举而不是假设"。做法：把 32..126 每个可打印 ASCII 逐个插进 `let x = 1 <c> 2;`，用 **C++ 前端**的 `--debug-tokens`（该前端对非法字符会拒绝，所以它的分类是权威的）读出每个字符的 token kind：

```
$ build-vs-llvm\Release\miko.exe --debug-tokens c<code>.miko     # 95 次
```

结果分组：

| Kind | 个数 | 字符 |
|---|---|---|
| **Invalid** | **10** | `#` `$` `&` `?` `@` `\` `^` `` ` `` `|` `~` |
| Identifier | 53 | `A-Z` `_` `a-z` |
| IntegerLiteral | 10 | `0-9` |
| （其余） | 22 | 单个运算符与括号，各 1 |

**可打印 ASCII 里会发 `Invalid` 的正好 10 个，就是上表那一行。**

**非打印字节另算**。实测（`out/t88probe/tokprobe/showctl.miko`，用 self lexer）：

| 字节 | self 的 token 流 |
|---|---|
| 0x01, 0x07, 0x0B, 0x0C | **完全没有 token**（被 `is_space` 吃掉） |
| 0x7F (DEL), 0x80, 0xC3 | `Invalid|6|1|<char>` |

**0x00–0x20 全部被静默丢弃，一个 token 都不留。** 这是第二条更彻底的丢弃路径，见 §3.2。

`0x` / `0b` 空基数、`"\q"` 非法转义在 self 上**不**发 `Invalid`——它们被判成 `IntegerLiteral` / `StringLiteral`（实测）。这是另外两个缺陷（与 C++ 前端的 `LexInvalidNumber` / `LexInvalidEscape` 不一致），**不在 T100 范围内**，登记在 §6。

---

## 3. 提议的修法

### 3.1 让 `Invalid` 载荷携带真实字节

`append_char_token` 改成把字符按其**转义拼写**写进载荷，而不是固定 `<char>`：

| 字节 | 载荷 |
|---|---|
| 可打印 ASCII（0x20–0x7E） | 该字符本身（单字节） |
| 控制字节与高位字节 | `\xNN`（两位大写十六进制） |

**这一条解决了两个问题**：(a) 诊断能点名是哪个字节；(b) 载荷不再是可被重新词法化的语言文本——`\x26` 里没有 `<`。

**为什么不用原字符原样塞进去**：`0x7F` 与高位字节原样进流会破坏 `token.miko` 声明的"一个 token 一个物理行、文本不含换行"不变量（文件头注释），而且不可打印。`\xNN` 是既有的转义拼写，`encode_text` 已能处理反斜杠。

### 3.2 `is_space` 不再吞掉控制字节

`compiler/lexer.miko:3`：`fn is_space(ch: char): bool { return ch <= ' '; }`

**改成与 C++ 前端一致的四个字符**：`' '`、`'\r'`、`'\t'`、`'\n'`（`src/lexer/Lexer.cpp:227` 就是这个列表）。

**后果必须写明**：0x00–0x1F 中除 `\t \n \r` 外的 29 个字节，以及在 0x7F 以上的一切，此后都会进 `Invalid` 分支，而不是被静默吞掉。**这是本任务里唯一会改变"哪些程序被拒绝"的一处**，所以它需要一个独立的判据（§4 的 C2），而且必须确认没有现存用例依赖"控制字节是空白"。

**实测核对**：`tests/diff/19_embedded_nul.miko` 读的是一个 `.bin` 文件的内容（`61 62 63 00 78 79 7A`），**源码里没有裸 NUL**——NUL 走的是 `read_file`，不过词法器。所以这条改动不碰它。

### 3.3 语法层拒绝 `Invalid`

在 `parse_program`、`parse_stmt`、`collect_expr`、`parse_type_until` 四处遇到 `Invalid` 即报错并终止该程序。

**关键：诊断必须是 `invalid token`，不能是别的。** Lead 的原话："一个让正确程序以错误理由失败的修法是半个修法。" 实测已有一个这样的半修：`let q: i64 = 1 $ 2;` 在 self 上是

```
error: cannot initialize variable 'q' of type 'i64' with 'bool'
```

**它拒绝了，但说错了名字**——用户会去查 `i64` 与 `bool` 的转换，而不是去查那个 `$`。**T100 的判据必须能抓住这一种。**

`parse_program` 的失败通道是空的（T24），所以 T100 **不能只靠 `parse_program`**：它需要让 `Invalid` 在一个一定会被检查到的位置失败。最小做法是在 `parse_program` 的每个循环体开头检查一次 `cursor.kind == "Invalid"`，报错后 `return` 一个空树，并由 `main_ll` 的 `sema.check_program` 之前检查树是否为空。**这条要写进实现，因为"报错但继续"等于没报。**

---

## 4. 判据（每条都配负对照）

### C1 — 十个可打印非法字符，三引擎都必须拒绝

```miko
fn main() { let a: i64 = 6; let b: i64 = 3; print(a & b); }
```

**判据**：interp / cpp / self 三列全部 `REJECT`。对 `# $ & ? @ \ ^ ` | ~` 十个字符各一条（可用一条 `.reject` 用例 + 参数化循环，但**至少 `&` 必须单独一条具名用例**，因为它是 T88 直接依赖的那一个）。

**负对照（能红的方向）**：把 `append_char_token` 的载荷改回 `<char>`，或删掉 parser 的 `Invalid` 检查，self 列变 `ACCEPTED`。**这一条在今天的树上就是红的**（实测 10/10 全部 `success`），所以它的"能红"不需要论证——**它现在就是红的**。

**为什么必须点名 `&`**：`a & b` 是 Lead 独立复现出 `false` 的那个形状。它同时验证"拒绝"与"不许给出错答案"。

### C2 — 控制字节不再被当成空白

源码里插一个裸 0x01（不是字符串里的转义，是**真的那个字节**）：

**判据**：三引擎都必须 `REJECT`，且 self 的诊断点名该字节（`\x01`）。

**负对照**：保留 `is_space(ch) = ch <= ' '`，self 会 `ACCEPT`（实测 `ctl1.miko` → `success`）。**也是一条今天红着的判据。**

**反向约束（这一条防我把范围放太宽）**：`\t`、`\n`、`\r`、空格必须**仍然**是空白。所以：

- `fn main() {\t print("ok");\n }` 三引擎必须 ACCEPT；
- 既有的 129 条 difftest 用例必须全部保持绿（它们含大量缩进与换行）。

**如果 C2 让任何一条现存用例变红，说明我把某个真空白字符误判成非法了**——这就是这条反向约束的作用。

### C3 — 诊断必须说对名字

**这是 Lead 特别要求的那一条，"半个修法"的守卫。**

```miko
fn main() { let q: i64 = 1 $ 2; print(to_string_i64(q)); }
```

**判据**：self 的诊断必须是 `invalid token`（或含 `invalid` 字样），**不许是** `cannot initialize variable 'q' of type 'i64' with 'bool'`。

**负对照**：只修 `parse_program` 的顶层检查、不修 `collect_expr`，这条仍会给出 `with 'bool'` —— 因为表达式在 `collect_expr` 里就已经塌缩了。**实测今天的输出正是 `with 'bool'`**（`out/t88probe/n_invalid2.miko`），所以这条判据同样今天红着，且它与 C1 不是同一条：C1 测"拒不拒"，C3 测"说没说对"。

**这两条必须分开**，否则一个"拒绝了但说错理由"的实现会让 C1 变绿而缺陷仍在。

### C4 — 不许靠放宽来"修"

**判据**：`git diff` 里 `compiler/lexer.miko` 的改动只许落在 `is_space`、`append_char_token` 两处；`compiler/parser.miko` 只许新增 `Invalid` 检查分支。

**负对照**：如果实现选择"让 `<char>` 变成合法语法"或"在 sema 里把 `Invalid` 当未知类型放行"，C1 会绿而 C3 会红。**C4 是那条禁止走捷径的围栏。**

### C5 — 基线与台账不动

- `tools/difftest.ps1`：**129 pass / 2 known / 0 fail**（本方案实测）。
- `tools/type-matrix.ps1`：**17 / 17**（本方案实测）。
- `module_private_error` 与 `module_alias_error` 仍为 `known`，不许转绿。
- `tools/bootstrap.ps1 -Generations 3`：定点仍为 `b21bb24d9ef2fb12`，gen1 == gen2 == gen3（本方案实测）。

**注意 C5 里可能有一个真问题**：`is_space` 的改动会让 lexer 对某些输入产出不同的 token 流，而 `dist/miko.exe` 是**用旧 lexer 编译出来的**。自举定点要求新 lexer 编译出的编译器与自己一致——**这件事只有在 lexer 改动被正确自举后才成立**。所以 C5 必须在阶段 3（重建 stage0）之后才有意义，见 §5。

---

## 5. 实施顺序

| 阶段 | 内容 | 停点 |
|---|---|---|
| **1** | `append_char_token` 载荷改 `\xNN`；parser 四处加 `Invalid` 检查；`is_space` 收窄 | C1、C2、C3 转绿；C4 diff 审阅通过 |
| **2** | 加 3 条 `tests/diff/20x_*.miko`（`&` 具名一条、控制字节一条、`$` 说对名字一条） | 新用例三引擎一致；difftest 从 129 变 132 |
| **3** | `rebuild-stage0.ps1` 重建 `dist/miko.exe`，再跑 bootstrap 定点 | C5 全绿，定点 `b21bb24d9ef2fb12` |

**阶段 3 不可省**：`is_space` 与 lexer 的改动会改变编译器自身的编译结果，只有重建后的 `dist/miko.exe` 才是"新 lexer 编译出的编译器"。**在阶段 3 之前引用 difftest 读数，测的是旧二进制。**

**为什么 `b21bb24d9ef2fb12` 可能变**：如果 lexer 的改动改变了编译器源码的 token 流（不该改变——编译器源码里没有 `Invalid` 字符和控制字节），定点哈希不变。**若它变了，说明某个编译器源文件里含有一个此前被静默吞掉的控制字节**，那本身是一个发现，要先查清再继续。

**这条已经先查了**：`compiler/` 下 12 个 `.miko` 逐字节扫描，控制字节（除 `\t \n \r`）、`0x7F`、以及所有 `> 0x7E` 的字节**命中 0**。源码是纯可打印 ASCII + `\t \n \r`。所以本预测有依据，不是"应该不会变"。

---

## 6. 不做的事

1. **不修 `0x` / `0b` 空基数**——self 判成 `IntegerLiteral`，cpp 报 `LexInvalidNumber`。这是第三类 lexer 分歧，与 `Invalid` 记号无关，单独立项。

2. **不修非法转义 `"\q"` / `'\q'`**——同上，self 接受，cpp 报 `LexInvalidEscape`。

3. **不改 `parse_program` 的失败通道（T24）**——T100 只需要在 `Invalid` 这一条路上能停住。把整个失败通道做对是 T24 的活，混进来会让一条红说不清是哪个缺陷。

4. **不实现 `&x`。** T100 只保证 `&` **被拒绝**。让它有意义是 T88 之后的事。

5. **不改 `runtime/`、不改 `docs/GC_VISIBILITY_CONTRACT.md`。**

---

## 7. 与本方案相关的既有登记

| 项 | 关系 |
|---|---|
| T88（`docs/T88_PLAN_FFI_PTR.md`） | **T100 是它的准入条件**。T88 §2.1 记录本缺陷的机制，T88 §5 把本任务列为先做项。 |
| T24（`parse_program` 无失败通道） | T100 绕开它而不是修它（§6 第 3 条）。 |
| T13（fuzz lexer/parser） | 本缺陷正是 fuzz 该先撞到的那一类。T100 的三个判据可以喂给 T13 当种子。 |
| T81（`type-matrix` 静默选错编译器） | 同族："给出一个看起来像结论的数字"。本缺陷给出的是"看起来像结果的 `false`"。 |

---

## 8. 复现命令

```powershell
$cpp  = "C:\Users\Administrator\project\miko\miko-team-frontend\build-vs-llvm\Release\miko.exe"
$self = "C:\Users\Administrator\project\miko\miko-team-frontend\dist\miko.exe"
Set-Location C:\Users\Administrator\project\miko\miko-team-frontend\out\t88probe\tokprobe

# 1.1 载荷丢字符（用 self 自己的 lexer）
& $cpp showtoks.miko --run

# 1.3 十个字符给同一段 IR
Set-Location ..\tokprobe2
& $self --emit-ir i38.miko oi38 ; Select-String oi38.ll -Pattern 'icmp'

# §2 可打印字符枚举（95 次，逐个分类）
1..126 | ForEach-Object { ... --debug-tokens ... }   # 见 §2 的表

# §2 控制字节
Set-Location ..\tokprobe ; & $cpp showctl.miko --run

# C1 / C3
& $self --emit-ir n_invalid.miko ns_n_invalid      # success（今天）
& $self --emit-ir n_invalid2.miko ns_n_invalid2    # with 'bool'（今天）

# C5
pwsh -NoProfile -File tools\difftest.ps1 -RepoRoot "C:\Users\Administrator\project\miko\miko-team-frontend"
```

**基线读数（本方案写作时实测）**：

```
difftest: 129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)
type-matrix: 17 / 17 rules meet their expectation and carry positions
bootstrap: IR fixed point holds: gen1 == gen2 == b21bb24d9ef2fb12
```

---

## 9. 实现记录（2026-12-14）

### 9.1 与方案的一处偏离：没有动 `parser.miko`

§3.3 原计划在 `parse_program` / `parse_stmt` / `collect_expr` / `parse_type_until` 四处加 `Invalid` 检查。**实际一处都没加。**

改为在 `compiler/token.miko` 加 `pub fn first_invalid(stream: string): string`，由 `main_ll.miko` 的两个入口各调用一次：

| 入口 | 位置 | 失败方式 |
|---|---|---|
| `compile_file` | `main_ll.miko:4162` | `report_error` + `return 1` |
| `combine_modules`（自举构建） | `main_ll.miko:105` | `report_error` + `exit(1)` |

**为什么这个改法更好，三条**：

1. **覆盖面更大。** 解析器里的检查只覆盖那个解析器恰好会走到的语法位置。扫 token 流覆盖**词法器拒绝过的每一个字节**，无论在顶层、语句、表达式、类型注解还是结构体字段。
2. **完全避开 T24。** `parse_program` 没有失败通道（`expect_kind` 只 `print`），所以在里面加检查会把"拒绝"变成"打印一行然后继续解析"——正是 §3.3 自己警告过的那种半修。在 `main_ll` 里返回 1 是真正的中止。
3. **C4 的围栏更紧。** 方案原本允许改 `parser.miko`；实际 diff 里 `parser.miko` **零改动**。

**代价**：`token.miko` 多了一个 66 行的扫描函数，且它必须自己解析 `Kind|LEN|line|text` 这个线格式（`find_bar` / `dec_of`）。这重复了 `parser.miko` 的 `read_cursor` 一小部分逻辑。**记为已知的重复**，不是遗漏——两处读同一个格式，如果格式变了要一起改。

### 9.2 一个方案没预见到的编译错误

`to_string_char` 的形参是 `char`，不是整数：传 `i64` 得到 `error: cannot convert 'i64' to 'i32' in native codegen`。方案 §3.1 假设可以写 `to_string_char(code)` 把字节码变回字符——**不成立**。

改成用 256 字节的 `\xNN` 表（`byte_table()`）做查表，`code_of(ch)` 返回下标。`\xNN` 转义词法器本来就支持，所以表里放控制字节和高位字节与放 `'A'` 一样容易。

**验证**：0..255 每个字节恰好一个下标命中，且等于字节本身（256/256）。

### 9.3 判据结果（重建后的 `dist/miko.exe`，sha256 `2ADF31A7F7E1C29F`）

| 判据 | 结果 |
|---|---|
| **C1** 十个可打印非法字节全部被拒 | **通过**，10/10，各自点名 |
| **C2a** `0x01`/`0x07`/`0x0B`/`0x0C` 被拒并点名 | **通过**，诊断 `\x01` `\x07` `\x0B` `\x0C` |
| **C2b** TAB / CR / LF / 空格仍被接受 | **通过**，三个位置各一条 |
| **C3** `1 $ 2` 说 `invalid token '$'`，不说 `with 'bool'` | **通过** |
| **C4** diff 围栏 | **通过**：`is_space` + `token.miko`；`parser.miko` 零改动 |
| **C5** 台账与基线 | **通过**：difftest 133/2/0、type-matrix 17/17、两条台账仍 known |

### 9.4 定点：常量变了，性质成立

原方案（§5）预测定点哈希 `b21bb24d9ef2fb12` 不变。**这个预测是错的，Lead 在批准时已指出，实现证实了他对**：

```
bootstrap: gen1  4664023 bytes  79/79 cases  d61042ee26829969
bootstrap: gen2  4664023 bytes  79/79 cases  d61042ee26829969
bootstrap: gen3  4664023 bytes  79/79 cases  d61042ee26829969
bootstrap: IR fixed point holds: gen1 == gen2 == d61042ee26829969
```

**哈希从 `b21bb24d9ef2fb12` 变成 `d61042ee26829969`。** 原因是二阶层面的：即使编译器的 token 流没变（编译器源码里没有非法字节，已逐字节核验），`is_space` 从一次比较变成四次、`append_char_token` 从固定串变成计算，**都是程序里的代码，都会改变编译器自身发出的 IR**。

**判据因此是定点性质，不是那个常量**：三次生成相邻相等、退出码 0、79/79 用例每代都编对。台账里 `4975de032f356a0c…` 是新条目，旧条目 `b21bb24d…` 仍在、未被覆盖（实测两者都在 `tools/fixedpoint-ledger.json` 里）。

### 9.5 提交时附带的已知问题：T110

**未闭合字符串字面量在 self 上编译成功。**

```miko
fn main() { print("abc); }
```

```
self: parse error: expected Semicolon, got EndOfFile
      parse error: expected RightBrace, got EndOfFile
      success          ← 退出码 0，.ll 已写出
cpp : error: invalid token ... Invalid  `"abc); }`
```

**这不是 T100 的失败，是 T24 的失败通道从第二个方向现形**：`parse_program` 的失败只 `print`，不中止。`"` 打开的字符串永远不闭合，于是词法器把它整段吞成一个 `StringLiteral`，`Invalid` 路径根本没被走到——所以 T100 的修复覆盖不到它。

**我事先不知道。** 方案与 T100 文档写作时没有记录这一条；`grep` 未闭合字符串，T100 §6 的"不做的事"里也没有它。是 Lead 独立复核时撞出来的。**登记为 T110，不在 T100 里修**，理由是纪律 68：T100 的红必须保持可命名。修它是 T24 的活。

**为什么它比 T100 更隐蔽**：T100 至少给出了**错答案**（`false`），而这一条给出 `success` 和一份 `.ll`，退出码 0——一个坏产物被宣布为成功。

### 9.6 三处探针留痕已移到 `out/`

`fv1.miko` / `fv2.miko` / `fv3.miko` 曾落在仓库根目录（那是验证时的临时 scratch），已移到 `out/t88probe/rootscratch/`。`out/` 在 `.gitignore:5` 里，不会进版本控制。根目录现在没有 `.miko` 文件。
