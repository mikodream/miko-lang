# `string.reverse` 破坏多字节 UTF-8：判定与修法方案

状态：**方案已裁定（Lead，2026-11-30），待实现**。本文件不含实现代码，未修改 `stdlib/**`、`tests/**`、`src/**`。
**实现时机**：等联合验收之后再做 —— 现在 runtime 与工具链正在取门禁读数，`stdlib/core/string.miko` 一改，他们的读数就换树了。

**已生效的四条裁定**（本文件按其执行）：

1. `reverse` 是**缺陷**，进 `tools/known-defects.psd1`，**不进** `docs/STDLIB_API.md` 的能力矩阵。
2. 采用方案 **(d)**，命名照用：`reverse` 改码点感知；新增 `reverse_bytes`、`is_valid_utf8`、`utf8_char_count`。不做 grapheme cluster。
3. (b)「拒绝」被否决的理由被提升为通用判据：**拒绝必须是可处理的**，否则它只是另一种失控 —— 本语言没有 `Result`，用户无法在程序内接住。
4. `O(n²)` 取舍接受，但**必须在文档中写明取舍原因**（§4），否则后人会把它"优化"回 bytes。

一句话结论：`reverse` 把一个**合法字符串**变成**非法 UTF-8 字节序列**，而 runtime 自己声明"字符串是 UTF-8 字节序列"
（`runtime/miko_runtime.c:2256`）。因此它是**缺陷**，不是能力边界；修法应落在 `stdlib/core/string.miko` 内部，
**不需要动任何引擎** —— 三个引擎当前产出逐字节相同的坏数据，语义一致，缺陷也一致。

---

## 1. 现状实测

### 1.1 测量环境

| 项 | 值 |
|---|---|
| C++ 编译器 | `build-vs-llvm/Release/miko.exe`，36383744 字节，2026-11-30 03:16 |
| 自举编译器 | `dist/miko.exe`，990720 字节，2026-11-30 01:14 |
| 观测方式 | `--run` 直跑；原生列用 `--compile --emit-ir` / `--emit-ir` → `clang -c` → `gcc … runtime/miko_runtime.c -lm` → 运行 |
| 证据目录 | `out/t11-utf8/`（git-ignored） |
| 未做 | 未重建任何二进制、未跑全量门禁、未改任何被跟踪文件 |

"中文"的 UTF-8 是 `E4 B8 AD E6 96 87`（6 字节，2 个码点）。

### 1.2 内核语义：`len` 与 `char_at` 数的是字节

```
$ build-vs-llvm/Release/miko.exe --run out/t11-utf8/p1_len.miko
6        # len("中文")
3        # len("中")
4        # len("a中")
6        # 跨函数传递后 len 仍然是 6
```

代码依据，三处一致：

* `src/runtime/Interpreter.cpp:97-99`：`len` 对字符串返回 `arguments.front().asString().size()`，即 `std::string::size()`。
* `src/runtime/Interpreter.cpp:149-162`：`char_at` 返回 `(unsigned char)text[index]`，注释写明"A byte in 0..255, matching the compiled runtime"。
* `runtime/miko_runtime.c:2258-2266`：`miko_char_at` 同样返回 `(int)(unsigned char)text[index]`。
* 自举后端 `compiler/codegen_ll.miko:2168`、`:2200` 分别调 `miko_str_len`、`miko_char_at`，与 C++ 后端同一组 runtime 函数。

**结论：`len`/`char_at`/`substring` 的字节语义是三个引擎共同实现、并由 runtime 注释显式声明的模型，不是某个后端的疏漏。**

### 1.3 逐函数行为（实测字节，不是推断）

原始字节由程序自己 `write_file` 落盘，再用 `Format-Hex` 读，避免终端代码页干扰：

| 调用 | 期望直觉 | 实际输出（hex） | 输出是合法 UTF-8？ |
|---|---|---|---|
| `reverse("中文")` | `文中` = `E6 96 87 E4 B8 AD` | **`87 96 E6 AD B8 E4`** | **否** |
| `reverse("abc")` | `cba` | `63 62 61` ✓ | 是 |
| `reverse("")` | `""` | 空 ✓ | 是 |
| `reverse("中")` | `中` | **`AD B8 E4`** | **否** |
| `substring("中文", 0, 1)` | ？ | `E4` | 否（**调用者按字节切片，属预期**） |
| `substring("中文", 0, 3)` | ？ | `E4 B8 AD` | 是 |
| `to_string_char(char_at("中文", 0))` | ？ | `E4` | 否（**字节构造器，属预期**） |
| `pad_start("中", 3, "*")` | 补到宽 3 | `E4 B8 AD`（**没补**，因 `len`=3 已 ≥3） | 是 |
| `pad_start("中", 6, "*")` | 补到宽 6 | `2A 2A 2A E4 B8 AD`（3 个 `*`） | 是（但显示宽度只有 5 列） |
| `upper("中文abc")` | `中文ABC` | `E4 B8 AD E6 96 87 41 42 43` ✓ | 是 |
| `lower("中文ABC")` | `中文abc` | `E4 B8 AD E6 96 87 61 62 63` ✓ | 是 |
| `replace("中文中文","中文","文")` | `文文` | `E6 96 87 E6 96 87` ✓ | 是 |
| `trim("  中  ")` | `中` | `E4 B8 AD` ✓ | 是 |
| `repeat("中", 2)` | `中中` | `E4 B8 AD E4 B8 AD` ✓ | 是 |
| `split("中,文", ",")` | 2 段，第一段 3 字节 | `count=2`, `part0=E4 B8 AD` ✓ | 是 |
| `join([中,文], "·")` | `中·文` | `E4 B8 AD C2 B7 E6 96 87` ✓ | 是 |
| `index_of("中文","文")` | ？ | `3`（字节偏移） | — |

### 1.4 三引擎产出同一串坏字节

同一个程序 `reverse("中文")` 落盘，三条真实运行路径（不是"生成 IR 就算过"）：

| 引擎 | stdout | 落盘字节 |
|---|---|---|
| interp `--run` | `6` / `ok` | `87 96 E6 AD B8 E4` |
| cpp-llvm（`clang -c` + `gcc` 链接后运行） | `6` / `ok` | `87 96 E6 AD B8 E4` |
| self-llvm（`dist/miko.exe --emit-ir` + `clang -c` + `gcc`） | `6` / `ok` | `87 96 E6 AD B8 E4` |

**这个结果决定了修法的归属**：三引擎同一份 `stdlib/core/string.miko` 代码、同一组 runtime 原语，
产出逐字节相同 → 修复只需改 stdlib，**不涉及 `src/**` 或 `compiler/**`，也不需要新任务分派给引擎席位**。

### 1.5 现有用例覆盖不到

`tests/diff/48_std_string_case.miko` 断言 `reverse("miko")`=`okim`、`reverse("ab")`=`ba`、`len(reverse(""))`=0 ——
**全部 ASCII**。`tests/diff` 与 `tests/stdlib` 下没有任何多字节 `reverse` 用例。

---

## 2. 判定：哪部分是设计选择，哪部分是缺陷

### 2.1 依据不是口味，是 runtime 自己的措辞

`runtime/miko_runtime.c:2251-2257`：

```
// A byte value in 0..255, not a C `char`.
//
// Plain `char` is signed on MSVC and on most other targets, so a UTF-8
// continuation byte (0x80..0xFF) would come back negative. Anything that does
// arithmetic on the result - building hex escapes, digit tables - then indexes
// out of bounds. Strings in this language are UTF-8 byte sequences, so a byte
// is what char_at means.
```

"Strings in this language are UTF-8 byte sequences" —— 这句话是**前提**，不是建议。于是三类行为可以干净地分开：

| 类别 | 函数 | 为什么 |
|---|---|---|
| **A. 与声明一致**（字节是单位，输出仍合法） | `starts_with` `ends_with` `contains` `index_of` `replace` `repeat` `trim` `trim_start` `trim_end` `upper` `lower` `join` `string_concat` `string_eq` `string_len` | 只在字节层面比较/搜索/替换，**不切割、不置换**。多字节序列要么整体匹配要么整体不匹配。`upper`/`lower` 只改 `0x41-0x5A`/`0x61-0x7A`，与 continuation byte（`0x80-0xBF`）和首字节（≥`0xC0`）不重叠，故对 UTF-8 透明。 |
| **B. 位置量是字节**（输出合法，但下标/宽度与"字数"不同） | `len` `char_at` `substring` `pad_start` `pad_end` `split` | 语义自洽且已被 runtime 声明；`pad_start("中",6,"*")` 补 3 个而非 5 个，是"按字节算宽度"的**必然结果**，不是 bug。用户需要知道单位是字节。 |
| **C. 破坏声明**（输入合法 → 输出非法） | **`reverse`** | 它按字节**置换**一个多字节序列，其契约是"返回反转后的字符串"，而返回物按 runtime 的定义**已经不是字符串**。 |

### 2.2 为什么 B 不是缺陷而 C 是

- B 类函数的契约里**显式含有位置参数**（`char_at(text, i)`、`substring(text, start, length)`、`pad_start(text, width, pad)`）。
  位置就必须有单位，单位是字节，且 runtime 已声明、三引擎一致。用户看到 `len`=6 时得到的是正确信息，只是量的名字（"length"）容易误读为"字数"。
  **修法是文档，不是代码。**
- `reverse` 的契约里**没有任何位置参数**。它不接受单位，也就不给用户选择单位的机会；它自己选了一个单位（字节）并把它藏起来，
  而那个选择在多字节输入上产出非法数据。**这不是"用户用错了单位"，是函数对一个不含单位的请求给出了越界的后备语义。**

一句话：**B 类把单位暴露给调用者并保持一致；C 类把单位藏起来并选错。**

> ### 更正（2026-12-12）：`pad_start` / `pad_end` **不属于 B 类**，上文那句归类是错的
>
> 上面 B 类的说明把 `pad_start`/`pad_end` 和 `char_at`/`substring` 并列，并断言
> 「`pad_start("中",6,"*")` 补 3 个而非 5 个，是"按字节算宽度"的**必然结果**，不是 bug」。
> **这个结论不成立。** 详见 `docs/T_PAD_WIDTH_PLAN.md`。
>
> **错在哪。** B 类要成立需要**两个**条件：「① 单位是字节」**且**「② 在那个单位下，函数给自己算出的
> 宽度与它返回的东西的宽度一致」。上文只检查了 ①，**没有检查 ②**。实测：
>
> | 表达式 | 字节单位下的实测 | 请求宽度 |
> |---|---|---|
> | `pad_start("a", 6, "ab")` | **11** | 6 |
> | `pad_start("a", 6, "abcdefgh")` | **41** | 6 |
> | `pad_start("a", 7, "abc")` | **19** | 7 |
>
> 也就是说，**在字节单位下它也不满足自己的 `width` 参数**，所以 ② 不成立，它掉出 B 类。
> `len` / `char_at` / `substring` **仍在 B 类**（它们不承诺返回"宽度"，只承诺位置量是字节），
> **本次更正不改它们**。
>
> **为什么当时看不出来（三条，都是可检验的，不是"疏忽"）：**
>
> 1. **所有验证都用了单字符 pad。** 上文举的例子是 `pad_start("中",6,"*")`，`len("*")=1`，
>    `repeat` 的乘积因子是 1，`width - text_len` **恰好等于**"还需要多少单位"。
>    **单字符 pad 是这个缺陷的隐形衣** —— 探针表里没有一个多字符 pad。
> 2. **B 类的反例当时只有 `reverse` 一个。** 论证是"`reverse` 没有位置参数 ⇒ 它自己选单位；
>    B 类有位置参数 ⇒ 单位已被声明"。这个对照在**两个样本**上都成立，于是"有位置参数 ⇒ 安全"
>    被当成了通则。**两个样本不足以支撑一条通则。**
> 3. **`len` 的字节语义太强，把问题盖住了。** 既然 `len`/`char_at`/`substring` 都是字节，
>    "`pad` 也是字节"看起来是**一致性**而非**假设**。**一致的东西不会被追问** ——
>    这正是本审计 §1 那句"一致不是正确性"的又一次应验，只不过这次一致的是**函数的单位**，
>    不是引擎的答案。
>
> **本方案的结论不变**：`reverse` 改码点、`reverse_bytes` 承接字节语义，仍然正确。
> **错的只是 `pad_*` 的归类。** 已按 `T_PAD_WIDTH_PLAN.md` 的裁定把 `pad_*` 的 `width`
> 改为码点，并由 `tests/diff/97`/`98`/`99` 三引擎值断言守护。
>
> **留给下一个人的判据**：凡是写"**单位是 X**"的地方，必须再问一句
> 「**在 X 单位下，这个函数的输出符合它自己的参数吗**」。上文只问了前半句。

### 2.3 这个区分如何决定修法

| 若 `reverse` 是能力边界（像 self 后端没有 vec） | 若 `reverse` 是缺陷（本方案的判定） |
|---|---|
| 应写进 `docs/STDLIB_API.md` 的矩阵，标注"字节语义"，加 `UNEXPECTED-PASS` 保护 | 应修代码 + 加能红的用例；**不进**能力矩阵，因为它不是"某引擎没有这项能力" |
| 用户被告知"别对中文用 reverse" | 用户默认安全，需要字节反转的人走显式名字 |
| 矩阵里加一行 | `tests/diff` 加用例 |

而且它**无法**被写成能力边界：三个引擎**都**能"跑通"，只是结果非法。能力矩阵表达不了"能跑但给出非法数据"这种状态。
这与 `docs/T16_PLAN.md` 处理 `vec<struct>` 的理由同构 —— 静默返回错误数据必须修，不能登记成边界。

### 2.4 严重度：静默、且不崩

- 不报错、不崩溃、退出码 0，`len` 仍然返回 6。
- 写进文件就是**一个非法 UTF-8 文件**；打到终端是乱码；喂给 JSON/HTML/SQL 是坏输入。
- 迭代风险：`reverse(reverse(x)) == x` **今天成立**（字节反转两次还原）。所以**往返测试抓不到这个缺陷**，
  必须比较内容。这条直接决定验收判据怎么写（见 §5）。

---

## 3. 候选修法

四个候选。"跨引擎一致性"一栏的判定标准是：三引擎**真实运行**（不是仅生成 IR）产出同一结果。

### (a) `reverse` 改为码点感知

**算法**（vec-free，关键约束）：从尾部往回走，跳过 `0x80..0xBF` 的 continuation byte 定位码点首字节，按码点整体追加。

```
i = len(text)
while i > 0:
    j = i - 1
    while j > 0 and is_continuation(byte_at(text, j)):  # 0x80 <= b < 0xC0
        j = j - 1
    out = out + substring(text, j, i - j)
    i = j
```

| 维度 | 评估 |
|---|---|
| 语义变化 | 合法输入 → 合法输出，码点顺序反转。ASCII 输入行为**完全不变**（`"abc"`→`"cba"`）。 |
| 现有用例影响 | `48_std_string_case` 的 `okim`/`ba`/`len("")==0` 全部不变。**零破坏**。 |
| 跨引擎一致性 | **已实测**：原型在 interp、cpp-native、self-native 三路产出逐字节相同（见下）。 |
| vec 依赖 | **无**。这是它能在 self-llvm 上跑的原因（self 没有 vec runtime）。 |
| 常数代价 | 同阶（两者都被 `out = out + …` 的 O(n²) 主导），常数约 2–4.6×（见 §3.5）。 |
| 副作用 | `reverse` 不再用 `to_string_char`，会削弱 `48_std_string_case` 注释所称"托管字符串契约回归"的覆盖面 —— 但 `upper`/`lower` 仍在用，覆盖不丢。 |

**原型实测**（`out/t11-utf8/p3_proto.miko`，仅作可行性证据，不入库）：

```
cn       E6 96 87 E4 B8 AD          # reverse("中文") = 文中 ✓
mixed    63 E6 96 87 62 E4 B8 AD 61 # "a中b文c" → "c文b中a" ✓
emoji    F0 9F 99 83 F0 9F 99 82    # 🙂🙃 → 🙃🙂（4 字节码点）✓
ascii    63 62 61                   # "abc" → "cba" ✓
empty                               # "" → "" ✓
one_cn   E4 B8 AD                   # "中" → "中" ✓
```

**self 引擎实测**（`out/t11-utf8/x_cp.miko` → `dist/miko.exe --emit-ir` → `clang -c` → `gcc` → 运行）：

```
self stdout=[9|ok]
self bytes=63 62 61 E6 96 87 E4 B8 AD      # reverse_chars("中文abc") = "abc文中" ✓
```

### (b) 保持字节语义，但逆序后不是合法 UTF-8 时拒绝

| 维度 | 评估 |
|---|---|
| 语义变化 | `reverse("中文")` → runtime error + 非零退出。ASCII 不变。 |
| 语气一致性 | 与仓库既有立场一致：`to_string_char` 越界就报错而非静默截断（`docs/STDLIB_API.md:39`）。 |
| 现有用例影响 | 无破坏。 |
| 跨引擎一致性 | 校验写在 stdlib 内 → 三引擎同一份逻辑，天然一致；但"拒绝"的**呈现**不同（interp 抛异常 / 原生 `stderr`+`exit(1)`），difftest 只比 stdout 可比。 |
| **代价** | 用户最坏体验：只想反转字符串的程序**直接终止**。且语言没有 `Result`（`docs/ERROR_MODEL.md` 仍是契约），用户**无法在程序内处理**这个失败。 |
| 额外成本 | 仍需写一个 UTF-8 校验器（vec-free）。 |

**判定：不推荐作为唯一修法。** 它把"永远拿不到正确结果"变成"要么正确要么死"。作为 (a) 的**输入校验**补充可以考虑，见 §4。

### (c) 分离 API：`reverse_bytes` 保持现状 + `reverse_chars` 码点感知

| 维度 | 评估 |
|---|---|
| 语义变化 | 取决于 `reverse` 本身怎么办。**若 `reverse` 仍是字节版**：缺陷原样保留，只是多了一个正确入口 —— 用户第一次调用仍然拿到坏数据。**若 `reverse` 指向码点版**：等价于 (a) 再加一个逃生口。 |
| 现有用例影响 | 无破坏。 |
| 跨引擎一致性 | 两版都 vec-free 时三引擎一致。 |
| 优点 | 名字诚实，能力不丢（哈希/编码类需求可能要字节反转）。 |

**判定：作为 (a) 的形态采纳**（即 §4 的 c′），但**不接受"`reverse` 保持字节语义"**这一支 —— 那样缺陷没修，只是被绕过。

### (d) 本方案的补充：c′ + 校验 API + 单位命名

在 (a) 的基础上补三件，理由是"让单位和合法性变成用户可查询的事实，而不是要背下来的注意事项"：

1. `reverse(text)` → 码点感知（默认安全）。
2. `reverse_bytes(text)` → 保留现有实现，显式命名（成本约 3 行，复用旧体）。
3. `is_valid_utf8(text): bool` 与 `utf8_char_count(text): i64` → 让用户能**测量**而不是猜；
   `is_valid_utf8(reverse(x))` 也正好是验收判据里最直接的一条断言（见 §5）。

### 3.5 代价实测

| n（ASCII 字节） | 现 `reverse`（字节） | 码点感知 | 比值 | 结果相同？ |
|---|---|---|---|---|
| 1 000 | 2 ms | 9 ms | 4.5× | 是 |
| 10 000 | 21 ms | 96 ms | 4.6× | 是 |

两者都是 O(n²)（`out = out + chunk` 每次重建），码点版额外只多一次"每码点回看 ≤3 字节"的线性扫描，
故**同阶、常数略高**。若将来要 O(n)，需要 vec 或预分配 —— vec 在 self-llvm 不可用（`docs/STDLIB_API.md:26-27`），
所以本方案主动选择 O(n²) 以换取三引擎可用。**这是有意的取舍，不是疏忽。**

### 3.6 各方案对比总表

| | 缺陷修掉？ | ASCII 行为变？ | 用户程序会崩？ | 能力保留？ | 三引擎一致？ | 需要动引擎？ |
|---|---|---|---|---|---|---|
| (a) 码点感知 | ✓ | 否 | 否 | 字节反转丢失 | ✓（已实测） | 否 |
| (b) 拒绝 | 部分（不再输出坏数据） | 否 | **是** | 丢失 | ✓ | 否 |
| (c) 仅分离，`reverse` 不变 | ✗ | 否 | 否 | ✓ | ✓ | 否 |
| **(d) c′ = (a) + `reverse_bytes` + 校验** | **✓** | 否 | 否 | **✓** | **✓** | **否** |

---

## 4. 推荐

**采纳 (d)。** 具体：

```text
reverse(text)        -> 码点感知，返回合法 UTF-8（默认安全）
reverse_bytes(text)  -> 现有实现，显式字节语义
is_valid_utf8(text)  -> bool
utf8_char_count(text)-> i64        # 与 len() 的差 = 多字节码点节省的字节数
```

理由，按重要性：

1. **缺陷必须修，且只能修在 stdlib**（§1.4：三引擎同缺陷、同修复点）。
2. **默认安全**是中文项目的正确默认。(b) 让正常需求崩溃，比静默错好但远不如正确。
3. **名字诚实**：`reverse` 不含单位 → 取"字符"这个最自然含义；要字节的人叫 `reverse_bytes`。
   这同时回答了"为什么不把 `substring`/`pad_start` 也改成码点感知"——**它们含位置参数，单位必须显式**
   （今天是字节，已由 runtime 声明）。`reverse` 不含位置参数，才可以把单位定成码点。
4. **能力不丢**：`reverse_bytes` 三行成本，避免"修了缺陷就丢了能力"。
5. **可测量**：`is_valid_utf8` 把不变量变成可断言对象，也是 §5 判据的直接工具。

**明确不做的**：

- 不做 **grapheme cluster**（图形簇）反转。需要 Unicode 表与 vec，标准库现在 223 行、无数据表。
  后果要写进文档：`e` + 组合音标 这类序列按码点反转后，组合符会跑到基字前面，显示会变形。
  **诚实标注为已知限制，而不是假装按"字"反转。**
- 不改 `len`/`char_at`/`substring`/`pad_start` 的字节语义（B 类，§2.2 已论证）。
- 不加 `substring_chars`（可以作为后续任务；本方案只在文档里点明这个不对称，见 §6 风险 R3）。

### 4.1 台账登记形态（裁定一的落地，含一处结构错配）

裁定要求"进 `known-defects.psd1`"。但台账的键是 **(用例名, 单个 Backend, Kind)**，逐条匹配：

```
tools/difftest.ps1:782    if ($entry -and $entry.Backend -eq $backend) {
tools/difftest.ps1:783        if ($entry.Kind -eq $verdicts[$backend].Kind) {
```

`$entry.Backend -eq $backend` 是**单值等值**，没有通配。而 `reverse` 的失败是**三个引擎同时**发生、且原因相同
（同一份 `stdlib/core/string.miko`）。于是有一个**结构错配**：

| 登记方式 | 形式 | 优点 | 缺点 |
|---|---|---|---|
| **A. 三条**（推荐） | `50_reverse_utf8` × {interp, cpp, self}，各自 `Kind='DIFF'`，`Note` 写同一根因 | 与台账机制完全一致；修好后三条同时 STALE-LEDGER，一次清干净 | 三条描述一个根因；读者可能误以为三个后端各有一个 bug |
| B. 一条 | 只登记其中一个 Backend | 简洁 | 另两个引擎的失败会变成 `unknownFailures` → 判红；等于没登记 |

**必须用 A**，并在三个 `Owner`/`Note` 里写明**单一根因在 stdlib，不在任何后端**，避免把台账读成"三个后端有缺陷"：

```
'50_reverse_utf8' = @{
    Backend = 'interp'          # 另两条同 Kind/Note，Backend 分别 cpp / self
    Kind    = 'DIFF'
    Owner   = 'miko-stdlib'
    Task    = 'T20'             # 编号待 Lead 分配
    Note    = 'core.string.reverse reverses BYTES, so reverse("中文") emits an invalid UTF-8 sequence. One root cause in stdlib/core/string.miko:180-189, identical on all three engines; the three entries record that it fails everywhere, not that each backend is wrong. Fixed by the codepoint-aware rewrite (docs/REVERSE_UTF8_PLAN.md).'
}
```

**为什么值得写清这一层**：台账现有两条（`module_private_error`、`module_alias_error`）都是"某一个后端拒绝得不对"，
Backend 单值天然合适。`reverse` 是第一条"**跨全部后端的单根因**"缺陷，如果按 A 登记却不写 Note，
它会被后来者读成三个后端缺陷 —— 而那样修的时候就会去改三个引擎，把一次 stdlib 改动变成三次引擎改动。

**顺序约束**：必须先落地用例（`50_reverse_utf8` 在三个引擎上都判 DIFF），再登记台账；
否则台账条目没有对应的失败可匹配，会立刻触发 `STALE-LEDGER`（`tools/difftest.ps1:794-799`）。

---

## 5. 验收判据（必须能红）

放置位置：**`tests/diff/`**。依据 `docs/STDLIB_API.md:123` ——"凡主张'某原生引擎输出正确'的用例，必须住在 `tests/diff`"。
`tests/stdlib` 的原生列只验"编译出 IR 且退出 0"，不能承载值断言。

`[backends=interp,cpp-llvm,self-llvm]` 三引擎全断言（修复是 vec-free，已实测三路可跑）。

### 5.1 红用例（今天必须红，修后绿）

| # | 用例 | 期望 | 今天实际 | 红的方式 |
|---|---|---|---|---|
| R1 | `reverse("中文")` | `文中`（`E6 96 87 E4 B8 AD`） | `87 96 E6 AD B8 E4` | **断言失败**（内容不等）—— 最有价值的一类 |
| R2 | `reverse("a中b文c")` | `c文b中a` | 字节倒序 | **断言失败** |
| R3 | `reverse("🙂🙃")` | `🙃🙂` | 4 字节码点被拆散 | **断言失败**；覆盖 4 字节码点 |
| R4 | `is_valid_utf8(reverse("中文"))` | `true` | 函数不存在 → **编译失败** | 编译失败也是红，但**不带诊断价值**（它只说"没这个函数"）；随 API 落地后才变成真断言 |
| R5 | `utf8_char_count("中文")` | `2`（对照 `len("中文")==6`） | 函数不存在 → **编译失败** | 同上 |

**必须分清这两种红**：R1–R3 是"函数在、结果错"，这才是本缺陷的证据；
R4–R5 在 API 落地前只是"函数不在"，如果把它们当成主要判据，就等于用"缺少工具"冒充"缺陷已证明"。
因此 **R1–R3 是必备项，R4–R5 是 API 落地后的加固项**，两者不可互换。
（这也是 `docs/STDLIB_API.md:86` 那条规矩的同构应用：不能独立变红的用例是注释，不是测试。）

### 5.2 不能作为判据的写法（记录下来，避免后人写出假绿用例）

| 写法 | 今天的结果 | 结论 |
|---|---|---|
| `len(reverse("中文")) == 6` | **通过** | 坏数据和好数据长度相同，**无鉴别力** |
| `reverse(reverse(x)) == x` | **通过** | 字节反转两次还原，**无鉴别力**（§2.4） |
| `reverse("abc") == "cba"` | 通过 | ASCII 不触发缺陷，只能当回归护栏 |

#### 为什么"往返断言"抓不住这个缺陷（Lead 要求原样保留的一段）

> **字节反转是对合，所以往返断言在缺陷存在时也通过。**

这条值得单独写出来，因为它是普遍规律的一个实例，而不只是这个缺陷的脚注：

> **任何不改变结构的缺陷，都会被"再操作一次还原"的断言漏掉。**

`reverse` 的缺陷**不改变结果的结构**（长度一样、字节集合一样、只是顺序错），所以 `f(f(x)) == x` 恒成立 ——
坏数据与好数据在这条断言下无法区分。同族的写法还有：对称操作的交换律断言、幂等操作的重复调用断言、
以及任何"用同一个可能出错的实现来构造期望值"的断言。

**推论**：判据必须**从外部给期望值**（一个字面量，例如 `"文中"`），而不是**用被测实现去推算期望值**。
R1–R3 全部是字面量比对，这是它们有效的原因。

### 5.3 护栏用例（修后仍须绿，防回归）

- `reverse("")` = `""`；`reverse("abc")` = `"cba"`；`reverse("中")` = `"中"`。
- `reverse_bytes("中文")` = `87 96 E6 AD B8 E4`（显式字节语义，**保持**现状，用来证明能力没丢）。
- `reverse_bytes("abc")` = `"cba"`。
- 既有 `tests/diff/48_std_string_case.miko` 全绿不变（`okim`/`ba`/`len("")==0`）。

### 5.4 判据的可执行定义

"能红"指：在当前 `stdlib/core/string.miko`（`reverse` 在 `:180-189`）上运行该用例，三引擎**都**判失败，
且失败原因是**内容不等**（不是编译失败、不是环境未就绪 `ENV_UNREADY(78)`）。
修好后三引擎同时转绿；若只有部分引擎转绿，说明引入了引擎分歧，判失败。

### 5.5 夹具必须自检字节（裁定四，Lead 加码要求）

**要求**：夹具文件不能只"含"多字节字面量，它必须**断言自己的字节**。

**为什么这条不是洁癖**：本缺陷的形态就是"字节被悄悄换掉而长度不变"。如果夹具被某个编辑器改成 CRLF 或加上 BOM，
`"中文"` 就不再是 `E4 B8 AD E6 96 87`，于是：

- `reverse` 的字节反转对**改变后的输入**可能恰好"正常"，或用例的期望串与输入一起漂移；
- 用例仍然是绿的，但**它已经不再测这个缺陷** —— 缺陷静默消失而用例变绿，**正是这个缺陷本身的行为**。

**落地形态**（两种都行，任选其一并写明理由）：

| 方式 | 做法 | 评价 |
|---|---|---|
| **A. 用例内自检**（推荐） | 用例开头先断言源码里的字面量字节：`len("中文") == 6` 且 `char_at("中文",0) == 0xE4` 之类，不成立就先 FAIL | 自包含；但 `\xHH` 只能到 `0xFF`，够用（逐字节比） |
| B. harness 侧自检 | 由 difftest 读夹具原始字节，断言 `E4 B8 AD E6 96 87` 出现，且无 BOM、无 CR | 更彻底；但改 `tools/difftest.ps1`，不在本席位写权限内，需 Lead 授权或派工具链席位 |

**本方案建议 A 先行**（stdlib 与 tests 侧可自理），B 作为加固项报给工具链。
A 的具体形式：在期望输出里加一个"字节指纹"字段，例如先打印

```text
bytes=E4B8AD E69687
```

再由 `.expected` 逐字匹配。这样**输入被改，指纹先变，用例立刻红**——红的原因直接指向"夹具被动过"，
而不是伪装成"reverse 又坏了"。这与 `docs/STDLIB_API.md:8` 用 `UNEXPECTED-PASS` 表达"声明过期"是同一思路：
**让过期的声明被判红，而不是让它静默失效。**

**BOM 的具体危害**：UTF-8 BOM（`EF BB BF`）会落在文件首个 token 之前。词法器若不跳过它，
第一个字面量就可能带上前导字节；位置偏移也会整体错 3 列，诊断里的 `:line:col` 会指错。
**要求**：夹具一律 LF + 无 BOM；且 A 的指纹断言足以在 BOM 出现时立刻失败。

---

## 6. 风险与未决

| # | 风险 | 影响 | 应对 |
|---|---|---|---|
| R1 | **破坏性语义变更**：任何依赖字节反转的现有程序（例如自定义编码/哈希拼装）行为会变 | 中 | 提供 `reverse_bytes`；文档与 `CHANGELOG` 标注为**行为修正**，因为旧行为在非 ASCII 上产出非法数据 |
| R2 | **常数变慢 4.6×**（10k 字节 21ms → 96ms） | 低 | 同阶；O(n²) 已由 concat 决定；换 O(n) 需 vec，与 self-llvm 冲突 |
| R3 | **单位不对称**：`reverse` 按码点，`substring`/`char_at` 仍按字节 | 中（认知负担） | 文档在 §15/API 表里并列写明单位；`substring_chars` 作为后续任务登记，不在本方案范围 |
| R4 | **非法输入**：若用户传入本就是非法 UTF-8 的字符串（例如 `to_string_char(184)` 的单字节） | 低 | 算法仍终止（`j` 在 0 处停下，最坏退化为字节反转），输出保持非法；`is_valid_utf8` 是用户自查工具。**不**在 `reverse` 里加校验抛错，避免 (b) 的"崩溃"路径 |
| R5 | **测试文件编码**：用例要含字面 UTF-8；BOM / CRLF 变化会换掉输入字节，让用例**变绿而失去意义** | **高**（本缺陷的形态就是"字节被换掉而长度不变"） | 见 §5.5：夹具必须**断言自己的字节指纹**（`bytes=E4B8AD E69687`），输入被动过就先红；一律 LF + 无 BOM |
| R6 | **终端代码页**：Windows 控制台按 cp936 显示时，即便字节正确也看着像乱码 | 低（对人）/ 无（对门禁） | difftest 比较的是捕获到的 stdout 字节；人工验证一律走 `write_file` + hex（本方案 §1.3 即如此） |
| R7 | 组合符/图形簇仍会视觉错乱（§4"明确不做"） | 低 | 文档标注为已知限制，不声称"按字反转" |

### 未决（需 Lead 决定，不阻塞方案成立）

1. **API 命名**：`reverse_bytes` vs `reverse_ascii`；`utf8_char_count` vs `char_count`。本方案倾向前者（显式编码）。
2. **是否同批加 `substring_chars`**：加了更对称，但会让"单位"这件事在 API 表面扩散，建议单独任务。
3. **是否把 `reverse` 变更写进 `docs/MATURITY.md`** 的已知缺陷段：它是已发布的公开函数，建议在 MATURITY 记一条"行为修正"。

---

## 7. 证据清单（可复现）

| 文件 | 内容 |
|---|---|
| `out/t11-utf8/p1_len.miko` | `len("中文")`=6、`len("中")`=3、`len("a中")`=4 |
| `out/t11-utf8/p2_bytes.miko` | 12 个函数的多字节字节级 dump（§1.3 全表） |
| `out/t11-utf8/x_rev.miko` / `x_rev_cpp.*` / `x_rev_self.*` | `reverse("中文")` 三引擎产出 `87 96 E6 AD B8 E4` |
| `out/t11-utf8/p3_proto.miko` | 码点感知原型：中文/混合/emoji/ASCII/空串全对 |
| `out/t11-utf8/p4_perf.miko`、`p6_scale.miko` | 1k / 10k 字节耗时对比 |
| `out/t11-utf8/x_cp.miko` + `x_cp_self.*` | 码点版在 self-llvm 上真实运行，输出 `abc文中` |
| `out/t11-utf8/p5_more.miko` | split/join/starts_with/ends_with/pad/repeat 多字节行为 |

全部位于 git-ignored 的 `out/`，作为证据而非交付物；`OUTPREFIX.out` 这个因观测脚本产生的误写文件已删除，`git status` 中无本次遗留。
