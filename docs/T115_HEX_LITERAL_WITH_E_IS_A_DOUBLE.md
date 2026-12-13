# T115 —— 含 `E` 的十六进制字面量被发成 double，且那不是一个数

**状态：已修。归属 runtime（`compiler/codegen_ll.miko` 的 `is_float_literal`）。**
**读数**：全部本轮实测。

---

## 0. 摘要，以及一处比 Lead 原判断更严重的事实

**规则是文本的、精确的**：任何**十六进制**字面量，只要它的数字里含 `E` 或 `e`，在**实参位置**
被重新发成 `<整数部分>.0E<后缀>`。

```
f(0x4E2D)  ->  call i64 @program__f(double 0x4.0E2D)
f(0xE)     ->  call i64 @program__f(double 0x.0E)
f(0xCAFE)  ->  call i64 @program__f(double 0xCAF.0E)
```

**而 `0x4.0E2D` 不是一个"值算错的 double"，它根本不是一个 LLVM 能解析的常量。** 实测：

```
clang: error: expected ',' in argument list        (0x4.0E2D)
clang: error: expected value token                  (0x.0E - 整数部分为空)
```

**⇒ 严重性比"悄悄得到错的 double"更明确，不是更轻**：这个程序**根本无法链接**，
而那是一个在 4.9 MB 之类的大 IR 里极难定位的错误。**它不是静默错答，是语法级崩溃。**

（Lead 的文档标题写的是"是 double"；实测更准确的说法是"发成了一个不是数的东西"。
两者都要写进记录，因为"静默错答"和"链接失败"的严重性判断相反。）

---

## 1. 根因：`is_float_literal` 在 `0x` 里把 `E` 当指数

`compiler/codegen_ll.miko`，修复前：

```miko
fn is_float_literal(tok: string): bool {
    let n = len(tok);
    let i: i64 = 0;
    while i < n {
        let c = char_at(tok, i);
        if c == '.' || c == 'e' || c == 'E' {
            return true;          // ← 不区分进制
        }
        i = i + 1;
    }
    return false;
}
```

十六进制数字表是 `0-9a-fA-F`。**`e` 和 `E` 在那里是数字，不是指数标记。**
这个函数不先看进制前缀，于是 `0xDEAD` 被判成浮点。

**第二步把它变成不可解析的文本** —— `float_literal_text`（同一文件）：

```miko
let big_e = find_char(out, 0, 'E');
if big_e < len(out) {
    return substring(out, 0, big_e) + ".0" + substring(out, big_e, len(out) - big_e);
}
```

**它在 `E` 所在处插 `.0`，不管那个 `E` 在哪。** 所以：

| 输入 | `E` 的位置 | 输出 | 为什么不可解析 |
|---|---|---|---|
| `0xE` | 紧随 `0x` | `0x.0E` | 整数部分为空 → `expected value token` |
| `0x1E` | 第 2 位后 | `0x1.0E` | 无 |
| `0x4E2D` | 中间 | `0x4.0E2D` | `0E` 后的 `2D` 不是合法的尾数延续 |
| `0xCAFE` | **末尾** | `0xCAF.0E` | 指数为空 |
| `0xFEFF` | 第 2 位 | `0xF.0EFF` | 同上 |

**`0xE → 0x.0E` 是本组最有诊断力的一条**（Lead 单独点名）：**空整数部分没有任何算术能产生**，
它证明机制是**文本重建**，不是数值误判。

---

## 2. Lead 的两个问题，实测答案

### 2.1 实参的类型从哪来？—— 从字面量自己的文本，先于参数类型

`parse_primary`（`codegen_ll.miko:3574`）先给字面量定型：

```miko
if is_float_literal(tok) {
    return TokResult { state: state, pos: ..., value: float_literal_text(tok), ty: "f64" };
}
```

**这一步在实参协商之前。** 之后 `parse_named_call` 才调
`coerce_value(s, arg.value, arg.ty, param_ty_at(param_tys, k))`（`:3642`）—— 那时实参已经是
`ty: "f64"`、`value: "0x4.0E2D"`，参数声明的 `i64` **再也救不回来**。

**⇒ 是"字面量按自己的文本定型"，不是"参数类型没被查"。** 这决定了修的位置：
修 `is_float_literal`，不是修参数协商。

### 2.2 `double 0x4.0E2D` 等于多少？—— **没有值，它不是合法常量**

LLVM 的十六进制浮点形式是 `0x<尾数>p<指数>`。实测本机 clang（LLVM 22.1.8）：

```
0x4000000000000000  -> PARSES      （十六进制整数形式的尾数）
0x4p0               -> REJECT
0x1p3               -> REJECT
0x1.8p3             -> REJECT
0x4.0E2D            -> REJECT   error: expected ',' in arithmetic operation
0x.0E               -> REJECT   error: expected value token
```

**`0x4.0E2D` 既没有 `p` 指数，`0E` 之后也不是合法尾数。它是语法错误。**

**⇒ 所以不是"程序静默得到错的 double"。程序无法链接。** 这一条要写清，
因为若它是"错答"，修法可以慢慢来；它是"编译不过"，那是发布级问题。

**附带**：`f64` 参数的情形实测**修复后正确** ——
`sitofp i64 20013 to double`，运行打印 `20013`，与 interp 一致。修复前那个形状是链接失败。

---

## 3. 位置敏感性：为什么 `let` 对、实参错

实测（修复前）：

```
let x: i64 = 0xDEAD;   -> 正确（i64 57005）
f(0xDEAD)              -> 错误（double 0xD.0EAD）
```

**这不是 `is_float_literal` 的差别** —— 两处它都返回 true。
**差别在下游**：`let` 的声明类型是写下来的，`check_types` 用它做 `tc_compatible`，
而 `coerce_value` 会尝试把 `f64` 拉回 `i64`。实参位置没有可比的声明类型，
**那个错误的 `f64` 标签一路活到 codegen。**

**修好标签，两处一起好**，实测确认。

---

## 4. 修法

```miko
fn is_float_literal(tok: string): bool {
    let n = len(tok);
    // A radix prefix means every digit after it is a digit. 0b has none of '.', 'e' or
    // 'E'; 0x may have all three, and none of them means what decimal notation means.
    if n > 2 {
        if char_at(tok, 0) == '0' && (char_at(tok, 1) == 'x' || char_at(tok, 1) == 'X') {
            return false;
        }
        if char_at(tok, 0) == '0' && (char_at(tok, 1) == 'b' || char_at(tok, 1) == 'B') {
            return false;
        }
    }
    ... 原逻辑
}
```

**为什么在 `is_float_literal` 而不是 `float_literal_text`**：
后者是"把一个**已判定为浮点**的文本整理成 IR 形式"，它不该承担判定进制的责任。
在判定处修，`float_literal_text` 就永远收不到十六进制输入。
**在下游修是治症状**：`0x4.0E2D` 已经生成了，再想办法修正它等于二次解析。

**为什么也排除 `0b`**：二进制没有 `.`/`e`/`E`，但它同样是一个进制前缀，
单独放行会让下一个读者以为 `0x` 是特例而不是"有前缀就先判前缀"。

---

## 5. 判据，四个，每个都实测

### 5.1 IR（正向）
```
f(0x4E2D) with f(x: i64)  ->  call i64 @program__f(i64 20013)
```
实测：**命中**。

### 5.2 运行（三引擎一致）
单个用例的 `.expected` = interp 的值；`difftest` 三引擎全绿（§6）。

### 5.3 枚举，不抽样 —— 12 条用例，各一个文件

含 `E`/`e` 的 9 条（`256`–`264`）：

| 用例 | 字面量 | 期望 | 修复前发成 |
|---|---|---|---|
| 262 | `0xE` | 14 | `double 0x.0E` ← **空整数部分** |
| 263 | `0x1E` | 30 | `double 0x1.0E` |
| 257 | `0xDEAD` | 57005 | `double 0xD.0EAD` |
| 264 | `0xdead` | 57005 | `double 0xd.0ead` |
| 256 | `0x4E2D` | 20013 | `double 0x4.0E2D` |
| 258 | `0xBEEF` | 48879 | `double 0xB.0EEF` |
| 259 | `0xCAFE` | 51966 | `double 0xCAF.0E` ← **`E` 在末尾** |
| 260 | `0xFEFF` | 65279 | `double 0xF.0EFF` |
| 261 | `0xFFFD` | 65533 | （本来就对）|

不含 `E` 的 3 条（`265`–`267`，反向约束）：`0xFF` 255、`0xABCD` 43981、`0x1234` 4660。
**修复前后都必须正确。**

### 5.4 反向约束的负对照 —— **能红的证明**

「`0xFF` 仍然正确」如果只是"今天恰好如此"，它不是判据。**实测负对照**：
把 `is_float_literal` 的 `0x` 分支改成 `return true`（= 把所有十六进制送进浮点路径）：

```
0xFF      ->  double 0xFF.0        ← 判据 4 变红
0xABCD    ->  double 0xABCD.0      ←
0x1234    ->  double 0x1234.0      ←
```

**三条全部变红。** 判据 4 因此是一个真判据，不是对现状的复述。

> **我第一次构造这个负对照是错的**：我删掉了 `0x` 的提前返回，但那只影响**含 `E`** 的 token，
> `0xFF` 本来就不含 `E`，所以三条都没变红 —— 看起来像"判据无法变红"。
> 正确的构造是让 `0x` 分支**返回 true**。**一个构造错误的负对照会给出"判据是空转"的假结论。**

---

## 6. 回归

```
difftest x3 : 147 pass / 2 known / 0 fail (149 cases)
```

新增 12 条用例（`256`–`267`），原 137 → 149。

---

## 7. 为什么它一直没被抓到

`tests/diff/14_num_literals.miko` 里**只有一个十六进制字面量，`0xFF`** —— 不含 `E`。

**一个样本覆盖不了一个字符类。** 这与本项目已记录的纪律 254 同形
（结构判据的覆盖是语料的形状），而这里的语料**在字符维度上只有 1 个点**。

**⇒ 修完之后该问的问题不是"还有没有别的进制 bug"，而是"还有哪些字面量维度只有 1 个样本"。**
本轮不展开，只登记。

---

## 8. 证据（`out/t115/`，git-ignored）

| 文件 | 内容 |
|---|---|
| `a_0x*.miko` / `a_0x*.ll` | 修复前 12 个形状的 IR |
| `b_0x*.ll` / `c_0x*.ll` | 修复后 |
| `neg2_0x*.ll` | 负对照（全部十六进制送浮点路径）|
| `hf3.ps1` 输出 | clang 对 `0x4.0E2D` / `0x.0E` / `0x4000...` 的判决 |
| `f64param.ll` | `f64` 参数形状：`sitofp i64 20013 to double` |
