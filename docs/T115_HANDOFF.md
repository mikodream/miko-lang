# T115 交接：`0xDEAD` 被当成浮点字面量

**交接人**：frontend。**接收**：runtime（`compiler/codegen_ll.miko` 是 runtime 的写作用域）。
**状态**：诊断已完成并实测；**修复已回退**（frontend 不拥有该文件，也没有提交）。
**日期**：2026-12-14，基线 `85a263b`。

---

## 1. 现象

任何**含 `E` 或 `e` 的十六进制字面量**被当成浮点数，并按文本重新拼成一个带 `.0` 的浮点常量：

| 源码 | 发出的 IR |
|---|---|
| `0xDEAD` | `store i64 0xD.0EAD` |
| `0xE` | `store i64 0x.0E` |
| `0x1E` | `store i64 0x1.0E` |
| `0XDEAD` | `store i64 0XD.0EAD` |
| `0xdead` | `store i64 0xd.0ead` |
| `0x00E0` | `store double`（走了浮点路径） |
| `0xABCD` | `store i64 43981` ✅ 无 `E`，正确 |
| `0xFF` | `store i64 255` ✅ |

**`0xE` → `0x.0E` 是最有诊断价值的一行**：整数部分是**空的**。没有任何算术会产出这种形状，所以这不是"算错了"，是**把字面量的文本在 `E` 处切成两半、中间插了一个 `.0`**。

## 2. 根因

`compiler/codegen_ll.miko` 的 `is_float_literal`（约 L292）：

```miko
fn is_float_literal(tok: string): bool {
    let n = len(tok);
    let i: i64 = 0;
    while i < n {
        let c = char_at(tok, i);
        if c == '.' || c == 'e' || c == 'E' {
            return true;
        }
        i = i + 1;
    }
    return false;
}
```

**它逐字符扫整个 token，不看进制前缀。** 于是十六进制字面量里的 `A-F` 数字被当成指数标记。

配套的 `float_literal_text`（约 L308）负责把 `1e5` 变成 LLVM 要的 `1.0e5`——它做的是"在 `e` 前插 `.0`"，正是 `0xDEAD` → `0xD.0E` + `AD` 的来源。

**调用点**：`codegen_ll.miko:3148`，`if is_float_literal(tok)` → 标 `ty: "f64"`。**唯一调用点。**

## 3. 触发面比"参数位置"宽（我第一版报错了，更正于此）

Lead 最初记录的是"在参数位置错，在 `let x: i64 = …` 里对"。**实测不是**：

| 位置 | 发出的 IR | clang -c |
|---|---|---|
| 参数 `f(0xDEAD)` | `call i64 @f(double 0x4.0E2D)` | **拒绝** |
| 带类型 `let x: i64 = 0xDEAD` | `store i64 0xD.0EAD` | **拒绝**：`floating point constant invalid for type` |
| 无类型 `let x = 0xDEAD` | `alloca double` + `store double 0xD.0EAD` | **拒绝**：`expected ',' after store operand` |

**三个位置全错。** 表面不同是因为下游各自拒绝的方式不同：
- 带类型 `let`：强制转换把 `double` 硬塞进 `i64` 槽 → IR 文本非法；
- 无类型 `let`：类型标签是 `f64`，于是 `alloca double` → **值会静默变成浮点**，如果那个 `0x.0E` 形状碰巧合法的话；
- 参数：调用签名不符。

**好消息**：三种情况下 `clang -c` 都拒绝，**没有一条静默给出错值的路径**。所以严重度是"编译失败"而不是"错误答案"。

> **这一条更正本身值得记**：Lead 的原始描述（"position-sensitive"）来自在 `let` 位置看到 `store i64`（看起来对）——**那是一个看起来像结论的观察，实际测量的是"转换发生过了"而不是"IR 合法"**。把它记下来，因为同一轮里两个团队都栽在这类探针上。

## 4. 建议的修法（未提交，已回退）

在 `is_float_literal` 开头加进制前缀判断：

```miko
fn is_float_literal(tok: string): bool {
    let n = len(tok);
    // A radix literal is never a float: after 0x/0X the letters A-F are digits,
    // and this language has no hex-float exponent (p/P).
    if n >= 2 && char_at(tok, 0) == '0' {
        let second = char_at(tok, 1);
        if second == 'x' || second == 'X' || second == 'b' || second == 'B'
            || second == 'o' || second == 'O' {
            return false;
        }
    }
    let i: i64 = 0;
    while i < n {
        let c = char_at(tok, i);
        if c == '.' || c == 'e' || c == 'E' {
            return true;
        }
        i = i + 1;
    }
    return false;
}
```

**我实测过这个修法在本 worktree 里是有效的**（下面 §6 的读数就是这个版本跑的）。**但它属于 runtime 的文件，所以没有提交，已回退。**

**覆盖的进制**：`0x/0X`（hex）、`0b/0B`（bin）、`0o/0O`（oct）。后两个其实不含 `E`，但一并返回 `false` 更整齐，也防止将来有人给二进制加后缀。

**不要顺手改 `float_literal_text`**：它只在 `is_float_literal` 返回 true 时才被调用，修好分类器之后它收到的就都是真浮点了。

## 5. 为什么没有判据抓到它

`tests/diff/14_num_literals.miko` 里**只有一个十六进制字面量 `0xFF`**，而它的数字里没有 `E`。

**一个唯一的样本恰好避开缺陷的门禁，和一个证明缺陷不存在的门禁，读数完全一样。**

## 6. 建议的判据（runtime 正在建的 256–258 就是这个）

| # | 内容 | 期望 |
|---|---|---|
| 256 | 含 `E` 的十六进制在**三个位置**都对 | 参数、带类型 `let`、无类型 `let` 各处一条 |
| 257 | **反向约束**：十进制浮点仍是浮点 | `1e5` → `100000`、`1.5` → `1.5`、`2.0E3` → `2000` |
| 258 | 其它进制不受影响 | `0b1010` → 10、`0o17` → 15、`0xFF` → 255、`0xABCD` → 43981 |

**257 是防"改过头"的那一条**：修法让 `is_float_literal` 更少地返回 true，而它过度收紧的方向就是把 `1e5` 当成整数（整数解码器在 `e` 处停下，值会从 100000 变成 1）。**没有 257，"修好了"可以是"改坏了另一头"。**

实测的期望值（用我回退前的版本跑出，三引擎一致）：

```
204/256 类：0xDEAD=57005  0xE=14  0x1E=30  0xdead=57005  0XDEAD=57005  0x00E0=224  0xABCD=43981  0xFF=255
205/257 类：1e5 → "100000"   1.5 → "1.5"   0.25 → "0.25"   2.0E3 → "2000"
```

（`to_string_f64` 对整数值的浮点印成 `100000` 而不是 `100000.0`，这是既有格式，不要因此改期望值。）

## 7. 你自己的探针要小心的一处

我在诊断过程中写错过一次探针：`to_string_i64(to_string_i64(c))`，外层拿到的是**字符串**，报 `to_string_i64 expects an integer, got 'string'`，我一度以为 `char → i64` 的隐式提升坏了。**修对探针之后三种写法都返回 65。** 与 §3 那条更正同类：**先怀疑仪器。**

## 8. 落点文件

- 根因：`compiler/codegen_ll.miko`，`is_float_literal`（~L292）、`float_literal_text`（~L308）、调用点（~L3148）
- 判据：`tests/diff/256`–`258`（runtime 正在写）
- 我先写的 `tests/diff/204`、`205` 已删除，避免号段冲突；**期望值在 §6 里，可以直接抄**
