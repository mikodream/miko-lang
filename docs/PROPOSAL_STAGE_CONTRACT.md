# 架构改进方案（Team Lead 审核材料）

> **状态说明（2026-11-30，T7 补记）**：内建全集已由 T7 增至 **44**（新增 `gc_stat`，
> 见 `include/miko/Builtins.h` 的 `static_assert`）。下文第 117、121-126 行的
> `43` / `43/43` 为**当时读数**，保留原样不改，以免篡改历史审计记录。

**提案人**：Miko 项目架构负责人
**日期**：2026-11-29
**基线**：`publish` @ `d9330f6`（perf: filter gc stack roots before marking）
**方案编号**：P0-α 阶段边界收敛
**性质**：只做方案，不含实现代码

---

## 0. 一句话结论

把自举流水线中"缩进文本 AST"这个**隐式接口**升级为**版本化显式契约**，同日**归档 C 转译支线**，把代码生成后端从 3 套降到 2 套。

这是 `ROADMAP.md` 第 8 项（统一 IR，P1，3–4 周，未开始）的**前置阶段**，而不是绕开它的替代品：它先把 8 要切的那条接缝钉死，使 8 从"重设计一个 IR"退化为"替换一个已定义边界的实现"。

**边界一句话**：不新增任何语言特性，不改可观察语义，不动类型系统，不动 runtime。

---

## 1. 目标

### 1.1 主目标

| # | 目标 | 可判定含义 |
|---|---|---|
| G1 | 阶段交接成为显式契约 | `.ast` / `.sema` 产物与内存交接均携带 `#miko-stage 1` 版本；消费端校验失败时给出明确诊断并拒绝继续 |
| G2 | 类型词表单一化 | LLVM 后端不再接受 `long long` 这一 **C 类型名**作为输入类型名 |
| G3 | C 转译支线归档 | `compiler/main.miko` + `compiler/codegen_c.miko` 标记 archived，退出默认测试集，代码生成后端 3 → 2 |
| G4 | 门禁覆盖到证据链 | CI 首次执行 ctest；`examples/` 正例集合进入门禁，已知不合法的 11 例以显式隔离清单暴露 |

### 1.2 为什么是"现在"这一步（而不是特性、不是完整 #8）

项目自身已给出战略判断，`ROADMAP.md:103`：

> 不要在 #8（统一 IR）之前加新特性。现在一份语法特性要落四个引擎、三套类型系统。这个倍数下，功能列表填得越满，不一致面积越大——"37 vs 6" 就是活的例子。

而 #8 本体（3–4 周）依赖 #1 已完成、却**未开始**；#11（冻结 C 支线）同样未开始。

P0-α 的定位是：**用 8–10 人日，把 #8 的输入条件从"未定义"变为"已定义"，同时立刻回收一份维护面积。** 即使 #8 后续被推迟，G1–G4 也各自独立成立。

### 1.3 明确不做（边界）

- 不引入新 IR（那是 #8 本体）。
- 不改 `vec<T>` 语义、不补自举端 6 个 `vec_*`（#2 余项，阻塞于 #12 泛型）。
- 不做内建清单 manifest 化（有价值，但属 #8 之后的收敛，见 §7.3）。
- 不删文件：归档 = 注释 + 测试集摘除，不是 `git rm`。
- 不动 `runtime/miko_runtime.c`、不动 GC、不动线程/文件句柄模型（当前活跃开发区，冲突面大）。
- 不改诊断措辞：`docs/TYPE_RULES.md:28` 已明确两端措辞可不同，只约束判定与位置。

---

## 2. 现状证据

以下全部为本次实测，不采信仓库内 README/BOOTSTRAP/BUILD/TUTORIAL。

### E1. 阶段交接是隐式文本协议，且无任何版本标记

`compiler/main_ll.miko:2504-2522` 是单文件编译主路径：

- `:2507` `parser.parse_program(stream)` → 产出**缩进文本** `tree`
- `:2511` `write_file(output_prefix + ".ast", tree)`
- `:2513` `write_file(output_prefix + ".sema", checked)`
- `:2521` `codegen_ll.generate_ir(imported + "Module " + "program" + "\n" + tree, source_path)`

`ROADMAP.md:58-66` 给出该文本形状：

```
Program
  Function main
    Let a
      Expr 7
```

消费端不读结构化数据，而是**重新词法、重新语法**一遍：`compiler/codegen_ll.miko:1576 fn tokenize_flat(text)`，另有 13 个 `parse_*` 函数（`parse_place` / `parse_primary` / `parse_postfix` / `parse_unary` / `parse_mul` / `parse_add` / `parse_rel` / `parse_eq` / `parse_and` / `parse_or` / `parse_struct_literal` / `parse_named_call`，见 `compiler/codegen_ll.miko:2363-2772`）。

**关键缺陷**：`main_ll.miko:2521` 用字符串拼接 `"Module " + "program" + "\n" + tree` 手工合成前缀。这是生产者与消费者之间唯一约定的"协议头"，它**没有版本、没有 schema、没有任何校验**。任一端的文本格式变化都不会被任何门禁发现——只会表现为误编译或崩溃。

### E2. 两个后端共享一套"非 miko"的类型词表（#8 的真实阻力点）

`compiler/codegen_c.miko:301-302`：

```
if ty == "i32" || ty == "i64" || ty == "long long" {
    return "long long";
```

`compiler/codegen_ll.miko:341`（`fn ir_type_for` 内，定义于 `:334`）：

```
if ty == "i32" || ty == "i64" || ty == "long long" {
```

`long long` 是 **C 的类型名**，却作为合法的**输入类型名**出现在 LLVM 后端里。它唯一的来源是 C 转译支线的类型词表。`ROADMAP.md:69` 已将其判为"壳留在系统内部的残留"。

含义：只要 `codegen_c.miko` 存在，`codegen_ll` 就永远无法把类型词表收窄到 miko 自有类型名——#8 的"共享前端产物"在第一步就会撞上这条别名。

补充实测（决定 G2 的规模）：`long long` 在 `compiler/*.miko` 共 19 处，分布为 `codegen_c.miko` **18 处**（全部是生成 C 文本的字符串字面量，随 G3 归档退出默认路径）+ `codegen_ll.miko` **恰好 1 处**（即 `:341`）。而全部 miko 源码（`examples/`、`stdlib/`、`tests/`、`packages/`、根目录 `.miko`）中 **0 处**以 `long long` 作类型名。因此 G2 在 LLVM 后端侧是**单行删改**，且不存在"现有源码依赖该别名"的兼容包袱。

### E3. C 转译支线是一套独立且语义不同的运行时

`compiler/codegen_c.miko:1184` 在**编译器源码里以字符串字面量形式内嵌了一整份 C 运行时**：`miko_str_concat`、`miko_char_at`、`miko_substring`、`miko_read_file`、`miko_write_file`、`miko_input` 等，全部 `malloc` 无回收，且错误路径统一 `exit(1)`：

```
if (!file) {
    fprintf(stderr, "failed to open file '%s'\n", path);
    exit(1);
}
```

而正牌运行时 `runtime/miko_runtime.c` 对同类失败返回结构化结果（`MikoFile` 句柄 + `file_is_open` 查询 + 重复关闭返回 0，见 `docs/MATURITY.md:117`）。

即：**同一段 miko 源码，在 C 支线上是"直接退出"，在正式后端上是"句柄状态可查询"**。这不是实现细节差异，是可观察语义的第二套定义。

### E4. 内建覆盖矩阵：引擎数量直接换算成不一致面积

以 `include/miko/Builtins.h` 为全集（43 个真实内建名，`main` 属入口名已排除），按**精确内建名出现次数**统计：

| 文件 | 覆盖 | 缺口 |
|---|---|---|
| `include/miko/Builtins.h` | 43/43 | 全集定义 |
| `src/sema/Sema.cpp` | 43/43 | — |
| `src/runtime/Interpreter.cpp` | 43/43 | — |
| `src/codegen/NativeCompiler.cpp` | 43/43 | — |
| `compiler/codegen_ll.miko` | **37/43** | 6 个 `vec_*`（`vec_new/push/pop/set/clear/reserve`） |
| `compiler/codegen_c.miko` | **6/43** | 37 个缺失 |

`codegen_ll` 对 `vec` 的处理是**明确拒绝**（`compiler/codegen_ll.miko:2148`）：

```
eprint("codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)");
```

这一点应记为**正面**：失败是响亮的，不是静默误编译。真正的问题是 `codegen_c` 的 6/43 —— 它既不拒绝，也不支持，而是按文本规则能转多少转多少。

### E5. 新增一个内建 = 9 个文件同步改（真实改动规模）

`git show --stat 07b8afa`（feat: expose file handles to miko programs）：

```
compiler/codegen_ll.miko           | 27 ++++++++-
include/miko/Builtins.h            |  3 +++
include/miko/runtime/Interpreter.h |  4 ++++
runtime/miko_runtime.c             | 21 ++++++++
runtime/miko_runtime.h             |  3 +++
src/codegen/NativeCompiler.cpp     | 44 +++++++++
src/runtime/Interpreter.cpp        | 43 +++++++++
src/sema/Sema.cpp                  | 44 +++++++++++
tests/diff/20_file_handle.*        | 13 +++
13 files changed, 211 insertions(+)
```

同型证据：`58c733a`（add language file reads）与 `06f7d6f`（make file handle cleanup explicit）各 13 文件 / 91–111 行。三次改动中 `compiler/codegen_c.miko` **一次都没有出现**——这正是 E4 中 6/43 的成因，也是"引擎数即不一致面积"的直接度量。

注意 `Builtins.h:62-64` 的 `canonicalBuiltinName` 是**恒等函数**（`isBuiltinFunctionName(name) ? std::string(name) : std::string(name)`，两分支相同），说明"名字归一"这层抽象曾存在但已退化——单一内建契约的位置目前是空的。

### E6. CI 从未执行 ctest，C 支线的测试从未真正跑过

`CMakeLists.txt` 注册了至少 15 个直接以 `compiler/main.miko` 为被测对象的 ctest 目标（`:674, :682, :690, :698, :706, :724, :743, :762, :792, :846, :854` 等），以及 `miko_bootstrap_codegen_c_c_syntax`（`:916`）、`miko_bootstrap_stage0_stage1_stage2_smoke`（`:927`）。

而 `.github/workflows/gate.yml` 中 `ctest` 出现次数 = **0**。gate 只跑：`check-line-endings`、`runtime-resource-test`、`difftest`、`static15`、`type-matrix`、`bootstrap`、`dwarfcheck`。

结论：这批 C 支线测试是"写了但没接线"的状态。它的失败不会阻断任何合并。

### E7. `examples/` 正例不在门禁内，已有 11 个例程编译不过

`examples/` 共 43 个 `.miko`。`ROADMAP.md:712` 实测记录：

> `examples/` 有 11 个程序编译不过，与本次改动无关（改前改后同样失败）：`modules`、`std_math` 等卡在 `%t50 defined with type double but expected i64`，`vec_basics`、`std_collections` 卡在 vec 无运行期支持，`module_struct_types` 卡在模块路径解析。`examples/` 不在门禁的正例集合里，所以一直没暴露。

gate 仅通过 `difftest` 覆盖 `examples/*_error.miko`（负例，29 例），**正例无人守**。

### E8. 发布链路不依赖 C 支线（归档可行性的前提证据）

- `dist` 自举编译器由 `compiler/main_ll.miko` 构建：`.github/workflows/release.yml:251`、`:384`（`main_ll.miko --compile --emit-ir -o stage1/miko.ll`）。
- C 支线入口 `compiler/main.miko:18-24` 产出 `.tokens/.ast/.sema/.c`，只被 ctest 引用。
- `compiler/main.miko` 在 `CMakeLists.txt` 的出现全部是**测试目标**（含 `:935` 仅将其作为"被编译的源程序"，不作为编译器）。

因此归档 C 支线不影响任何发布产物。

### E9. 现有门禁的强度（作为方案的安全网）

- `tools/difftest.ps1`：三引擎（`interp` / `cpp` LLVM / `self`）对同一份源码比对 `.expected`，目录含 20 个正例 + 14 个拒绝例。
- `tools/bootstrap.ps1:122`：`Get-FileHash "$prefix.ll" -Algorithm SHA256` → 不动点（`docs/MATURITY.md:11` 记录 `FAFD73FC5B317FF3`）。

**这给本方案一个极强的验收锚点**：P0-α 不改语义，因此 `.ll` 字节应保持不变，不动点必须**不变**。任何变动都意味着方案越界。

---

## 3. 涉及文件

### 3.1 必改

| 文件 | 锚点 | 动作 |
|---|---|---|
| `compiler/main_ll.miko` | `:2511`、`:2513`、`:2521`、`:2542-2544` | 生产者侧：`.ast`/`.sema` 首行写入 `#miko-stage 1`；去掉 `"Module " + "program" + "\n" +` 手工拼接，改为显式传入版本与模块头 |
| `compiler/codegen_ll.miko` | `:334`（`ir_type_for`）、`:341`（`long long` 分支） | 收窄类型词表；`:1576` `tokenize_flat` 与各 `parse_*` 入口增加版本前置校验 |
| `compiler/codegen_c.miko` | 文件头、`:301-302` | 归档声明；类型词表随 G2 一并失效 |
| `compiler/main.miko` | 文件头、`:18-24` | 归档声明 |
| `docs/STAGE_CONTRACT.md` | 新建 | 阶段契约正文：文法、不变量、版本规则、错误语义 |
| `CMakeLists.txt` | `:674-935` | C 支线 ctest 目标加 `ARCHIVED` label 并移出默认集合；`:935` 的 `STAGE1_SELF_SOURCE` 保持可运行 |
| `.github/workflows/gate.yml` | 新增 step | 接入 ctest；接入 examples 正例门禁 |
| `tools/type-matrix.ps1` | 追加规则输入 | 复用现有 15 规则机制，新增 `long long` 类型名拒绝例 |

### 3.2 只读依赖（不改，作为验收基准）

`include/miko/Builtins.h`、`src/sema/Sema.cpp`、`src/runtime/Interpreter.cpp`、`src/codegen/NativeCompiler.cpp`、`runtime/miko_runtime.c`、`runtime/miko_runtime.h`、`tools/difftest.ps1`、`tools/bootstrap.ps1`、`tools/static15.ps1`、`tests/diff/*`。

### 3.3 新增测试

| 路径 | 用途 |
|---|---|
| `tests/stage/version_missing.miko` + `.reject` | 缺失版本头 → 明确拒绝 |
| `tests/stage/version_mismatch.miko` + `.reject` | 版本号不匹配 → 明确拒绝 |
| `tests/stage/unknown_tag.miko` + `.reject` | 未知节点标签 → 明确拒绝，不静默跳过 |
| `tests/diff/34_long_long_type.miko` + `.reject` | `long long` 作为源码类型名，三端一致拒绝 |
| `tests/known-limitations/examples-quarantine.txt` | 11 个已知编译不过的 examples 显式清单 |
| `tools/stage-contract-check.ps1` | 校验 `.ast`/`.sema` 首行版本；`.ll` 与不动点比对 |

---

## 4. 接口约束

以下为**契约**，实现方式自由，但语义不得偏离。

### 4.1 磁盘产物契约

`.ast` 与 `.sema` 均为 UTF-8 + LF，**首行固定为**：

```
#miko-stage 1
```

- 首行之后为现有缩进文本正文，**逐字节保持不变**。
- 版本号单调递增的整数。新增节点标签、改变缩进语义、改变字面量转义规则，均必须递增版本。
- 消费端读到不认识的版本 → 报错退出，**不得尝试兼容解析**。
- 以 `#` 开头的行在正文中非法（当前文法不使用 `#`），因此首行判定无歧义。

### 4.2 内存交接契约

生产者与消费者之间以**显式版本参数**交接，不再依赖字符串拼接：

| 角色 | 约束 |
|---|---|
| 生产者 `compile_file` / `--self` | 传入 `stage_version = 1`；`.ast`/`.sema` 首行由同一常量生成，禁止字面量重复 |
| 消费者 `generate_ir` | 签名扩展为接收 `stage_version`；实现内与支持常量比对，不一致即诊断 |
| 模块头 | 现 `main_ll.miko:2521` 手工拼接的 `"Module " + "program"` 由**单一函数**产生（如 `stage_module_header(name)`），生产者不得再手写前缀 |

**不变量**：`stage_version` 只有一个定义点。任一端的字面量漂移都必须由 `tools/stage-contract-check.ps1` 检出。

### 4.3 类型词表契约（G2）

`ir_type_for(ty)` 的**接受集合收窄**为 miko 自有类型名：

```
i32 | i64 | f64 | bool | char | string | void | 结构体名 | 枚举名
```

- `long long` **移出**接受集合。它是 C 词表，不是 miko 词表。
- 移出后，源码中写 `long long` 必须被前端拒绝（三端一致），而不是被后端当成 `i64` 的同义词接受。
- 该收窄的三个 C++ 侧对应点（`Sema.cpp` / `Interpreter.cpp` / `NativeCompiler.cpp`）当前 43/43 覆盖，须复核它们同样不接受 `long long`；若接受，一并收窄并纳入 `tools/type-matrix.ps1`。

### 4.4 归档契约（G3）

- `compiler/main.miko` 与 `compiler/codegen_c.miko` 文件头加 `ARCHIVED` 声明：不再接受新内建、不再接受新类型、不再接受新语法。修改需 Team Lead 批准。
- 二者退出**默认**测试集合（CMake label `ARCHIVED`，默认 `ctest` 排除），但仍可显式运行（`ctest -L ARCHIVED`），保留考古能力。
- 归档后代码生成后端为 **2 套**：`src/codegen/NativeCompiler.cpp`（C++/LLVM）与 `compiler/codegen_ll.miko`（自举/LLVM）。
- 任何新内建只落 4 处：`Sema.cpp` / `Interpreter.cpp` / `NativeCompiler.cpp` / `codegen_ll.miko`（加 `Builtins.h` 与 runtime 各 1 处）。E5 的 9 文件规模降为 7，且不再有"第四套语义"。

### 4.5 门禁契约（G4）

| 约束 | 内容 |
|---|---|
| ctest 必须进 CI | gate 中新增 `ctest --output-on-failure -LE ARCHIVED`，失败即红 |
| examples 正例必须进 CI | `tools/difftest.ps1` 扩为正例集合 = `tests/diff/*.miko` ∪ `examples/*.miko` 减去隔离清单 |
| 隔离清单不得静默增长 | 门禁断言清单条目数 == 11；增加条目必须显式改数字，形成评审点 |
| 不动点 | `tools/bootstrap.ps1` 两代不动点必须与基线一致 |

---

## 5. 实施步骤

按 commit 粒度拆分，**每步独立可回滚、独立可验收**。顺序不可颠倒：S1 必须先于 S3，否则 S3 的拒绝证据会被 `long long` 别名掩盖。

### S1（1–2 人日）契约显式化，不改语义

1. 新增 `docs/STAGE_CONTRACT.md`：写入 §4.1/§4.2 全文，附当前 `.ast` 文法（节点标签清单需从 `codegen_ll` 的 `parse_*` 反推并人工确认）。
2. `compiler/main_ll.miko`：定义 `stage_version` 常量与 `stage_module_header()`；`:2511`/`:2513` 写首行；`:2521` 去掉手工拼接；`:2542-2544` 的 `--self` 路径同步。
3. `compiler/codegen_ll.miko`：`generate_ir` 接收版本参数并校验；`tokenize_flat` 与 `parse_*` 入口跳过并校验首行。
4. **守门**：跑 `difftest` + `bootstrap`，确认 `.ll` 字节不变、不动点不变。若变了，说明步骤 2 的字符串拼接改动影响了 IR，必须退回重做而不是更新不动点。

### S2（0.5 人日）契约负例

1. 加 `tests/stage/` 三个负例（§3.3）。
2. 加 `tools/stage-contract-check.ps1`：直接喂入篡改过首行的 `.ast` 给消费者，断言非零退出且诊断含版本信息。
3. **守门**：三个负例必须红→绿（先有失败用例，再让消费者产生诊断）。

### S3（1 人日）类型词表收窄

1. 删除 `compiler/codegen_ll.miko:341` 的 `|| ty == "long long"`。
2. 复核 `Sema.cpp` / `Interpreter.cpp` / `NativeCompiler.cpp` 对 `long long` 的处理，一并收窄。
3. 新增 `tests/diff/34_long_long_type.miko` + `.reject`，并把该输入并入 `tools/type-matrix.ps1` 的规则集。
4. **守门**：`type-matrix` 由 15 → 16 规则全绿；`difftest` 三端对 `long long` 一致拒绝；不动点不变。

### S4（1 人日）C 支线归档

1. 两个文件头加 `ARCHIVED` 声明（§4.4）。
2. `CMakeLists.txt:674-935` 中 C 支线目标加 `ARCHIVED` label。
3. **守门**：`ctest -LE ARCHIVED` 不含任何 C 支线目标；`ctest -L ARCHIVED` 仍可跑（证明只是摘除，不是删除）；`release.yml` 未受影响（`main_ll.miko` 路径不变）。

### S5（2 人日）门禁补强

1. `gate.yml` 新增 ctest step（`-LE ARCHIVED`）。
2. `tools/difftest.ps1` 扩正例集合到 `examples/`，引入 `tests/known-limitations/examples-quarantine.txt`（11 条）。
3. 门禁断言隔离清单条目数。
4. **守门**：完整 gate 绿；故意从隔离清单删一条 → 必须红（证明清单是活的，不是摆设）。

### S6（1 人日）收口与交接 #8

1. 更新 `ROADMAP.md`：#11 状态改"已完成"；新增 #8-Phase0 已完成条目；把 E4 矩阵作为 #8 的输入基线写入。
2. 更新 `docs/MATURITY.md:116` 的当前进度。
3. 产出 #8 的下一阶段设计输入：`.ast` 文法已文档化 → 可直接设计二进制/结构化 IR 替换点。

**合计**：6.5–8 人日（含守门时间约 8–10 人日）。

---

## 6. 测试与验收标准

### 6.1 硬门禁（必须全绿，缺一不验收）

| 项 | 命令 | 通过标准 |
|---|---|---|
| 三引擎一致 | `pwsh -File tools\difftest.ps1 -RepoRoot .` | 全部用例通过；`examples/` 正例集合并入后，仅隔离清单内 11 例允许失败 |
| 自举两代 | `pwsh -File tools\bootstrap.ps1 -RepoRoot .` | 两代通过；不动点 **与基线一致**（`FAFD73FC5B317FF3` 或当前基线值） |
| 类型规则 | `pwsh -File tools\type-matrix.ps1 -RepoRoot .` | 16/16 规则两端一致且带源位置 |
| 静态诊断 | `pwsh -File tools\static15.ps1 .` | 15/15 携带 `file:line:col` + 插入符 |
| 阶段契约 | `pwsh -File tools\stage-contract-check.ps1` | 3 个负例全部被拒；`.ast`/`.sema` 首行版本正确 |
| ctest | `ctest --test-dir build-vs-llvm -LE ARCHIVED` | 全绿，且**不含** C 支线目标 |
| 归档留存 | `ctest --test-dir build-vs-llvm -L ARCHIVED` | 可运行（证明摘除非删除） |
| 线尾 | `pwsh -File tools\check-line-endings.ps1` | LF 一致 |

### 6.2 语义不变性（本方案的核心验收）

**不动点不变 = 语义未改。** 这是全案最强的一条判据：

- 若 `.ll` SHA256 与基线一致 → S1 的契约化确实只是"加头 + 参数化"，没有触碰代码生成。
- 若不一致 → 立即停止，定位到具体用例，**不得**以"更新不动点"方式放行。更新不动点应视为方案失败，回滚重做。

### 6.3 结构性验收（人工评审项）

- [ ] `compiler/codegen_ll.miko` 中 `long long` 出现次数 = 0。
- [ ] `stage_version` 在全仓库只有 1 个定义点（grep 计数）。
- [ ] `main_ll.miko` 中不再存在 `"Module " + "program"` 手工拼接。
- [ ] `docs/STAGE_CONTRACT.md` 的节点标签集合与 `codegen_ll` 的 `parse_*` 分派一致（逐项对照表）。
- [ ] 归档两文件未被删除，`git log --follow` 可追溯。
- [ ] E4 矩阵已写入 `ROADMAP.md`，作为 #8 的基线数字。

### 6.4 回滚验收

- [ ] S1–S6 每个 commit 单独 `git revert` 后，硬门禁可回到绿（抽取 S3 与 S4 各做一次演练）。
- [ ] 归档 commit revert 后，`ctest -LE ARCHIVED` 重新包含 C 支线目标。

---

## 7. 风险和回滚

### 7.1 风险表

| # | 风险 | 概率 | 影响 | 缓解 |
|---|---|---|---|---|
| R1 | 首行版本头破坏 `codegen_ll` 解析，导致大面积误编译 | 中 | 高 | 先写 §6.2 的不动点守门；消费者"跳过首行"实现必须在 S2 负例先红后绿；`difftest` 20 正例 + 14 拒绝例全量回归 |
| R2 | 删除 `long long` 别名后，仓库内某些现有源码以 `long long` 写类型而突然编译失败 | **低（已实测排除）** | 中 | 已实测：全部 miko 源码 0 处以 `long long` 作类型名；`compiler/*.miko` 的 19 处中 18 处在 `codegen_c.miko` 的 C 文本字符串里、1 处在 `codegen_ll.miko:341`。S3 只需删该单行并补一条拒绝例 |
| R3 | 不动点因 AST 文本变动而改变（`.ll` 含 AST 文本片段等非预期耦合） | 中低 | 高 | 这是**发现隐藏耦合的机会**：若发生，先定位并记录为 #8 的已知约束，再决定是否接受。禁止无声更新不动点 |
| R4 | `examples/` 入门禁导致 gate 长期红 | 高 | 中 | 11 例隔离清单 + 计数断言；清单条目增加必须显式改动数字，形成评审 |
| R5 | ctest 首次接入 CI 暴露大量既存失败，阻塞他人 | 高 | 中 | S5 先接 `-LE ARCHIVED` 并在 PR 中附首次全量结果；既存失败按"归档/隔离/修复"三分类处理，不做静默跳过 |
| R6 | 归档 C 支线后发现隐藏依赖（某脚本/stage1 旧路径） | 低 | 高 | E8 已证发布链路用 `main_ll.miko`；S4 前再全仓 grep `main.miko` / `codegen_c` 确认；归档只加注释与 label，revert 成本近零 |
| R7 | 与当前活跃开发区冲突（runtime GC/线程/文件句柄） | 低 | 中 | 本方案不触碰 `runtime/*`、`Interpreter.*`、`Sema.*` 的实现体；仅 `main_ll.miko` / `codegen_ll.miko` 的交接入口，冲突面可控 |

### 7.2 回滚策略

**分层回滚，每层独立：**

| 层 | 回滚动作 | 影响面 |
|---|---|---|
| L1 契约头（S1+S2） | revert 两个 commit，`.ast` 回到无头文本 | 恢复原状，语义本就未变，零风险 |
| L2 类型词表（S3） | revert 单 commit，恢复 `long long` 别名 | 回到"能编译但不该编译"的旧行为 |
| L3 归档（S4） | revert 单 commit，C 支线重回默认测试集 | 文件从未删除，无需恢复数据 |
| L4 门禁（S5） | revert 单 commit，`examples/` 退出正例集合 | 回到 11 例不可见的旧状态 |

**紧急回滚判据**：只要 §6.2 不动点发生变化且 30 分钟内无法定位原因，**立即回滚 L1**，不带病前进。

**不可回滚项**：无。本方案不迁移数据、不改磁盘格式（`.ast` 仅加一行且可去）、不改 ABI、不改 runtime。

### 7.3 后续（不在本方案内，供 Lead 决策排序）

按 `ROADMAP.md` 既有判断，P0-α 之后应依次为：

1. **#8 统一 IR 本体**（P1，3–4 周）：P0-α 已把接缝定义清楚，此时 #8 的边界是"用一个结构化产物替换 `#miko-stage 1` 文本"，不是"重新设计中间表示"。
2. **内建契约单一化**（新增建议）：E5 的 9 文件规模在归档后仍为 7 文件。`Builtins.h` 已有名字全集，但 `canonicalBuiltinName` 是恒等函数（E5 末），说明归一抽象位是空的。建议在 #8 之后把"名字/arity/参数类型/返回类型/runtime 符号/各后端可下降性"收敛为一份清单，由 4 处消费。**此事的正确时机是 #8 之后**——否则会在 3 套语义之上再叠一层抽象。
3. **#12 泛型**（P2）：vec 的 6 个 `vec_*` 缺口与 `examples/` 的 `vec_basics` 失败同源，须等泛型机制，不宜以特例补齐。

---

## 8. 决策请求（给 Team Lead）

需要明确批准的三件事：

1. **是否接受"不动点不变"作为本方案的一票否决判据**（§6.2）。接受则 S1 的改动范围被严格锁死；不接受则需另行约定语义不变性的验证手段。
2. **是否接受归档而非删除 C 支线**（§4.4）。归档保留考古能力，但代码仍在仓库中，扫描工具仍会看到它。
3. **是否接受 `examples/` 隔离清单 11 条作为门禁的临时债务**（§4.5）。替代方案是先修好 11 例再入门禁，但那会把本方案从 8–10 人日扩大到 3–4 周，且其中 3 例阻塞于 #12 泛型（`vec_basics`、`std_collections`）与模块路径解析，短期无法闭环。

**建议**：三项全部接受，按 S1→S6 串行推进，S1 与 S2 合并为一次 PR（契约 + 负例必须同时进），S3/S4/S5 各自独立 PR。
