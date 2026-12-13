# T4c 方案：`commonType` 的短路早于结构性拒绝

> 本文只出判断，不含实现。所有「改成什么语义」都是描述，不是补丁。
> 快照标注见 §9 —— 这份文档描述的是哪个树，必须能回答。

## 0. 一句话结论

`commonType` 的 `left == right` 短路（`src/sema/Type.cpp:298`）会把**两侧类型完全相同**的运算判定为「合法且有该类型」，而这条路径对**非数值类型**也生效。于是 `Point + Point`、`"a" * "b"`、`vec<i64> + vec<i64>`、`Color + Color`、`true + true` 全部绕过 Sema 的拒绝，其中前三条在 Sema 之后被更低的层绊倒（LLVM 校验失败 / C++ 异常），**报出的错误不带位置、不带类型**，违反项目自己的静态错误契约；后两条**静默成功**，`Color + Color` 直接产出 IR 并退出 0。

Lead 在派发信里给的前提（「两个同名但结构不兼容的类型会走短路返回」）**在当前编译器上构不出来**，原因见 §2.1。真正的伤害在另一处，而且比原描述更硬。

## 1. 问题陈述（代码位置）

```cpp
// src/sema/Type.cpp:297-315
Type commonType(Type left, Type right) {
    if (left == right) {
        return left;                     // 298-300  短路：先返回，不问类型是否可参与运算
    }
    if (left.isUnknown())  { return right; }
    if (right.isUnknown()) { return left; }

    if (left.isArray() || right.isArray() || left.isVec() || right.isVec()
        || left.kind() == TypeKind::Struct || right.kind() == TypeKind::Struct
        || left.isEnum() || right.isEnum()
        || !left.isNumeric() || !right.isNumeric()) {
        return Type::unknown();          // 310-315  结构性 / 非数值 → 拒绝
    }
    ...                                   // 317-333  纯数值的宽度提升
}
```

短路在 298，结构性拒绝在 310。**顺序颠倒的后果不是「拒绝得太晚」，而是「同型非数值的运算永远到不了拒绝」** —— 因为 `==` 已经把它们判为相等，于是 298 直接 return 了 310 本该拒绝的那个类型。

`==` 的定义（`:336-355`）不是身份比较，是**结构比较**：

```cpp
if (left.isVec()   || right.isVec())   return both && elementType() == elementType();
if (left.isArray() || right.isArray()) return both && arrayLength()  == arrayLength() && elementType() == elementType();
if (Struct || Enum) return (bothStruct || bothEnum) && structName() == structName();
return left.kind() == right.kind();      // 其余按 kind 全等
```

所以 `==` 回答的是「这两个类型是不是同一个类型」，而 `commonType` 用它回答的是「这两个操作数能不能一起参与算术」。**两件事被一个 `==` 混在一起了** —— 这是根因的准确表述。

## 2. 哪些类型对会被短路吞掉

### 2.1 先纠正前提：同名不同结构，当前构不出来

派发信的假设是「两个同名的、结构不兼容的类型」。这条在当前编译器上**不可构造**，证据三条：

1. `Type` 只有一个裸 `std::string structName_`（`include/miko/sema/Type.h:68`），**不存模块限定**。`structOf(name)` 存的就是 AST 里的裸类型名。
2. `Sema::structs_` 用裸名作键：`structs_.emplace(structure.name(), ...)`（`src/sema/Sema.cpp:97`），重名在 `:71` 直接判重复定义。
3. 全项目没有把类型名限定成 `模块.类型` 的逻辑 —— `lookupStruct(name)` 直接查 `structs_.find(name)`（`:1088-1090`）。

结论：两个模块各自声明 `struct Point` 会先在**定义期**撞成重复定义，不会走到 `commonType`。所以「同名不同结构被短路吞掉」是一个**将来**的风险（等泛型 / 模块限定类型落地后成立），不是今天的缺陷。今天的缺陷是 §2.2。

### 2.2 真正的伤害：同型非数值运算被判定合法

`==` 对以下类型返回 true，于是 298 直接返回该类型，310 的 `!isNumeric()` 检查**永远不被执行**：

| 类型对 | 今天的行为（实测） | interp | cpp-llvm |
|---|---|---|---|
| `Point + Point`（同一结构体） | Sema 放行 → 下游 `throw std::runtime_error("value is not integer-compatible")`（`src/runtime/Value.cpp:109`） | exit 1，**无文件:行:列，无插入符** | IR 生成器发出 `%0 = add ptr %a, %b`，被 LLVM 校验拒绝：`Integer arithmetic operators only work with integral types!` |
| `"a" * "b"` | 同上 | exit 1，同样无位置 | 同上，`add ptr` / LLVM 校验 |
| `vec<i64> + vec<i64>` | 同上 | exit 1，同样无位置 | 同上，LLVM 校验 |
| `[i64;2] - [i64;2]` | 同上 | exit 1，同样无位置 | —（同为指针算术） |
| `Color + Color`（同一枚举） | **Sema 放行 → 编译成功 → 打印 1** | **exit 0** | **exit 0，IR 写出且合法** |
| `true + true` | Sema 放行 → 打印 `2` | **exit 0** | **exit 0，IR 合法** |
| `true - false` | 打印 `1` | **exit 0** | **exit 0，IR 合法** |

三条边界必须分开看：

* **`Point` / `string` / `vec` / 数组算术**：错误最终被挡住了，但**是由 LLVM 或 C++ 运行时挡的，不是由编译器挡的**。编译器自己判定合法并写出了（或试图写出）IR。用户看到的错误是 `value is not integer-compatible` —— 这句话没有主语、没有位置、没有类型名，无法用来定位。
* **`Color + Color`**：**没有任何一层挡**。枚举在 IR 里是 i32，指针算术不成立，于是产出完全合法的 IR 并退出 0。结果是一个 `Color` 类型的值由两个 `Color` 相加得到 —— 语义上无意义，但三个引擎里有两个会照做。
* **`Bool` 算术**：`isNumeric()` = `isInteger() || isFloat()`（`Type.cpp:68-70`），**Bool 不在其中**。所以 `true + true = 2` 纯属短路的副产品，不是设计。

### 2.3 这条缺陷违反了项目自己的契约

`tools/static15.ps1` 定义的 15 条静态错误里，**没有「运算符不可应用于这两个类型」这一类**（清单见该文件 `:12-38`）。所以今天 `Point + Point` 报出的无位置错误不违约，因为它压根不在这份契约里 —— 但也正因为不在契约里，没有任何用例守着它（§3）。修这条缺陷等于**新增第 16 条静态规则**，这应当被显式记录，而不是捎带。

## 3. 现有用例覆盖：零

实测扫描（注释已剥离，避免把 `tok == "-"` 这类字符串比较误判成算术）：

* `tests/diff/`、`examples/`、`stdlib/core/`、`compiler/` 全部 **没有** `bool` 字面量算术。
* `tests/diff/` 的 36 个 `.expected` 与 16 个 `.reject` 里，**没有任何一条**断言非数值算术被拒绝。
* `tools/static15.ps1` 的 15 条里没有这一类。

也就是说：**这条缺陷今天完全没有防线**。`Point + Point` 修好或修坏，现存的 43+2 条 difftest 读数都不变。

## 4. 候选修法（含「为什么不退化」的论证）

### 4.1 顺序：结构性拒绝必须在相等短路之前

改法只有一句话：把 `:310-315` 那段「数组 / vec / 结构体 / 枚举 / 至少一侧非数值 → unknown」的判断**提到 `:298` 的短路之前**，短路只保留给数值类型分支。

即：先问「这两个操作数能不能一起参与算术」，能，再做宽度提升；不能，返回 unknown。相等短路降级成宽度提升里的一个加速分支（两侧 kind 相同就直接返回，不需要走完 317-333 的链）。

### 4.2 为什么不退化 —— 三个方向分别论证

**方向一：比较运算不受影响。** `Sema.cpp:410-414` 是
```cpp
Type result = commonType(left, right);
if (result.isUnknown() && left != right) { report(...); }
```
改成先结构性拒绝后，`Point == Point` 的 `commonType` 会返回 unknown，但 `left != right` 为 false（同类型），所以**不报错**，`return Type(TypeKind::Bool)` 照旧。这正是期望行为：结构体相等是合法的（实测 `Point{x:1} == Point{x:1}` → `true`，逐字段比较）。**比较路径零回归。**

**方向二：赋值 / 转换不受影响。** `commonType` 的 6 个调用点（`Sema.cpp:398,410,455`；`NativeCompiler.cpp:1529,2330,2350`）里，**没有一个是类型可赋值性判断**。可赋值性走 `canImplicitlyConvert`（`Type.cpp:241-295`），那是另一个函数，本次不动。所以「把 `==` 拆成两件事」不会改变任何赋值兼容性判断。

**方向三：现有代码库不依赖被吃掉的行为。** 实测：`compiler/*.miko`（自举源码，最硬的非回归目标）**零处** bool 算术、零处非数值同型算术；`tests/diff/`、`examples/` 同为零。唯一的命中都是 `tok == "-"` 这种字符串比较（正则误报）。因此把结构性检查提前，**现存代码一行都不需要改**。

### 4.3 唯一的行为变更，必须由 Lead 裁决

`true + true` 今天等于 `2`，`true - false` 等于 `1`，两引擎一致。改顺序后它们会变成编译期错误。

* 保持合法的一方理由：`canImplicitlyConvert` 允许 `Bool → I32`（`:270`），所以 `true + true` 相当于 `1 + 1`，与隐式转换规则自洽。
* 判为错误的一方理由：`commonType` 今天**没有**用 `canImplicitlyConvert`，`true + true = 2` 是短路的意外产物；Miko 的类型规则文档里 Bool 不是数值类型；`print(true + true)` 打印 `2` 而不是 `true`，本身就可疑。

**我的判断：判为错误**，理由是它今天能通过只是因为没人问过这个问题。但这是语言语义变更，不是缺陷修复，**必须 Lead 拍板**，且如果判为错误，`canImplicitlyConvert` 里那条 `Bool → I32` 是否需要同步收紧要一起决定。

### 4.4 不要做的事

* **不要**在 `commonType` 里调 `canImplicitlyConvert`。那会把「求公共类型」变成「查可赋值性」，两个语义混起来的正是本次要修的毛病。
* **不要**在 Sema 的三个调用点各自打补丁。缺陷在 `commonType` 这一个函数里，六处调用者应当一起得到修正。
* **不要**顺手改 `operator==`。它现在对结构体做的是**正确的**结构比较，问题不在 `==` 错，在于 `commonType` **用错了它**。

## 5. 验收判据（必须能红）

每条都给了「怎么证明它现在是红的」。**修之前必须先看到红**，否则不知道在修什么。

| # | 判据 | 今天的状态（已实测） | 修好后应有的行为 |
|---|---|---|---|
| A1 | `struct Point{x:i64} ... let c: Point = a + b;` 被拒，诊断带 `文件:行:列` + 插入符 | **红**：无位置，`value is not integer-compatible` | 报 `operator '+' cannot be applied to 'Point' and 'Point'`，带位置与插入符 |
| A2 | `enum Color{Red,Green} ... let c: Color = a + b;` 被拒 | **红**：exit 0，静默产出 IR | 同 A1 形态 |
| A3 | `"a" * "b"` 被拒，带位置 | **红**：无位置 | 同 A1 形态 |
| A4 | `vec<i64> + vec<i64>` 被拒，带位置 | **红**：无位置 | 同 A1 形态 |
| A5 | `[i64;2] - [i64;2]` 被拒，带位置 | **红**：无位置 | 同 A1 形态 |
| A6 | 拒绝必须来自**编译器**，不是 LLVM 校验 | **红**：A1/A3/A4 今天靠 `Integer arithmetic operators only work with integral types!` | `--emit-ir` 阶段就退出非 0，且**不写出 IR 文件** |
| A7 | `Point == Point`、`Color == Color` 仍然合法且行为不变 | 绿 | **保持绿**（这是不退化判据） |
| A8 | 自举三代定点不变 | 绿 | 若变动，说明 §4.3 的裁决影响了编译器源码，必须解释 |
| A9 | difftest 43+2+0 不变 | 绿 | 保持 |

A6 是一条容易被忽略但很关键的判据：今天「被拒绝」和「写出了坏 IR 然后被 clang 挡住」是两件事，前者是编译器尽责，后者是运气好。A6 要求把这两件事分开量。

已实测的一处补强：`--emit-ir` **确实会跑 Sema**（`let x: i64 = "s";` 在两条路径上都 exit 1、报同一条 Sema 诊断、不写 IR）。所以 A6 要量的不是「Sema 会不会被跳过」，而是「`commonType` 收紧之后，Sema 报出的那句话是否带位置」。今天 A1/A3/A4 之所以无位置，正是因为它们**根本没被 Sema 判为错误** —— Sema 认为合法，于是错误由更低的层产生。这才是 A6 的真实含义。

## 6. 风险与波及面

| 风险 | 说明 | 缓解 |
|---|---|---|
| **`NativeCompiler.cpp:1529` 会 throw** | `commonType` 返回 unknown 时抛 `std::runtime_error("operator '...' cannot be lowered for ...")`。收紧后，今天能通过 Sema 的用例会走到这里抛异常而不是 Sema 诊断 | **已实测排除这条风险**：`--emit-ir` 会跑 Sema —— `let x: i64 = "s";` 在 `--run` 与 `--compile --emit-ir` 两条路径上都 exit 1、报同一条 Sema 诊断、**不写出 IR**。所以收紧后 Sema 必然先开火，codegen 的 `throw` 对这些用例不可达 |
| **Sema 与 codegen 的诊断可能不同步** | 两处都有「运算符不可应用」的判断（`Sema.cpp:400`、`NativeCompiler.cpp:1530`），文案不同。收紧后 Sema 先开火，用户只会看到 Sema 那句 | 可接受；但两处文案应当统一，否则换个入口就换一句话 |
| **`begin`/`end` 增量** | `commonType` 被 codegen 的 `inferExprType`（`:2330`）和数组字面量（`:2350`）共用 | 两处都在 `isUnknown()` 时走 `canImplicitlyConvert` 兜底，行为不变 |
| **语言语义变更** | `bool + bool` 从 `2` 变成错误（§4.3） | 需 Lead 裁决；若保留，必须在 `commonType` 里显式允许 Bool 并写明理由，不能靠短路副作用 |
| **既有用例** | 零波及（§4.2 方向三，已实测） | 但 difftest 只有 43 条，覆盖不到这条缺陷本身 —— 必须**新增用例**才算修完 |

## 7. 应当新增的用例（不写文件，只列要求）

| 名字 | 输入要点 | 期望 | 类型 |
|---|---|---|---|
| `50_struct_arith_rejected` | `struct P{x:i64}`，`let c: P = a + b;` | 拒绝，带 `文件:行:列` + 插入符 | `.reject` |
| `51_enum_arith_rejected` | `enum C{A,B}`，`let c: C = a + b;` | 拒绝，带位置 | `.reject` |
| `52_string_mul_rejected` | `"a" * "b"` | 拒绝，带位置 | `.reject` |
| `53_vec_arith_rejected` | `vec<i64> + vec<i64>` | 拒绝，带位置。注意 `.reject` 语义是「前端拒绝」，self 因 vec 边界也拒绝，所以这条**三引擎都会拒**，但拒绝**理由不同** —— 需要 `[backends=...]` 或接受「都拒就算通过」 | `.reject` |
| `54_struct_eq_still_legal` | `Point{x:1} == Point{x:1}` → `true` | pass，值断言 | `.expected`（不退化防线） |

### 7.1 关键范围事实：只改 C++ 的 `commonType` 不会让 self 一致

这一条决定 T4c 的真实工作量，必须先说清。

`compiler/sema.miko` 确实是桩 —— 它自己的注释写着「is a stub: it reports inferred types and rejects nothing」（`main_ll.miko:423`）。但 self 前端**并非不做静态拒绝**：`main_ll.miko` 从 `:421` 起有一组**手写的检查 pass**，专门补这个缺口：

| pass | 行 | 管什么 |
|---|---|---|
| `check_const_assignments` | 385 | const 赋值 |
| `check_index_types` | 431 | 下标必须是整数 |
| `check_array_lengths` | 492 | 数组长度 |
| `check_struct_literals` | 615 | 结构体字面量 |
| `check_name_resolution` | 988 | 名字解析（未定义变量等） |
| `check_types` | 2118 | 类型检查，内含 `tc_check_calls` / `tc_check_members` / `tc_check_struct_literal` / `tc_check_index` 四个子检查 |
| `check_static_rules` | 2332 | 汇总入口 |

实测确认这组 pass 真的在工作：`print(missing);` 在 self 上 exit 1，且诊断带 `文件:行:列` + 插入符。
（原文此处的推断有误 —— 我先写了「self 前端不做语义拒绝」，实测推翻了它，记录在此以免后人重犯。）

**推论：**「运算符不可应用于这两个类型」这条规则若只改 `src/sema/Type.cpp`，结果是 **C++ 前端（interp + cpp-llvm）拒绝、self 仍然接受**。三引擎就会在静态错误上分叉 —— 比缺陷本身更坏，因为它会让 `static15` 这类「三前端一致拒绝」的契约变成半真。

所以 T4c 的完整范围是两件事：
1. `src/sema/Type.cpp` 的 `commonType` 顺序（影响 interp + cpp-llvm）
2. `compiler/main_ll.miko` 的 `check_types` 下新增一个运算符适用性子检查（影响 self）

第 2 件必须与第 1 件同时做，否则不能宣布修完。若 Lead 只想先做第 1 件，那么必须在 `tools/known-defects.psd1` 里立一条 self 侧的 `ACCEPTED` 条目，明确「C++ 前端已拒、self 未拒」，并写明清除任务 —— 不能让这个分叉无声存在。

### 7.2 `static15.ps1` 加不加第 16 条

**建议加**（`16_operator_not_applicable`）：15 条是静态错误契约的正式清单，这条修好后属于契约。前提是 §7.1 两件事都做完 —— 否则 static15 会红，而它红得对。

## 8. 顺序

1. 先补 §7 的 A1/A2 两条红用例，确认红（尤其是 A2 `Color + Color` 现在 exit 0 —— 这是最干净的红的证据）。
2. Lead 裁决 §4.3（`bool + bool` 留还是杀）。
3. 改 `src/sema/Type.cpp` 的 `commonType`：结构性拒绝提前，短路降级为数值分支加速。
4. `compiler/main_ll.miko` 的 `check_types` 下新增运算符适用性子检查（§7.1，影响 self）。**与第 3 步同一轮完成**，否则三引擎分叉。
5. 跑 A1-A9，其中 A7/A8/A9 必须由红转绿的过程中**保持不变**。
6. 若 A6 显示 codegen 也有独立入口，同步 `NativeCompiler.cpp:1530` 的文案。
7. `static15.ps1` 加第 16 条（§7.2），确认 16/16。

## 9. 快照标注（纪律第 9 条）

本文所有实测数据取自以下状态，**任何一条读数换了树就不再有效**：

* `HEAD = 04e3db4`（`docs(t12a): the setbuild cost is 2.5 hashes per block, not a slow hash`）
* 工作区**不干净**：`runtime/miko_runtime.c`、`runtime/miko_runtime.h`、`CMakeLists.txt`、`dist/miko-link.{bat,sh}`、`tests/runtime_gc_stats.c`、`tools/harness-tests-registered.ps1` 有未提交改动（runtime / 工具链席位在飞）
* `src/sema/Type.cpp` **未被修改**（`git status` 无此项），所以本文引用的 297-355 行就是 HEAD 内容
* 实测用的编译器：`build-vs-llvm/Release/miko.exe`（C++ 前端 + LLVM 后端），`dist/miko.exe`（自举）。**两者都是既有产物，本文未重建任何二进制**
* 没有运行 `cmake --build`，没有运行 difftest / stdlib-diff / bootstrap 等门禁 —— 所有数字都是对**单个源文件**的定点观察，不是门禁读数
