> **状态（2026-11-30）**：已完成，本文仅作历史记录。
> 方案已实施完毕：`tools/stdlib-diff.ps1` 实测 `pass=10/10 real-defects=0`，能力边界声明在
> `docs/STDLIB_API.md`。正文保留当时的表述，包括 `unknown type 'vec'` 等**已过期**的诊断原文
> （§2 第 2 条正是建议改这个措辞，已照做）。不要把正文当作当前行为的断言。

# T3 方案：P0 标准库自举收口

**性质**：只做方案，本轮不改代码。
**基线**：工作树 HEAD `79c7bac`（T1 前端 span 提交）+ 未提交的 P0 实现（`compiler/main_ll.miko` +411、`compiler/codegen_ll.miko` +45、`tools/stdlib-diff.ps1` +54）。
**实测工具**：`build-vs-llvm/Release/miko.exe`（C++ 前端 + LLVM）与由当前源码重生的 `dist/miko.exe`（sha256 `D86D5C42B2C8EC3E`）。
**状态**：待 Team Lead 审核。

---

## 0. 一句话结论（含一条与派发前提相反的实测）

**P0-STD-004 与 P0-STD-001 已经被在途实现修好了，不需要新写代码。**派驻信里"4 条真缺陷全在自举后端"的读法，我复现后是 **1 条真缺陷 + 3 条仪器假象**：

| 用例 | 派发信的读法 | 我的实测 | 依据 |
|---|---|---|---|
| `example_std_string` | self FAIL | **exit 0，`success`，拼入 1/22 个函数** | `out/stdlib-diff/logs/example_std_string/self.ll.ll` 含 `@core__upper` |
| `import_string` | self FAIL | **exit 0，`success`，拼入 1/22** | 含 `@core__starts_with`，不含 `split`/`join` |
| `import_unused` | self FAIL | **exit 0，`success`，拼入 0/22** | 整个 `Module core` 段未发射 |
| `vec` | self FAIL（003） | self FAIL（**前端** `unknown type 'vec'`） | 见 §2 |
| `len_i64` | 无缺陷 | 无缺陷 | 三引擎一致拒绝 |

**三条假象的根因是同一个 harness 缺陷**：`tools/stdlib-diff.ps1:132-134` 把 `self.ll`（带扩展名）当**前缀**传给自举编译器，而 `main_ll.miko:2913` 的 `compile_file` 写的是 `output_prefix + ".ll"`，实际落盘 `self.ll.ll`；随后 `:96` 的 `Test-Path $irPath` 查的是 `self.ll` → **永远 False → 永远 FAIL**。C++ 侧用 `-o <完整文件名>` 所以不受影响，这解释了"只有 self 列红"。

我用一份临时副本验证过（`out/probe-stdlib-diff.ps1`，只改这一个路径口径）：

```
Case               Expected Interp CppLLVM SelfLLVM Status
example_std_string pass     PASS   PASS    PASS     PASS
import_string      pass     PASS   PASS    PASS     PASS
import_unused      pass     PASS   PASS    PASS     PASS
len_i64            fail     PASS   PASS    PASS     PASS
vec                pass     PASS   PASS    FAIL     FAIL
stdlib-diff: pass=4/5 real-defects=1
```

⇒ **T3 的真实工作量不在"补模块 lowering"，而在：修仪器、把 `vec` 按能力边界表达、后缀感知、接门禁、把对抗样例入库。**

---

## Q1 可达性闭包的判据

### 1.1 实现现状（逐函数复核，`main_ll.miko:2474-2909`）

| 步骤 | 位置 | 行为 |
|---|---|---|
| 分段 | `imp_segments` `:2630` | 扫 AST 文本，**缩进 ==2** 的行是顶层节点起点；`Pub`/`StructVisibility`/`EnumVisibility` 记为 pending，归属**下一个**片段；片段结束于其后第一个**非空且缩进 ≤2** 的行。产出一行 `kind|name|start|end`（end 独占）。`kind` = `F`（Function）或 `D`（Import/Struct/Enum/Const）。空模块返回 `""`，**形状不认识返回 `"*"`**。 |
| 名字表 | `imp_module_names` `:2691` | 每个 `F` 一行函数名。miko 无重载（`nr_param_counts` 按 `name\|count` 一函数一行），故名字在模块内 1:1。 |
| 种子 | `imp_reachable` `:2780` | `scan = prior`（= 已拼接的模块文本 + `Module program` 段 + 主树）。**随后把所有 `D` 片段文本也追加进 `scan`**，使 `const` 初始值里的调用能成为种子。 |
| 闭包 | 同上 `:2797-2817` | 反复遍历：若某 `F` 的名字在 `scan` 里作为**完整标识符**出现且未保留 → 保留它、把它的片段文本追加进 `scan`、置 `growing`。直到不增长。 |
| 安全阀 | `imp_calls_resolve` `:2755` / `imp_body_calls_resolve` `:2734` / `imp_call_token_ok` `:2715` | 对**每个已保留函数体**的每条 `Call <token> ( …` 判定 token 是否可放置；任一不可放置 → 返回 `"*"`。 |
| 发射 | `imp_selected_text` `:2828` | 所有 `D` 片段一律保留；`F` 片段按 `kept` 保留；返回 `头部（Program 行）+ 选中片段`。**一个都没保留 → 返回 `""`，整个 `Module <alias>` 段不发射**。 |

### 1.2 「什么算一次调用引用」——判据是**词出现**，不是调用形状

闭包的唯一谓词是 `imp_word_in(scan, name)`（`:2515`）：名字在已保留文本里作为完整标识符出现（左右都不是名字字符）。这是一个**上近似**，因此覆盖了派发信点名的全部形态：

| 形态 | AST 文本实测 | 是否被判为引用 | 方向 |
|---|---|---|---|
| 直接调用 | `Call mid ( ) @15` | 是（`mid` 是词） | ✓ |
| 模块别名调用 | `Call print ( string . starts_with ( … ) )` | 是（`starts_with` 是词） | ✓ 且**不依赖**点号两侧空格 |
| 函数作为值传递/赋值 | `Expr foo @N` / `Let f` 的初值 | 是（词出现） | ✓ 上近似 |
| 递归（自调用） | 函数体内含自身名 | 是（已保留则不再增长，收敛） | ✓ |
| 互递归 | `ping` ↔ `pong` | 是（`ping` 保留→文本含 `pong`→保留→文本含 `ping`→已在 `kept`） | ✓ 实测收敛 |
| `pub` 可见性 | `Pub` 独立行（`:15`、`:53`、`:59`） | **不参与**判据，只作为 pending 归属下一个片段 | 正确：可见性是 sema 的事，不是可达性的事 |
| `main` 作根 | `prior` 含 `Module program\n` + 主树 | 主树里的任何词都是种子 | ✓ |

**闭包传递性**：是。`scan` 累加已保留函数体文本，循环到不增长。实测链深 3（`entry → mid → leaf`）与互递归（`cycle → ping → pong`）都正确收敛。

### 1.3 fail-open 是怎么做到的：三个可识别的「判不准」

派发信要求"判不准时必须保留"且"判不准可识别"。实现给了**三条独立的识别路径**，任一命中即整模块原样拼接（等价于旧行为，只多花字节，绝不丢符号）：

| # | 判不准的信号 | 位置 | 处置 |
|---|---|---|---|
| 1 | **分段形状不认识**：缩进 2 的行既不是 `Function`/`Struct`/`Enum`/`Const`/`Import`，也不是可见性标记 | `imp_segments:2659-2661` 返回 `"*"` | `imp_prune_module:2863` 整模块拼接 |
| 2 | **已保留函数体里有不可放置的调用名**：既不是内建、不是 `vec_*`、不是本模块函数、也不是任意 `owner.name` 限定形态 | `imp_call_token_ok:2731` → `false` → `imp_calls_resolve` → `"*"` | `imp_prune_module:2868` 整模块拼接 |
| 3 | **模块没有可识别的顶层片段**（`table == ""`） | `imp_prune_module:2863` | 整模块拼接 |

设计上还有一个刻意的倾斜（`:2712-2714` 注释）：`vec_*` 算"可放置"，因为后端对它有专门诊断；若把它算作未知，`split` 里的 `vec_new` 会让**整个模块**回退成整拼接，`starts_with` 又会编不过——正是要修的那条链。

**上近似的代价（诚实记录）**：名字出现在**字符串字面量**里也会被判为引用。实测把 `says(): string { return "hidden_fn leaf mid"; }` 放进模块后，这三个名字都会被保留。方向安全（多留），但会让"只在字符串里出现过某函数名"的程序多编几个函数。

---

## Q2 文本级解析的脆弱边界：实测谱系

**最重要的结构性事实**：`imp_segments` 的输入**不是源码，是 AST 文本**（`main_ll.miko:2899`：`parser.parse_program(lexer.lex(read_file(path)))`）。因此派发信列的若干攻击面**结构上不存在**：

| 攻击面 | 结论 | 依据（实测 AST） |
|---|---|---|
| 注释里的 `fn ` | **不可能**：注释不进 AST | 我的夹具首行 `// comment mentioning hidden_fn`，`out/q2/modast.ast` 里零出现 |
| doc 注释 | 同上 | 同上 |
| 字符串字面量里的 `fn ` | **会**进 AST，但**不会**被误认为分段起点（只扫缩进 ==2 的 `Function `/`Struct ` 等前缀） | `Expr "hidden_fn leaf mid" @33` 在缩进 6，不触发分段 |
| 字符串里的换行 | **不会破坏行扫描**：lexeme 保留 `\n` 两字符转义，不产生真实换行 | 实测词法 `"fn split\n  pub fn join"` 在 AST 中仍是**一行** |
| 嵌套块 | 安全：片段终止条件是"其后第一个缩进 ≤2 的非空行"，深层缩进一律属本片段 | `Binary <=` / `Left n` / `Then` / `EndIf` 全在缩进 ≥4 |
| `fn` 出现在行首但属拼接结果 | 不适用：AST 文本没有"拼接"概念，只有节点行 | — |
| 缩进不一致的续行 | **已由 fail-open 兜住**：任何非 2 非深层的行要么被当作上一片段内容，要么触发路径 1 整模块拼接 | — |
| 位置标记 `@N` | `ast.strip_pos`（`ast.miko:59`）要求 `@` 前有空格，且尾部全数字，否则原样返回 | `Function leaf @2` → `Function leaf` |

**真正残留的两类风险**（必须有用例）：

1. **字符串字面量造成上近似保留**：名字写在字符串里 → 多保留函数。安全方向，但要断言"多保留"而不是"错保留/漏保留"。
2. **分段终止依赖缩进恰好 2**：若 AST 打印的缩进单位变化（例如未来改成 4 空格），`imp_indent_of` 的比较会整体失配 → 期望走路径 1 整模块拼接（安全），但**不能变成静默漏拼**。这条要靠"拼入数 == 22"来断言。

### 2.1 对抗用例清单（入库位置与断言）

因为 `imp_resolve`（`:2440`）只在 `stdlib/` 与 `packages/<pkg>/` 下找模块，而 `stdlib/**` 与 `packages/**` 都不在我的写权限内，夹具必须通过**影子根**注入：

**影子根方案**（我推荐的、完全在权限内的做法）：`stdlib-diff.ps1` 在 work 目录下建 `root/stdlib/`，把真 `stdlib/` 复制进去，再把 `tests/stdlib/fixtures/*.miko` 覆盖成 `root/stdlib/fixtures/<name>.miko`；两引擎的 `WorkingDirectory` 都指向影子根。`imp_stdlib_root()`（`:2425`）查 `file_exists("stdlib/core/math.miko")` 是相对 cwd 的，所以影子根天然生效，**生产解析逻辑零改动**。

| 用例 | 夹具内容 | 期望 | 断言 |
|---|---|---|---|
| `fixture_comment_name` | 注释里写 `hidden_fn`，模块另有 `hidden_fn` | 不拼 `hidden_fn` | 拼入数 == 1（只有被真调用的那个） |
| `fixture_string_name` | 返回 `"hidden_fn leaf mid"` 的函数被调用 | **上近似**保留这 3 个 | 拼入数 == 4（被调者 + 3 个字符串命中的） |
| `fixture_transitive` | `entry → mid → leaf` | 3 个 | 拼入数 == 3，且 `.ll` 含三者符号 |
| `fixture_mutual` | `cycle → ping ↔ pong` | 3 个 | 拼入数 == 3，收敛不悬挂（时限断言） |
| `fixture_nonpub` | 非 `pub` 的 `leaf` 被 `pub` 的 `entry` 调用 | 保留 `leaf` | 拼入数 == 2（可见性不影响可达性） |
| `fixture_pending_pub` | `Pub` 行紧邻函数 | `Pub` 随函数一起留/走 | 保留者带 `Pub`，被裁者不残留孤立 `Pub` |
| `fixture_unknown_call` | 保留函数体里调用一个**完全无法放置**的名字 | **整模块回退拼接** | 拼入数 == 模块总数（路径 2 生效） |
| `fixture_weird_shape` | 缩进 2 处放一个非声明节点（若可构造） | **整模块回退拼接** | 拼入数 == 模块总数（路径 1 生效） |

`fixture_unknown_call` 与 `fixture_weird_shape` 是 fail-open 的**直接**证据；没有它们，"fail-open"只是注释里的一句话。

---

## Q3 `vec` 缺口怎么表达 —— 我同意你的裁决，并给出比"台账豁免"更强的表达

### 3.1 我确认你的方向正确

台账条目的纪律是"必须能被清除"。`vec` 在自举后端是**设计决定不补**（路线 c，`PROPOSAL_STAGE_CONTRACT.md` §1.3 与 §7.3），它永远不会有"被清除"的那一天。把它写成台账条目 = 制造一条永久豁免，正是 T2 消灭的东西。**你否掉它是对的。**

### 3.2 但我要修正一处实测事实，它让表达更干净

派发信与方案文档都假设 `vec` 在自举端是 `codegen_ll` 那条噪音式拒绝（`vec<T> is not supported by the LLVM IR backend`）。**实测不是**：当前 `vec` 用例在**前端**就被拒绝：

```
error: unknown type 'vec' for variable 'values'
 --> …/out/stdlib-diff/stage/vec.miko:2:17
  |
2 |     let values: vec<i64> = vec_new();
  |                 ^
```

即 `main_ll.miko:2206` 的 `check_static_rules` 分支。这有两个后果：

1. **能力边界已经是一条"指名到源行 + 带插入符"的准确诊断**，不是噪音。比你我都以为的状态好。
2. 但措辞 `unknown type 'vec'` 对**语言里存在的类型**是误导的（README 5.8 有文档）。**建议改成 `vec<T> is not available in the self-hosted backend (documented capability boundary)`**，与 `nr_is_vec_api:924-931` 注释表达的意图一致。这条属"措辞"，不动能力面。

### 3.3 表达方案（三层，比台账更强）

**(1) 用例元数据声明后端范围** —— `tests/stdlib/*.expected` 增加一行：

```
kind=pass
backends=interp,cpp-llvm
stdout=
```

`vec.expected` 写 `backends=interp,cpp-llvm`（**无 `self-llvm`**）。其余用例省略该行 = 三引擎全断言。

**(2) 引擎可用性矩阵**（`docs/STDLIB_API.md`，新建）：

| 能力 | interp | cpp-llvm | self-llvm |
|---|---|---|---|
| `vec<T>` 与 6 个 `vec_*` | ✓ | ✓ | ✗ **P0-STD-003，设计决定不补（路线 c）** |

**(3) 为什么这比台账强**：
- 台账条目 = "有缺陷，等着被清"。能力边界 = "**断言它就是不支持的**"。
- 关键收益：如果一个未来改动**意外让 `vec` 在 self 上通过了**，`backends=` 声明会让"本不该跑的后端跑绿了"变成一条**可见的偏差**（我提议：声明外后端若意外 PASS，输出 `UNEXPECTED-PASS` 并按失败计），而不是被静默吞掉。这是台账做不到的——台账只会说"这条 known 转绿了，删条目"，而能力边界必须**保持不接受**。
- 于是不变量成立：**`stdlib-diff` 退出 0 且台账 stdlib 条目 == 0，无需任何"期望失败数"常量。**

### 3.4 一处必须请你裁决的细节

`vec` 声明 `backends=interp,cpp-llvm` 之后，self 列的 `FAIL` 不再计失败。但**同一份 `tests/stdlib/vec.miko` 在 C++ 两引擎上必须真通过**——实测就是这样（`Interp PASS / CppLLVM PASS`）。所以这条声明不是"整例不看"，而是"**只对声明内的后端负责**"。若你认可，我在实现里会同时断言：声明内的后端必须 PASS（否则仍是缺陷），声明外的后端必须**不 PASS**（若是 PASS 就报 `UNEXPECTED-PASS`）。

---

## Q4 `stdlib-diff.ps1` 的后缀感知与门禁接线

### 4.1 后缀（`:31-39` 硬编码 `.exe`）

现状：candidates 只有 `build-vs-llvm/Release/miko.exe`、`build/miko.exe`、`build/miko`、`dist/miko.exe`、`dist/miko`。Linux lane 上前两个候选名不存在 → 落到 `build/miko`/`dist/miko` 才对，但 `dist/miko`（无扩展）在 Windows 也会被 `Test-Path` 命中**目录**风险。

**改法**（复用工具链席位的 `tools/lib/miko-env.ps1` `Get-MikoExeSuffix`，不自己造）：
```
$suffix = Get-MikoExeSuffix
candidates = @("build-vs-llvm/Release/miko$suffix", "build/miko$suffix", "dist/miko$suffix")
```
并对每个候选先 `Test-Path -PathType Leaf`，避免把目录当可执行文件。

### 4.2 顺手修的两处仪器缺陷（都在同一文件，同一批）

| # | 缺陷 | 位置 | 改法 |
|---|---|---|---|
| 1 | **`.ll` 路径口径错**（T3 的核心发现） | `:132-134`、`:96` | self 传**前缀**（`$caseLog/self`），断言 `$prefix + ".ll"`；C++ 保持 `-o 完整名`。两侧都用同一 helper `Test-IrProduced` 归一化 |
| 2 | `Get-BackendStatus` 对 `expected=fail` 只查 `ExitCode≠0 && stderr≠""`，不查 `.ll` | `:100-101` | 保持（`.reject` 用例本就不产 IR），但显式注释说明这是 `kind=fail` 的判据 |

另需把 `vec` 的 `backends=` 读入并参与 `$statuses` 聚合（Q3）。

### 4.3 ctest 接门禁

`CMakeLists.txt` 不在我权限内（`CMakeLists.txt` 未列在硬约束里，但也不在我的写权限清单里——**我需要你确认这一点**；若给我，我加一条 `add_test`+`LABELS p0-stdlib`；若不给，请工具链席位代加，我提供确切文本）。

我提议的两处：

```cmake
add_test(NAME p0_stdlib_diff
         COMMAND ${CMAKE_COMMAND} -E env pwsh -NoProfile
                 -File ${CMAKE_SOURCE_DIR}/tools/stdlib-diff.ps1
                 -RepoRoot ${CMAKE_SOURCE_DIR})
set_tests_properties(p0_stdlib_diff PROPERTIES LABELS "p0-stdlib")
```

gate 两个 job 各加一步 `ctest -C Release -L p0-stdlib --output-on-failure`，**判据只有退出码**：`0` 绿、`78` 环境未就绪（三态）、其它红。**不引入任何"期望失败数"常量。**

---

## Q5 与 T5 的边界

`compiler/codegen_ll.miko` 的 +45 行属 002a。派发信要求本轮只做 002b/004 需要的部分。**我的实测结论：本轮 `codegen_ll.miko` 零改动。**

理由：
1. 004 已由在途实现完成（§0），不需要碰 codegen。
2. `len_i64` 已经是三引擎一致拒绝（`SelfLLVM PASS`），**002b 不是 T3 转绿的必要条件**。
3. 002a（f64/类型擦除/诊断分区）与 T5 同文件同函数区域，混做会让 T5 的独立验收失去基线。

因此我把 **002b 作为可选项交你裁决**：
- 做：`check_static_rules` 里给 `len` 加实参类型判定，措辞对齐 `Sema.cpp:565`，把拒绝从 codegen 提到前端（质量提升，非必需）。
- 不做：保持现状（`len_i64` 已正确拒绝，只是拒绝点在后端且带一条冗余 vec 行）。

**我建议不做**，理由是 T3 的验收目标 A-G 没有一条需要它，而它会让 `compiler/main_ll.miko` 的可达性闭包与 `len` 检查两处逻辑同批改动，回滚粒度变粗。**f64 那条链路我一行不碰，明确留给 T5。**

---

## Q6 定点与台账

### 6.1 本轮会不会动定点

**会**，只要 `compiler/main_ll.miko` 有字节变化。在途实现已经改了 +411 行，所以定点**已经**变了：重生 stage0 后 `dist/miko.exe` = `D86D5C42B2C8EC3E`（派发前 `B38C0E7B`，`79c7bac` 前后为 `BC60A632`）。

若本轮按我的建议**不再改 `compiler/*.miko`**（§Q5），那么 T3 的定点变化**只来自在途实现这一次**，已发生、且可一次性记账。

### 6.2 台账更新（`tools/fixedpoint-ledger.json`）

新条目键 = **源码指纹**（`compiler/*.miko` 的合并 sha256），值 = 该源码下 `--self` 的 `gen1.ll` sha256 + 生成时间 + 工具链指纹（`miko --version`、clang 版本、OS）。**只追加，不改旧条目**。T2 已把语义改为"相邻代收敛"，所以条目里不再存"全局常量"，只存"这一份源码的相邻代收敛证据"。

### 6.3 `-Generations 3` 收敛证据怎么出

```
pwsh -File tools/bootstrap.ps1 -RepoRoot . -Generations 3
```
判据（T2 后的语义）：**gen1 == gen2 == gen3** 且每代 20/20 用例通过；台账追加一条，记录三个哈希与源码指纹。若只做相邻代收敛，则断言 `gen2 == gen3` 且 `gen1` 与它们不同（第一代由旧编译器产出，允许滞后——这正是钩子 A 保持跨代稳定的原因）。

**本轮的强回归判据不变**（比定点更有力）：**无 import 程序的 `.ll` 逐字节不变**。覆盖 `tests/diff` 34 + `examples/*_error` 11 = 45。任何一例漂移即视为越界，回滚重做，**不更新期望值**。

---

## 7. 批次拆分（本轮之后执行）

| 批次 | 内容 | 文件 | 风险 | 回滚 |
|---|---|---|---|---|
| **T3-A** | 修 harness `.ll` 前缀口径 + 后缀感知（`Get-MikoExeSuffix`）+ `backends=` 元数据 + `UNEXPECTED-PASS` | `tools/stdlib-diff.ps1`、`tests/stdlib/*.expected` | 低（纯仪器） | revert 单 commit |
| **T3-B** | 对抗夹具 + 影子根 + 8 条断言 | `tests/stdlib/fixtures/**`、`tools/stdlib-diff.ps1` | 中（影子根路径） | 删 fixtures + revert |
| **T3-C** | 能力矩阵文档 + `vec` 拒绝措辞 | `docs/STDLIB_API.md`、`compiler/main_ll.miko`（仅 :2206 措辞） | 低 | revert |
| **T3-D** | 台账追加 + `-Generations 3` 证据 | `tools/fixedpoint-ledger.json`、`docs/P0_*` | 低 | revert |
| **T3-E** | ctest + gate 接线 | `CMakeLists.txt`（**待你授权**）、`.github/workflows/**`（**待你授权**） | 低 | revert |

**A 与 B 必须同批验收**（B 依赖 A 的路径口径）。C/D/E 可并行。

---

## 8. 验收自检（我执行时会给出原始输出）

| 判据 | 我的预期结果 | 当前实测 |
|---|---|---|
| **A** `stdlib-diff` 退出 0，台账 stdlib 条目 0 | 5/5，exit 0 | **4/5，exit 1**（仅差 `vec` 声明，算术上已成立） |
| **B** `difftest` 42 pass + 3 known + 0 fail | 不变 | 待跑（T1 时为 45/45，T2 改了 difftest 口径，需用新版重测） |
| **C** 自举 IR 过 `clang -c` | 无 `IR_INVALID` | 待跑 |
| **D** import 只拼可达函数 | `22 → 0/1/1` | **已实测：0、1（`starts_with`）、1（`upper`）** |
| **E** 对抗样例入库并有断言 | 8 条 | 设计完成，待实现 |
| **F** `-Generations 3` 收敛，台账有指纹 | 收敛 | 待跑 |
| **G** 两个 job 都跑 `ctest -L p0-stdlib`，exit 0 | 无期望失败常量 | 待授权接线 |

---

## 9. 需要你裁决的五件事

1. **是否认可 §0 的重新定性**：T3 的主体是"修仪器 + 表达能力边界"，而不是"补模块 lowering"（后者在途实现已做完）。若你认可，T3 的工作量从 2-3 人日降到约 1 人日。
2. **`vec` 的 `backends=` 是否加 `UNEXPECTED-PASS` 反向断言**（我建议加：它让"能力边界"具备可证伪性，台账做不到）。
3. **002b 做还是不做**（我建议不做，理由见 §Q5）。
4. **`CMakeLists.txt` 与 `.github/workflows/**` 是否授权我改**那两行/两步；若不授权，请工具链席位代加，我给确切文本。
5. **`vec` 拒绝措辞**是否改成指名能力边界（`compiler/main_ll.miko:2206` 一处字符串），这是本轮唯一可能碰 `compiler/` 的地方。

**我的建议**：全部认可 1-5，按 T3-A → T3-B → (T3-C ∥ T3-D ∥ T3-E) 推进，每批单独提交、各自为绿。
