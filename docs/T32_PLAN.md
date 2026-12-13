# T32 方案：C 后端的树消费契约破裂

**这一份只出方案，零代码改动。** 每一条都给实测出处，能被我自己的读数反驳。

T32 是 release blocker，第一优先级。缺陷本体是：**C 后端（`codegen_c.miko`）消费的树，与 parser 产出的树，是两个不同的格式。**
`parser.miko` 在 2026-11-27 11:39 给节点加了位置后缀，`codegen_c.miko` 最后改动是 11:39 之前的 10:51，**没有跟上**。

---

# 一、`@N` 是什么，有几个读者（问题 1）

## 1.1 它是什么

`parser.miko` 在节点行尾追加 `" @" + 行号`，让位置随树传播，而不是事后从 token 序数反推。

生产者两处，共 **17 个发射点**：

| 函数 | 位置 | 作用 |
|---|---|---|
| `pos_suffix(line)` | `parser.miko:323-328` | 语句级节点：返回 `" @N"` 或 `""` |
| `expr_line(indent, prefix, text, line)` | `parser.miko:238-...` | 表达式节点：`payload = prefix + text`，再追加 `" @N"` |

`pos_suffix` 的调用点（`parser.miko`）：`:334` let/const、`:357` Return、`:365` If、`:388` While、`:401` For、`:411` Assign、`:438` 表达式语句、`:465` **Param**、`:485` **Function**、`:510` Struct、`:534` Enum。

`expr_line` 的调用点：`:276` ExprOp、`:298` Expr、`:302` **Callee**、`:308` Expr、`:310` **Binary/Left/Right**、`:313` 通用前缀。

**它是树的正式内容，不是打印装饰。** `build-vs-llvm/bootstrap/bootstrap_functions.ast` 原文：

```
Program
  Function add @1
    Param a: i32 @1
    ...
```

## 1.2 有几个读者

官方 API 在 `ast.miko`：`line_pos`（`:34`）、`strip_pos`（`:59`）。

**实测全部读者**（`Select-String` 扫 `compiler/*.miko`）：

| 读者 | `strip_pos`/`line_pos` 调用 | 认识 `@N`？ |
|---|---|---|
| `codegen_ll.miko` | `:146` `:891` `:1053` `:1113` `:1363` `:3789` | **是**（6 处） |
| `main_ll.miko`（诊断） | `:1166` `:1167` `:2396-2411` `:2760` `:2856` | **是** |
| **`codegen_c.miko`** | **0 处** | **否** |
| `sema.miko` | 0 处 | 不消费（它读结构标记，不读表达式文本） |

**`codegen_c.miko` 里 `@`、`strip_pos`、`line_pos` 零出现。**

## 1.3 根因：一句没人验证的普遍断言

`ast.miko:25-27` 原文：

> **Every reader of the tree goes through strip_pos**, so the nodes a backend sees are byte-identical to what they were before positions existed - that is what keeps the emitted IR unchanged.

**这句是假的。** `codegen_c` 就是那个不经过 `strip_pos` 的读者。

**这是两天无人发现的直接原因**：设计上声明了一条不变量（"每个读者都剥"），而没有任何机制检查它。**一句写在注释里的全称断言，恰好是唯一不会被编译器发现的那种错误。**

---

# 二、枚举而非抽样：还有多少种概念漏进 C（问题 2）

方法两条，互补：

* **集合差**：把 `parser.miko` 产出的节点前缀，与 `codegen_c.miko` 的分派前缀做机械化差集（不靠肉眼）。
* **受控实验**：复制 `compiler/` 到 `out/t32/probe/`，**只**把 `pos_suffix` 的返回值和 `expr_line` 的追加改成空串，其余一字不改，跑同一源，对比产物。

## 2.1 类别 A：**`@N` 家族**（一处改动全部消失）

受控实验结果（`--run` 输出里 `@\d` 的行数）：

```
有 @N: 138 行
无 @N:   0 行
```

同一实验里，以下**全部**同时消失：

| # | 现象 | 有 `@N` | 无 `@N` |
|---|---|---|---|
| A1 | 标识符被污染 | `static long long add @1(` | `static long long add(` |
| A2 | **类型名泄漏** | `i32 @1 a, i32 @1 b` | `long long a, long long b` |
| A3 | 表达式被污染 | `total = total + k @4;` | `total = total + k;` |
| A4 | 条件被污染 | `while (total @7 > @7 0 @7)` | `while (total > 0)` |
| A5 | **token 误吞** | `printf("...", (long long)(total ) @));` | `printf("...", (long long)(total));` |
| A6 | **`unknown` 当类型** | `unknown result @6 = add ( 10 , 20 ) @6;` | `long long result = add(10, 20);` |

**A2 与 A6 是关键，因为它们推翻了"这是第二处缺陷"的判断** —— 见 §五。

**A5 的机制**（这是最危险的一条，也是"不许输出后正则删"的依据）：
C 生成器按 token 扫描表达式文本，遇到 `@` 开始一个新 token 并消费 `@N`，**顺手把紧跟其后的 `)` 或 `]` 也吃掉了**，然后在 `@N` 之后补打一个。所以：

```
bootstrap_array_assign.c:140   long long nums @2[] = {  10 , 20 , 30 , 40 ] @ };
                                                             ↑ { 被 ] 关闭
bootstrap_args.c:142           const char* first @4 = miko_str_concat(argv[(0 ) @), 1]);
                                                                          ↑ @) 而不是 ]
```

**括号已经错位。事后删除 `@N` 无法恢复** —— 原文里被吃掉的 `)` 不在删除对象里。

## 2.2 类别 B：**独立的第二处缺陷**（`@N` 修好也不会好）

同一次受控实验里**依然坏**的：

```
138: int main(int argc, char** argv) {        ← @N 已消失
139:     long long total = 0;                  ← 正确
140:         total = total + k;                ← for 循环骨架消失，k 从未声明
141:     }                                     ← 游离右括号
142:         7;                                ← const 声明变成裸初值语句
143:     while (total > 0) {                   ← 正确
144:         total = total - 1;                ← 正确
145:     }
146:     printf("%lld\n", (long long)(total));  ← 正确
147:     return 0;
148: }
```

集合差给出的缺分派清单（11 种）：

```
✗ For   ✗ Header   ✗ ForInit   ✗ ForCondition   ✗ ForStep
✗ Body  ✗ ExprStmt ✗ Assign     ✗ ExprOp         ✗ Callee   ✗ Const
```

**按"缺失是否有害"分三类**，这是枚举之后必须做的一步：

| 类 | 节点 | 判定 | 依据 |
|---|---|---|---|
| **有害** | `For` `Header` `ForInit` `ForCondition` `ForStep` | **循环整体丢失**，body 语句被提升为外层语句，循环变量未声明 | 上表 140-142 行 |
| **有害** | `Const` | 声明退化为裸初值语句 `7;` | 上表 142 行 |
| 冗余（可安全跳过） | `Body` `ExprStmt` `ExprOp` `Callee` `Assign` | 信息在父行或子行里已有；`Assign` 经 `Expr` 兜底输出正确 | 同上，`total = total - 1;` 正确 |

**关键补充：`For` 与 `Const` 是潜伏缺陷，不解释 bootstrap 的红。**
实测 `compiler/*.miko`：

```
'for let' 出现次数 = 0
'^\s*const' 出现次数 = 0
'^\s*let ' 出现次数 = 2029
```

**编译器自己全用 `while` 和 `let`。** 所以 25 条红测试里**没有一条**是 `For`/`Const` 造成的。
它们只会在用户程序里发作 —— **这是"枚举"才能拿到、而"跑红的那条车道"永远拿不到的东西。**

---

# 三、改哪一侧（问题 3）

## 3.1 两个方向的成本与三引擎影响

| | (a) parser 有条件不写 `@N` | (b) C 生成器 token 层跳过 `@N` |
|---|---|---|
| 改动面 | `parser.miko` 加开关 + 17 个发射点改成条件 | `codegen_c.miko` 的行入口与表达式入口加剥离；或 `ast.miko` 加一个 `strip_all_positions` |
| 修好类别 A | 是（受控实验已证：138→0） | 是（需覆盖行入口**与**表达式入口两处） |
| 格式数量 | **两个**（有位置/无位置） | **一个** |
| 对 T19 诊断的影响 | **会损失位置** —— `@N` 正是 T19 为改善诊断加的 | 不损失 |
| 三引擎影响 | 开关由谁决定？parser 不知道自己在为哪个后端解析，**必须由调用方传** | 无（只动 C 后端内部） |
| 漏一个消费者的后果 | 旧消费者拿到无位置树，静默少诊断 | 再坏一次（但只有一个消费者） |

## 3.2 建议：**(b)**，理由三条

1. **`@N` 是 T19 的成果，不该为了迁就一个没跟上的消费者而退回去。** 用 (a) 等于说"诊断不如 C 后端重要"。
2. **两个格式并存 = 每个未来消费者都有一次选错的机会。** 这与 T19b 的教训同型（一个脆弱的默认值被固化）。
3. **三引擎一致性是硬约束。** (a) 需要一个 parser 层面的开关，而 parser 被两个后端共用；任何"按后端切换树格式"的设计都会让"同一份源在三个引擎上看到不同的树"。

## 3.3 (b) 的落地必须分三块，每块单独验证

| 块 | 内容 | 修好的判据 |
|---|---|---|
| **B1** | `@N` 从**行入口**剥离（标识符、类型、语句） | `A1 A2 A3 A4` 消失 |
| **B2** | `@N` 从**表达式文本**剥离（`@N` 可能不在行尾，且 token 扫描会误吞） | `A5` 消失：括号平衡 |
| **B3** | `For`/`Const` 分派 | 类别 B 消失 |

**B1 与 B2 不能合成一次验证**：`A5` 是 token 层误吞，`A1-A4` 是文本污染，**两者失败的证据不同**（前者看括号平衡，后者看 token 内容）。合成一次就看不出是哪一个修好了。

**B3 必须在 B1/B2 之后单独提交**：它不解释任何现有红测试（§2.2 末尾），把它和 B1/B2 混在一起会让"哪条测试因何变绿"失去归因。

## 3.4 "不能这么做"清单

| 不能做 | 为什么 |
|---|---|
| **输出后正则删 `@N`** | 被吃掉的 `)` / `]` 已不在删除对象里，括号错位不会恢复（§2.1 A5） |
| 只改行尾剥离（只调 `ast.strip_pos`） | `strip_pos` 只处理**行尾**后缀；`add @1(` 的 `@1` 在拼接后位于**行中**，`strip_pos` 对它无效 |
| 把 `@N` 从 parser 全局删掉 | 会同时拿掉 LLVM 后端与诊断的位置信息（6+5 处读者依赖它） |
| 一次改 B1+B2+B3 然后一起看结果 | 违反"25 条一起变绿不可接受" |

---

# 四、为什么两天没人发现，怎么防（问题 4）

## 4.1 三个并存的原因

1. **注释里的全称断言**：`ast.miko:25` 写"every reader goes through strip_pos"。**没人验证它，因为它读起来像事实。**
2. **车道太慢**：整条 bootstrap C 车道 2183 秒。**一个 36 分钟的检查，没有人会在改 parser 后顺手跑。**
3. **缺陷在自己的测试里不可达**：`For`/`Const` 在编译器源码里出现 **0 次**，所以唯一会跑到 C 后端的车道**永远碰不到它们**。

## 4.2 廉价哨兵：**1.5 秒**

实测（`miko compiler/main.miko --run` + 期望正则）：

```
耗时 = 1526 ms
正则 'long long add.*long long a, long long b' → False（今天）
```

把它做成两条，**都不编译、不链接**：

| 哨兵 | 断言 | 耗时 |
|---|---|---|
| **S1** | 生成的 C 里**不含 `@`**（一个字符级断言） | ~1.5s |
| **S2** | `long long add.*long long a, long long b`（现有正则，已在 CI 里） | 同上 |

**S1 是目前唯一能一次抓住整个类别 A 的判据**，而且比 24 条 `_c_*` 测试加起来更快。它不替代它们，它是"改 parser 后 2 秒内知道有没有搞坏 C 后端"的那道闸。

## 4.3 机制要求（不只是哨兵）

**"改 `parser.miko` 必须跑 S1"要变成机械约束，不能靠人记得。**
最便宜的实现：把 S1 挂成 `miko_bootstrap_functions_codegen_c_run` 的**兄弟测试**（同一次 `--run`，多一个断言），这样它天然在 ctest 里，且与现有测试共享进程。**不新增车道。**

## 4.4 一条更普遍的教训

**一个格式有两个以上消费者时，"我改格式"必须伴随"列出全部消费者"。**
T19 这轮已经因为同类问题踩过两次（`dwarfcheck.ps1:105` 是 self 而非"C++ 或 self"；两个同名 `miko.exe` 的 CLI 形态）。
T32 是第三次，而且这次代价是 25 条测试红。

建议写进工程约定：**改动 AST 行格式时，提交消息必须列出读取该格式的每一个文件与行号** —— 与 T19 第 3 步爆炸半径表同一形态。

---

# 五、`i32` 与 `unknown`：不是第二处缺陷（问题 5，**与立项时的判断相反**）

## 5.1 立项要求的说法

> 即便去掉 `@N`，`i32` 也不是 C 类型。这说明生成器还有第二处没跟上（类型名映射），不只是定位标记。**两处必须分开列出、分开修、分开验证。**

## 5.2 实测：`map_type` 本来就正确

`codegen_c.miko:300-314`：

```
fn map_type(ty: string): string {
    if ty == "i32" || ty == "i64" || ty == "long long" { return "long long"; }
    if ty == "bool"  { return "int"; }
    if ty == "string"{ return "const char*"; }
    if ty == "char"  { return "char"; }
    return ty;                      ← 默认原样返回
}
```

**`i32` 在第一行就被映射成 `long long`。**

那 `i32 @1 a` 怎么来的？`Param` 处理（`codegen_c.miko:1263-1266`）：

```
let colon2 = find_char(line, 0, ':');
let name2 = substring(line, 6, colon2 - 6);
let ty2   = substring(line, colon2 + 2, len(line) - colon2 - 2);
params = append_param(params, name2, ty2);
```

`Param a: i32 @1` → `ty2 = "i32 @1"` → **不等于 `"i32"`** → `map_type` 走默认分支原样返回。
（且此处**根本没调 `map_type`**，`ty2` 直接进 `append_param`。）

## 5.3 对照证据：`let` 为什么是好的

`parser.miko:338` 发 `Type` 行时**不调 `pos_suffix`**：

```
out = append_str(out, ast.line3("Type " + type_result.text));
```

所以 `Type i64` 不带标记 → `pending_type` 干净 → `let total: i64` 输出 `long long total`。
**同一份产物里 `let` 对、`Param` 错，差别只在 `@N`。**

## 5.4 决定性实验

受控实验（§2.1）里 `A2`：

```
有 @N:  static long long add @1(i32 @1 a, i32 @1 b)
无 @N:  static long long add(long long a, long long b)
```

**一行 `pos_suffix` 的改动同时修好了 `i32`。** 所以 `i32` 不是独立缺陷，是 `@N` 的下游后果。

`unknown` 同理，`A6`：

```
有 @N:  unknown result @6 = add ( 10 , 20 ) @6;
无 @N:  long long result = add(10, 20);
```

## 5.5 但有一条**真独立**的残留，必须单独记

无 `@N` 时，`--run` 的诊断输出里仍有：

```
ExprType unknown for add ( 10 , 20 )
```

这是 `infer_c_expr_type` 不认用户定义函数的签名（它认识内建函数与前缀形态）。**它不影响本次产物**，因为 `let` 没有 `Type` 行时 `pending_type` 默认 `long long`，恰好对。

**但它是一个真缺陷**：若 `let s = somefn()` 而 `somefn` 返回 `string`，C 会声明成 `long long s`。
**建议立为 T35**（C 后端的表达式类型推断不认识用户函数签名），**不并入 T32** —— 理由与 T19 的 A/B 裁定同型：并进来会让归因变复杂。

## 5.6 结论

| 立项时的判断 | 实测 |
|---|---|
| `@N` 泄漏是缺陷 1 | **成立** |
| `i32` 未映射是缺陷 2（独立） | **不成立** —— 是缺陷 1 的下游 |
| `unknown` 是缺陷 2（独立） | **不成立** —— 是缺陷 1 的下游 |
| （未列出） | **缺陷 2 其实是 `For`/`Const` 缺分派**，且它是潜伏的 |

---

# 六、判据与归因表（按立项要求）

**"25 条一起变绿"不可接受。** 分三组报，每组给出"因何而绿"。

| 组 | 判据 | 预期由哪一块修好 | 今天的读数 |
|---|---|---|---|
| **G1** | 生成的 C 不含 `@`（S1） | B1+B2 | 138 行含 `@` → RED |
| **G1** | `miko_bootstrap_functions_codegen_c_run` 的期望正则 | **B1 单独** | **RED**（实测 False；受控实验无 `@N` 时 True） |
| **G2** | `*_c_syntax` 一族（clang 只做语法检查，不链接） | B1+B2 | 待测 |
| **G3** | `*_c_e2e` 一族（链接并运行） | B1+B2（`For`/`Const` 不参与，编译器源码无此二构造） | 待测 |
| **G4** | 用户程序里的 `for` / `const` 能正确生成 | **B3 单独** | RED（实测 `feat2`） |

**G4 不是现有任何测试的一部分，需要新建。** 它的夹具必须包含 `for` 与 `const`，而**编译器源码里没有这两种构造**，所以这是唯一能覆盖 B3 的判据。

## 6.1 每一步的"部分绿、部分仍红"预期

| 完成 | 应绿 | 应仍红 |
|---|---|---|
| B1 | `functions_codegen_c_run`、S1 的部分 | 含表达式 `@N` 的用例、G4 |
| B1+B2 | S1、G1、G2 | G3 的链接与运行、G4 |
| B1+B2+B3 | 全部 | — |

**若 B1 之后 S1 就全绿，说明 B2 没必要** —— 那要回头修改本方案，不能默默保留 B2。

---

# 七、我不知道的（必须由测量补上，不许推断）

1. **`*_c_syntax` 一族今天各自红在哪一行** —— 24 条测试我只看了产物，没逐条跑。
2. **B1 的确切入口点**：`codegen_c` 有多个行读取处，我不确定是否全部经过同一个函数（`codegen_ll` 有 6 处各自调 `strip_pos`，`codegen_c` 可能同样分散）。**这决定了 B1 是一处还是多处改动。**
3. **`@N` 是否可能出现在行中而不仅是行尾**（除拼接之外）：`Expr total = total + k @4` 是行尾；`add @1(` 是拼接结果。需确认是否有第三种。
4. **`Assign` 经 `Expr` 兜底**这一条我只在 `feat2` 里验证过，没有在大产物里逐例确认。

**这四条都不写进判据，只写进"下一步先测什么"。**

---

# 八、执行结果（实施后补记，2026-11-30）

**这一节是回填，不是预测。** 上面的 §一~§七 保持原样，包括我写错的地方。

## 8.1 B2 被删除 —— 早先的设计冗余了

**原设计**：B1 剥行入口、B2 剥表达式文本，两块分开验证。理由是"`@N` 也会出现在子串里"。

**实测推翻**（B1 落地后立即验证，真树）：

```
文件            .c 行数   @N（B1 后）   @N（改前）
parser              725        0            385
lexer               508        0            230
sema                361        0            153
type                325        0            119
main                179        0             28
codegen_c          1563        0            980
合计                            0           1895
```

**机制**：`@N` 在 `codegen_c` 读行时**一律位于行尾** —— parser 每节点写一行、后缀最后追加。输出里那些行中的标记（`add @1(`、`i32 @1 a`）是 `codegen_c` **自己截子串**造成的，行干净了子串自然干净。所以下游那几十处 `trim_spaces(substring(expr, ...))` 不需要各自处理。

**B2 已从方案中删除，没有实施。** 留这一段是因为：知道行中标记存在的人，会合理地预期需要一个 B2。不写下来，下一个人会重新设计一遍。

## 8.2 判据 A（真树，非探针副本）

被测物 `compiler/` @ `54686d9`，由 `build-vs-llvm/Release/miko.exe`（06:02:18，编自 `725c92d`）解释执行。
**数的是 `.c` 文件。** `--run` 无参会打印 AST dump（117 行含 `@N`，合法），按全部输出数永远不可能到 0。

clang `-fsyntax-only`：`sema`/`type`/`main`/`codegen_c` = 0；`parser`/`lexer` = 1（T39，见 8.4）。

## 8.3 判据 B（三态对照，同一夹具、同一二进制）

三个 git worktree，同一份 `CTestTestfile.cmake` 只换 `SOURCE_DIR`：

| | W0 `out/wt-pre` | W1 `out/wt-b1` | W2 `out/wt-b1p` |
|---|---|---|---|
| `codegen_c.miko` 取自 | `76fe668`（无 B1） | `681fd6f`（B1） | `54686d9`（B1+原型） |
| 结果 | **1/18** | **15/18** | **16/18** |

- **14 条由 B1 转绿**；
- **1 条（`codegen_c_c_syntax`）由 `54686d9` 转绿**；
- **2 条（`lexer_c_syntax`、`parser_c_syntax`）仍红 ⇒ T39**；
- **未知 0 条。**

`codegen_c_run` 在 W0 就是绿的 —— 它是"grep 解释器 stdout"的那一族（T38 已认定断言太弱），**它绿不代表 C 对，不能算作修复的功劳**。

## 8.4 T39 的证据比立项时更强

两条红的 40 条 error **全部**属于"外来函数声明缺失/失配"这一族：

```
19x  too many arguments to function call, expected 3, have 4     append_token
 4x  call to undeclared function 'append_str'                    ← 不在原型表
 3x  call to undeclared function 'parse_block'                   ← 不在原型表
 1x  call to undeclared function 'number_text'                   ← 不在原型表
 1x  conflicting types for 'number_text' / 'parse_block'         ← 隐式声明先入
  + 级联：int 转指针、ParseResult 初始化自 int
```

**一张表同时以两种方式失效：写错的（`append_token` 3 vs 4）和漏写的（三个函数根本没进表）。**
`54686d9` 给 `strip_pos` 补的正是"漏写"这一类 —— 这本身就是 T39 的一次发作（B1 引入 `ast.strip_pos` 调用后，`codegen_c` 自编立刻断）。

**一个值得记住的现象**：缺一条原型不是"缺一个功能"，是**一个类型静默变错** ——
`let line = strip_pos(...)` 推断成 `unknown`，生成 `unknown line = ...`，于是 `line` 从未声明，后面 15 处使用全部失败。

## 8.5 预测与实测的差（我错了，记下来）

**原预测**（§六）："`main/type/codegen_c` 三条 syntax 绿，`lexer/parser/sema` syntax 与**全部 e2e** 仍红。"
**实测**：只有 2 条红，e2e 大多绿。

**错在方法**：我用**机制族**外推（"`append_token` 错配 ⇒ 链接失败 ⇒ 所有 e2e 红"），而没有问"**这个源文件是否调用了那些失配/缺失的函数**"。

- `lexer.miko` 调 `append_token` 36 次 ⇒ 红
- `parser.miko` 调 `append_str`/`parse_block`/`number_text` ⇒ 红
- `sema.miko` 一次都不调 ⇒ **绿**（我预测它红）
- e2e 的夹具是**小示例程序**，不含 lexer ⇒ 碰不到失配函数 ⇒ 绿

**教训：把"缺陷存在"当成"缺陷在每条车道上都发作"，是把发作面当成了缺陷本身。**

## 8.6 §七 那四个"不知道"，现在的答案

1. `*_c_syntax` 今天红在哪一行 → **8.4 给了逐类计数**。
2. B1 是一处还是多处 → **8 个入口 / 4 个函数**（`line_at` + 4 处 inline + 1 行 import），不是十几处，也不需要重议 (b)。
3. `@N` 是否有第三种位置 → **没有**；只有行尾与拼接两种，且拼接是 `codegen_c` 自己造成的。
4. `Assign` 经 `Expr` 兜底 → **未在大产物里逐例确认**，仍然只是小例证据。**这一条我不改口。**

## 8.7 一个实施中的自伤与它的教训

我第一次编辑原型字面量时，把 `\n` 写成了**真换行**。miko 的字符串可以跨行，于是它静默生成了一行合法 C —— **编译过、测试过、看起来全对**。只有读 diff 才看得见。

**这是本项目第 N 次"工具没报错不等于对"，但形态是新的：语法上合法的输入产生了语义上意外但恰好可用的输出。** 这类错误不会被任何门禁抓住，只有 diff 能抓。
