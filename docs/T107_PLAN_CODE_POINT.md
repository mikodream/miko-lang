# T107 方案：`to_string_code_point` —— 以及为什么它的必要性要重写

**状态**：方案，未实现。**本文件不含任何代码改动。**
**基线**：HEAD `85a263b`（T88 阶段 3 已发布），本 worktree 实测。
**探针**：`out/t88probe/`（git-ignored，可重跑）。

---

## 0. 结论摘要：三条前提里有一条是错的

Lead 给的 framing 是：

> stdlib 实测 677 个连续区间，**而这个障碍不是大小，是表达性**：Miko 没有模块级数组字面量、`vec` 在 self 上不可用，所以 677 个区间意味着 677 行手写 `if`。`to_string_code_point` 改变这一点，因为**生成的表需要编译器发出自己的源文本**。
>
> 所以 T107 不只是"stdlib 需要的一个内置"，它是**让数据表在这个语言里可表达**的那件事。

**这个结论不成立。我实测了三条**：

| 前提 | 实测 | 结论 |
|---|---|---|
| Miko 表达不了表 | `let t = "…10000 个字符…"` 可以，`len(t)` = **10000**；`\xNN` 转义可放任意字节；`char_at` 按下标取值 | **表可以用字符串字面量表达** |
| 677 个区间必须 677 行 `if` | 一个函数里放 **700 行 `if` 比较**，编译并正确返回 → 36282 字节的源文件 | **手写 677 行是可编译的** |
| 写编码器需要位运算符 | **`/` 和 `%` 完全够**：`192 + cp / 64`、`128 + cp % 64` | **不需要新增任何东西** |

**第三条是决定性的。我用纯 Miko 写了一个 UTF-8 编码器，四行 `to_string_char` 拼接，没有用任何新内置，`utf8_char_count` 对 U+4E2D / U+1F600 / U+00E9 / U+0041 全部返回 `1`**（实测，`out/t88probe/g2run.ps1`）：

```
fn enc(cp: i64): string {
    if cp < 128 { return to_string_char(cp); }
    if cp < 2048 {
        return to_string_char(192 + cp / 64) + to_string_char(128 + cp % 64);
    }
    if cp < 65536 {
        return to_string_char(224 + cp / 4096) + to_string_char(128 + (cp / 64) % 64) + to_string_char(128 + cp % 64);
    }
    return to_string_char(240 + cp / 262144) + to_string_char(128 + (cp / 4096) % 64)
         + to_string_char(128 + (cp / 64) % 64) + to_string_char(128 + cp % 64);
}
```

**所以"表不可表达"不是理由，"编码器写不出"也不是理由。**

**但这不意味着 T107 不该做。** 它意味着**理由要换一个**，而换上的那个更弱也更诚实。见 §2。**Lead 说"如果你的方案能说出这一点，我就用那个 framing 进队列"——我说不出来，因为它是错的。这是更正，不是确认。**

---

## 1. 三条前提的实测细节

### 1.1 `to_string_char` 是**字节转换**，不是 UTF-8 编码器

```
to_string_char(233)              len = 1
  char_at(s,0) == char_at("\xE9",0)   → true
  char_at(s,0) == char_at("\xC3",0)   → false
  utf8_char_count(to_string_char(233)) → -1
```

`to_string_char` 发出的是**单个原始字节 `0xE9`**。U+00E9 的正确 UTF-8 是 `C3 A9` 两字节。所以这个字符串长度是 1 但**不是合法 UTF-8**，`utf8_char_count` 返回 `-1`。

`runtime/miko_runtime.c` 的 `miko_to_string_char` 注释写清了这是设计：`char` 是"carried in an i32"的一个字节，域是 0..255，越界拒绝而非截断。

**所以 `to_string_char(20013)` 报 `to_string_char code out of range` 是对的**——20013 不是一个字节。`tests/diff/36` 与 `37` 钉着这个行为，**它们是正确行为，不是缺陷**。

### 1.2 表可以用字符串字面量表达

```
fn main() { let t = "<10000 个 x>"; print(to_string_i64(len(t))); }
→ 10000   exit 0

fn main() { let t = "\xE4\xB8\xAD"; print(to_string_i64(len(t))); }   // U+4E2D
→ 3

（源文件里写真的 UTF-8 中）
fn main() { let t = "中"; print(to_string_i64(len(t))); }
→ 3
```

**字符串字面量是任意长的字节数组，`char_at(t, i)` 按下标取字节。** 一张 677 项的 `(start, end)` 表可以编成一张字节串（每项 4-6 字节），用两个 `char_at` + 算术解码——**不需要数组，不需要 `vec`，不需要新内置**。

### 1.3 700 行 `if` 可编译

36282 字节、700 行 `if cp >= N && cp <= M { return true; }` 的函数编译通过并正确返回。**所以"677 行手写 `if`"不是不可写，只是丑。**

---

## 2. 去掉错误理由之后，T107 还剩什么理由

**三条，按强度排序。**

### 理由 A（最强，且可测）：`to_string_char` 的域不是码位域，两者会一直混用

这一条**与表无关**，是 T107 唯一不可替代的部分。

今天想从码位得到字符串，只能自己拼 `to_string_char`。**那样写出来是对的**（§1 实测），但它要求每个调用者都重复同一段四级编码逻辑，而且**每一个都必须自己记住范围检查**：

- `cp > 0x10FFFF` —— 超出 Unicode 最大值
- `0xD800..0xDFFF` —— 代理项，**在范围内但非法**
- `cp < 0` —— 负数

§1 那四行 `enc` **没有做任何这些检查**。它是"能工作"的版本，不是"拒绝错输入"的版本。而按本项目这一整轮的主题（T100 / T110 / `miko_ptr` / 符号名），**一个静默接受非法输入、产出无效 UTF-8 的辅助函数，正是最不该被复制 677 次的东西**。

**这就是 T107 的真实理由**：不是"没有它写不出来"，是**"没有它，每个写的人都会写一份自己的、没有检查的版本"**。把它做成内置，检查只写一次。

### 理由 B（中等）：内建可以被优化，纯 Miko 的拼接不能

四段字符串拼接 = 四次分配 + 三次拷贝。677 项的表构建时如果每项都走一遍，分配次数是可观的。内建可以在一次分配里写完。

**但这一条我没有测**，不知道实际差多少。**在说出来之前不该当成理由**——本轮的教训正是"推断出来的前提必须被实测确认"（T87 的教训原文）。**列为待测，不作为立项依据。**

### 理由 C（弱）：一致性

cpp 与 interp 也得有；纯 Miko 的版本只要放 stdlib 就三引擎一致。**所以这一条不成立。**

**结论**：T107 应该做，理由是 **A**：把"码位 → UTF-8"这件事连同它的**三条拒绝**收敛到一个地方，而不是让 677 个表生成器各自复制一份无检查的实现。

**这比"让表可表达"弱，但它是真的。**

---

## 3. 提议的语言表面

```miko
to_string_code_point(cp: i64): string
```

**新名字，不改宽 `to_string_char`。** 理由（Lead 已给，我同意并补实测）：`char` 在类型系统里是**一个字节**（§1.1 实测 `0xE9`），把它重定义为"码位"会让 `let c: char = 233` 的含义改变；而 `tests/diff/36`、`37` 断言 0..255 的拒绝**是正确行为**，扩宽就得改写它们。**新名字让那两条一条都不用动。**

### 3.1 三条拒绝，**必须是三个条件三条报文**

**这是 Lead 说要最严地看的一条，我同意，并且认为它是整个任务里唯一真正有设计含量的地方。**

```miko
0xD800   → 代理项。在 0..0x10FFFF 之内，因"代理项不能单独编码"而非法
0x110000 → 超出 Unicode 最大值
-1       → 负数，连码位都不是
```

**一个 `cp > 0x10FFFF || cp < 0` 加一个 `cp >= 0xD800 && cp <= 0xDFFF` 是两条。合并成 `cp > max || is_surrogate` 会让一条报文说两件事。**

| 输入 | 报文 |
|---|---|
| `-1` | `to_string_code_point: negative code point -1` |
| `0xD800` | `to_string_code_point: surrogate code point 0xD800 cannot be encoded as UTF-8` |
| `0x110000` | `to_string_code_point: code point 1114112 exceeds the Unicode maximum 0x10FFFF` |

**报文里的数字用十进制还是十六进制，要定死一个。** 我选**十六进制给边界值、十进制给具体输入**会不一致；**统一十进制**：`55296` 而不是 `0xD800`。理由：这个语言的字面量诊断已经在印十进制（`integer literal 2147483649 does not fit in 'i32'`），**同一类报文不该有两种数字写法**。**但"代理项"这个词必须出现**，否则读者只会看到"一个数"，不知道它为什么特殊。

> **待 Lead 裁定**：十进制 vs 十六进制。我倾向前者（与既有诊断一致），但十六进制对 Unicode 边界更可读。

### 3.2 合法输入

| 范围 | 字节数 | 首字节 |
|---|---|---|
| 0x00 .. 0x7F | 1 | `0xxxxxxx` |
| 0x80 .. 0x7FF | 2 | `110xxxxx 10xxxxxx` |
| 0x800 .. 0xFFFF | 3 | `1110xxxx 10xxxxxx 10xxxxxx` |
| 0x10000 .. 0x10FFFF | 4 | `11110xxx …` |

**不含代理项**（§3.1 拒绝）。**NUL（0）合法**——它是合法码位，返回长度为 1 的字符串；`tests/diff/19_embedded_nul` 已经证明 Miko 的字符串能携带裸 NUL。

**不写超长编码（overlong）。** 上面的分段天然不产生超长：每段的起点就是该字节数能表示的最小值。

### 3.3 `cp` 的类型是 `i64`，不是 `char`

`char` 的域是 0..255，装不下码位。`i64` 是唯一能表达"最大 0x10FFFF"的整数类型。

**副作用**：`to_string_code_point(c)` 会需要一次 `char → i64` 的隐式提升。**已实测确认可用**（三种写法都行）：

```
fn takes(cp: i64): i64
let c: char = 'A';  takes(c)          → 65
let c: char = 'A';  to_string_i64(c)  → 65
let c: char = 'A';  let n: i64 = c;   → 65
```

`docs/TYPE_RULES.md` 记录 `char → 数值` 允许，实测吻合。**否则会强制调用者写 `to_string_i64` 再转回来，荒谬。**

> 一处我自己写错的探针，记下来以免别人重犯：第一次测时用了 `to_string_i64(to_string_i64(c))`，外层拿到的是**字符串**，报 `to_string_i64 expects an integer, got 'string'`——**那是探针的错，不是提升的错**。把探针修对之后三种写法都返回 65。**"一个看起来像结论的错误"在探针里也同样发生。**

---

## 4. 实现位置与爆炸半径

| 文件 | 改动 |
|---|---|
| `compiler/main_ll.miko` | `is_builtin_name` 不加（那是 codegen 的），`tc_check_calls` 的参数数量/类型检查 |
| `compiler/codegen_ll.miko` | `is_builtin_name` 加名字；`lower_builtin_call` 加分支；`ir_runtime_decls` 加 `declare` |
| `src/Builtins.h`（`include/miko/`） | 内置表加一行（arity 1、参数 `i64`、返回 `string`） |
| `src/codegen/NativeCompiler.cpp` | 内置调用分派 |
| `src/runtime/Interpreter.cpp` | 解释器实现（**不能只是转发**，见 §4.1） |
| `runtime/miko_runtime.c` | 新增 `miko_to_string_code_point` |
| `tests/diff/2xx` | 判据 |

### 4.1 解释器不能"转发到运行时"

`src/runtime/Interpreter.cpp` 的 `gc_stat` 先例是**拒绝回答**（`docs/STDLIB_API.md` 记录：解释器的字符串是 `std::string` + RAII，没有 GC 概念）。但 `to_string_code_point` 是**纯计算**，没有 GC 语义，解释器**必须实现它**，否则三引擎不一致。

**这与 `gc_stat` 不同，要写清楚**：`gc_stat` 的拒绝是因为"测量的东西在解释器里不存在"；`to_string_code_point` 测的是 UTF-8 编码，**在任何引擎里都存在**。

### 4.2 `--self` 的模块列表

`miko_runtime.c` 的新函数要被 self 编译的产物链接到。**`module_list()`（`main_ll.miko:62`）是 9 个 `.miko` 模块，不含任何 C**，所以这里**零改动**——只要 `declare` 发出、运行时提供定义即可。

---

## 5. 判据（每条配负对照）

### C1 — 三字节码位是真的 UTF-8，不是字节转换

```miko
let s = to_string_code_point(20013);
print(to_string_i64(len(s)));            // 3
print(to_string_i64(utf8_char_count(s))); // 1   ← 判别式
```

**判据**：三引擎 `len` = 3、`utf8_char_count` = 1。

**为什么 `utf8_char_count` 那一行是判别式**：`to_string_char(20013)` 今天直接报错，而任何"把 cp 截断成一个字节"的实现会给 `len` = 1 且 `utf8_char_count` = -1。**§1.1 实测 `to_string_char(233)` 正是 -1**——所以这一条能分辨"真编码器"与"字节转换"。

**负对照**：把实现写成 `to_string_char(cp % 256)`，`len` 变 1、`utf8_char_count` 变 -1，两行同时红。

### C2 — 四字节（星位面）

`to_string_code_point(128512)` → `len` = 4、`utf8_char_count` = 1。

**负对照**：实现只处理到三字节（漏掉 `cp >= 0x10000` 分支），会落到三字节分支给出错误长度。

### C3 — **代理项与超最大值必须是两条不同的报文**

```miko
to_string_code_point(55296)     // 0xD800
to_string_code_point(1114112)   // 0x110000
to_string_code_point(-1)
```

**判据**：三条**都拒绝**，且**三条报文互不相同**，且代理项那条**含"surrogate"或"代理"字样**、超最大值那条**含最大值**。

**负对照（这是 Lead 要的）**：写成 `if cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) { error("out of range") }` ——**一条报文**。此时三条报文相同，**C3 红**，而 C1/C2 **仍然绿**。**这证明 C3 是独立判据，不是 C1/C2 的重复。**

**三引擎报文必须逐字一致**（`TYPE_RULES.md` 的更强要求，本轮 T88 已经做到三次）。

### C4 — `to_string_char` 完全不变

```miko
to_string_char(233)      → 长度 1，首字节 0xE9（§1.1 实测）
to_string_char(20013)    → REJECT "to_string_char code out of range"
```

**判据**：`tests/diff/36`、`37` **不改一个字节**且仍绿；再断言 `to_string_char(233)` 的字节仍是 `0xE9`。

**负对照**：如果实现选择"顺手把 `to_string_char` 扩宽成码位编码器"，`36`/`37` 会红。**这正是新名字存在的理由。**

### C5 — NUL 与边界

```
to_string_code_point(0)         → len 1，字节 0x00
to_string_code_point(127)       → len 1
to_string_code_point(128)       → len 2
to_string_code_point(2047)      → len 2
to_string_code_point(2048)      → len 3
to_string_code_point(65535)     → len 3   ← 0xFFFF 不是代理项，合法
to_string_code_point(65536)     → len 4
to_string_code_point(1114111)   → len 4   ← 0x10FFFF 恰好合法
```

**判据**：九个边界值，每段两侧各一个。**`65535` 特别注意**：它是 `0xFFFF`，**不是代理项**（代理项是 `0xD800..0xDFFF`），必须合法。

**负对照**：把代理项判据写成 `cp >= 0xD800 && cp <= 0xFFFF`，`65535` 会被错误拒绝。**这是一条容易写错一位的边界。**

### C6 — 门禁

- `difftest` ×3：**133 → 至少 139**（新增 6 条用例），三次一致，两条台账仍 `known`；
- `type-matrix` 17/17；
- `bootstrap -Generations 3` 定点成立（哈希会变，判据是性质）；
- `runtime/` **不是零改动**（本任务必须加一个函数）——**这是与 T88 相反的一点，要写明**。

---

## 6. 不做的事

1. **不改 `to_string_char`。** 理由见 §3、C4。

2. **不做 `code_point_at(s, i)`（反向）。** stdlib 需要它吗？**我没测，所以不声称。** 如果 `is_letter` 的调用方要遍历字符串取码位，那是另一个内置，**应该有自己的判据**。**列为 T107b 候选，不在本任务。**

3. **不做码位迭代器 / `for cp in s`。** 同上，没有测量依据。

4. **不实现位运算符。** §1 实测 `/` 与 `%` 够用。位运算符是收集器的前置（T88 §3.4 第四个阻断项），**与 T107 无关**，混进来会让一条红说不清名字。

5. **不生成 677 项的表。** 那是 stdlib 的任务（H4）。**T107 只提供它需要的那一个内置**，表的编码方式（字符串字面量 vs 677 行 `if`）由 stdlib 按 §1.2 的实测自己选。

6. **不为性能做优化。** §2 理由 B 没测，不做。如果内建版本与纯 Miko 版本性能差到有意义，那要有读数才动。

---

## 7. 需要 Lead 裁定的两件事

1. **framing**：§2 的理由 A 比"让表可表达"弱。**T107 该按哪个理由进队列？** 我建议按 A（收敛三条拒绝），因为它是唯一站得住的。

2. **报文里数字的进制**：十进制（与既有 `integer literal ... does not fit` 一致）还是十六进制（对 Unicode 边界更可读）？§3.1 倾向前者。

---

## 8. 复现命令

```powershell
$cpp  = "C:\...\build-vs-llvm\Release\miko.exe"
$self = "C:\...\dist\miko.exe"
Set-Location out\t88probe

# §1.1 to_string_char 是字节转换
& $cpp e1.miko --run          # len=1, first byte 0xE9, not 0xC3

# §1.2 表可用字符串字面量
& $cpp d3.miko --run          # 10KB literal -> len 10000
& $cpp d4.miko --run          # \xNN escapes -> len 3

# §1.3 700 行 if 可编译
& $cpp f1.miko --run          # exit 0, true

# §1 纯 Miko 编码器已经可用（决定性）
pwsh -NoProfile -File tools\run-in-vs-env.ps1 -RepoRoot <abs> -Target <abs>\out\t88probe\g2run.ps1
# → 4 x "1"
```
