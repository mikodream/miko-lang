# T19 方案：合法程序被拒绝，然后被宣布成功

> 本文只出判断，不含实现。
> 快照标注见 §8。**没有修改 `dist/miko.exe`，没有重建任何二进制，没有跑门禁。** 所有观察都是对既有二进制的只读实验。

## 0. 问题的性质（已更正 —— 罪名排序变了）

**初稿把"失败了还说 success"写成主罪。实测证明排序要反过来，因为第一条不是"少支持一种写法"，而是"一种合法写法被静默误判"。**

### 0.1 两条罪名，按损害排

| 排序 | 罪名 | 损害类型 | 用户看到什么 |
|---|---|---|---|
| **第一条** | **一个合法的程序被拒绝** | **功能不可用** | 写对了，编译器说找不到模块 |
| 第二条 | 失败了仍然 `print("success")` + `return 0` + 写出非法 IR | 诊断不可信 | 以为编成功了，直到链接或运行才炸 |

**所以 T19 不是"缺少一种 import 写法"的功能请求，是"正确输入被拒绝"的缺陷。** 这个定性差异决定验收口径：判据不能只问"失败时说清了吗"，必须先问"**这个程序本来就该编过吗**"。

### 0.2 第一条罪名的实证（第 2 步之后取得）

`out/t19/sub/main.miko` 的内容是 `import "../x.miko" as x;`，而 `out/t19/x.miko` **确实存在**。

```
改前：exit=0  success  stderr: cannot find module '"../x.miko"'  IR 非法
改后：exit=0  success  ircheck VALID  链接 → 运行输出 42
```

**"cannot find module" 从来不是"模块真的不存在"。** 目标文件一直在那里，是解析器把 `../x.miko` 搅成了 `../stdlib/"///x/miko".miko` 之后去那里找，找不到，然后把"我找错了地方"报成"你要的东西不存在"。

这条也是 §2.4、附录 B（`imp_stdlib_root` 探 cwd）和附录 C（T19b 首段碰撞）三个缺陷的共同形态：**编译器把自己的内部错误说成用户的错误。**

### 0.3 第二条罪名的机制：不是忘了检查错误计数器，是**返回类型装不下失败**

* `imp_gather()`（`compiler/main_ll.miko:2893`）返回 `string`（拼接后的模块文本），**没有失败通道**。它在 `:2911` 用 `eprint` 报「找不到模块」，然后**原样返回**，调用方无法得知。
* `compile_file()`（`:2922`）在 `:2938` 调它，`:2939` 生成 IR，`:2940` **写出 IR**，`:2954` `print("success")`，`:2955` `return 0`。
* `generate_ir()`（`compiler/codegen_ll.miko:3746`）同样**只返回 `string`**，也没有失败通道。

**发现失败的那个函数没有语言层面的办法把失败说出来。** 爆炸半径实测为**一行 `eprint`**（见 §2.2 的所有权表）—— 这不是"很多地方忘了检查"，是一个地方想说而说不出。

### 0.4 与第一条的关系

修第二条（通道）**不会**修第一条（误判）：通道建好后，一个被误判的合法程序仍然失败，只是失败得**响亮且说清理由**。

**两条都要修，而且第一条靠的是第 2、3 步（引号分流 + stdlib 根去 cwd），第二条靠第 1 步（通道）。** 这就是第 1 步与第 2 步必须分成两个提交的根本原因：它们是两个罪名，不是一个修法的两半。

## 1. 问题 1：`import "../x.miko"` 在语法层是什么

### 1.1 三处代码位置

| # | 位置 | 职责 | 对字符串路径的处理 |
|---|---|---|---|
| 1 | `src/ast/Ast.cpp:541-563` | C++ 侧 `ImportDecl` 节点 + `isStringPath()` + `dump()` | `:547` dump 时**给字符串路径加引号**：`(isStringPath_ ? "\"" : "")` |
| 2 | `compiler/parser.miko:550-593` | self 侧 `parse_import_decl` | `:557` 字符串形态发 `"ImportPath " + path.text`（`path.text` 是词法令牌原文，**含引号**）；`:586` dotted 形态发**去引号**的重建名 |
| 3 | `compiler/main_ll.miko:2893-2918` | `imp_gather`，消费 `ImportPath` 行 | `:2902` `trim_line(substring(line, 11, len(line) - 11))` → 取出的文本**引号还在** |

**C++ 侧的解析入口已定位**（本文初稿曾标为未定位，现已补上）：

```cpp
// src/main.cpp:504-507
std::string resolveImportPath(const miko::ImportDecl& import, const std::filesystem::path& importerPath) {
    if (import.isStringPath()) {
        return canonicalPath(importerPath.parent_path() / import.path());   // ← 相对导入文件目录
    }
```

调用点在 `src/main.cpp:975`。`isStringPath` 标志的置位在 `src/parser/Parser.cpp:350-374`（`:353` 置 true，`:374` 传给 `ImportDecl`）。

注意 C++ 这个分支**不做存在性检查** —— 它直接把拼好的路径返回，失败发生在后面打开文件的时候。这与 self 侧「先猜路径再看 `file_exists`」的形态不同，是两者失败语义不一致的一个具体来源。

### 1.2 树文本里已经有区分两种形态的信息

实测 `parser.parse_program` 产出的 `.ast` 文件（两种形态并排）：

```
// import "helper.miko" as h;
Import "helper.miko" as h
  ImportPath "helper.miko"          ← 带引号
  ImportAlias h

// import core.math as m;
Import core . math as m
  ImportPath core.math              ← 不带引号
  ImportAlias m
```

**引号就是 `isStringPath` 的线格式标记。** 也就是说：区分「路径」与「模块名」所需的信息**从来没有丢失**，它在 `compiler/parser.miko:557` 被有意写进树里，然后在 `imp_gather:2902` 被当成普通标识符文本消费掉。

这就是 Lead 说的第 1 条错误（「把路径当成了标识符字符串，报错文本带引号」）的精确机制。**不是解析器不认识它，是消费者不看那个标记。**

### 1.3 后果：`imp_resolve` 收到的是带引号的怪物

`imp_resolve`（`:2449-2468`）把入参当 dotted module name：

`imp_dotted_to_path`（`:2415-2432`）把每个 `.` 换成 `/`。于是 `"../x.miko"` 变成
`stdlib/"/` + `/x` + `/miko".miko` 这类不可能存在的路径，三处探测全失败，返回 `direct`（一个不存在的路径），`:2907` 的 `file_exists` 为假，于是 `:2911` 报错。

报错文本里的 `'"../x.miko"'` 带着嵌套引号，正是这个过程的化石。

## 2. 问题 2：为什么失败后还打印 `success`

### 2.1 控制流（这是本方案的核心）

```cpp
// compiler/main_ll.miko:2922-2956  compile_file
let checked = sema.check_program(tree);
let error = check_static_rules(tree);
if error != "" {                      // ← 唯一的失败检查
    report_error(source, source_path, error);
    print("failed");
    return 1;
}
let imported = imp_gather(tree, "");  // ← 失败在这里被吞掉
let ir = codegen_ll.generate_ir(imported + "Module " + "program" + "\n" + tree, source_path);
write_file(output_prefix + ".ll", ir); // ← 坏 IR 照写
if want_exe { ... }
print("success");                      // ← 无条件
return 0;
```

`imp_gather` 的签名是 `fn imp_gather(tree: string, seen: string): string`。返回类型是 `string`。**它没有任何参数或返回值可以表达「我失败了」。** `:2911` 的 `eprint` 是一发即忘：打印完继续循环，返回的 `out` 与「全部模块都找到」时长得一样。

`compile_file` 因此**无从检查**，`:2939-2940` 照常生成并写出 IR，`:2954` 无条件 `success`。

### 2.2 精确回答 Lead 的怀疑

Lead 怀疑「不是模块解析的问题，是错误计数没被检查，若是则影响所有诊断路径」。**分两半回答：**

**对的一半**：确实不是模块解析的问题。解析失败只是**触发**；决定行为的是失败无法上报。

**需要修正的一半**：不是「错误计数没被检查」，而是**没有错误计数**。而且**影响范围不是所有诊断路径 —— 恰好只有一条**。

我把 `compiler/*.miko` 里全部 `eprint` 逐个查了归属：

| 位置 | 所属 | 有失败通道？ |
|---|---|---|
| `main_ll.miko:1168, 1229-1235` | `report_error()` | ✓ 由 `check_static_rules` 的返回值驱动，`:2933` 检查 |
| `main_ll.miko:2911` | **`imp_gather`** | **✗ 无通道** ← **唯一一条** |
| `main_ll.miko:2944-2945` | 链接失败 | ✓ `:2946` `print("failed")` + `return 1` |
| `main_ll.miko:3030` | 用法错误 | ✓ `:3031` `return 1` |
| `codegen_ll.miko` 3 处 | 后端能力拒绝 | ✓ 都跟着 `exit(1)`（如 `:2161`） |

实测对照（同一个二进制，两条路径）：

```
dist/miko.exe --emit-ir <未定义变量>   → stdout "failed"   exit 1   不写 IR
dist/miko.exe --emit-ir <缺失模块>     → stdout "success"  exit 0   写 IR
```

**所以：诊断基础设施是好的，`eprint` 不是问题；问题是 `imp_gather` 这一个函数缺少失败通道。** 这是一个一行级的修复，不是一次架构改造 —— 但必须是**签名**级别的改动，加个 `if` 不管用。

### 2.3 为什么这个 bug 能活到现在

因为 `imp_gather` 只在 `compile_file`（单文件模式）里被调用，而**自举主路径走的是 `compile_self_to` + `combine_modules()`**，那条路根本不经过 `imp_gather` —— 它用 `module_list()` 的硬编码列表（`:61`）读 `compiler/<name>.miko`（`:102`）。

也就是说：**自举三代定点、20/20 用例、`-Check current` 全绿，一次都没有执行到 `:2911` 这一行。** 这是「仪器覆盖不到」的又一例，与 T3 那次的 `SKIP_RETURN_CODE 78` 同族。

## 3. 问题 3：为什么 IR 非法却没被发现

### 3.1 先修正一处事实：IR **不一定**非法

Lead 给的第三点是「产出的 IR 是非法的（`llvm-as` 级别过不去）」。实测分两种情形，结论不同：

| 情形 | IR | 说明 |
|---|---|---|
| 缺失模块，且**符号未被使用** | **VALID** | 编出一个完整合法的 `main`，静默地少了一个模块。程序能链接、能跑，只是行为错 |
| 缺失模块，且**符号被使用** | **INVALID** | `use of undefined value '@x__x_val'` |

第二种才是 Lead 遇到的。第一种更阴 —— 它连 IR 都是合法的，任何下游检查都看不出来。

所以「IR 非法」是**第二种情形的症状**，不是 T19 的必然结果。这个区分要写下来，否则修法会只盯 IR 合法性而漏掉「合法但错」。

### 3.2 T19 原样复现（三条错误一次可见）

```
$ dist/miko.exe --emit-ir main.miko t19        # 在 out/t19/sub/ 下，源码为 import "../x.miko" as x;
self exit  = 0
stdout     = success
stderr     = miko: cannot find module '"../x.miko"'
IR wrote   = True
ircheck    = INVALID  →  :52:20: error: use of undefined value '@x__x_val'
IR 里那一行 : %t0 = call i64 @x__x_val() , !dbg !5
```

### 3.3 self 侧有没有 `verifyModule()` 的等价物

**没有。零。** 实测全 `compiler/*.miko` 检索 `verify` / `Verify` / `llvm-as` / `IR_INVALID` / `validate`，命中数全是 **0**。

对照 C++ 侧的管线（`src/codegen/NativeCompiler.cpp:143-149`）：

```
declareStructs → declareEnums → declareFunctions → defineFunctions → verifyModule() → optimizeModule → writeIr
```

self 侧的管线（`compile_file:2938-2940`）：

```
imp_gather → generate_ir → write_file
```

**中间没有闸门。** 这就是「后端能产出非法 IR 而无人知晓」的结构原因。

### 3.4 加验证的成本，三种做法

| 做法 | 成本 | 换到什么 | 评价 |
|---|---|---|---|
| **A. 外部 `llvm-as` / clang 兜底** | 低。已有 `tools/ircheck.ps1`；self 已会调 clang（`link_executable`），加一次校验调用不难 | 能挡住「非法 IR」 | **只治症**。它给出的是 `use of undefined value '@x__x_val'`，而用户需要的是 `cannot find module '../x.miko'`。**同一个 bug，报一个更差的错**。且多一次进程启动，编译变两阶段 |
| **B. self 侧写一个真验证器** | 高。等价于把 LLVM 的 `Verifier` 重写一遍 | 完整 | **不该做**。这与「路线 c」的精神冲突：能力边界要诚实，不是无限扩张 |
| **C. 针对性的结构检查** | 低。`generate_ir` 已经有 `funcs` 签名表（`:3750` `collect_funcs`）；在 `:2657` 发 call 前查一下目标是否在表里，不在就**报告并失败** | 恰好挡住 T19 这一类（未定义被调者） | **推荐作为第二道防线**，但**不是首要修法** |

**我的判断：首要修法是 §4 的失败通道，不是验证器。** 理由：
1. 失败通道修好后，`imp_gather` 在生成 IR **之前**就失败退出，IR 根本不会产生 —— 验证器无事可做。
2. 验证器会把「找不到模块」这个**准确、可行动**的错误，替换成「IR 里有个未定义符号」这个**间接、难行动**的错误。诊断质量是退化。
3. 做法 C 仍然值得做，作为**第二道防线**（防的是另一类：模块找到了但拼接逻辑漏了函数）。它与 T3 的 `UNEXPECTED-PASS` 同属「让断言可证伪」的思路。

## 4. 修法与「不退化」论证

### 4.1 三条契约

| 契约 | 语义 | 落地位置 |
|---|---|---|
| **C1. 解析或响亮失败** | 模块名/路径解析不到时，必须报告**且**让调用方得知失败。不接受「猜一个路径然后继续」 | `imp_gather` 的返回值（`:2893`）；`imp_resolve`（`:2449`）必须在「找不到」时**返回可判定的失败**，而不是返回一个猜测路径 |
| **C2. 失败不报成功** | 任何失败路径都不得 `print("success")`、不得 `return 0` | `compile_file`（`:2922`） |
| **C3. 不产非法 IR** | 失败时**不写出** `.ll` | `compile_file:2940`；以及第二道防线 §3.4-C |

**关键：C1 的修法不是加 `if`，是改签名。** `imp_gather` 现在返回 `string`。它必须能同时返回「拼接结果」与「是否失败」。在 Miko 里（无多返回值、无 optional 的自然表达，看 `compiler/main_ll.miko` 全用 `struct` 与裸 `string`），可行形态有两种：
* 返回一个 struct（`text` + `failed`）—— 与代码库现有风格一致（`NameResult`/`TokResult`/`ParseResult`/`GenState` 都是这种 struct 套路）
* 或在失败时返回一个**哨兵**（如空串 + 单独的错误文本），但哨兵容易被「合法的空模块」撞上 —— **不推荐**，这正是 `main.cpp:441-446` 注释里讲过的教训：「a sentinel that the decoy naturally provides cannot tell the decoy apart」

**推荐 struct 形态**，与库内其余 `*Result` 一致。

### 4.2 字符串路径的正确语义

`imp_gather:2902` 取出 `dotted` 之后，必须**先看它带不带引号**：
* 带引号 → 是字面路径。去掉首尾引号，**按路径解析**（相对谁，见 §4.3）。
* 不带引号 → 是 dotted module name，走现有的 `imp_resolve`。

这个判断所需的信息已经在树里（§1.2），不需要改 `parser.miko`。

### 4.3 一个必须先定的契约：相对谁解析

这是本方案里唯一需要 Lead 裁决的设计问题。

| 引擎 | 现有语义 | 来源 |
|---|---|---|
| C++ 前端 | 字符串路径：`importerPath.parent_path() / path`（`src/main.cpp:504-507`）—— **相对导入文件所在目录**；dotted 形态：`findStdlibRoot(importerPath)`（`src/main.cpp:475-501`）**从导入文件路径向上逐级找 `stdlib`，且明确不兜底 cwd** | `src/main.cpp:475-501` + `:504-520` |
| self | 只查 cwd 下的 `stdlib` / `packages/<pkg>[/src]` | `imp_stdlib_root():2434-2439` + `imp_resolve:2449-2468` |

两者不同。修 C1/C1' 时必须选一个：

* **选 C++ 语义**（相对导入文件）：正确，且与 README:1504 的 `import "../some_file.miko" as local;` 意图一致 —— 那个 `../` 只有在「相对导入文件」下才有意义。**但有代价**：`imp_gather` 现在拿不到「导入文件自身的路径」，需要把 `source_path` 一路传下来（`compile_file` 有它，`:2923`）。
* **选 cwd 语义**：改动小，但 `../x.miko` 的语义就依赖用户在哪个目录敲命令，与 C++ 前端分叉，且和 README 冲突。

**我的判断：选 C++ 语义（相对导入文件）**，并把它写成 T9 的输入之一（stdlib 解析契约）。这不是 T19 发明的需求 —— README 已经这么承诺了。

**顺带记录一个已经存在的语义差异（不属 T19，但同在 import 面）**：self 上 stdlib 导入必须**限定调用**（`import core.math as m;` + `m.abs_i64(-5)` ✓），裸调用 `import core.math;` + `abs_i64(-5)` 今天失败（`unknown function 'abs_i64'`）。C++ 前端不这样。这条也进 T9。

### 4.4 不退化论证

| 契约 | 可能退化的地方 | 为什么不退化 |
|---|---|---|
| C1 | 正常 import 被误判失败 | `imp_resolve` 的三条探测路径不动，只改「找不到时怎么表达」。**正例必须用限定调用形态**（见 §5 R1）—— 用裸名正例会拿一条本来就红的用例守回归 |
| C1' | 去掉引号的边界处理错（路径本身含引号？） | Miko 字符串字面量不支持内含未转义引号，`path.text` 的首尾字符就是引号。判据：`import "../x.miko"` 与 `import "a.b.miko"`（路径里有点）都要正确 —— 后者是关键反例，**不能**对带引号的形态做 `.` → `/` 转换 |
| C2 | 某些「良性」警告变成硬失败 | 现在 `imp_gather` 的 `eprint` 触发的**全部**情形都是「模块真的找不到」，没有良性警告混在里面（`:2911` 唯一的 `eprint` 在 `else` 分支，`file_exists` 为假）。所以把它升级为硬失败不会误伤 |
| C3 | 失败时不写 `.ll` 会让某些调试流程看不到现场 | `:2929` / `:2931` 已经把 `.ast` 与 `.sema` 写出来了，现场可查。**建议保留写 `.ast`/`.sema`，只不写 `.ll`** —— 这是 T3 里 `:2926-2928` 那段注释的意思（「the tree is the only place the ImportPath lines the driver searches for can be inspected」） |

## 5. 验收判据（必须能红）

### 5.1 今天的红（三条各自可见，不是「红了就行」）

用 `dist/miko.exe`（既有二进制，不重建）跑 `out/t19/sub/main.miko`（内容 `import "../x.miko" as x;` + `print(x.x_val());`）：

| # | 判据 | 今天实测 |
|---|---|---|
| **R0-a** | stdout **不含** `success` | **红**：stdout = `success` |
| **R0-b** | exit code **≠ 0** | **红**：exit = 0 |
| **R0-c** | 不写出 `.ll` | **红**：`t19.ll` 存在 |
| **R0-d** | 错误文本**不含**嵌套引号（`'"..."'`） | **红**：`cannot find module '"../x.miko"'` |
| **R0-e** | 若写出了 IR，它必须通过 `ircheck` | **红**：`INVALID`，`use of undefined value '@x__x_val'` |

**这五条必须分别可见**，因为它们对应三条不同的错误：R0-a/R0-b 是「失败报成功」，R0-d 是「路径当标识符」，R0-c/R0-e 是「产非法 IR」。**只测「exit≠0」会让三者的区分消失**，修好一条掩盖另两条。

### 5.2 修好后（二值，不许第三种）

| # | 判据 |
|---|---|
| **R1** | `import "../x.miko" as x;`（合法相对路径，目标存在）→ **成功编译、链接、运行**，输出 `42` |
| **R2** | `import "../nope.miko" as x;`（目标不存在）→ **明确报错**（`cannot find module '../nope.miko'`，无嵌套引号）、**exit ≠ 0**、**stdout 无 `success`**、**无 `.ll`** |
| **R3** | 反向用例（防假绿）：**合法的相对路径 import 修好后必须能工作** —— 即 R1。若「全部拒绝」也能让 R2 变绿，那是假绿，R1 就是它的解药 |
| **R4** | 路径含点的反例：`import "a.b.miko" as x;` → 按**路径**解析（不把 `.` 转 `/`），指向 `a.b.miko` |
| **R5** | 限定调用的 stdlib 正例不退化：`import core.math as m;` + `m.abs_i64(-5)` → exit 0、IR 合法 |
| **R6** | dotted 形态不退化：`import core.math as m;` 仍走 `imp_resolve`（不因加了引号分支而误判） |
| **R7** | **不产非法 IR**（第二道防线）：对任意输入，若 `.ll` 被写出，则 `ircheck` 必须 `VALID`。可用 §3.4-C 的结构检查保证 |
| **R8** | **不退化**：difftest / stdlib-diff / bootstrap 三代定点在修完后由**负责实现的席位**重跑（本轮未跑） |

### 5.3 一条元判据

**R0 必须在新用例入库之前跑一次并留档。** 若先写用例再修，用例与修复会互相迁就 —— T3 那次的教训（我改完才发现仪器本身有问题）。

## 6. 风险与波及面

| 风险 | 说明 | 缓解 |
|---|---|---|
| **`imp_gather` 改签名会波及调用点** | 它只有一个调用点（`compile_file:2938`），成本低。但要确认没有别的地方直接用它 | 实现前先 `grep imp_gather` |
| **`source_path` 传参链** | 选 C++ 语义（相对导入文件）需要把 `compile_file` 的 `source_path` 传进 `imp_gather` 与路径解析。这会让嵌套 import（A 导入 B，B 再导入 C）的相对基准成为「每个模块各自的目录」还是「入口文件的目录」—— **必须明确**。建议：每个模块各自的目录（这才是相对导入的常规语义，也与 `findStdlibRoot` 从导入文件向上走一致） | 写成判据：三层嵌套 import 各用各自的相对路径 |
| **与 T4c/T5 抢同一个文件** | `compiler/main_ll.miko` 是 T4c（`check_types`）、T5（`imp_resolve`/`tc_declared_type`）、T19（`imp_gather`/`compile_file`）三方交汇处 | **必须串行**。T19 只动 `imp_*` 与 `compile_file`；T4c 只动 `check_*`/`tc_*`；T5 的 D1 动 `codegen_ll.miko`（另一文件，安全） |
| **自举定点会移动** | 改 `main_ll.miko` 必移动 `convergedHash`。按 T3 教训：在**提交后的树**上跑三代，先贴 `rebuild-stage0 -Check` 的 verdict（纪律第 9 条） | 台账新增条目，旧条目保留为历史 |
| **「不写 .ll」可能让人以为没跑** | `:2926-2928` 的注释说明 `.ast` 是有意写出来供排查的 | 保留 `.ast` / `.sema`，只跳过 `.ll`；并在 stderr 说明「IR not written」 |
| **第二道防线可能误报** | §3.4-C 的「调用目标必须在签名表里」可能对**合法的外部 runtime 函数**（`miko_print_i64` 等）误报 | 检查前先排除 `ir_runtime_decls` 里的已知 runtime 符号（`:3754` 已有这张表） |

## 7. 顺序

1. **先跑 §5.1 的 R0-a..R0-e 并留档**（用既有 `dist/miko.exe`，不重建）。
2. Lead 裁决 §4.3（相对谁解析）。
3. 改 `imp_resolve` 的失败表达 + `imp_gather` 的签名（C1）。
4. 加引号分支（C1'）+ 相对路径解析。
5. `compile_file` 检查失败并短路：不生成 IR、不写 `.ll`、不打印 `success`、返回非 0（C2/C3）。
6. 跑 R1-R6。
7. 第二道防线（§3.4-C，R7），可选但推荐。
8. R8 由实现席位重跑门禁。

## 8. 快照标注（纪律第 9 条）

* `HEAD = 04e3db4`
* **工作区不干净**：`runtime/miko_runtime.c`、`runtime/miko_runtime.h`、`dist/miko-link.{bat,sh}`、`tests/runtime_gc_stats.c`、`tools/runtime-resource-test.ps1` 有未提交改动（runtime / 工具链席位在飞）。**快照期间这份名单还在变** —— 我第一次取快照时 `tools/harness-tests-registered.ps1` 是脏的，十分钟后它干净了而 `tools/runtime-resource-test.ps1` 变脏了
* **`compiler/main_ll.miko`、`compiler/parser.miko`、`compiler/codegen_ll.miko` 在 HEAD 上是干净的** —— 本文所有 self 侧行号都对得上 HEAD
* 本文**未修改 `dist/miko.exe`**，只用它跑只读实验（它建于 2026-11-29 15:55）。也**未运行 `cmake --build`**
* **未运行任何门禁**（difftest / stdlib-diff / bootstrap / ctest）。所有数字都是单文件定点观察

**本文初稿的两处自我更正**（留档，不删）：
1. 我最初判断「C++ 侧字符串路径解析入口在 `src/main.cpp:451`」——**错**。`:451` 是 `looksLikeStdlibRoot()` 的注释区。真正的入口是 `:504` `resolveImportPath`。Lead 派发信里给的 `:451` 同样是这个误指，实际位置是 `:504`。
2. 我最初把「IR 一定非法」当成 T19 的必然结果 ——**错**。缺失模块但符号未被使用时，IR 完全合法（§3.1）。这个区分影响修法：只盯 IR 合法性会漏掉「合法但错」那一半。

---

# 附录 A：实现设计（Lead 于第 5 轮要求写细，仍不写代码）

## A.1 先回答 §7 的问题：D4 与 T19 是两个入口，但**一个提交**

Lead 问 `--self` 与 `--emit-ir` 是同一处根因还是两处。实测答案是**两处，但性质不同**：

```
compile_self_to(prefix)              // :2958-2971  --self 入口
    let tree = combine_modules();    // :2959  → module_list():61 硬编码 9 个模块名
                                     //          → read_file("compiler/" + name + ".miko")
    write_file(prefix + ".ast", tree);
    let checked = sema.check_program(tree);
    write_file(prefix + ".sema", checked);
    let ir = codegen_ll.generate_ir(tree, "miko-self");
    write_file(prefix + ".ll", ir);
    print("success");                // :2970 无条件
                                     // 函数返回 void，没有失败通道
```

```
compile_file(source_path, output_prefix, want_exe)   // :2922-2956  --emit-ir / 普通编译入口
    ... check_static_rules → 有失败通道（:2933）
    let imported = imp_gather(tree, "");              // :2938  → 失败被吞  ← T19 所在
    ...
    print("success");                                 // :2954
    return 0;
```

**逐条对照：**

| | `compile_file`（`--emit-ir` / 普通编译） | `compile_self_to`（`--self`） |
|---|---|---|
| 解析 import | `imp_gather` → `imp_resolve`（`:2449`） | **完全不解析** —— 用硬编码 `module_list():61` |
| 字符串路径 import 会怎样 | 带引号 → 解析失败 → **T19 现场** | **不适用**（从不读 `ImportPath` 行） |
| 静态检查 | `check_static_rules`（`:2932`），有通道 | **不调用** |
| `success` | `:2954`，在检查之后 | `:2970`，**无条件** |
| 失败通道 | `return 1` 存在（`:2936`/`:2947`） | **函数返回 void，没有** |

**结论（三段，都要写进提交说明）：**

1. **D4 的根因是两处，不是一个**：
   * `--emit-ir` 路径：`imp_gather:2902` 不剥引号 → 路径被当 dotted name。这是 T19 的**触发条件**。
   * `--self` 路径：`module_list():61` 把模块集合硬编码在源码里，**import 语句被完全忽略**。这不是「解析失败」，是「根本没看」。
2. **T19 的可观察缺陷只在一个入口**：`compile_file`。`--self` 路径**没有 T19 的症状**，因为它从不解析 import —— 编译器能自举，正是因为它绕过了那个解析器。
3. **T19 是一个提交，但改两个函数。** 理由：报成功这条契约（C2）在**两个入口都破了**，只是 `compile_self_to` 目前没有可失败的事（`generate_ir` 里对 vec 的拒绝是 `exit(1)`，直接终止，不走返回值）。**但只给 `compile_file` 写红判据** —— `compile_self_to` 的失败通道是防御性收尾（约 3 行），今天**无法构造出红判据**，必须如实标注，不能假装它有。

**`module_list():61` 的硬编码本身不在 T19 范围内。** 修它等于让编译器自己解析自己的 import，会改变 `--self` 的模块集合推导方式，**直接移动自举定点**，而且它跟 T9（stdlib 解析契约）是同一件事。**记为 T19b / T9 输入，不捆进 T19。**

## A.2 `imp_gather` 的新签名

按库内既有 `*Result` 风格（`struct ParseResult { next: i64; text: string; }`，`compiler/parser.miko:3-6`；构造 `ParseResult { next: next, text: text }`）：

```
struct ImpResult {
    text: string;        // 拼接结果，成功时是模块文本，失败时是已成功拼接的部分
    failed: bool;
    missing: string;     // 第一个解析不到的名字，按源码原样（保留引号形态），供诊断
    path: string;        // 该名字解析后尝试过的路径，供诊断与排查
}
```

**为什么用 struct 而不是哨兵**（重申 §4.1）：`main.cpp:441-446` 记录过教训 ——「a sentinel that the decoy naturally provides cannot tell the decoy apart」。合法空模块会让空串哨兵失效。

**签名变化：**

```
旧: fn imp_gather(tree: string, seen: string): string
新: fn imp_gather(tree: string, seen: string, base_dir: string): ImpResult
```

`base_dir` 是新参数，用于字符串路径的相对解析（§4.3 选了 C++ 语义）。递归调用（`:2909` 那句 `imp_prune_module` 内部若再进 `imp_gather`）都要传对应的 `base_dir`。

**关于 `missing` 与引号**：`missing` **保留源码原样**（`"../x.miko"` 带引号），但**诊断文本里打印时去掉引号**。理由：R0-d 要求错误文本不含嵌套引号；而排查时人需要看到「用户写的是什么」。两者用不同字段承载（`missing` 给排查看，诊断给用户看）。

## A.3 `imp_resolve` 的失败表达

现状（`:2449-2468`）：找不到时 `return direct` —— 返回一个**猜测路径**。调用方只能靠 `file_exists` 二次判断，这就是「猜」的来源。

新形态二选一（设计上推荐前者，因为不改 `imp_resolve` 的调用面）：

* **A（推荐）**：`imp_resolve` 增加一个 `found` 出参或返回 struct；`file_exists` 的判断移到它内部，**返回即代表找到**。
* **B**：保留现状，但把 `file_exists` 判断提升为**唯一的判定点**，且 `imp_gather` 在 `else` 分支必须设置 `failed`。改动最小，但「猜路径」仍然存在，只是被检查了。

**推荐 A**，因为 B 会让「路径猜错了但文件恰好存在」这种情形继续可能（例如 `import core.math` 猜出 `stdlib/core/math.miko` 恰好存在，是对的；但 `import "../x.miko"` 猜出某个怪路径恰好存在，就是错的模块）。**A 让「解析」与「存在性」成为一个决定。**

## A.4 `compile_file` 的检查点

在 `:2938` 之后、`:2939` 之前插入失败检查（这是唯一必要的新检查点）：

```
let gathered = imp_gather(tree, "", dir_of(source_path));
if gathered.failed {
    eprint("miko: cannot find module " + strip_quotes(gathered.missing));
    eprint("miko: looked for " + gathered.path);
    print("failed");
    return 1;
}
let imported = gathered.text;
```

**四条要求：**

1. **在 `generate_ir` 之前返回** —— IR 不产生，`R0-c`/`R0-e` 同时满足。
2. **`print("failed")` 与 `return 1`** —— `R0-a`/`R0-b`。
3. **`strip_quotes(missing)`** —— `R0-d`。不打印 `'"../x.miko"'`。
4. **`.ast` / `.sema` 仍然写**（`:2929`/`:2931` 不动）—— 保留排查现场，这是 `:2926-2928` 注释的原意。

**错误文本形态建议：**

```
miko: cannot find module ../x.miko
miko: looked for C:\...\out\t19\x.miko
```

两行：第一行是**用户写的**，第二行是**编译器试的**。今天的单行错误只说「找不到 X」，不说「去哪找过」，用户无法判断是路径写错还是环境不对。这与 `read_file` 失败时的 `failed to open input file: <path>`（C++ 侧行为）精神一致。

## A.5 引号分支与相对路径（`imp_gather:2901-2913` 重写）

```
旧: let dotted = trim_line(substring(line, 11, len(line) - 11));
    let alias = imp_alias_of(dotted);
    ...
    let path = imp_resolve(dotted);

新: let raw = trim_line(substring(line, 11, len(line) - 11));
    let is_path = raw 以 " 开头且以 " 结尾;        // 引号即 isStringPath 的线格式标记（§1.2）
    let name = is_path ? strip_quotes(raw) : raw;
    let alias = is_path ? imp_alias_of_path(name) : imp_alias_of(raw);
    ...
    let path = is_path ? join_path(base_dir, name) : imp_resolve(raw);
```

**三处必须小心：**

1. **引号判定必须在 `trim_line` 之后** —— 否则行尾的 `\r`（若树文本是 CRLF）会让「以 `"` 结尾」判断失败。实测当前树文本是 LF，但不要依赖它。
2. **`is_path` 分支绝对不能做 `.` → `/` 转换** —— 这是 `R4` 判据（`a.b.miko`）。`imp_dotted_to_path` 只用于 dotted 形态。
3. **别名来源**：dotted 形态用 `imp_alias_of`（取第一个 `.` 之前）；路径形态应当取**文件名去扩展名**（`../x.miko` → `x`，`lib/foo.bar.miko` → `foo.bar`？需定）。实测 `import "../x.miko" as x;` 与 `import "helper.miko" as h;` 都显式带了 `as`，**所以无 `as` 的路径形态今天没有用例** —— 建议**无 `as` 时按文件名去扩展名**，并写进 `imp_alias_of_path` 的注释。

## A.6 `compile_self_to` 的防御性收尾（无红判据，如实标注）

`compile_self_to` 当前返回 void、`:2970` 无条件 `success`。改法：让它返回 `i32`，`success` 只在无失败时打印。

**但必须写明：今天构造不出让它失败的输入**，因为：
* `combine_modules()` 读 `compiler/<name>.miko`，名字来自硬编码列表，必然存在（不存在则 `read_file` 的行为需确认）
* `generate_ir` 内部的能力拒绝是 `exit(1)`，直接终止

所以这一条是**契约完整性**，不是缺陷修复。**不能给它编一条红判据。** 写进提交说明，别混进验收表。

## A.7 提交划分

**一个提交**，标题性质：`fix(import): give module resolution a failure channel, and stop reporting success without one`

涉及文件（预计）：`compiler/main_ll.miko` 一个。**不涉及** `src/**`（C++ 侧语义已正确，`resolveImportPath:504` 不用改）、不涉及 `tests/**`（用例由 §5 定义、按 Lead 决定另立）。

**它会移动自举定点** —— 按 T3 教训：实现后必须在**提交后的树**上跑三代，先贴 `rebuild-stage0 -Check` 的 verdict 再贴读数（纪律第 9 条），台账新增条目、旧条目保留。

## A.8 实现前必须先确认的三件事

### A.8.1 已完成的两项（本轮核实）

1. **`imp_gather` 只有一个调用点**：`main_ll.miko:2938`。无递归，无其他调用方。所以 `base_dir` 的传递没有嵌套递归问题，改动面比预期小。
   * **但由此发现一个独立缺口**：`imp_gather` 只扫**入口文件**的 `ImportPath` 行（`:2899-2916` 的循环只遍历 `tree`），所以**被导入模块自己的 import 不被跟进**。`import` 链（A 导入 B、B 导入 C）在 self 侧没有递归解析。这不是 T19 的触发条件，但同属 import 面，记为 T9 输入。
2. **`read_file` 是内建函数**（`codegen_ll.miko:1711` 的内建名单、`:2226-2228` 发 `miko_read_file`），不是 `main_ll.miko` 里定义的。它的失败行为（返回空串还是终止）需在实现前实测一次 —— 这决定 `combine_modules()` 能否真的失败（A.6 的判定）。

### A.8.2 仍需决定的一项

`imp_alias_of_path` 对「无 `as`」与「文件名含多点」的期望语义。今天所有路径形态用例都显式带了 `as`，所以没有既有行为可循 —— 需要 Lead 或实现者定一个（建议：无 `as` 时取文件名去最后一个扩展名）。

---

# 附录 B：一个更强的复现 —— 合法源码 + 换目录 = 同样的谎

A.8 核实过程中发现，T19 的打击面**不限于畸形的字符串路径**。同一份**完全合法**的源码，只改运行目录：

```miko
// out/t19/trans/main.miko
import core.math as m;
fn main() { print(m.max_i64(1, 2)); }
```

| 运行目录 | stderr | stdout | exit | 写出的 IR |
|---|---|---|---|---|
| 仓库根 `mikolang/` | （空） | `success` | 0 | 正确 |
| `out/t19/trans/` | `miko: cannot find module 'core.math'` | **`success`** | **0** | **INVALID**：`use of undefined value '@m__max_i64'` |

原因：`imp_stdlib_root()`（`:2434-2439`）用 **cwd 相对**探测：

```
if file_exists("stdlib/core/math.miko") { return "stdlib"; }
return "../stdlib";
```

在 `out/t19/trans/` 下两条都不成立，于是 `core.math` 解析不到 —— 但 `compile_file` 照旧报 `success` + exit 0 + 写 IR。

**这条比附录前的所有复现都更值得进验收表**，因为：

1. 它**不需要任何畸形输入**。用户写的是教科书式的正确代码。
2. 它证明 T19 不是「字符串路径特例」，而是**任何解析失败**都会触发。修法必须是通用的失败通道，不能只补引号分支。
3. 它同时暴露了 `imp_stdlib_root` 的 cwd 依赖 —— 这是 §4.3 那个契约问题（相对谁解析）在 **stdlib** 上的同一种病。C++ 侧用 `findStdlibRoot(importerPath)` 从导入文件向上走，不看 cwd；self 侧看 cwd。**两个引擎对同一份源码的可编译性取决于用户在哪个目录敲命令**，这一条本身就该记为缺陷。

对应新增判据见施工图 `R9`。修 T19 时必须一并处理 `imp_stdlib_root` 的 cwd 依赖，否则 R9 仍会红 —— 而只修引号分支是实现者最可能犯的窄化。

## B.1 同一教训在同一项目里第二次发生（应当进复盘）

`src/main.cpp:475-501` 的 `findStdlibRoot` 里有一段注释，写的就是 T19 这个病：

> No fallback to `current_path() / "stdlib"`. That guess returns a path that usually does not exist, so the failure surfaced much later as "cannot open <some deep file>" and named a symptom three steps away from the cause. Whoever hit it had to reason backwards from an unrelated path to learn that no stdlib had been found.

拆开看，每一句都对应 T19 的一条错误：

| 注释里的话 | 对应 T19 的哪一条 |
|---|---|
| "That guess returns a path that usually does not exist" | `imp_resolve` 失败时 `return direct` —— **猜一个路径** |
| "the failure surfaced much later" | `imp_gather` 吞掉失败，失败推迟到 clang |
| "named a symptom three steps away from the cause" | 用户看到 `use of undefined value '@x__x_val'`，真正原因是「模块没找到」 |
| "had to reason backwards from an unrelated path" | 最坏情形：IR 合法但少了一个模块，**连症状都没有** |

**C++ 侧在某个时间点踩过这个坑，把结论写进了代码注释，并且把那个兜底删掉了。self 侧的同一段逻辑至今保留着兜底。**

这不是「两侧不一致」，是**同一条教训在同一个仓库里的第二次发生**。它说明三件事：

1. 这个坑对实现者不显然 —— 一个聪明人在一处写下正确结论，另一个聪明人在另一处又犯一遍；
2. **注释不够**。C++ 侧那条注释写得很好，但它救不了 self 侧，因为它躺在另一个文件里。真正防住的是「删掉兜底」这个动作**加上一条会红的判据**；
3. 所以 T19 的验收必须有 **R9**，不能只在注释里写「不要兜底 cwd」。

**给复盘的建议**：把 `src/main.cpp:495-498` 那段注释当作「失败必须立刻响亮」这条纪律的出处引用，并在 T19 提交信息里链到它。后人搜「为什么不能猜路径」，应当同时找到 C++ 侧的原始结论与 self 侧的这次复发。

---

# 附录 C：相邻缺陷 T19b（Lead 独立复现，我方已定位根因）

> 证据来源：Lead 的独立复现（`out\lead_verify`）+ 本附录的实测（`out\t19b_verify`）。
> **T19b 与 T19 不是同一个根因，修法不同、判据不同。** 但它们都在 `compiler/main_ll.miko` 的 import 族里，T19 施工时必须知道它的存在。

## C.1 现象

两个 import，第二个模块的**模块体没被 splice**，且调用点前缀是「错的」：

```miko
import core.math as math;
import core.string as string;
fn main() { print(math.max_i64(3, 9)); print(string.string_concat("a", "b")); }
```

```
define i64 @core__max_i64(i64 %a, i64 %b)      ← 只有第一个模块
define i32 @main(i32 %argc, ptr %argv)
%t5  = call i64 @core__max_i64(i64 3, i64 9)              ✓
%t10 = call i64 @string__string_concat(ptr %t7, ptr %t9)  ✗ 未定义
ircheck: INVALID — use of undefined value '@string__string_concat'
exit=0, stdout=success, stderr 为空
```

## C.2 三个问题的答案（带代码位置）

### Q1：前缀是怎么算的？定义侧与调用侧各在哪个函数？

**只有一条前缀规则**：`mangle_pair(module, name)`，`compiler/codegen_ll.miko:861-875`。它的注释（`:855-860`）写明了设计意图：

```
// Definitions are emitted as `module__name`; a call spelled `alias.fn(...)`
// resolves to `alias__fn`, and a bare `fn(...)` resolves to the enclosing module.
// `main` keeps its name as the entry point.
fn mangle_pair(module: string, name: string): string {
    if name == "main" { return "main"; }
    let dot = find_char(name, 0, '.');
    if dot < len(name) {                                  // 名字里带点
        let alias = substring(name, 0, dot);
        let fn_name = substring(name, dot + 1, len(name) - dot - 1);
        return alias + "__" + fn_name;                    // ← 用「拼写里的别名」
    }
    if module == "" { return name; }
    return module + "__" + name;                          // ← 用「enclosing module」
}
```

| 侧 | 位置 | 喂进去的 `module` / `name` |
|---|---|---|
| **定义侧** | `collect_funcs:899` 调 `mangle_pair(module, ...)` | `module` = 当前 `Module <label>` 行的 label。这个 label 由 `imp_gather:2909` 的 `imp_prune_module(alias, ...)` 决定，`:2878`/`:2884` 发出 `"Module " + alias` |
| **调用侧** | `parse_named_call:2625` 调 `mangle_name(state, tok)` → `mangle_pair(state.module, tok)` | `tok` = 调用拼写（`math.max_i64`）；`state.module` = 当前 `Module` 行 |

**所以 `core__` 与 `string__` 不是两条规则产生的。** 调用侧的 `tok` 带点，`mangle_pair` 走第一个分支，用拼写里的别名 `string` → `string__string_concat`。这是**朴素默认值**。

### Q2：为什么 import 数会改变它？

**它不改。「import 数」不是变量。**

实测矩阵（`out\t19b_verify`，全部 exit=0）：

| 组 | imports | first segment | DEFINE | CALL | 结果 |
|---|---|---|---|---|---|
| **A** | `core.math`, `core.string` | `core`, `core` **碰撞** | 只有 `core__max_i64` | `@core__max_i64`, **`@string__string_concat`** | 第二个模块丢失，INVALID |
| **B** | `core.math`, `acme.math` | `core`, `acme` **不同** | `core__max_i64`, **`acme__triple`**, `acme__adjust` | 全部正确 | **两个都 splice 成功，VALID** |
| **D** | `core.string`, `core.math`（A 的顺序互换） | `core`, `core` 碰撞 | 只有 `core__string_concat` | **`@math__max_i64`**, `@core__string_concat` | **丢的是另一个模块** |
| E | `core.math`, `core.string`, `core.io` | 全 `core` | 只有 `core__max_i64` | `@core__max_i64` | 丢两个，但没调用 → 意外 VALID |

**A 与 B 都是 2 个 import，结果不同。D 证明是「第一个赢，后续同首段的被丢」。** 所以变量是 **first segment 是否碰撞**。

**那条依赖分支的确切位置**：

```
compiler/main_ll.miko:2903   let alias = imp_alias_of(dotted);
compiler/main_ll.miko:2904   if !imp_loaded(marks, alias) {        ← 去重键是 alias
compiler/main_ll.miko:2905       marks = marks + alias + "\n";
compiler/main_ll.miko:2906       let path = imp_resolve(dotted);
compiler/main_ll.miko:2907       if file_exists(path) { … splice … }
```

`imp_alias_of`（`:2441-2447`）**返回第一个点之前的子串**，**完全忽略 `as` 子句**：

```
fn imp_alias_of(dotted: string): string {
    let dot = find_char_in(dotted, 0, '.');
    if dot < len(dotted) { return substring(dotted, 0, dot); }   // core.math → "core"
    return dotted;
}
```

于是 `core.math` 与 `core.string` 的 alias **都是 `core`**，第二次 `imp_loaded(marks, "core")` 为真 → **整段跳过，模块体从未读入**。

### Q3：单 import 的对照组都是 `core__`，所以「正确的规则是首段」？

**这个推断不成立，要紧。** `core__` 不是任何规则产出的，是**兜底查找纠正**出来的：

```
compiler/codegen_ll.miko:2621-2636   parse_named_call
    let target = mangle_name(state, tok);          // math.max_i64 → math__max_i64
    let entry = funcs_lookup(state.funcs, target);
    if entry == "" {                               // 没找到
        let bare = substring(tok, dot + 1, ...);   // "max_i64"
        entry = funcs_lookup_bare(state.funcs, bare);   // 全程序按裸名搜
        if entry != "" { target = signature_name(entry); }   // → core__max_i64
    }
```

链路：`mangle_pair` 给的朴素名 `math__max_i64` → 查不到（模块 label 是 `core` 不是 `math`）→ 按裸名 `max_i64` 全程序搜 → 命中 `core__max_i64` → **纠正**。

**模块体在 → 兜底成功 → 调用点被自动纠正。模块体不在 → 兜底失败 → 朴素名 `string__string_concat` 原样进 IR。**

所以 `string__` 前缀不是「第二个 import 走了另一条规则」，而是**兜底失败后裸露出来的默认值**。

## C.3 对 Lead 两处推论的更正

| Lead 的判断 | 实测结论 |
|---|---|
| 「修 T19b-1 而不修 T19b-2，会得到一个'符号定义了但仍然未定义'的 IL」 | **不成立**。B 组证明：模块体一旦被 splice，兜底就成功，调用点被自动纠正成 `acme__triple`。**不需要单独修前缀。T19b-2 不是独立缺陷，它是 T19b-1 的可见面。** |
| 「失败通道建好后，T19b 的症状会从'IR 非法'变成'编译失败且说清原因'」 | **不成立**。T19b 全程 `stderr` 为空 —— 模块**找到了**（`file_exists` 为真），是被 `:2904` 的去重静默跳过。**T19 的通道不会碰到它。** |

**推论（关键）：T19 的修复不会让 T19b 变可见。T19b 必须有自己的红判据。**

## C.4 T19b 的修法与判据

**根因一个**：`:2903` 用 `imp_alias_of(dotted)` 当模块 label 与去重键，而这个函数返回首段、忽略 `as`。

**仓库里已有正确规则**：`nr_module_name`（`:904-922`），注释还写明它已经修过同类问题：

```
// The name a module is called by in this file. `import acme.math as pkg` gives
// `pkg` from the ImportAlias line, and `import core.io` with no `as` is called
// `io` - the last segment of the dotted path. Reading only ImportAlias made every
// un-aliased import look undefined.
fn nr_module_name(tree: string, i: i64, path: string): string {
    let alias_line = imp_line_at(tree, imp_next_line(tree, i));
    if imp_starts(alias_line, "ImportAlias ") { return const_line_name(alias_line, 12); }
    … 取最后一个点之后 …
}
```

**两个候选修法：**

| 方案 | 改法 | 效果 | 代价 |
|---|---|---|---|
| **A（推荐）** | `imp_gather:2903` 改用 `nr_module_name` 的规则（`as` 别名优先，否则末段） | label 变成 `math` / `string`；调用 `math.max_i64` → `math__max_i64` **直接命中**，不依赖兜底 | 去重键同时变正确（`math` ≠ `string`）。**副作用**：所有 stdlib 调用的符号名会从 `core__*` 变成 `io__*`/`math__*`/`string__*`，**移动定点哈希、影响所有现存 IR 比对** |
| **B（保守）** | 保留首段作 label，但**去重键改用完整 dotted path**（`:2904` 的 `alias` → `dotted`） | 两个模块都 splice，label 都是 `core`；调用靠兜底纠正，行为与今天单 import 一致 | 改动最小，符号名不变，**不动定点哈希**。但兜底仍是主路径，且同一模块内两个 import 会重复 splice（需在 `marks` 里记 dotted 即可避免） |

**我的判断：T19b 先做 B（最小、不影响任何现存 IR），把 A 作为独立议题**（它改善命名质量，但代价是全程序符号名变动，必须单独验收）。

**判据（必须能红）：**

| # | 判据 | 今天 |
|---|---|---|
| **N1** | 两个 import 同首段 → **两个模块都被 splice**，两个调用点都能解析 | **红**（A 组：只有 `core__max_i64`） |
| **N2** | 顺序无关：A 与 D 两种顺序，**被定义的两个函数集合相同** | **红**（顺序决定了丢哪个） |
| **N3** | 两个 import 不同首段 → 仍正确（**防退化**） | 绿（B 组），必须保持 |
| **N4** | IR 必须 `VALID` | **红**（A/D 组 `INVALID`） |
| **N5** | **`stderr` 非空 或 exit≠0** —— 但 T19b 修好后应当**不报错**（模块确实找到），所以这条判据应当是：**修好后 N4 绿且 stderr 仍为空** | 说明 T19b 是「静默正确」，不是「响亮失败」 |

**注意 N5**：T19b 不应被修成「报错」。模块**是找得到的**，缺的是 splice。把它修成报错是另一类错误。

## C.5 一个未被实测的潜在缺陷（如实标注）

`funcs_lookup_bare`（`:2631`）是**全程序按裸名搜索**。`:856-857` 的注释自己承认同名的模块私有函数存在（`find_char` 在多个模块里都有）。

**若两个模块导出同名函数**，兜底会取第一个命中 —— 可能取错。这是独立于 T19b-1 的潜在缺陷，但**本附录没有实测它**（造这个用例需要写 `packages/` 或相对路径 import，后者今天还不能用，前者会污染工作树，与工具链的定点实验冲突）。

**标注为：已识别、未实测、需要专门用例。**

---

# 附录 D：self 的 `--emit-ir` 的消费者（T19 第 3 步的真实爆炸半径）

改 `imp_gather` / `imp_stdlib_root` 会影响谁 —— 实测，不是估计。

## D.1 两个同为 `miko.exe` 的可执行文件，CLI 形态不同

```
self : dist/miko.exe                 --emit-ir <src> <prefix>
C++  : build-vs-llvm/.../miko.exe    <src> --compile --emit-ir -o <full-filename>
```

周长不同：**self 吃前缀**（自己拼 `prefix + ".ll"`），**C++ 吃完整文件名**。传错一个就会出现 `self.ll.ll` 这种产物 —— `tools/stdlib-diff.ps1` 头部注释记录的正是这个坑：它曾把 `self.ll`（文件名）当 self 的前缀传，IR 落到 `self.ll.ll`，断言找 `self.ll` 找不到，于是**self 列在每个用例上都报 FAIL，无论编译器好坏**。

**两个同名可执行文件 + 不同 CLI 形态 = 一个必然会被再搞混一次的坑。** 写下这一条是因为我本人在本轮就搞混过（把 `dist/miko.exe` 当成 C++ 侧，实际它是 self；无参运行等于 `--self out/whole_program`）。

## D.2 消费者清单：**三个**，不是一个

| # | 位置 | 调用形态 | 走 self 的 `imp_gather`？ |
|---|---|---|---|
| 1 | `.github/workflows/release.yml:505` | `./stage1/miko --emit-ir "$src" "verify-$target/$name"` | **是** |
| 2 | `tools/stdlib-diff.ps1:356` | `@("--emit-ir", $source, $selfPrefix)` | **是** |
| 3 | `tools/dwarfcheck.ps1:105` | `@('--emit-ir', $src, $prefix)`（`-IROnly` 时） | **是** |
| — | `tools/lib/miko-stage0.ps1:430` | `compiler/main_ll.miko --compile --emit-ir -o $ir` | **否** —— C++ 侧 |
| — | `release.yml:273` `:418` | 同上 | **否** —— C++ 侧 |
| — | `tools/difftest.ps1:358`、`examples-gate.ps1:94`、`type-matrix.ps1:58`、`static15cpp.ps1` | `<src> --compile --emit-ir` | **否** —— C++ 侧 |

**`dwarfcheck.ps1:105` 一度被标为"可能是 self"，已核清：是。** 依据 `:63` 默认 `$Compiler = Join-Path $RepoRoot "dist/miko$(Get-MikoExeSuffix)"`，而 `dist/miko.exe` 是 self。

## D.3 由此得到的两条推论

**① 三代门禁本身不经过 `imp_gather`，但发布链的交叉验证与两个车道经过。**
真正的 bootstrap 第一步（`miko-stage0.ps1:430`）用 C++ 侧的 `--compile --emit-ir` 编 `compiler/main_ll.miko`，不碰 self 的 import 解析。但上面三个消费者碰。**所以"R9 转绿与 `-Generations 3` 无关"只对门禁本身成立，对发布链不成立。**

**② `--self` 不经过 `imp_gather`。**
`compile_self_to` 走 `combine_modules` + 硬编码 `module_list()`（`main_ll.miko:61`），读 `compiler/<name>.miko`。**`--self` 的 import 解析路径与 `--emit-ir` 是两条独立的实现** —— 这也是 T19b（`module_list` 硬编码）能长期隐藏的原因。

## D.4 `stdlib-diff` 的绿能证明什么（自我限定）

第 3 步实测（新编译器与基线 `dist/miko.exe`，逐列完全一致）：

```
pass=9/9  real-defects=0  unexpected-pass=0  environment-unready=0
```

**但这只能证明"我的改动没让它变红"，不能证明"它今天报的绿是真的"。**

原因是标准库席位实测到的 self **fail-open**：编译器报 `success`、exit 0，IR 里 `@s__is_valid_utf8` 从未定义，靠 clang 才现形。`stdlib-diff` 的 `self-llvm` 判据是"编出 IR 且 exit 0"，**不做符号定义检查**，所以对这类缺陷必然报 PASS。

证据就在它自己的用例表里：`prune_failopen` 一行，`Interp=FAIL`、`CppLLVM=FAIL`、`SelfLLVM=PASS`，而 Status 判 **PASS**（因为它只声明 `self-llvm`）。**这个用例名字里就写着 failopen，它把 fail-open 当成期望行为记录了。**

修法是 T29（产出 IR 前检查所有被引用符号都有 `define`），排在 T19c 之后。