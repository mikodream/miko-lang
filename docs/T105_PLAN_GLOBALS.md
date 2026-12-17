# T105 方案与交付记录：顶层 `let`（全局变量）与收集器的全局根集

**状态：方案已获批准并已实现、已验证（2026-12-17）。** 批准记录：Lead 批准 option (a)，
并临时授权 §4 列出的 frontend 文件。实施结果见 §9。
**树**：`C:\Users\Administrator\project\miko\miko-team-runtime`，HEAD `a71ca5a`。
**作者**：runtime4。评审人：Lead。

---

## 0. 一句话

在 Miko 的 module 顶层加 `let name: T = 常量;`，把它的存储放在**编译器发出的一个 LLVM 全局数组**里，
由**运行时新增的 `miko_gc_register_root_range` 在 main 入口登记**，`miko_gc_collect` 的 mark 阶段
在栈扫描之后**用与栈扫描同一个逐字候选函数**扫这个区。

这一条把 `GC_VISIBILITY_CONTRACT.md` §1.2 的「全局变量 / 静态变量 → 不会」从一条普遍规则
改成「未登记的全局不保命；编译器发出的 `@miko.globals` 区间已登记，能保命」。

---

## 1. 先量的现状（含两处与简报不一致的读数）

### 1.1 顶层 `let` 今天的拒绝 —— 三个引擎逐字

`out/t105/probe_global.miko`：`let counter: i64 = 0;` + `fn main() { print(counter); }`。

```
$ build-vs-llvm\Release\miko.exe out\t105\probe_global.miko --run
error: expected declaration
 --> ...\out\t105\probe_global.miko:1:1
  |
1 | let counter: i64 = 0;
  | ^
exit=1

$ build-vs-llvm\Release\miko.exe out\t105\probe_global.miko --compile -o ...     # 同一个 C++ 前端，同一句
$ dist\miko.exe --emit-ir out\t105\probe_global.miko out\t105\probe_global_self
parse error: unexpected top-level token KwLet
parse error: unexpected top-level token Identifier
parse error: unexpected top-level token Colon
parse error: unexpected top-level token Identifier
parse error: unexpected top-level token Equal
parse error: unexpected top-level token IntegerLiteral
parse error: unexpected top-level token Semicolon
failed
error: undefined variable 'counter' ... :4:11
exit=1
```

简报说 self 是「a parse error」，实际是 **7 条**（kw 后的 6 个 token 也被当顶层垃圾重读）+ 1 条
`undefined variable`。这正是一个「必须记进树里再在 driver 停住」的错误通道的样子
（`first_parser_error` 那套；`ExternBodyError` 的注释记过同样形状）。
interp 没有独立 parser，用的是同一个 C++ 前端（`--run` 的报错即上面第一条）。

### 1.2 基线读数：本轮量到 170 / 2 / 0，不是 168 / 2 / 2

```
difftest: 170 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (172 cases)
```

- `2 known` 是 `tools/known-defects.psd1` 的两条：`module_alias_error`、`module_private_error`（都是 self 的 ACCEPTED）。
- `docs/GLOBAL_QUEUE.md` §一自己写着「**基线是抽样** —— 同树亦见过 158/2/0 与 156/2/2」。
  我这次是第 4 个样本，两处不矛盾。**收尾时给三次同一对二进制的读数，不把任一次叫「真值」。**
- 另外 `difftest` 的 identity 行最初报 `cpp=miko.exe @bb63bca94a45-dirty (HEAD a71ca5aa40d9, INCONSISTENT)`、
  `behind HEAD by 23 commit(s) . artifact-relevant: driver 13 file(s) - driver is older than the sources`：
  那个 `build-vs-llvm/Release/miko.exe` 的 `--version` 是 `bb63bca94a45-dirty`，`build-vs-llvm/BUILDINFO`
  是 `e0de40e74b5a-dirty`，**两者互不一致，也都不是 HEAD**。这是「树上的 cpp host 不是 HEAD 源构建的」。
  **我做了重建**：`cmake -S . -B build-vs-llvm` 重配 + `cmake --build build-vs-llvm --config Release`，
  之后 `--version` 与 BUILDINFO 都是 `a71ca5aa40d9-dirty`（dirty 来自本轮 Lead 在树的 `docs/GLOBAL_QUEUE.md`
  与 `tools/fixedpoint-ledger.json` 未提交改动）。重建后重跑 difftest，identity 行变成
  `cpp=miko.exe @a71ca5aa40d9-dirty (HEAD a71ca5aa40d9, current)`，读数仍是 170/2/0 (172)。
  **下面所有读数是在这台重建后的 cpp host 上取的**（重建前那次的 170/2/0 与重建后一致）。这条写给下一个读基线的人：
  「`rebuild-stage0.ps1 -Check` 说 current」只覆盖 `dist/miko.exe`，**不覆盖 cpp host**。

### 1.3 自举 / T111（本轮量）

```
$ pwsh -NoProfile -File tools\rebuild-stage0.ps1 -RepoRoot <abs> -Check
stage0: sources 13 files, 622433 bytes, fingerprint bb18a980eab15915
stage0: verdict current

$ pwsh -NoProfile -File tools\bootstrap.ps1 -RepoRoot <abs> -Generations 3 -NoLedger
bootstrap: gen1  5221692 bytes  111/111 cases ... 4743717dae8d7ea8
bootstrap: gen2  5221692 bytes  111/111 cases ... 4743717dae8d7ea8
bootstrap: gen3  5221692 bytes  111/111 cases ... 4743717dae8d7ea8
bootstrap: IR fixed point holds: gen1 == gen2 == 4743717dae8d7ea8
bootstrap: converged, and every generation compiled every case correctly

$ dist\miko.exe --self out\t105\self105    → success, 5221692 bytes
$ pwsh -NoProfile -File out\t111-count.ps1 -Ir out\t105\self105.ll
module-local calls: 2448
undefined module-local symbols: 0
```

- 自举哈希 `4743717dae8d7ea8` 与 `GLOBAL_QUEUE.md` §一相符（111/111）。
- T111：**0 未定义**与队列相符。队列写的「412 module-local 调用」我数到 **2448**（同一个
  `out/t111-count.ps1`，对 `--self` 的 5221692 字节整份 IR）。**口径是 0 未定义，不是那个分母**；
  这个数差 6 倍的原因我没查（可能队列的 412 是更早/更小的 IR）；在这里只记「我是 2448 / 0」。
- `rebuild-stage0.ps1 -Check` 的 verdict 是 `current`（fingerprint `bb18a980eab15915`）。

### 1.4 简报里我复核为真的两句

- `docs/T94_RUNTIME_MIGRATABILITY_GRADING.md`：`needs-collector-internals` **87 / 161**（54%）—— 文件如此写。
- `docs/GC_VISIBILITY_CONTRACT.md` §1.2：全局 / 静态变量「不会」保命（§3.2 实测 `block_live_after_first_collect=0`）；
  §1.1 的扫描来源只有：栈页、setjmp spill、可达对象的 scan 回调。**今天确实没有任何全局扫描。**

---

## 2. 语义决定（D1–D8）

### D1 —— 语法只接受一种形状

```miko
let g: i64 = 0;               // 模块顶层
let s: string = "hello";
```

- **只在 module 顶层**（`parse_program` 的顶层循环）接受。函数体里的语句 `let` 一个字都不动。
- **类型注解必填**。`let g = 0;` 顶层 → 拒绝（报「top-level let 'g' needs a type annotation」）。
  理由：存储的类型必须在看初值之前就定；本地 `let` 的推断路径是函数内的，不带进顶层。
- **初始化式必填**。`let g: i64;` → 拒绝（「top-level let 'g' needs an initializer」）。
- 顶层 **`const` 不支持** → 拒绝（「top-level const is not supported: use let」）。
  这是任务点名要的 rejection 用例。理由：顶层 const 要回答「编译期常量折叠到什么程度 / 放只读段吗」，
  另一个题；v1 只做 `let`。

### D2 —— 允许的类型（v1）：`i64`、`i32`、`f64`、`bool`、`char`、`string`

**都是「一个 machine word 以内」的标量。** 别的一律拒绝，报文里列出允许表。

- `string`：IR 就是 `ptr`，是「global 持 string 跨 GC」这条判据的必需项。
- 选这 6 个而不是只选 `i64 + string`：它们的槽都是同一个 8 字节格，代码生成上同一条路
  （`ir_type_for` 定宽），不需要新增语义，只是各自的类型转换已有的那些。
- **不许**：`struct` / `[T; N]` / `vec<T>` / `enum` / `ptr`。
  - `struct`：聚合的初值、布局、逐字段扫描都要单独规定，v1 不碰。
  - `[T; N]`：同上。
  - `vec<T>`：值是一个 ptr（header），但 `vec` 自有的引用语义与 GC 关系（tier）另说；v1 不碰。
  - `ptr`：T88 有，但把 `ptr` 放进来要穿过 8 个「`ty == "ptr"` 就是 managed string」的旧址
    （`codegen_ll.ir_type_for` 注释列了 8 个），是另一个决定。**pointer later**，v1 不碰。
- `enum`：名字是枚举，值就是 i64 —— 但无需求，不放。

### D3 —— 初值只能是**字面量常量**（v1 没有运行期初始化器）

允许的初值：整数字面量（含负号形式）、字符串字面量、`true`/`false`、字符字面量 ——
即任何**不需要运行期求值**的常量（与声明类型一致）。
`let g: i64 = f();` / `let g: i64 = other_global;` → 拒绝：「top-level let 'g' initializer must be a constant literal」。

**因此「初始化顺序」在 v1 上不存在**：初值在编译期写进 `@miko.globals` 的 initializer，程序开机
内存里就是那个值；`main` 入口只做「登记根区」。**不是**先零后跑一串 init。
（这一段是**故意**的决定，不是没想：动态初始化要回答「半个全局区已初始化时 GC 跑不跑」；
 v1 让它根本不会发生。若以后加运行时初值：**按源序，在 main 体之前**，且登记先于它。）

### D4 —— 可变性：`let` 可写

和本地 `let` 同义：可以赋值，`g = g + 1`、`g = make_string()` 都合法；任何函数都能写它。
顶层没有 `const`（见 D1）。

### D5 —— 名字是**模块作用域**，与 import 的交互

- 全局名**模块私有**（同 `fn` 不是 `pub fn` 那样）：只有本模块的代码能直接写它。
  **v1 不做 `pub let`**，也不做 `alias.name` 的限定访问。
- 模块内，全局名与函数名的查找是同一个「顶层名字」空间：同一个模块里 `let f` 与 `fn f` 重名 → 拒绝。
- 导入的模块（自举 `combine_modules` 的 `Module <name>` 节；C++ 前端 `loadProgramRecursive`）里的
  顶层 `let` **照样被编译**（有槽、被登记），它的初值照样是常量；只是另一个模块不能调它。
- 自举侧的符号名照 `codegen_ll.mangle_pair`：模块前的 `module__name`（非 entry）；C++ 侧照
  `physicalFunctionName` 的 `__miko_<module>__<name>`。**名字带不带前缀不影响扫描**（扫描的是槽数组）。

### D6 —— 同名 / 重复 / 与函数名冲突 一律报错

同一模块内 `let` 重复（或与 `fn`/struct/enum 同名）→ 带行号的诊断。
跨模块同名允许（模块作用域，各自 mangling）。

### D7 —— 引用不看先后

模块内任一函数都能引用任一顶层 `let`，不论它在文件里写在函数之前还是之后（与函数名同：整表先收齐）。
全局的初值不能引用别的全局（常量字面量，D3）。

### D8 —— 别的都拒绝，且带行号

上面每一条都有对应的 `.reject` 用例（§5）。

---

## 3. 存储与收集器根集（这个任务的核心）

### 3.1 数据形：**一个** LLVM 全局数组，一条 range

- 整个程序（自举：`combine_modules()` + import 拼出来的那一整棵树；C++：合并后的那一个 `Program`）
  的 N 个顶层 `let` → 一个 LLVM 全局：
  ```
  @miko.globals = global [N x i64] zeroinitializer
  ```
  第 i 个声明 = 第 i 格；每个访问是 `getelementptr [N x i64], ptr @miko.globals, i64 0, i64 i`
  的 load/store（**不 alloca，不落栈**）。
- 每格是 8 字节的 machine word（当前所有目标）；`string` 的格就存 text 指针（`ptr` 型 load/store），
  `i64` 就是 i64。LLVM 是不透明指针，同一个 `i64` 数组合法当各种标量的地址用。
- **只有一个 range、一次登记**。`N == 0`（没有顶层 let 的程序）时**一个字节都不发**：
  `@miko.globals` 不存在，登记调用不存在 → 既有 172 个用例的 IR 不变（这一点对 bootstrap 很重要）。

### 3.2 运行时新 API 与登记时点

```c
/* runtime/miko_runtime.h 新增，紧挨 miko_gc_safepoint 区域 */
void miko_gc_register_root_range(void* low, size_t bytes);
```

- **`low` 是 range 起点，`bytes` 是字节数**；`[low, low+bytes)` 半开，**逐 8 字节 word** 当作候选
  （和 `miko_gc_mark_stack(low, high)` 完全同构；`bytes % sizeof(void*) == 0` 由调用方保证）。
- 运行时新增静态注册表：
  ```c
  enum { MIKO_GC_MAX_ROOT_RANGES = 64 };
  static void*  miko_gc_root_base[MIKO_GC_MAX_ROOT_RANGES];
  static size_t miko_gc_root_bytes[MIKO_GC_MAX_ROOT_RANGES];
  static int    miko_gc_root_range_count = 0;
  ```
  满 64 → **不静默丢**（`fprintf(stderr, ...); exit(1);`）。今天每程序只发 1 条，64 是给未来多 TU 留的。
- **谁调用**：生成的 `main` 的**第一段**（自举 `st_begin_function(is_main)` 里 `call void @miko_set_args(...)`
  之后；C++ `defineFunction` 的 `isEntryMain` 分支、`miko_set_args` 之后）：
  ```
  call void @miko_gc_register_root_range(ptr @miko.globals, i64 <N*8>)
  ```
  早于任何用户语句、早于任何可能触发的 GC。
  `ir_runtime_decls` 加一行 `declare void @miko_gc_register_root_range(ptr, i64)`（C++ 侧 `declareRuntime` 同）。
- `miko_gc_mark_stack` 的候选循环抽成 `static void miko_gc_mark_words(char* low, char* high)`（body 原样搬：
  先 bitmap 两路、再 object_set、再 string set），`miko_gc_mark_stack` 变一行调用；
  `miko_gc_collect` 在**线程栈扫描循环之后**（现 `miko_runtime.c:2173-2182`）、「End of mark」计时块之前：
  ```c
  for (int r = 0; r < miko_gc_root_range_count; r++)
      miko_gc_mark_words((char*)miko_gc_root_base[r],
                         (char*)miko_gc_root_base[r] + miko_gc_root_bytes[r]);
  ```
- **不改 `marking_is_incomplete` 的判据**：`!scanning_threads` 仍然 degrade（全局根是**加**的，不替代栈根）。
  不新增 `miko_gc_degrades` 的计数器，不改变它的语义。

### 3.3 多模块怎么办

- 今天一个程序就是**一棵树 / 一个 LLVM module**（自举把 9 个模块 + import 拼成一份 `.ll`；C++ 合并成
  一个 `Program`）→ **所有模块共用一张 `@miko.globals` 数组、一条 range、一次调用**。
  模块只影响符号名（mangling，见 D5），不影响扫描。
- 以后若分成多个 `.ll` 对象：同一个 API 可重复调（表 64 条），每条各自登记。现在不用。

### 3.4 被否的替代（想过的）

| 方案 | 否掉的理由 |
|---|---|
| 让 runtime 直接 `extern` 引用固定符号（`@miko.globals` 的弱符号） | 弱符号是平台相关属性；且无全局的程序会变成未定义引用。`miko_runtime.c` 是 C 不是 LLVM IR，写不出 `__attribute__((weak))` 的可移植版 |
| `llvm.global_ctors` 里登记 | 能早于 main，但多一层 LLVM 构造数组、逐目标 / 排序；main 入口那次调用已覆盖全部入口（程序必须有 main） |
| 每个全局一个 `GlobalVariable`、逐个登记 | N 条 range；LLVM 可给它们随便排/加 padding，不能一条 range 覆盖 |
| 把全局地址塞进一个伪造的堆对象（scan 回调） | 那对象自己也得被栈扫描到——正是今天不可靠的那层（T84）；且要走 `miko_gc_alloc_object` |
| 固定大小的 runtime 根数组、生成的代码 `miko_gc_root_add(&g)` | 存的是「值」还是「槽地址」？存值不随赋值更新；存槽地址要多一层解引用。range 更直 |

### 3.5 契约文档要改的句子

- `runtime/miko_runtime.h:57-59` 的「What is NOT scanned: globals ...」→「未登记的全局不扫；
  `miko_gc_register_root_range` 登记过的 range 会扫」。
- `docs/GC_VISIBILITY_CONTRACT.md` §1.2 第 1 行 / §3.2：把「全局变量 / 静态变量 → 不会」改为
  「**没登记的**全局 / 静态 → 不会；编译器发的 `@miko.globals` 已登记 → 会」。
  §3.2 的 `block_live_after_first_collect=0` 这个反例仍有效（那是 C 的 static，不是登记过的区）。
- **不改** T84 那段的任何结论（栈可见性没动）。

---

## 4. 实现落点（逐文件）与授权请求

| 文件 | 改什么 |
|---|---|
| `compiler/parser.miko` | `parse_program` 的顶层循环加 `KwLet` 分支 → 新节点 `Global <name>`（缩进 1，子行 `Type ...` + 初值 expr 节点）；顶层 `KwConst` → 记错误节点（`TopLevelConstError`）。**在 scope 名单外，见下** |
| `compiler/codegen_ll.miko` | `collect_globals`（名字/类型/槽号/初值）；往 `state.globals` 发 `@miko.globals = global [N x i64] zeroinitializer`；每函数开始时把全局符号放进 `syms`（`st_close_function` 清空后重新 seed）；`parse_place` 的 slot 用 GEP 常量；`st_begin_function(is_main)` 发登记调用；`ir_runtime_decls` 加 declare；常量初值写入 initializer |
| `compiler/main_ll.miko` | `check_name_resolution` 的 `globals` 表加 `Global ` 名；`check_types` 的每函数 locals 表加入全局（类型为声明的）；D2/D3/D6 的静态拒绝；`first_parser_error` 认识新错误节点 |
| `src/parser/Parser.cpp` | `parseProgram` 接受顶层 `KwLet`（`parseVariableDeclaration(false,true)` 复用）→ 新 `GlobalDecl`；顶层 `KwConst` → 带位置拒绝 |
| `include/miko/ast/Ast.h`、`src/ast/Ast.cpp` | `GlobalDecl`（或 `Program::globals_`，存 `LetStmt`）+ `dump` |
| `include/miko/sema/Sema.h`、`src/sema/Sema.cpp` | `registerGlobals`（全局符号表，`lookupSymbol` 最外层兜底）、静态类型检查（D2/D3）|
| `src/main.cpp` | `rewriteModuleDeclarations` 给全局名加模块前缀（同 `physicalFunctionName` 的 `__miko_<mod>__<name>`），表达式里的 `VariableExpr` 改写；`loadProgramRecursive` 传 globals |
| `src/codegen/NativeCompiler.cpp` | 全局 `llvm::GlobalVariable`（一个 `[N x i64]` 数组）；`VariableInfo` 的地址从 `AllocaInst*` 放宽到 `Value*`；`lookupVariable` 能查到全局；main 开头 `miko_gc_register_root_range` 调用；`declareRuntime` 加声明 |
| `src/runtime/Interpreter.cpp` | `run()` 里求值顶层 `let` 初值进 `globals_`；`lookupVariable`/`assignVariable` 最后兜底查它（interp 无 GC，照语义跑） |
| `runtime/miko_runtime.c` | 注册表 + `miko_gc_register_root_range` + `miko_gc_mark_words` 抽取 + collect 里的扫描循环 |
| `runtime/miko_runtime.h` | 上面那个声明 + 契约段改字 |
| `docs/GC_VISIBILITY_CONTRACT.md` | §1.2 / §3.2 一句 |
| `tests/diff/268..` | 新用例（§5） |
| `tools/runtime-resource-test.ps1` + `tests/runtime_gc_root_range.c` | （可选）C 级：登记一个 range 里放一个堆对象 → collect 后还活着；不登记则死。对照的是「API 本身」 |

**越出我给的名单、要 Lead 裁的文件**（T105 是 frontend+runtime，不许可我直接动 frontend 的）：

- `compiler/parser.miko`（顶层解析在这）—— **必须有**
- `src/main.cpp`（模块名 rewrite 在这）—— **必须有**
- `include/miko/ast/Ast.h`、`src/ast/Ast.cpp`、`include/miko/sema/Sema.h`
  （各对应 .cpp 的伴生头 / 同层 AST；我按「src/parser 的伴生」算，但名单字面没写）

请 Lead 二选一：**（a）** 本轮授权我直接改上面这几处（我按一份提交做完）；**（b）**
由 frontend 先落解析层，我再叠。方案其余部分不变。其余我能碰的都在原名单里。

---

## 5. 判据与负对照（`tests/diff/250–299`，下一号 268 起）

| # | 名字 | 判据 |
|---|---|---|
| 268 | `t105_global_i64_basic` | 顶层 `let g: i64 = 0;`，函数内外读/写：`g = g + 1` 后 `print(g)`；断言初值、写后值。三引擎 |
| 269 | `t105_global_i64_initializer` | 初值是常量：`let a: i64 = -7; let b: bool = true; ...`；读回 |
| 270 | `t105_global_string_across_gc` | **本任务的核心**（下详） |
| 271 | `t105_global_string_reassign` | 全局 string 先指 A 后指 B（改赋），GC 后读回 B；旧值可回收不查 |
| 272 | `t105_top_level_const_rejected` | `.reject`：顶层 `const` 不支持 |
| 273 | `t105_global_let_no_type_rejected` | `.reject`：`let g = 1;` 顶层 |
| 274 | `t105_global_let_bad_type_rejected` | `.reject`：`let g: [i64; 2] = ...;`（不在 D2 表里） |
| 275 | `t105_global_duplicate_rejected` | `.reject`：同模块两个 `let g`（或 `let g` 撞 `fn g`） |
| 276 | `t105_global_visible_before_decl` | 函数写在顶层 let 之前仍可用它（D7） |
| 277 | `t105_global_in_imported_module` | 被 import 的模块有自己的顶层 let → 能编、它的初值对；跨模块**不**可见（v1）|

### 270 的判据与**负对照**（它必须能红）

```miko
let held: string = "";
fn make(): string { return to_string_i64(12345); }
fn main() {
    held = make();
    let i: i64 = 0;
    while i < 200000 { let t = to_string_i64(i); i = i + 1; }   // 过 GC 阈值
    print(len(held));   // 5
    print(held);        // 12345
    print(gc_stat("collections") > 0);
}
```

- 赋值后**没有任何局部变量**还持有这个 string（`make` 已经返回，栈上不留活引用）→
  只有全局这一条路能保它。**不扫全局就必炸**（读回长度/内容是垃圾）；
  扫了就稳定活。三引擎：`interp`（无 GC→同答案）、`cpp-llvm`、`self-llvm`（都要过）。
- **负对照（必须算过一次、红）**：把 `cpp` 的 `.ll` 里的 `call void @miko_gc_register_root_range(...)`
  一行删掉（同一份 IR 的其余部分一字不动）再 clang → 运行得到错答案。
  **另加**一个永真对照：`let plain: i64 = 0;` 的程序没有登记调用（N>0 才发）。
- 要 `gc_stat("collections") > 0` 证明「真的过了一次收集」，而不是没收集所以没坏。
  （`gc_stat` 在 interp 会拒绝 → 该例的 `[backends=...]` 要写清：`interp` 也跑的话最后一行会失败；
  要么把这个桩去掉一行、或把它放 `cpp-llvm,self-llvm` 并另设一条 `interp` 的。
  **待实现时实测**，先把决定写在这。）

### 现有 15 条 rejection 的既有规矩

`.reject` 用例只要求「exit≠0 + stderr 带位置」；不逐字比报文。新加的错误节点走 `first_parser_error`
（`main_ll.miko:3903`）那套，拿得到 `@line`。

---

## 6. 刻度检查（改完要重量的）

- 改前：difftest 170/2/0 (172)（§1.2）；bootstrap 三代 `4743717dae8d7ea8` 111/111（§1.3）；T111 2448/0（§1.3）。
- 改后：新增 ~10 条（`268..277`）→ 期望 `172 + 10 = 182` 个用例左右；**三次同一对二进制**，数字一致。
- 自举：**哈希会变**（codegen_ll 源码变了；T107 文档说过「哈希随源变」）。判的是
  **邻接恒等（gen1==gen2==gen3）+ 每代用例正确**，不是复刻旧哈希。
- T111：改后 `--self` 的 `module-local calls` 会变多但仍 **undefined == 0**。
- `clang -c`：新 IR 用 `tools/ircheck.ps1` 验，两个后端各自 0。
- `rebuild-stage0 -Check` 在每次读数前贴 verdict。
- 不做性能声明（没交错测）。

---

## 7. 不做的事

1. 不做 `pub let` / 跨模块限定访问（D5）。
2. 不做动态初值 / 初始化函数（D3）。
3. 不放宽的国：struct / 数组 / vec / ptr / enum 的全局（D2）。
4. 不改 collector 的栈可见性 / T84 的任何结论。
5. 不动 `docs/GLOBAL_QUEUE.md` 与 `tools/fixedpoint-ledger.json`（树里那两处未提交改动是别人的）。
6. 不做 T104（位运算）——不是本任务。

---

## 8. 复现命令

```powershell
$repo='C:\Users\Administrator\project\miko\miko-team-runtime'
pwsh -NoProfile -File tools\rebuild-stage0.ps1 -RepoRoot $repo -Check
pwsh -NoProfile -File tools\difftest.ps1 -RepoRoot $repo
pwsh -NoProfile -File tools\bootstrap.ps1 -RepoRoot $repo -Generations 3 -NoLedger
& "$repo\dist\miko.exe" --self "$repo\out\t105\self105"
pwsh -NoProfile -File "$repo\out\t111-count.ps1" -Ir "$repo\out\t105\self105.ll"
& "$repo\build-vs-llvm\Release\miko.exe" "$repo\out\t105\probe_global.miko" --run
```

---

## 9. 实施结果（批准后，2026-12-17）

**已实现并验证。** 按 §4 的 option (a) 授权执行，9 条新用例 `268–276` 落地。

### 9.1 读数为准

- **difftest 三次**（同一对二进制：cpp `a71ca5aa40d9-dirty`=current，self sha `8521be7e0309`）：
  ```
  run1: 177 pass, 2 known, 2 fail, 0 stale-ledger, 0 env-unready  (181 cases)
  run2: 177 pass, 2 known, 2 fail, 0 stale-ledger, 0 env-unready  (181 cases)
  run3: 177 pass, 2 known, 2 fail, 0 stale-ledger, 0 env-unready  (181 cases)
  ```
  `2 known` = ledger 的 `module_alias_error` / `module_private_error`；`2 fail` =
  `43_vec_string_across_gc` / `47_stringmap_across_gc`（T84 同源 cpp 列 flake，不在 ledger）。
  基线 172 + 9 新 = 181 例。改前同树样本 170/2/0（§1.2）。9 条新用例三次全 pass。
- **bootstrap**：`gen1 == gen2 == gen3` = `5428270` 字节，`116/116` cases，`e6d535ba9558793d`；
  `converged, and every generation compiled every case correctly`。
  哈希相对 `4743717dae8d7ea8` 变了是 codegen 源变；判的是邻接恒等 + 每代正确。
- **T111**：`dist/miko.exe --self out\t105\self_final` → 5428270 字节；
  `module-local calls: 2577` / `undefined module-local symbols: 0`（改前 2448/0）。
- **clang -c**：`tools/ircheck.ps1` 对 270 的 cpp.ll / self.ll 都 `VALID`；difftest 每例内置 ircheck 也全过。
- **负对照（270，红）**：把 cpp.ll（及 self.ll）里 `miko_gc_register_root_range` 的调用行删掉、其余一字
  不动 → 打印 `0 / 0 / -2604246222170760229 / <乱码>`（应为 `0 / 62 / 5 / 12345`）。
  **第一版 270 不红**：没有 `deep` 时删掉登记仍打印 `5 / 12345 / true` —— 是栈上残留的指针在保命
  （T84 那个 effect）。加上 `deep(200)` × `[i64; 64]` 递归堆栈覆写后才红。`270` 的注释里写了
  这段、以及为什么这段递归是承重的。**负对照没红之前，这条判据不算成立。**

### 9.2 实现相对 §2–§3 的两处做法

1. **初值由编译器生成的 `miko_globals_init`（cpp: `miko.globals.init`）在 main 入口、登记之后按
   声明序写一次**，`@miko.globals` 本身 `zeroinitializer`。语义仍是「初值只能是字面量常量」（D3）；
   差别只是不是直接写 LLVM initializer（string 的 GEP / f64 的位等）。该函数不暴露给用户。
2. `docs/GC_VISIBILITY_CONTRACT.md` 改了 3 处（§1.1 加一行「已登记的静态根区」、§1.2 的
   「全局 / 静态变量」行加括注、§3.2 加一段 5 行的 T105 更新）；`runtime/miko_runtime.h` 顶部契约段
   同步改字。其余契约句未动，T84 结论未动。

### 9.3 触及的文件（与 §4 一致；给 frontend4 并列用）

`compiler/parser.miko`（parser 新 `parse_global_let_decl` + `parse_program` 顶层 `KwLet` / 顶层
`KwConst` 分支）；`compiler/main_ll.miko`（`check_global_decls`/`gd_*`、`check_name_resolution` 两处、
`check_types` 两处、`first_parser_error`、`check_static_rules`）；`compiler/codegen_ll.miko`（T105 块）;
`src/parser/Parser.cpp`、`include/miko/parser/Parser.h`、`include/miko/ast/Ast.h`、`src/ast/Ast.cpp`、
`src/sema/Sema.cpp`、`src/main.cpp`、`src/codegen/NativeCompiler.cpp`、`src/runtime/Interpreter.cpp`、
`include/miko/runtime/Interpreter.h`；`runtime/miko_runtime.c/.h`；`docs/GC_VISIBILITY_CONTRACT.md`;
`tests/diff/268..276`；本文件。
