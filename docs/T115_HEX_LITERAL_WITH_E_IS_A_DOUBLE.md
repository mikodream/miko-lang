# T115 —— self 后端把含 `E`/`e` 的十六进制字面量当成浮点数

**状态：Lead 本轮实测。归属 runtime（`compiler/codegen_ll.miko`）。** 既有缺陷，**自 baseline 起就有，不是 T88 引入的。**

---

## 1. 判据与实测

任何十六进制字面量，只要它的数字部分含 `E` 或 `e`，被**当作函数实参**时就会降级成 `double`：

| 字面量 | self 发出的实参 | 正确值 |
|---|---|---|
| `0x4E2D` | **`double 0x4.0E2D`** | 20013 |
| `0xDEAD` | **`double 0xD.0EAD`** | 57005 |
| `0xdead` | **`double 0xd.0ead`** | 57005 |
| `0x1E` | **`double 0x1.0E`** | 30 |
| `0xE` | **`double 0x.0E`** | 14 |
| `0xFF` | `i64 255` | 255 ✓ |
| `0xABCD` | `i64 43981` | 43981 ✓ |
| `0x1234` | `i64 4660` | 4660 ✓ |

**规则精确**：`0x` 前缀 + 数字里有 `E`/`e` ⇒ 被重新解释成 `<整数部分>.0E<后缀>` 的**浮点字面量**。`0xE` 变成 `0x.0E`（空整数部分），说明这是**文本重新拼接**，不是数值判断。

**三个位置全错，不是位置敏感。** 我初版写的「位置敏感：`let` 里正确」是**错的** —— frontend 纠正了我，我复核确认：

| 位置 | 发出的 IR | `clang -c` |
|---|---|---|
| `f(0xDEAD)` | `call i64 @f(double 0x4.0E2D)` | 拒绝 |
| `let x: i64 = 0xDEAD` | `store i64 0xD.0EAD` | **拒绝**：`floating point constant invalid for type` |
| `let x = 0xDEAD` | `alloca double` + `store double 0xD.0EAD` | 拒绝 |

**`let` 位置看起来正确，是因为 `store i64` 这个形状对了 —— 而操作数不是合法的 i64 常量。** 这与我在本文 §7 记录的那两次测量错误是同一个形态：**判据读的是「转换发生了」，而不是「IR 合法」。**

**好消息**：三个位置都被 `clang -c` 拒绝，所以本缺陷**没有静默错值路径**，只有编译失败。这与本会话大多数缺陷相反。

**根因（frontend 定位）**：`is_float_literal`（L292）逐字符扫 `.`/`e`/`E`，**不看进制前缀**；`float_literal_text`（L308）在第一个 `e` 前插 `.0` —— 这正是 `0xE` 变成 `0x.0E`（空整数部分）的原因。单一调用点 L3148。

## 2. 跨引擎分歧

```
self : %t1 = call i64 @program__f(double 0xD.0EAD)
cpp  : succeeded, runtime output 57005   (correct)
```

**cpp 正确，self 错误。** 这不是"两个实现都不对"，是发布编译器单方面的错。

## 3. 为什么没有判据抓住它

`tests/diff/14_num_literals.miko` 里唯一的十六进制是 `print(0xFF);` —— **`0xFF` 没有 `E`**。

所以现有用例恰好只用了一个不含 `E` 的十六进制字面量，而**缺陷只在含 `E` 时触发**。这是纪律 254 的形状：**结构判据的覆盖面 = 语料的构形覆盖面**。语料里有一个十六进制构形，而那个构形不在缺陷的触发集合里。

## 4. 严重性

**任何用十六进制写 Unicode 码点的程序都会静默出错**，而十六进制是这个用途的**标准写法**：`0x4E2D`（中）、`0xDEAD`、`0xFFFD`（替换字符）、`0x1F600`（😀，无 `E` 所以碰巧正确）、`0xFEFF`（BOM）。

`0xFEFF`、`0xDEAD`、`0x4E2D`、`0xBEEF`、`0xCAFE` —— **这些是最常被写下的十六进制常量**，因为它们是助记的。**缺陷恰好集中在人们最愿意写的那些值上。**

而它不会报错：IR 里是一个合法的 `double` 实参，clang 接受（因为函数签名是 `i64`，clang 会拒绝——见下），或者在一个 `f(x: f64)` 里**静默通过**。

### 两种情况

- **实参声明类型是整数** → clang 拒绝：`'%t14160' defined with type 'ptr' but expected 'i64'` 那一类，**链接期才发现**；
- **实参声明类型是浮点** → **完全静默**，因为 `double 0xD.0EAD` 是合法 IR，值也确实是 `0x4E2D` 的十进制解释吗？

**第二个需要实测，我还没测。** 如果 `double 0x4.0E2D` 在 LLVM 里是十六进制浮点常量（`0x` 前缀在 LLVM IR 里确实表示 hex float），那么它的值是一个**完全不同的数**，而不是 20013。

## 5. 判据（拟）

1. **IR 层**：`fn f(x: i64): i64`，调用 `f(0x4E2D)`，IR 必须是 `call i64 @f(i64 20013)`。今天不是。
2. **运行层**：三引擎输出必须一致且等于 20013。
3. **枚举而不是抽样**：对 `0xE`、`0x1E`、`0xDEAD`、`0xdead`、`0x4E2D`、`0xBEEF`、`0xCAFE`、`0xFEFF`、`0xFFFD` 各一条，且**必须包含一个不含 `E` 的对照**（`0xABCD`）证明缺陷与 `E` 相关，不是"十六进制全坏"。
4. **反向约束**：`0xFF`、`0xABCD`、`0x1234` 保持正确（它们今天是`i64`）。

### 负对照（纪律 256）

- 坏输入：当前树 → 判据 1、2 红，判据 4 绿；
- 好输入：修复后 → 全绿；
- **额外的反向负对照**：把 `0xABCD` 也弄坏（比如让所有十六进制都走浮点路径），判据 4 必须红。**没有这一条，判据 4 就只是"现在恰好对"的陈述。**

## 6. 复现

```powershell
cd C:\Users\Administrator\project\miko\mikolang
$d = "out/leadverify/hex"; New-Item -ItemType Directory -Force -Path $d | Out-Null
@'
fn f(x: i64): i64 { return x; }
fn main() { print(to_string_i64(f(0x4E2D))); }
'@ | Set-Content -Encoding utf8 "$d\q.miko"
& .\dist\miko.exe --emit-ir "$d\q.miko" "$d\q"
Select-String -Path "$d\q.ll" -Pattern 'program__f\('
# %t1 = call i64 @program__f(double 0x4.0E2D) , !dbg !6     <- wrong
```

## 7. 我自己的两次测量错误（留档）

**第一次**：我看到 `define i64 @program__f(i64 %x)` 就判定"正确"，**那是 `define` 行，不是 `call` 行**。行匹配命中了函数头而不是调用点。

**第二次**：我写了一个 bisect，判据是 `-notmatch 'double'`，但匹配的是**整行**，而行尾带 `!dbg !6 !4 = distinct !DISubprogram(...)`，于是判据在整行上失真，四个提交全部被判为 "OK"。**bug 在所有提交上都存在，我的 bisect 是假的。**

**两次都是同一个错误：判据匹配了错误的文本。** 这与本项目反复记录的「看起来像结论、实际在测量别的东西」完全同形，而这次是我在给团队定这条规矩的同一轮里犯的。
