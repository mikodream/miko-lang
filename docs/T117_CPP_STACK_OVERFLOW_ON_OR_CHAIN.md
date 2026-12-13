# T117 —— cpp 前端在长二元表达式链上栈溢出，无诊断

**状态：根因已定位（frontend 实测，Lead 复核）。归属 frontend（`src/sema/Sema.cpp`）。**

---

## 0. 三条更正（本文件初版写错了）

| 初版说法 | 实测 |
|---|---|
| 阈值是 **72 项** | **阈值取决于项的复杂度，不是项数。** 复合项 `(cp>=N && cp<=N+5)` 71 过 / 72 崩；简单项 `cp==N` 72 过 / 73 崩 ⇒ 这是**内存阈值**（约 14 KB/帧） |
| 位置敏感（`let` 里正确） | **三个位置全错**，只是下游拒绝方式不同。见 §2 |
| `is_builtin_name` 有 40 项，余量 32 | **38 个名字**（40 个 `||`），且 **cpp 侧用的是 `std::array` + `for` 循环**（`include/miko/Builtins.h:71`，44 项），没有栈风险 |

---

## 1. 现象

```miko
fn pred(cp: i64): bool {
    return (cp >= 0 && cp <= 5) || (cp >= 10 && cp <= 15) || … ;   // n 项
}
```

| 项形状 | n=71 | n=72 | n=73 | n=1400 |
|---|---|---|---|---|
| 复合 `(cp>=N && cp<=N+5)` | — | **崩** | 崩 | 崩 |
| 简单 `cp==N` | — | 过 | **崩** | 崩 |

`exit -1073741571` = `0xC00000FD` = `STATUS_STACK_OVERFLOW`。**无诊断、无源码位置、无输出。**

## 2. 三个位置全错，不是位置敏感

| 位置 | 发出的 IR | `clang -c` |
|---|---|---|
| `f(0xDEAD)` | `call i64 @f(double 0x4.0E2D)` | 拒绝 |
| `let x: i64 = 0xDEAD` | `store i64 0xD.0EAD` | **拒绝**：`floating point constant invalid for type` |
| `let x = 0xDEAD` | `alloca double` + `store double 0xD.0EAD` | 拒绝 |

（这是 T115 的现象，列在这里是因为初版把它误当成"位置敏感"写进了 T117 的对比表。**它关系的是同一个十六进制缺陷，与本 walk 溢出的根因无关。** 两个任务分开验收。）

## 3. 根因：`Sema::inferExpr` 对左深 AST 递归

`src/sema/Sema.cpp:504-505`：

```cpp
if (const auto* binary = dynamic_cast<const BinaryExpr*>(&expression)) {
    Type left = inferExpr(binary->left());    // ← 左深链：N 层栈帧
    Type right = inferExpr(binary->right());
```

**AST 是左深的**（`--debug-ast` 在 n=500 时 exit 0，AST 522 KB）。所以 `inferExpr(left)` 对 N 项链递归 N 层。

- **约 14 KB/帧**（`dynamic_cast` + `Type` 拷贝），74 × 14 KB ≈ 1 MB ⇒ 超过 Windows 默认栈。
- **`--debug-ast` 在 n=500 时仍成功** ⇒ parser 不是瓶颈。
- **`--compile` 与 `--run` 在同一阈值崩溃** ⇒ 递归在两者共用的路径上。

## 4. 五种运算符形状共用同一机制

`||`、`&&`、`+`、`*`、`==` 在 n=60 都通过、n=200 都崩溃。所以判据需要**每个形状各一条**，而不是只测 `||`。

## 5. 只有 cpp 有这个问题

`self` 在 2000 和 5000 项时 `--emit-ir` 都成功。**T117 是 cpp-only。**

## 6. `is_builtin_name` 的真实风险面

- `compiler/codegen_ll.miko` 里是 **38 个名字**的 `||` 链；
- `include/miko/Builtins.h:71` 里是 **44 项 `std::array` + `for` 循环**，cpp 侧**没有**栈风险。

**所以真正的风险面是：一个 38 项的 Miko 源文件，由 cpp 编译器编译，而 cpp 的上限是 74（简单项）。余量 36 项。**

不是"发布编译器会崩"，因为发布编译器是 self，self 不崩。**是"cpp 编译这个特定源文件时余量 36 项"。** 这个表述窄得多，但它是真的。

## 7. 判据（应为形状，不是项数）

1. 复合项链 **200 项**：cpp 必须编译并正确运行（今天 72 崩）。
2. 简单项链 **2000 项**：同上。
3. `&&`、`+`、`*`、`==` 各 **200 项**：同上。
4. **反向约束**：普通 5 项表达式仍编译，且 `is_builtin_name` 的 38 项不受影响。
5. **速度**：显式栈有成本。`--compile` 编译编译器自身（500 KB 源）的前后耗时必须报告。

### 负对照

- 坏输入：当前树，判据 1–3 红（今天就是红的，`exit -1073741571`）；
- 好输入：修复后全绿；
- **额外的反向负对照**：**深度嵌套**（不是链）`((((a+b)*c)-d)/e)` 60 层必须仍然工作 —— 一个把左递归改成迭代的实现很容易破坏右递归。**没有这一条，修法可能只是把崩溃从链转移到嵌套。**

## 8. 不做的事

1. **不加大 cpp 前端的线程栈。** 一个依赖栈大小的上限不是上限，而复合项与简单项的阈值不同说明它就是栈大小除以帧大小。
2. **不选择"拒绝"。** frontend 已裁定改为迭代。拒绝方案的负对照（把上限设成 40 并证明判据 4 变红）因此不适用，但**如果实现转向拒绝，那条负对照必须补上** —— 否则上限是任意的。
3. **不在这条任务里改 `float_literal_text`。** 那是 T115，runtime 的域。

## 9. 复现

```powershell
# 简单项，n=73 崩；n=72 过
$n = 73
$t = @(); for ($i=0; $i -lt $n; $i++) { $t += "cp == $i" }
@"
fn pred(cp: i64): bool {
    return $($t -join ' || ');
}
fn main() { print(to_string_bool(pred(15))); }
"@ | Set-Content -Encoding utf8 out\chain.miko
& build-vs-llvm\Release\miko.exe out\chain.miko --compile --emit-ir -o out\chain.ll
$LASTEXITCODE    # -1073741571
```
