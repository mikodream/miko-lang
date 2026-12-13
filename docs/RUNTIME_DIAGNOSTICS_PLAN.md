# 运行时诊断位置化 —— 改进方案

状态：格式决议待 Team Lead 最终批准。本文只做方案与影响面核对，不含 runtime、codegen_ll、CI 或期望文件改动。

提出：Miko 运行时与工具链负责人
范围：自举（stage1，即真正发布出去的那一个）LLVM 后端的运行时守卫诊断 + 运行时入口。

---

## 0. 结论摘要

一项改进：**让运行时失败携带 `file:line`，并把三套引擎的运行时诊断收敛到与静态诊断相同的格式。**

理由不是审美。`docs/ERROR_MODEL.md` 已经把这件事写成了契约，而契约里这一半从未实现：

- 第 22 行：「运行时错误包含稳定类别、平台错误码、可读消息和 **source position**。」
- 第 112 行：「**编译失败和运行时失败都使用同一基本格式**。」
- 第 15 行：数组越界属于「程序员错误」，默认处理是「**debug 构建提供位置**」。

今天这三条全部不成立：运行时失败只有一行裸消息，没有位置，而且三套引擎给出**三种不同格式**。

关键事实：**位置信息已经算出来了，只是被丢掉。** 见 §2.4 —— DWARF pass 已经把 `!DILocation(line: 3)` 挂在**报错的那条 call 指令本身**上。

因此这不是「新增一个子系统」，而是「把已有的信息接到输出上」：一个 runtime 函数、一个 emit 函数、DWARF pass 里一条规则、一个校验脚本。

**一个必须先说的话**：本工作区此刻有别人在并行改诊断（`include/miko/diagnostic/`、`src/diagnostic/`、`Token.h`，以及 `docs/PROPOSAL_FRONTEND_REJECTION.md`）。那些处理的是**静态**错误（拒绝语法错误），本方案处理**动态**错误（越界、除零），文件零重叠、错误不重叠，但**输出格式必须共用一套**。所以本方案的运行时入口从第一天就把错误码做成参数，不单方面定义码表。见 §3.6。批准前建议做 10 分钟格式对齐。

---

## 1. 为什么是这一项（其余候选为何落选）

| 候选 | 判断 |
| --- | --- |
| 标准库 | 只有 4 个模块（`core/{collections,io,math,string}.miko`），缺 map / sort / 格式化。价值高但**边界不清**：等于开一条产品线，且没有可验收的书面契约。 |
| CLI | `--version/--help/--run/--compile/--emit-*` 已齐；退出码方面没找到实际故障。价值低。 |
| 构建 | 根目录 19 个 `*.obj`、10 个 `build*` / `cmake-build-*` 目录属于卫生问题（见 §12 附带发现），价值低、无设计含量。 |
| 调试工具链 | DWARF 已做完并有 CI 守护（`tools/dwarfcheck.ps1`，gate 与 release 双覆盖）。没有明显缺口。 |
| 运行时 GC / 线程 | 最近四次提交都在做（`d9330f6`、`4f5e401`、`8a16264`、`3a3c482`），正在别人手里推进，不宜插入。 |

选中项恰好落在「运行时 + 调试工具链」的交点上，并且是**唯一一项有已写好的契约、明确的缺口、且缺口可以用很小的改动补上的**。

---

## 2. 现状证据

全部在本机实测，仓库 `C:\Users\Administrator\project\miko\mikolang`，HEAD `d9330f6`。

### 2.1 静态诊断：完整、漂亮、有 CI 守护

```powershell
.\dist\miko.exe tests\diff\27_unknown_type.miko out\evidence\st
```

```text
error: unknown type 'Nope' for variable 'a'
 --> tests\diff\27_unknown_type.miko:2:12
  |
2 |     let a: Nope = 1;
  |            ^
```

`tools/static15.ps1` 在 gate.yml 与 release.yml 两处强制这一格式（15 个用例逐个要求 `file:line:col` + caret）。

### 2.2 运行时诊断：三套引擎三种格式，全都没有位置

同一个失败（`tests/diff/11_div_zero.miko`：`print(10 / z)`，z = 0）：

| 引擎 | 实测 stderr |
| --- | --- |
| stage0 解释器 `--run` | `error: division by zero` |
| stage0 LLVM 后端 | `runtime error: division by zero` |
| **自举后端（发布的就是它）** | `division by zero` |

数组越界（`tests/diff/10_array_bounds.miko`）在自举后端：

```text
array index out of bounds
```

三种措辞、零个位置。注意自举后端连 `runtime error:` 前缀都没有。

复现命令见 §7.1。

### 2.3 缺陷在代码里的确切位置

自举后端的守卫出口只有一个函数，`compiler/codegen_ll.miko:1876`：

```miko
fn emit_runtime_check(state: GenState, condition: string, message: string): GenState {
    ...
    let s2: GenState = st_emit(text.state, "call void @miko_eprint_str(ptr " + text.name + ")");
    let s3: GenState = st_terminate(s2, "call void @exit(i32 1)");
    let s4: GenState = st_terminate(s3, "unreachable");
    return st_label(s4, ok.name);
}
```

调用点只有两个，都在同一个文件：

- `:1970` 除法守卫 —— `emit_runtime_check(s1, chk.name, "division by zero")`
- `:2398` 数组越界守卫 —— `emit_runtime_check(s3, both.name, "array index out of bounds")`

`runtime/miko_runtime.c:1589` 有一段注释，说明作者本来就打算让 IR 走运行时函数：

```c
/* Fatal diagnostic used by the generated IR for its own guards (division by
 * zero, index out of range, and so on). ... */
void miko_runtime_error(const char* message) {
    fprintf(stderr, "runtime error: %s\n", message);
    exit(1);
}
```

也就是说：**运行时早就提供了正确的入口，自举后端却没用它**，而是自己拼 `miko_eprint_str` + `exit`。stage0 的 C++ 后端（`src/codegen/NativeCompiler.cpp:2009` → `emitRuntimeAbort`）用的是 `miko_runtime_error`，所以两边措辞才不一样。

另有一个隐患：`miko_eprint_str` 同时被**用户可见的 `eprint` 内建**使用（`codegen_ll.miko:2257`）。所以「在 IR 里认出这是守卫」不能靠这个符号 —— 这是设计上的硬约束，见 §3.3。

### 2.4 决定性事实：位置已经算出来并挂在那条 call 上

`.\dist\miko.exe --emit-ir tests\diff\11_div_zero.miko out\evidence\dz_self` 的产物（`out/evidence/dz_self.ll`）：

```llvm
55: br i1 %t2, label %check.ok0, label %check.fail1, !dbg !7
56: check.fail1:
57: %t4 = getelementptr inbounds [34 x i8], ptr @.str.3, i64 0, i64 16, !dbg !8
58: call void @miko_eprint_str(ptr %t4), !dbg !9        ← 报错这条 call
59: call void @exit(i32 1), !dbg !10
60: unreachable, !dbg !11
...
81: !9 = !DILocation(line: 3, column: 0, scope: !4)     ← 第 3 行，正是 print(10 / z)
```

`11_div_zero.miko` 第 3 行就是 `print(10 / z);`。**第 58 行那条报错指令已经带上了正确的行号。**

这个行号来自 `dwarf_finish`（`codegen_ll.miko:3596`）这个后处理 pass：它扫描 IR 文本，用 `;@miko <line>` 注释标记维护 `pending_line`（`:3654`），给每条指令挂 `!DILocation(line: pending_line)`（`:3664-3673`）。而 `generate_ir` 的最后一行（`:4210`）无条件 `return dwarf_finish(assembled, source_path)`，所以这个 pass 一定跑。

一句话：**信息在，没接出去。**

### 2.5 为什么拿不到位置的顾虑不成立

`codegen_ll.miko:3760` 有一条明确的设计决定：

> 把标记放在语句循环顶部，才让每条语句都被覆盖，**而不必把行号穿过下面几百个 emit 站点**。

所以「给 `GenState` 加个 `cur_line` 字段、逐个 emit 站点传下去」是**违背既有架构**的，而且 `GenState` 在多个地方以字面量整体重建（`:3725`、`:3771` 等），改动面大。

本方案因此不碰 `GenState`，把行号交给**已经在做这件事的 pass**。这是刻意顺应 :3760 的决定，而不是绕过它。

### 2.6 现有的验证盲区（这是方案另一半的理由）

`tests/diff/10_array_bounds.error` 和 `11_div_zero.error` 是 `mustFail` 用例。`tools/difftest.ps1:263-264` 对它们的判定是：

```powershell
$diagnosed = ($res.Stderr -ne "")
$ok = ($res.Outcome -eq "error") -and ($res.Output -eq $expected) -and $diagnosed
```

**只要求 stderr 非空，从不比对内容。** 两个 `.expected` 文件是空文件（因为运行时失败只写 stderr）。

结论：把 `division by zero` 改成乱码，CI 依然全绿。运行时诊断文本在当前工程里**零覆盖**。所以本方案必须自带校验，否则改完也无法证明没退化。

---

## 3. 设计

### 3.1 原理

分三层，各层职责单一：

1. **发射层**（`emit_runtime_check`）：只声明「这里是个守卫失败出口，消息是 X，位置暂时未知」。用 `ptr null` 作位置占位。
2. **后处理层**（`dwarf_finish`）：它已经知道每条指令的行号和 `source_path`，把占位替换成真正的 `"<path>:<line>"` 字符串常量。
3. **运行时层**（`miko_runtime.c`）：按契约格式打印，然后 `exit(1)`。

为什么占位用 `ptr null` 而不是像 `;@pend` 那样留一个待解析标记：`ptr null` 是**任何阶段都合法的 IR**。即使某条路径没跑 pass，产物依然能汇编、能链接，只是丢了位置。这符合 `BUILD.md` 第 526 行那条原则 ——「宁可退化，也不要产出非法中间物」。而 `;@pend` 若没被解析，留在文本里的是注释，同样是合法 IR；两者思路一致。

### 3.2 运行时入口

新增（**增量，不改旧函数**）：

```c
void miko_runtime_fail(const char* code, const char* message, const char* where);
```

输出外壳决议：

```text
error: division by zero
 --> tests/diff/11_div_zero.miko:3:12
  |
3 |     print(10 / z);
  |            ^
```

运行时实际可提供的字段是 `runtime code`、`message` 和 `where`。首行必须保持 `error:` 起始，以兼容 `tools/static15.ps1` 当前的匹配逻辑。位置行沿用 ` --> file:line:column`，后续源码行和 caret 仅在调用方仍持有源码时渲染。二进制运行时默认只持有 `where`，因此运行时实现阶段至少输出首行和位置行，不能伪造源码行或 caret。

`E_*` code 属于结构化字段或可选内部值。它暂不渲染为 `error[E_*]:`，避免破坏既有 `error:` 匹配和静态诊断脚本。未来前端统一渲染时，代码字段可以附加到结构化诊断对象，文本外壳仍需维持兼容策略。

`where` 使用 `file:line:column`。缺少位置时省略位置行，仍输出 `error: message`。`code` 为空时也不改变首行格式。运行时继续 `exit(1)`。

保留 `miko_runtime_error` 不动：stage0 的 IR 仍然引用它（实测 `dz_stage0.ll:59`），删掉会打断 stage0 链路和已发布的二进制。

### 3.3 发射层改动（`emit_runtime_check`）

守卫失败块从：

```llvm
call void @miko_eprint_str(ptr %msg)
call void @exit(i32 1)
unreachable
```

改为：

```llvm
call void @miko_runtime_fail(ptr @code_msg, ptr null, ptr null)
unreachable
```

- 换符号是必须的：`miko_eprint_str` 与用户 `eprint` 共用（`:2257`），pass 无法区分。
- 三个参数依次是 `code`、`message`、`where`。`message` 用既有的 `intern_string` 生成（它已经返回指向 miko 字符串体的指针，且体是 NUL 结尾，可直接当 C 字符串用）。`code` 和 `where` 先传 `null`。
- 去掉 `call void @exit`：`miko_runtime_fail` 自己会 `exit(1)`。但 `unreachable` 必须保留 —— 新声明不标 `noreturn`，LLVM 要求终止符。
- `GenState` 不动，两个调用点（`:1970`、`:2398`）的签名不动。
- 在 `ir_runtime_decls`（`:3096`，紧邻 `:3123-3124` 的 `exit` / `eprint` 声明）加一行：

```llvm
declare void @miko_runtime_fail(ptr, ptr, ptr)
```

### 3.4 后处理层改动（`dwarf_finish`）

在现有单趟扫描里加一条规则。命中条件（全部满足才改写）：

- `body_open` 为真；
- `pending_line > 0`；
- 当前行包含 `@miko_runtime_fail(` 且以 `, ptr null)` 结尾（即**第三个**参数仍是占位）。

改写动作：

1. 为该 `pending_line` 复用/新建一个字符串常量 `@.loc.<n> = private unnamed_addr constant [<len+1> x i8] c"<path>:<line>\00"`，字节转义复用 `ir_string_bytes` 已有的那套 `\XX` 规则。
2. 把该行**末尾那个** `, ptr null)` 换成 `, ptr <指向该常量首字节的 getelementptr>)`。第一个 `null`（`code`）不动 —— 它是留给 §3.6 码表的占位，与本步骤无关。
3. 常量累积到**独立的 `loc_globals` 缓冲**，最后与 `dwarf_resolve_pending(body_text)` 之前拼接（全局必须落在模块作用域，不能混进函数体）。

若 `pending_line == 0`（函数体在首个标记之前的退化情形，与现有 `;@pend` 处理同类），保持 `ptr null`，运行时只打印消息。

开销控制：同一行只建一次常量（维护一个「已建行号 → 常量名」的小表，或直接按 `pending_line` 变化去重）。编译器自身只有两个守卫形态，实际增量极小。

### 3.5 与既有机制的相似性

这不是新发明的技巧。同一文件里已经有两处同构机制：

- `;@miko <line>` 标记 → pass 消费（`:3651-3657`）；
- `;@pend` 占位 → pass 事后解析（`:3683-3687`、`:3554` 起）。

本方案是第三个：**占位 → pass 解析**。团队不需要学习新概念。

### 3.6 与并行诊断工作的协同（重要）

写这份方案的过程中，同一工作区出现了**别人正在进行的诊断相关改动**（未跟踪 / 已修改）：

```text
 M include/miko/lexer/Token.h
?? include/miko/diagnostic/Diagnostic.h
?? src/diagnostic/Diagnostic.cpp
?? docs/PROPOSAL_FRONTEND_REJECTION.md
?? docs/BUILTIN_SPEC_INVENTORY.md
```

`Diagnostic.h` 已经定义了 `DiagnosticSeverity`、`DiagnosticCode`（`E_LEX_*` 等**稳定错误码**）、`SourceSpan`、`notes`、`DiagnosticBag` —— 正是 ERROR_MODEL 第 94-103 行那套格式的基础设施。`PROPOSAL_FRONTEND_REJECTION.md` 处理的是**另一个缺口**：自举编译器无法拒绝语法错误、且解析失败时无位置。

两者的关系与本方案的定位：

| | 谁的活 | 覆盖的错误 |
| --- | --- | --- |
| 前端拒绝权提案 | 前端负责人 | 词法/语法/语义（**静态**） |
| 本方案 | 运行时与工具链 | 守卫失败（**动态**：越界、除零） |

**不重叠，但共享格式。** 因此本方案自我约束三条：

1. **不单方面定义 `E_*` 码名。** `miko_runtime_fail` 收 `code` 参数，码表由 ERROR_MODEL 实施顺序第 1 步统一裁定；未定前传 `NULL`，输出退化为 `error: <msg>`。这样本方案可以**先落地**，码表到位后只改传参。
2. **不改 `Diagnostic.h` / `Diagnostic.cpp` / `Token.h`。** 那是别人的改动面。本方案的改动全部在 `runtime/` 与 `compiler/codegen_ll.miko`，与该工作**零文件重叠**。
3. **输出结构向 ERROR_MODEL 第 92-103 行靠拢**（`error[CODE]: msg` + ` --> file:line`），这样前端把 `DiagnosticBag` 接到 stage0 之后，两种诊断读起来是同一套语言。

**建议 Lead 在批准前做一次 10 分钟对齐**：确认（a）运行时要不要现在就用 `E_*` 码；（b）` --> ` 前缀与缩进是否以 `Diagnostic` 的渲染为准。这两点若先不定，落地的文本很可能要返工 —— 而返工意味着二次改 IR、二次改不动点 hash，代价远高于现在多问一句。

---

## 4. 文件范围

改动 3 个源文件、新增 1 个校验脚本、2 个期望输出、2 处 CI、1 处文档。

| 文件 | 改动性质 | 内容 |
| --- | --- | --- |
| `runtime/miko_runtime.c` | 新增函数 | `miko_runtime_fail(code, message, where)`，约 12 行，紧邻 `miko_runtime_error`（`:1594`） |
| `runtime/miko_runtime.h` | 新增声明 | 与实现同步；保持头文件准确 |
| `compiler/codegen_ll.miko` | 3 处小改 | `emit_runtime_check`（`:1876`）换符号；`ir_runtime_decls`（`:3096`）加 declare；`dwarf_finish`（`:3596`）加占位解析 |
| `tests/diff/10_array_bounds.stderr` | 新增 | 期望 stderr |
| `tests/diff/11_div_zero.stderr` | 新增 | 期望 stderr |
| `tools/runtime-diag.ps1` | 新增 | 校验脚本，参照 `tools/static15.ps1` 的内联用例表写法 |
| `.github/workflows/gate.yml` | 加一个 step | 在 `static15` 附近加「运行时诊断带位置」 |
| `.github/workflows/release.yml` | 改一个常量 | 重新测定并更新 bootstrap 不动点 hash（见 §6.1） |
| `docs/ERROR_MODEL.md` | 状态注记 | 第 22/112 行两项标注「已由自举后端实现」 |
| `BUILD.md` | 说明 | 记录运行时诊断格式与守卫契约 |

`GenState`、前端（lexer/parser/sema）、解释器、stage0 C++ 后端、GC、线程、标准库：**全部不动**。

---

## 5. 实施步骤

每步都有检查点，任一步失败即停，不要带病往下走。

**第 1 步 — 运行时函数。** 加 `miko_runtime_fail`，并在头文件补声明。此时还没有调用者，IR 不变。
检查点：`cmake --build build-vs-llvm --config Release --target miko` 通过；`dist/gen2.ll` 的 hash 不变。

**第 2 步 — 发射层换符号。** 改 `emit_runtime_check`，并在 `ir_runtime_decls` 加 declare。此时 IR 里出现 `ptr null` 占位，位置仍缺失，但**行为应与改动前一致**（消息相同、退出码 1）。这一步把「换入口」和「加位置」分开，便于定位问题。
检查点：§7.1 三条命令的 stderr 前缀统一为 `error:`，但**行号仍缺**；三者 stdout 与改动前逐字节一致。

**第 3 步 — pass 解析占位。** 改 `dwarf_finish`。
检查点：`--emit-ir` 产物里出现 `@.loc.N`，值含 `:<line>`；`clang -O2` 能汇编（IR 合法性）；运行后 stderr 带 ` --> path:line`。

**第 4 步 — 校验脚本。** 写 `tools/runtime-diag.ps1`（两种模式，见 §7.2），生成两个 `.stderr` 期望文件。
检查点：脚本在 `-IROnly` 与 `-Link` 两种模式下都绿。

**第 5 步 — 自举不动点重测。** 跑 `tools/bootstrap.ps1`，记录新的 gen2 hash。
检查点：三代 IR **逐字节相同**（不动点成立）；新 hash 在 Windows 与 Linux 一致。

**第 6 步 — CI 接线。** gate 加 step；release 更新 pinned hash。
检查点：见 §7.3。

**第 7 步 — 文档。** 更新 `ERROR_MODEL.md` 状态、`BUILD.md`。

---

## 6. 兼容性

### 6.1 自举不动点 hash 必然改变（必须处理）

`release.yml` 里 pin 了一个常量：

```powershell
$expected = 'FAFD73FC5B317FF3'
```

本机实测该 pin 当前**成立**（`out/bootstrap-check/gen2.ll`）：

```text
SHA256            = FAFD73FC5B317FF3B9D2C6BC15AF7E4FA3C2B056914FE23E0E6BF56B4F74C50C
first 16 (pinned) = FAFD73FC5B317FF3
match             = True
```

它断言「IR 不携带 target triple，所以六个平台的自举 hash 相同」。本方案改变了 IR 文本，**这个值一定变**。必须重新测定并更新，否则 release 会在六个平台同时红。

hash 仍然是**跨平台单一值**，因为：

- 位置串里的路径取自 `compiler/main_ll.miko:102` 的 `read_file("compiler/" + name + ".miko")` —— 相对路径、正斜杠，六个平台完全一致；
- 因此实现里**不得**把路径绝对化、也不得把 `/` 转成 `\`。这一条要写进代码注释，否则半年后又会出现「Windows 上 hash 不一样」。

### 6.2 旧产物

- **旧 IR + 新 runtime**：能链接、能跑，行为不变（纯增量函数）。
- **新 IR + 旧 runtime**：链接期报 `undefined symbol: miko_runtime_fail`。这是**响亮且正确**的失败，不会静默算错。发布包内 `runtime/` 与编译器同包分发，用户不会遇到；自行混用者会立刻看到链接错误。要在 `BUILD.md` 记一句。

### 6.3 不受影响的部分

- stage0 解释器与 stage0 C++ 后端：不改，`--run` 仍输出 `error: division by zero`。
- `tools/difftest.ps1` 只比 stdout，且 mustFail 只要求 stderr 非空 → **不会因为措辞变化而红**。这也是为什么本方案能保持小边界（见 §8）。
- 已发布二进制、`dist/miko.exe` 旧版：仍按旧 IR 工作。

### 6.4 语言语义

零影响。没有改语法、类型规则、求值顺序、退出码（仍是 1）。只改了失败时的输出文本，并新增一个 IR 调用。

---

## 7. 验证命令

### 7.1 人工对照（改动前后各跑一次，记录差异）

```powershell
# 解释器（不应变化）
.\build-vs-llvm\Release\miko.exe tests\diff\11_div_zero.miko --run

# 自举后端：IR 里应出现 @.loc.N 且含 ":3"
.\dist\miko.exe --emit-ir tests\diff\11_div_zero.miko out\evidence\dz_self
Select-String -Path out\evidence\dz_self.ll -Pattern 'miko_runtime_fail|@.loc|!DILocation\(line'

# 自举后端：链接后运行，stderr 应带位置
#   （本机 clang 缺 MSVC 头，用 mingw sysroot 链接，见下方注）
clang --target=x86_64-w64-mingw32 -O2 out\evidence\dz_self.ll runtime\miko_runtime.c -o out\evidence\dz_self.exe -fuse-ld=lld
.\out\evidence\dz_self.exe
```

> 注：本机 `clang` 是 LLVM 官方安装，找不到 `stdio.h`（Windows Kits 里只有 `shared/um`，没有 `ucrt`）；`dist\miko-link.bat` 因此在本机无法完成链接。已实测可用的替代是把 `C:\mingw64\bin` 放进 `PATH` 并用 `--target=x86_64-w64-mingw32`。CI 有 mingw + llvm-mingw，不受影响。这一点已影响本方案对「本地能否验证」的判断，写在这里以免后来者踩同一个坑。

预期输出：

```text
error: division by zero
 --> tests/diff/11_div_zero.miko:3
```

### 7.2 新校验脚本

```powershell
pwsh -NoProfile -File tools\runtime-diag.ps1 -RepoRoot . -IROnly          # 快速，不链接
pwsh -NoProfile -File tools\runtime-diag.ps1 -RepoRoot . -Compiler dist\miko.exe   # 端到端，需链接器
```

`-IROnly` 只断言 IR 里有正确的位置常量（不依赖链接器，本地随时可跑）；默认模式链接并运行，**逐字节**比对 stderr，比对对象就是新增的两个 `.stderr` 文件。

### 7.3 回归门

```powershell
# 全套
pwsh -NoProfile -File tools\difftest.ps1 -RepoRoot .
pwsh -NoProfile -File tools\static15.ps1 .
pwsh -NoProfile -File tools\type-matrix.ps1 -RepoRoot .
pwsh -NoProfile -File tools\dwarfcheck.ps1 -RepoRoot . -IROnly
pwsh -NoProfile -File tools\bootstrap.ps1 -RepoRoot . -Generations 2
pwsh -NoProfile -File tools\check-line-endings.ps1 -RepoRoot .
pwsh -NoProfile -File tools\runtime-diag.ps1 -RepoRoot .
```

最后一行的退出码必须是 0，且它必须**能红**：把 `miko_runtime_fail` 的第二行输出临时删掉，脚本应当失败。这一步是验收的一部分（见 §9 第 4 条）—— 一个不会红的检查等于没有检查。

---

## 8. 非目标（明确不做，避免边界蔓延）

1. **不统一 stage0（解释器 + C++ 后端）的措辞。** 它们输出 `error:` / `runtime error:`，会继续与自举后端不一致。理由：stage0 只用于引导，且 `difftest` 不比 stderr，改它没有验收价值、只增加回归面。留给「统一三套引擎」的独立方案。
2. **不补 `E_*` 稳定错误码。** 属 ERROR_MODEL 实施顺序第 1 步。
3. **不打印堆栈。** ERROR_MODEL 第 116-125 行要求结构化堆栈帧，需要 unwind + 符号化，是独立项目。
4. **不打印 caret / 源码行。** 需要把源码嵌进二进制。
5. **不改 `difftest.ps1` 的 stderr 盲区。** 保持 diff 面最小；盲区由新脚本覆盖自举后端，已在 §2.6 记录为已知限制。
6. **不动 GC / 线程 / 标准库 / 构建卫生。**

---

## 9. 验收标准

1. 自举编译器对 `tests/diff/11_div_zero.miko` 的 stderr 恰为：位置行 ` --> tests/diff/11_div_zero.miko:3`（行号正确），消息行含 `division by zero`。
2. `10_array_bounds.miko` 同样带正确行号，消息仍为 `array index out of bounds`。
3. 两个 `.stderr` 由 `tools/runtime-diag.ps1` 逐字节校验，且在 gate.yml 与 release.yml 均执行。
4. 该脚本能红：注入一处措辞或行号错误后必须失败。
5. `tools/bootstrap.ps1` 三代 IR 逐字节相同（不动点成立）。
6. 新 hash 在 Windows 与 Linux 一致；`release.yml` 的 pin 已更新为该值。
7. `difftest` / `static15` / `type-matrix` / `dwarfcheck` / `check-line-endings` 全绿。
8. 所有程序的 stdout 与改动前逐字节一致（运行时诊断只走 stderr）。
9. `miko --version` 与既有 CLI 行为不变。
10. `docs/ERROR_MODEL.md` 第 22、112 行对应的缺口已标注为实现状态。
11. **格式与 `Diagnostic` 约定不冲突**：本方案落地的两行输出，与 §3.6 的 `Diagnostic.h` 渲染在「行首 severity、` --> ` 前缀、无 caret」三点上一致；若 Lead 决定采用 `E_*` 码，`runtime-diag.ps1` 的期望文件同步更新即可，不改 IR。
12. **零文件重叠**：本方案的 diff 不包含 `include/miko/diagnostic/`、`src/diagnostic/`、`include/miko/lexer/Token.h`（§3.6 并行工作）。

---

## 10. 风险

| 风险 | 可能性 | 影响 | 缓解 |
| --- | --- | --- | --- |
| 混淆常量注入位置非法（落进函数体） | 中 | IR 无法汇编，编译期即失败（不会静默） | 常量累积到独立缓冲、在 `body_text` 前拼接；第 3 步检查点强制 `clang` 汇编验证 |
| 忘更新 pinned hash | 高 | release 六平台全红 | §5 第 6 步单列；验收第 6 条 |
| 路径绝对化/分隔符转换导致跨平台 hash 漂移 | 中 | 不动点断言失效，掩盖真实差异 | 只嵌入 `source_path` 原样；代码注释写明；验收第 6 条要求跨平台一致 |
| `miko_eprint_str` 换符号时误伤用户 `eprint` | 低 | `eprint` 行为变化 | `eprint` 走 `:2255-2262` 独立分支，与守卫无共用代码；difftest 有 `16_builtins` 覆盖 |
| `unreachable` 之后缺终止符导致 IR 非法 | 低 | 编译期失败 | 保留 `unreachable`（§3.3） |
| 占位未被解析时静默丢位置 | 低 | 退化而非错误 | 设计上允许退化（`ptr null`），`-IROnly` 模式会对本应带位置的用例报错，能发现 |
| 本机无法完成端到端验证（缺 MSVC 头） | 已发生 | 只能用 `-IROnly` + mingw 旁路 | 已在 §7.1 记录；CI 环境不受影响 |
| 与并行 `Diagnostic` 工作格式分叉，导致二次改 IR | 中 | 返工 + 不动点 hash 再变一次 | `code` 从第一天是参数（§3.2）；不碰对方文件（§3.6）；Lead 批准前做一次格式对齐 |

---

## 11. 回滚

改动是 3 个源文件 + 1 个脚本 + 2 个期望文件 + 2 处 CI，无数据迁移、无状态。

**完整回滚**：`git revert <commit>`。注意 pinned hash 必须与 IR 改动**同进同退** —— 单独 revert 任意一半都会让 release 红。

**分步回滚**（按 §5 的步序，每步都是独立提交）：

- 第 3 步（pass 解析）回退 → 位置丢失，但 `ptr null` 仍是合法 IR，程序照常运行、消息照常输出。**这一步可以单独回滚而不影响正确性**，这是把「换入口」与「加位置」分成两步的主要收益。
- 第 2 步回退 → 回到 `miko_eprint_str` + `exit`，即今天的行为。
- 第 1 步回退 → 纯增量函数被删，无人引用。

**紧急止血**（不想 revert 源码时）：在 `emit_runtime_check` 里把第二参数从 `ptr null` 改回 `ptr null` 之外无需改任何东西 —— 因为退化的默认行为本来就是「只打印消息」。也就是说**线上不会因本方案出现无法运行的产物**，最坏情况是位置字段消失。

---

## 12. 附带发现（不属本方案，供排期参考）

1. `BUILD.md:22` 的示例路径是 `C:\Users\Administrator\project\mikolang`，实际仓库在 `...\project\miko\mikolang`，已漂移。
2. `BUILD.md:347` 称自举断言「gen2.ll == gen3.ll（当前 867382 字节）」。实测 `out/bootstrap-check/gen2.ll` 为 **3,664,592 字节**（`dist/gen2.ll` 为 894,379 字节，也不是这个数）。字节数漂移了四倍多，说明这行注释从写下起就没再跟过。不动点本身仍然成立：`gen1.ll` 与 `gen2.ll` 实测**大小相同**，且 hash 与 release pin 一致（见 §6.1）。
3. 仓库根目录有 19 个 `stage1_*.obj` / `bootstrap_*.obj` 和 10 个 `build*` / `cmake-build-*` 目录。它们都已被 `.gitignore` 覆盖（`.gitignore:59:*.obj`），所以 `git status` 干净；问题是编译中间产物落在了**仓库根目录**而不是 `out/`，与 `BUILD.md` 反复强调的「在仓库根目录执行」混在一起，容易让人误以为它们是源码。
4. `runtime/miko_runtime.h` 未声明 `miko_runtime_error`，但它被 stage0 IR 与自举后端引用 —— 头文件与实现不同步，本方案顺手补上 `miko_runtime_fail` 的声明时应注意同时补 `miko_runtime_error`。
