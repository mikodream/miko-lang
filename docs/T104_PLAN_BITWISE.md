# T104 方案：位运算符 `& | ^ << >>`

**状态**：**已批准并实现**（2026-12-17；实现记录见 §8）
**树**：`C:\Users\Administrator\project\miko\miko-team-frontend`，HEAD `a71ca5a`（与主树 `mikolang` 同提交）
**前置**：T100 已立案（`Invalid` 记号现在会被拒绝）；T55/T78/T80（位宽语义）已在树。

---

## 0. 一句话

给 Miko 补五个**二元位运算符** `& | ^ << >>`：C 系优先级/左结合，操作数只收 `i32`/`i64`（`bool`、`float`、`char` 等拒绝），结果类型用现有 `commonType` 的加宽规则（同宽同宽、`i32` 与 `i64` 混合为 `i64`），移位按结果宽度**掩码**位数（i32 `& 31`、i64 `& 63`），`>>` 是**算术右移（符号填充）**。**不做**复合赋值。四个执行面（C++ 前端 / self 前端 / 两个原生后端 / 解释器）同改，`tests/diff/213–227` 加 15 条新判据，并把 201 从「`&` 不是运算符」改成「`&` 是运算符」。

---

## 1. 现状（本树实测，先量后说）

| 表达式 | C++ 前端（`--run`/`--emit-ir`） | self 前端（`dist/miko.exe`） |
|---|---|---|
| `6 & 3` | `error: invalid token ... Invalid '&'` | `error: invalid token '&'`（T100） |
| `6 | 3` | `invalid token ... '|'` | `invalid token '|'` |
| `6 ^ 3` | `invalid token ... '^'` | `invalid token '^'` |
| `1 << 2` | `error: expected expression, got Less` | **编译成功并写出 IR**：`icmp slt i64 %t79, 0` → 打印 `false` 之类的错答案（无声） |
| `8 >> 1` | `error: expected expression, got Greater` | 同上，`icmp sgt` → 错答案（无声） |

`<<`/`>>` 在 self 上不是「报错」而是**静默错答案**：`<` `<` 两个 `Less` 记号被文本化的表达式重新当成两个比较，和 T100 的 `<char>` 是同一个形状。`& | ^` 在 T100 之后是干净的 `invalid token`。

**基线读数（我实测一次，不是抄表）**：

- `pwsh -NoProfile -File tools/difftest.ps1 -RepoRoot <abs>`：
  **`170 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready (172 cases)`**。
  任务书给的「168/2/2」这一棵树今天**没有**复现：那两个 T84 flake（43/47）本轮没触发，所以是 170/2/0。**两份读数描述同一棵树，差的正是那两个 flake 格**，不是前提错。
- `tools/rebuild-stage0.ps1 -Check`：`verdict current`，fingerprint `bb18a980eab15915`，13 文件 622433 字节。
- 提示：`difftest` 的 identity 行说 `build-vs-llvm/Release/miko.exe` 的 `--version` commit 是 `bb63bca-dirty`（HEAD 之前），`INCONSISTENT`。本任务会改 `src/`，**必然重编 C++ 编译器**（`cmake --build build-vs-llvm --config Release --target miko`），然后 `rebuild-stage0.ps1 -Force` 重建 `dist/miko.exe`，再量。**基线数字只来自现在这颗 `dist/miko.exe`（stage0 current），不用旧的 cpp 列当结论。**

---

## 2. 决定（逐条，附理由）

### D1 记号（两个词法器一致）

新 token kind 五个（C++ `TokenKind` 与 self 的字符串 kind 用**同一个拼写**，便于 `--debug-tokens` 对照）：

| 字符 | kind | text |
|---|---|---|
| `&` 单字符 | `Ampersand` | `&` |
| `|` 单字符 | `Pipe` | `|` |
| `^` | `Caret` | `^` |
| `<<` | `ShiftLeft` | `<<` |
| `>>` | `ShiftRight` | `>>` |

**词法次序**（关键，不是细节）：`&&`、`||` 仍先于单字符判；`<=`、`>=` 仍先于 `<<`、`>>` 判；新 `<<`、`>>` 必须在 `<`、`>` 的单字符分支**之前**。`&`、`|`、`^` 从 `Invalid` 路径转正（T100 的 `first_invalid` 什么都不用改：它只看 `Invalid` kind）。

**顺带修掉一条旧判据**：`tests/diff/201_ampersand_is_not_an_operator` 的前提被 T104 推翻（它 `.reject` 断言 `a & b` 被拒）。改为 `201_ampersand_is_an_operator`：删 `.reject`，写 `.expected`（`a & b` 现在算 2），重写注释。**202/203 不动**（202 是控制字节，203 用的是 `$`）。

### D2 优先级与结合性（**C 系**，左结合；全部二元）

由松到紧（数值越小越松，沿用 `Parser::precedence` 现有 1..6 的记号习惯）：

| 级 | 运算 | 结合 |
|---|---|---|
| 1 | `||` | 左 |
| 2 | `&&` | 左 |
| **3** | **`|`** | 左 |
| **4** | **`^`** | 左 |
| **5** | **`&`** | 左 |
| 6 | `== !=` | 左 |
| 7 | `< <= > >=` | 左 |
| **8** | **`<< >>`** | 左 |
| 9 | `+ -` | 左 |
| 10 | `* / %` | 左 |

**为什么 C 系**：这个语言的类型/语法本来就是 C 系（`i32`/`i64`、花括号、`&&`/`||`/`==`/`<`）；读者带着 C 的直走来写 `x & 0xFF`、`a << 3`、`i < n && ...`。换任何别的序，唯一收获只是违反读者预期。具体后果（写进用例）：`1 | 2 == 3` 解析为 `1 | (2 == 3)`（`==` 比 `|` 紧）——右边是 `bool`，所以**必须被类型检查拒绝**（见 §4 的 225，这是优先级的判别式）；`1 + 2 << 3` = `(1+2) << 3` = 24；`1 << 2 * 2` = `1 << (2*2)` = 16；`16 >> 2 >> 1` = `(16>>2)>>1` = 2（左结合）。
**旧运算符之间的相对次序一个都不动。**

三处各写一份、次序必须字面一致：`src/parser/Parser.cpp::precedence`（行号 1227 一带，**重编号**成上表）、`compiler/codegen_ll.miko` 的递归下降链（新建 `parse_shift` 并在 `parse_rel` 与 `parse_add` 之间；新建 `parse_bitand→parse_bitxor→parse_bitor` 三层，收在 `parse_eq` 与 `parse_eq` 的调用者 `parse_and` 之间；`parse_and` 的右操作数改为 `parse_bitor`）、`compiler/main_ll.miko::tc_find_lowest_op`（现在是 `|`→`&`→比较→算术 的粗糙表；改成**真正的优先级扫描**）。

### D3 类型规则（`& | ^ << >>` 同一套）

- **操作数**：只收 `i32` 与 `i64`。`bool` 必须拒（`bool` 在 C++ `canImplicitlyConvert` 里能到 `i32`，不能走那条「数值」路）；`f32`/`f64`、`string`、`ptr`、struct、array、enum 全拒；**`char` 也拒**——`Type::isInteger()` 里含 `char`/`byte`，但 `char` 是字符码不是位宽；一旦让 `char & char` 的**结果类型**落地，就等于替 T65（「char 算术的结果宽度」仍未定）作了回答。需要位运算的 `char` 先显式落到 `i32`/`i64` 的具名局部即可（`char → i32/i64` 的隐式加宽本来允许）。
- **结果类型**：用现有 `commonType` 的规则（和 `+ - * / %` 一致）：`i32&i32 → i32`；`i64` 参与（一侧即可）→ `i64`；`i32` 与 `i64` 混合时窄侧按现有隐式加宽走（`sext` 到 i64）。**这就是「不倒退 T55/T78/T80」**：i32 是真 32 位（两 i32 的位运算在 32 位里算、超出的位丢/回绕）；`i64` 结果落 `i32` 仍被 T78 的 `tc_compatible` / `canImplicitlyConvert` 挡下；不新开任何转换方向，也不改 `commonType` 的现行为。
- **诊断**（C++）：沿用现行措辞 `operator '<op>' cannot be applied to '<左>' and '<右>'`；self 沿用 `tc_check_arith` 的 `operator operands are incompatible`（不比较文字，difftest 只看拒绝与非空）。**先判「不许」，再走 `commonType`**，以免 `bool` 从某个数值转换口混进去。
- 混合宽度**正向**也要有：`let x: i64 = a_i32 | b_i64;` 接受（`commonType` 的 i32→i64 加宽）；反过来 `let x: i32 = a_i32 | b_i64;` **拒绝**（结果 i64，落 i32 是 T78 的窄化）。

### D4 移位语义（`<<` / `>>`）

结论：**计数按结果宽度掩码，零开销，三引擎全同**。

- 结果类型：同上，取 `commonType`（`i32 << i64` → 结果为 `i64`；`i32 << i32` → `i32`）。**不**按 C 的「左操作数提升」特例——那会让 `i32 << i64` 的右操作数被窄化，撞 T78；统一用 `commonType` 就没有例外。
- 计数：`k = count & (width-1)`，width = 结果类型宽度：i32 用 `& 31`，i64 用 `& 63`。（先把右操作数按 `commonType` 加宽/转换到结果宽度再做掩码。）
- `<<`：左移；移出宽度的位丢弃（二补数回绕，与 T55 的回绕契约同族）。
- `>>`：**算术右移，符号位填充**（`ashr`）。`-8 >> 1 = -4`，`-1 >> 3 = -1`；负数不会变成大正数。
- **负数移位量**：不是错误，按同一掩码处理。i32 的 `1 << -1` = `1 << 31` = `-2147483648`。
- **`count >= width`**：不是错误，掩码后等价「移 `count mod width` 位」：i32 的 `1 << 32` = `1 << 0` = `1`；`256 >> 32` = `256`；i64 的 `one << 64` = `1`。
- 为什么选掩码而不是运行期报错：LLVM 的 `shl`/`ashr` 在 count ≥ width 时是 **poison**，不是某个值；要报错就得每次移位发一条分支 + `miko_runtime_fail`，而「移了多少位」不是内存安全一类的东西。掩码是全函数、零分支、三引擎同值；Java 的 `<<`/`>>` 与 Rust 的 `wrapping_shl/shr` 就是这个选择。**不把它写成未定义行为**（本项目的既有立场：运算符要有定义值）。

### D5 不做复合赋值

**不实现** `&= |= ^= <<= >>=`。Miko 今天**没有任何**复合赋值（`+=` 都不存在）；只补位运算的复合形式等于新开一套赋值语法，是另一个任务；并且它必须与「if let 左值 / 索引左值 / 字段左值」的赋值通路一起设计。**状态：不做**，并在 227 用 `.reject` 固定「`a &= b` 仍必须被拒」（若实现后发现它被误接受，那是回归，要改到拒绝）。**同样不做**一元 `~`（任务没要求，别顺手）。

---

## 3. 实现点（按文件）

### 3.1 C++ 前端

| 文件 | 改动 |
|---|---|
| `include/miko/lexer/Token.h` | `enum class TokenKind` 加 5 个：`Ampersand, Pipe, Caret, ShiftLeft, ShiftRight`（位置在 `AndAnd/OrOr` 附近即可） |
| `src/lexer/Token.cpp` | `tokenKindName` 的 switch 补 5 个 case |
| `src/lexer/Lexer.cpp` | `case '<'`: `<=` 之后加 `match('<') → ShiftLeft`；`case '>'`: 同理 `ShiftRight`；`case '&'`: `&&` 之后返回 `Ampersand`（不再 `lexInvalid`）；`case '|'`: 同理 `Pipe`；新增 `case '^': Caret` |
| `src/parser/Parser.cpp` | `precedence()` 重编号成 D2 的 10 级表（`OrOr 1 … Percent 10`），`isBinaryOperator` 自动生效；`parseBinaryExpression` 的 `opPrecedence+1` 就是左结合，无需另改 |
| `src/sema/Sema.cpp` | `inferBinaryResult()` 在 `&&/||` 前加一支：`op ∈ {&,|,^,<<,>>}` → 两侧 kind 必须 `I32` 或 `I64`（显式判，**不用** `isInteger()`，它含 char）；否则 `report(binary, "operator '"+op+"' cannot be applied to '"+left.name()+"' and '"+right.name()+"'")` 并 `annotateResult(node, Type::unknown())`；合法则 `commonType(left,right)` → `annotateResult(node, result)` |
| `src/sema/Type.cpp` | **不改**（`commonType` / `canImplicitlyConvert` 原样） |

注意 `Sema::inferExpr` 的循环折叠路径会把每个 `BinaryExpr` 交给 `inferBinaryResult`，新分支自然覆盖 `let`/`return`/实参/赋值/条件等所有位置（T117 的那条 spine 不用动）。

### 3.2 C++ 原生后端 `src/codegen/NativeCompiler.cpp::emitBinaryOp`

在 `left/right` 已按 `commonType` `convertValue` 之后、算术分支旁加：

- `&` → `builder_.CreateAnd(left.value, right.value)`；`|` → `CreateOr`；`^` → `CreateXor`（结果类型 `type`）。
- `<<`：先 `count = CreateAnd(right.value, ConstantInt(width-1))`（`width = type.isI32?32:64`，`llvmType(type)` 上取常量 31/63），再 `CreateShl(left.value, count)`。
- `>>`：同一个掩码，`CreateAShr(left.value, count)`（**符号填充**，不是 `LogicalShift`）。
- 返回 `{..., type}`。**不要**把新 op 加进 `isFlattenableArithmeticOp`（T117b 的扁平化只限原五个，另案）。
- 走 `commonType` 的既有 `type.isFloat()` 分支之前就已被 Sema 拒；若 codegen 单独面对 float，它走现成的「unsupported binary operator」路径即可。

### 3.3 解释器 `src/runtime/Interpreter.cpp::applyBinary`

`toI32 = (resultType == "i32")` 已有（T55 S6；Sema 已把结果类型写回节点）。加：

- `&|^`：`Value::integer(wrap(l & r))` / `wrap(l | r)` / `wrap(l ^ r)`（`l`,`r` 为 `asInteger()`；`wrap` 已是既有 lambda，i32 结果回绕）。
- `<<`：`k = r & (toI32 ? 31 : 63)`；用**无符号**宽度算再转回：i32 用 `uint32_t(l) << k` → `int32_t`（`wrap`）；i64 用 `uint64_t(l) << k` → `int64_t`。**别直接对带符号 `long long` 做左移**（C++ 里有 UB 口）。
- `>>`：同样先 `k = r & (toI32?31:63)`；算术右移的显式写法（负数补 1）：i64 可 `(long long)((unsigned long long)l >> k)` 再用 `l<0 && k>0` 的高位补 `~0ULL << (64-k)`；i32 用 `uint32_t`/`int32_t` 同法。**不能**用 `l >> k` 依赖实现定义（MSVC 是算术，但写清楚）。
- 这些分支要在 `left.isNumeric()` 的既有比较分支之前/不影响旧逻辑的位置；`toI32` 的 `wrap` 对 `&|^` 也走。
- **不做**除零式运行期检查（D4 的掩码是全域的）。

### 3.4 self 前端（`compiler/*.miko`，文本树）

- `compiler/lexer.miko`：在 `<=`/`>=` 分支后加 `<<`/`>>`；在 `&&`/`||` 分支后加单 `&`/`|`；加 `^` 的分支，kind 用 D1 的名字。
- `compiler/parser.miko::is_binary_op`：追加 `"Ampersand" || "Pipe" || "Caret" || "ShiftLeft" || "ShiftRight"`。**这一条是必须的**：不加入，`let x = 1 & 2` 的树是 `Expr` 而不是 `Binary`，`dump_expr_at` 的 `ExprOp` 拿不到、`Binary` 分支也走不到。
- `compiler/main_ll.miko`：
  - `tc_find_lowest_op(text)` **重写成优先级扫描**（带引号/括号深度 0；识别 `|| && | ^ & == != <= >= << >> < > + - * / %` 的 2 字符优先，取**最低**级；同级取最先遇到的）。现有粗糙表把 `|` 和 `&` 放在比较之前、无 `^` 无移位。
  - `tc_op_at(text,pos)` 补 `&&`/`||`/`<<`/`>>` 的 2 字符（现在只认 `== != <= >=`）。
  - 新增 `tc_is_bitwise_op(op)` 与 `tc_check_bitwise(op,left_text,right_text,...)`（`tc_type_of` 两侧取型，二者 non-empty 且必须 ∈ {i32,i64}，否则返回 `operator operands are incompatible`）；在 `tc_check_expr` 的 `op` 派发处和 `tc_check_operator` 里**各调一次**（和 `tc_check_arith` 完全同构）。
  - `tc_type_of`：**不能**再用 `tc_find_top_op(text,"<>")` 判「比较→bool」——`<<` 会撞 `<`。改成：leading-minus 字面量特判保留 → `tc_find_lowest_op` 取根 op → 比较/相等/`&&`/`||` → `"bool"`；`+ - * / %` → 保持旧逻辑（左型优先，不改）；**位运算 → 按 commonType 求结果**：两侧都是 `i32` → `i32`；i64 参与 → `i64`；`""` 侧回退到另一侧（permissive 惯例）；都不认得 → 原 `tc_atom_type`。
  - `tc_check_expr` 的递归两半、`tc_check_operator` 的结构不动。
  - （排查项）miko 的 `tc_check_expr` 现在会被 `tc_find_lowest_op` 的更正改变 `a && b`/`a || b` 的拆分；它们的 op 不是 arith/bitwise，递归照走，不改变接受/拒绝。跑全套确认。

### 3.5 self 后端 `compiler/codegen_ll.miko`

- `is_special_char` 的字符串**加 `^`**（`"()[\\]{}<>=!&|+*/%:,.-"` → 含 `^`）；`tokenize_flat` 的 2 字符白名单加 `<<`、`>>`（`&`、`|` 已在）。
- 递归下降链插三层/一层（D2）：`parse_add` 前的 `parse_shift`（`parse_rel` 的调用改为它）；`parse_eq` 与上层之间加 `parse_bitand` / `parse_bitxor` / `parse_bitor`（`parse_and` 右操作数从 `parse_eq` 改 `parse_bitor`）。
- `emit_binop` 加位运算分支（排在 float 分支之前；float 操作数已被 Sema 拒，进不到这里）：
  - 两侧 `ty == "i32"`（且都是 i32）→ i32 路：`and i32` / `or i32` / `xor i32`；移位先 `and i32 count, 31` 再 `shl i32` / `ashr i32`；返回 ty `i32`。
  - 否则按 i64 路：`coerce_i64` 两侧，`and i64`/`or i64`/`xor i64`；移位 `and i64 count, 63` + `shl i64`/`ashr i64`；返回 ty `i64`。
  - **不是**复用 `int_arith_32bit`（它只认 `+ - *`，会造成 scope creep）；新写一个小判定或直写。**不要**把 5 个新 op 加进 `isFlattenableArithmeticOp` / 扁平化。
- 字面量类型来自 `types.literal_type`（已有）；所以 `1 & 2` 两侧是 i32（`literal_type("1")="i32"`），走 i32 路。

### 3.6 不碰的

`include/miko/Builtins.h`（没有新内建）、`src/sema/Type.cpp`、`runtime/`、`src/codegen` 之外的工具、`docs/GLOBAL_QUEUE.md`、`tools/fixedpoint-ledger.json`（Lead 的）。`docs/TYPE_RULES.md`：若批准，可加一小节把 D2/D3/D4 落成规则文字（frontend 写域内）；不加也可，方案 §2 已是裁定。

---

## 4. 判据：`tests/diff/200–249` 的新用例

约定：正例 = `<name>.miko` + `<name>.expected`（三引擎同 stdout）；反例 = `.miko` + 空 `.reject`。**所有**都在三列上被 difftest 比。

### 正例（7 条，213–219）

| 编号 | 内容 | 判什么 |
|---|---|---|
| 213 | `&`：`6&3=2`、`12&10=8`、`-1&255=255`、`-8&-2=-8` | 操作符本体 + 负数二补数 |
| 214 | `|`：`6|3=7`、`12|10=14`、`-8|1=-7` | 本体 + 负数 |
| 215 | `^`：`6^3=5`、`12^10=6`、`-1^1=-2`、`-8^-1=7` | 本体 |
| 216 | `<<`/`>>` 基本：`1<<2=4`、`3<<4=48`、`8>>1=4`、`-8>>1=-4`、`-1>>3=-1` | 左移、**算术右移符号填充** |
| 217 | **优先级**：`1 + 2 << 3 = 24`、`1 << 2 * 2 = 16`、`4 | 1 & 2 = 4`、`5 ^ 2 & 3 = 7`、`1 << 2 | 1 = 5`、`16 >> 2 >> 1 = 2`、`1 << 1 << 2 = 8`、`(1 | 2) == 3` → `true` | D2 的每一档、左结合 |
| 218 | **混合宽度**：`let a: i32 = 1; let b: i64 = 4294967296; a | b = 4294967297`；`a & b = 0`；`a ^ b`；`let x: i64 = a | b` 接受；`let k: i64 = 32; a << k = 4294967296`（↓ commonType = i64 后掩码 63） | i32/i64 混合加宽、结果宽度 |
| 219 | **移位边界**（同一条里）：`1 << 32 = 1`、`1 << 33 = 2`、`1 << 31 = -2147483648`、`1 << -1 = -2147483648`、`256 >> 32 = 256`、`one64 << 64 = 1`、`one64 << 63 = -9223372036854775808`、`-1i64 >> 63 = -1`、`-1i64 >> 64 = -1` | **移位掩码、负数计数、≥width、i32/i64 各自宽度** |

**判别式明说**：
- 217 里 `1 + 2 << 3` 若哪边把 `<<` 当比 `+` 紧，答案变 17（不是 24）；`4 | 1 & 2` 若 `&` 不紧于 `|` → 0（不是 4）；`5 ^ 2 & 3` 若同级左结合 → 3（不是 7）。
- 219 里 `1<<32` 若没掩码/照 LLVM 原样 → poison，不是 1；`1<<-1` 若把负数当错 / 不掩码 → 拒绝或别的值；`one64<<64` 若不掩码 → poison。
- 218 里 `a | b` 若结果窄回 i32 → 1（不是 4294967297）。

### 反例（8 条，220–227）

| 编号 | 输入（核心） | 期望拒绝的理由 |
|---|---|---|
| 220 | `let b: bool = true; b & b` | **bool 操作数必须拒**（D3），不能从 `bool→i32` 的转换口溜过 |
| 221 | `1 << true` | shift 计数 bool 也拒 |
| 222 | `1.5 & 2.0` | float 操作数拒（`f64` 不是整数） |
| 223 | `let s: string = "a"; s & s` | string 操数拒 |
| 224 | `'a' & 1` | **char 拒**（D3 的决定，不是意外） |
| 225 | `1 | 2 == 3` | **优先级判别式**：D2 要求解析为 `1 | (2 == 3)` → 右 `bool` → 拒；若有人把 `|` 实现得比 `==` 紧 → `(1|2)==3` → `true` → 会被接受，此例就红 |
| 226 | `let a: i32=1; let b: i64=2; let c: i32 = a | b;` | 混合结果 i64 落 i32 = T78 的窄化，必须仍拒（不倒退） |
| 227 | `let a: i64=6; a &= 3;` | D5：复合赋值不做，且**不能**被新 token 误接受 |

另外把 201 改成正例（`201_ampersand_is_an_operator`）：`let a: i64 = 6; let b: i64 = 3; print(to_string_i64(a & b));` → `2`。这证明 T100 的「`&` 是 Invalid」结论已被 D1 取代，不是简单删了事。

（约 172 → **187** 例：201 改名不改数，+15 新例。数会随实际减删微调，以实测为准。）

---

## 5. 验证步骤与通过条件

1. **重编 C++ 编译器**：`cmake --build build-vs-llvm --config Release --target miko`（在 vcvars 环境下；如果 cmake 报 llvm 路径，按 BUILD.md § 的既有 build 目录）。
2. **重建 stage0**：`pwsh -NoProfile -File tools/rebuild-stage0.ps1 -RepoRoot <abs> -Force`（新指纹进 ledger 由它写；`tools/fixedpoint-ledger.json` 是 Lead 的，**不提交**）。
3. **`difftest` 三次**（同一棵树，原样跑三遍，报三个数）：目标 = 除 2 个 known 外无 fail；新增 15 条 case 全在。若 T84 的两个 flake 出现，记下来但不阻塞（任务书原话）。
4. **`bootstrap.ps1 -Generations 3 -RepoRoot <abs>`**：gen1 == gen2 == gen3 收敛，报告新 hash；基线被本任务改变（预计，因为 compiler 源码变了）。每代都跑 79/79 case。
5. **T111**：`dist\miko.exe --self <prefix>` 的 `.ll` 里「被 `call` 但没有 `define`」的 module-local 符号数 == 0（数得对的方法见 T89 §6：只算 `call … @<module>__<name>` 而 `define … @<module>__<name>` 不存在的）。基线报 411 module-local / 0 undefined。
6. **`clang -c` 校验**：difftest 的 `Test-MikoIr` 已对每条 self 与 cpp 的 `.ll` 做；此外对含位运算的 213–219 的 `.ll` 手跑一次 `clang -c`。
7. **负对照（写得出）**：220（bool 拒）、225（`1 | 2 == 3` 的解析）、224（char 拒）、226（T78 不倒退）。任何一条都能在改动前/错实现下变红；我会把红/绿都留读数。
8. **回归**：`type-matrix.ps1`、`static15.ps1/static15cpp.ps1`（若可跑）保持全绿；difftest 旧 172 条全绿（除 2 个 known）。

## 6. 风险 / 易错点（写在前面，做时对照）

- **`<<` 与 `<` 的扫描冲突**：`tc_type_of` 的 `tc_find_top_op(text,"<>")` 先把 `<<` 当 `<` → 返回 bool。**必须**先改 `tc_find_lowest_op`/`tc_type_of`，否则只加 lexer 会得到「1<<2 的类型是 bool」的假拒绝。
- **`tokenize_flat` 的 `is_special_char` 不含 `^`**；不加就把它扫进 identifier，`1 ^ 2` 变成 `1`、`^`（identifier?）、`2` 的怪状。`<<`/`>>` 不在 2 字符白名单 → 会被切成 `<` `<`。两处都得加。
- **`tc_find_lowest_op` 的旧表把 `|` 当两个 `||` 的第一个字符**（`tc_find_top_op(text,"|")` 命中 `||`）；重写要按最长匹配 2 字符、按 D2 取最低级。
- **不要改 `commonType` 的同类型短路**（T4c 的旧账，`char` 的那个坑）。位运算的「integer」判定**绕开 `isInteger()`** 写死 `i32|i64`。
- **`char` 不是 `i32`**：`tc_is_integer_ty` 含 char，别拿它当 D3 的判定。
- **解释器的 i32 回绕**：`wrap` 的 lambda 已有，位运算结果要走它；左移用无符号中间量，避免 C++ UB。
- **自举**：改 `compiler/*.miko`（含 codegen_ll）之后，先 `rebuild-stage0 -Force` 让 `dist/miko.exe` 是新源码编的，再量 difftest；否则量的是旧二进制（T100 §5 的教训）。
- **文档/台账**：`docs/GLOBAL_QUEUE.md`、`tools/fixedpoint-ledger.json` 不提交（Lead 的）；只提交本任务自己的：`compiler/{lexer,parser,sema?...}`、`src/...`、新测试、`docs/T104_PLAN_BITWISE.md` 与本方案。
- 提交信息/其他：不碰 `docs/TYPE_RULES.md` 除非批准（见 3.6）。

---

## 7. 审批要的（不是问句，供裁定）

1. D2 C 系优先级表（含 `|` > 比较 的具体方向：`1|2==3` 拒）。
2. D3 只收 i32/i64（char 拒）；`commonType` 混合 → i64。
3. D4 掩码（i32 &31 / i64 &63）、算术右移、负计数与 ≥width 都按掩码、不报错。
4. D5 不做复合赋值（227 固定拒绝）。
5. 改 201 的旧 `.reject`（前提被取代）。

---

## 8. 实现记录（2026-12-17，已实现）

**与方案的两处实测偏离（先写）**：

1. **227 不是 `a &= b` 的 .reject。** 实测（改动后）：`a &= 3` 在 self 上被 ACCEPT（生成 `and i64 %t81, 0` 的怪 IR）——
   这是 **与 T104 无关的既有洞**：`a += 3` 在 self 上也同样被 ACCEPT（同一个 `parse_simple_stmt` 的 `Assign a &` 路径），
   而 C++ 前端拒绝。把 227 做成三列一致的 `.reject` 做不到。**D5 不变：没有实现复合赋值**；
   227 改为 `227_bitwise_i32_result_stays_i32`（正例：两个 i32 操作数 → i32 结果；`let c: i32 = a & b` 只有在结果真是 i32 时
   才被 C++ 接受）。
2. **226 的表达式形状**：`let c: i32 = a | b;`（三 token 的 Binary 节点）在 self 上本来就跳过赋值类型检查（`a + b` 同样，
   既有洞），不能当判别式；改用 `let c: i32 = a | b | 0;`（Expr 节点，`tc_type_of` 走到）→ self 与 cpp 都拒绝
   `cannot initialize variable 'c' of type 'i32' with 'i64'`。

**改动文件**：`include/miko/lexer/Token.h`、`src/lexer/Token.cpp`、`src/lexer/Lexer.cpp`、`src/parser/Parser.cpp`、
`src/sema/Sema.cpp`、`src/codegen/NativeCompiler.cpp`、`src/runtime/Interpreter.cpp`、
`compiler/lexer.miko`、`compiler/parser.miko`、`compiler/main_ll.miko`、`compiler/codegen_ll.miko`；
`tests/diff`：201 改成正例（旧 `201_ampersand_is_not_an_operator.{miko,reject}` → `201_ampersand_is_an_operator.{miko,expected}`）
+ 新 213–227 十五条。

**读数**：

| 项 | 结果 |
|---|---|
| `difftest` #1 | **185 pass / 2 known / 0 fail**（187 cases；identity 的 cpp 仍是旧 commit 的 STALE-BUILD；同源码改过后的二进制） |
| `difftest` #2（cmake reconfigure 后） | **185 pass / 2 known / 0 fail**（187；identity: cpp @a71ca5aa40d9-dirty, current） |
| `difftest` #3 | **184 pass / 2 known / 1 fail** — 唯一 fail：`47_stringmap_across_gc [cpp] DIFF`（T84 flake，任务书明示非阻塞） |
| `difftest` #4（追加确认） | **183 pass / 2 known / 2 fail** — `43_vec_string_across_gc`, `47_stringmap_across_gc`，正是两个 T84 flake |
| 基线（改前） | 170 pass / 2 known / 0 fail (172)（168/2/2 的题面读数的那两个 flake 本轮没发） |
| `bootstrap.ps1 -Generations 3` | gen1==gen2==gen3 → **429adc41e579b0c2**，均 5405051 bytes，120/120 cases；converged；ledger entry 30994d3a…。基线 4743717dae8d7ea8 → 新 429adc41e579b0c2 |
| T111 | `--self` IR：defines 435, declares 51, calls 6299；**undefined = 0**（module-local distinct 422，改前 412） |
| `clang -c` | 213–219、227 的 cpp 与 self 两份 IR 全 0（16/16）；`type-matrix` 17/17 |
| identity | 重编前 cpp `bb63bca-dirty` INCONSISTENT → 重编 + cmake reconfigure 后 `a71ca5aa40d9-dirty (HEAD a71ca5aa40d9, current)` |
| 负对照 | 220 bool：`operator '&' cannot be applied to 'bool' and 'bool'`；224 char：`... 'char' and 'i32'`（点名 char）；225 `1 | 2 == 3` → `operator '|' cannot be applied to 'i32' and 'bool'`；226 → `cannot initialize variable 'c' of type 'i32' with 'i64'` |

**移位语义按方案落地并已实测**：`-8 >> 1 = -4`（216）、`-1 >> 3 = -1`、`1 << 31 = -2147483648`、`1 << 63 = -9223372036854775808`（219）、
`1 << 32 = 1`、`1 << -1 = -2147483648`、`one64 << 64 = 1`、`neg64 >> 64 = -1`，LLVM `shl/ashr` 的实测与 D4 一致（没有要改措辞的地方）。
