# 标准库引擎可用性矩阵

Miko 有三个执行引擎，它们对同一个标准库的支持**不相同**。这份文档是唯一的声明处：某条能力在某个引擎上不可用，是一个**决定**，不是缺陷。

- **缺陷**进 `tools/known-defects.psd1`，有 owner、有清除任务、必须能被删除。
- **能力边界**进本文档与用例元数据，必须**可证伪**：断言它在声明的引擎之外永远不通过。

两者都该判红，但语义不同：缺陷转绿是"修好了"，能力边界转绿是"我们的事实陈述过期了"。`tools/stdlib-diff.ps1` 用 `UNEXPECTED-PASS` 表达后者。

---

## 引擎

| 引擎 | 选择方式 | 说明 |
|---|---|---|
| `interp` | `<miko> <src> --run` | C++ 前端的树遍历解释器 |
| `cpp-llvm` | `<miko> <src> --compile --emit-ir -o <file.ll>` | C++ 前端 + LLVM 后端 |
| `self-llvm` | `dist/miko --emit-ir <src> <prefix>` | 自举编译器（miko 写成）+ LLVM 后端 |

## 能力矩阵

| 能力 | interp | cpp-llvm | self-llvm | 说明 |
|---|---|---|---|---|
| `core.math` 全部函数 | ✓ | ✓ | ✓ | interp 有值断言（`examples-gate` 跑 `std_math`）；**cpp/self 只有"能编译"**，见下节 |
| `core.string` 标量函数（30/32） | ✓ | ✓ | ✓ | 见下节；interp 有值断言，cpp/self 多为"能编译"。**分母 32 是 `string.miko` 的 `pub fn` 实数**（含 `split`/`join` 两个 vec 函数，故标量是 30）；旧文本写 20/22 是过期读数 |
| `core.string.pad_start` / `pad_end` | ✓ | ✓ | ✓ | **`width` 的单位是码点，不是字节**。三引擎**值断言**在 `tests/diff/97`（判别）+ `98`（ASCII 对照）+ `99`（不变量），**逐字节比对**，不是只断言能编译。单位语义见下方「单位表」 |
| `core.string.split` / `join` | ✓ | ✓ | ✗ | 依赖 `vec<T>` |
| `core.collections` 全部函数（18） | ✓ | ✓ | ✗ | **整个模块建立在 `vec` 上**：`StringMap` 是 `vec<string>` 两个字段，`IntMap` 是 `vec<string>` + `vec<i64>`。self 上实测 exit 1（`vec<T> is not supported by the LLVM IR backend`），不是只有 `map_keys` 受影响 |
| `core.collections.map_keys` / `int_map_keys` | ✓ | ✓ | ✗ | 返回 `vec<string>`，与上一行同一边界；另两引擎无此限制 |
| `core.collections.map_lookup` / `int_map_lookup` | ✓ | ✓ | ✗ | 与上一行同一 `vec` 边界。**值断言在 `tests/diff/50–52` 上跑（interp + cpp-llvm）**，不是只断言存在。返回结构体 `Lookup` / `IntLookup` 的字段顺序是 `value` 在前，那是 **T37 的 workaround**（后端按字段宽度求和拷贝，`{bool,i64}` 只拷 12/16 字节），不是布局偏好 |
| `core.io`（3 个函数） | ✓ | ✓ | ✓ | 三引擎无差异；`print_line`/`read_line` 由 `examples/modules_input` 执行，`eprint_line` **无执行支撑** |
| `vec<T>` 类型声明 | ✓ | ✓ | ✗ | **P0-STD-003，设计决定不补（路线 c）** |
| `vec_new/push/pop/get/set/len/clear/reserve` | ✓ | ✓ | ✗ | 同上 |
| 函数级模块拼接（只编可达函数） | — | — | ✓ | 自举专属机制，另两引擎整模块编译 |
| `to_string_char`，入参在 `0..255` | ✓ | ✓ | ✓ | 字节语义既定：`char` 是一个字节 |
| `to_string_char`，入参越界 | 报错 | 报错 | 报错 | **已对齐（T4b，随 T6 落地）** |
| `gc_stat(name)` | ✗（无 GC，可读错误） | ✓ | ✓ | 能力边界，非缺陷：解释器没有回收器，见下 |
| `vec<i64>` 等**无指针元素** | ✓ | ✓ | ✗ | 标量元素，零 GC 开销 |
| `vec<string>` | ✓ | ✓ | ✗ | T16 修好：头部是 GC 对象，元素由 `miko_gc_scan_vec` 标记 |
| `vec<struct>`（含 `string` 字段） | ✓ | **✗** | ✗ | **T16 新增的 cpp 拒绝**；T16b 第一优先项，理由见下 |
| `vec<[string; N]>` | ✓ | **✗** | ✗ | 同上；另含 `Type::arrayOf` 的 kind 陷阱，见 `T16_PLAN.md` §2.2 |
| `vec<vec<T>>`（嵌套） | ✓ | **✗** | ✗ | 内层头部布局问题，随 T16b；**（暂无执行支撑）** |

### 单位表：一个字符串有**两个**长度，函数各自用哪一个必须写清

`core.string` 里有两种长度单位，**它们不是同一个数**，也没有哪个是"正确"的：

| 函数 / 参数 | 单位 | `"中文"` | `"abc"` | 一句话 |
|---|---|---|---|---|
| `len(s)` / `string_len(s)` | **字节** | `6` | `3` | 内存里的字节数；`runtime/miko_runtime.c` 的既定边界 |
| `char_at(s, i)` / `substring(s, i, n)` | **字节** | 下标 0..5 | 下标 0..2 | 位置量按字节；切在字符中间时产出非法 UTF-8，可用 `is_valid_utf8` 查 |
| `utf8_char_count(s)` | **码点** | `2` | `3` | 字符数；非法输入返回 `-1` |
| `reverse(s)` | **码点** | `文中` | `cba` | 反转换的是字符 |
| **`pad_start(s, width, pad)` / `pad_end(s, width, pad)`** | **码点** | `width=6` 时补到 6 个码点（8 字节） | 同左 | **`width` 是码点数，不是字节数** |
| **`trim(s)` / `trim_start(s)` / `trim_end(s)`** | **码点**（分类单位） | 两端剥到第一个非空白 | 同左 | 剪的是**码点**；空格集合是 Unicode `White_Space`。见 §"`is_space_char` 的语义变更" |
| **`is_space_char(cp)`** | **码点**（参数语义，H3 起） | — | — | **参数是码点，不是字节。`char_at` 的返回值不能直接传进来** |
| `code_point(s, at)` / `code_point_advance(s, at)` | **入参字节 / 出参码点 或 字节** | — | — | H5 起。`at` 与 `char_at` 同为**字节**索引；`code_point` 出码点，`code_point_advance` 出下一个**字节**索引。见 §"分类的单位" |
| **`upper(s)` / `lower(s)`** | **码点**（逐码点） | `HÉLLO`（H4 起；旧为 ASCII-only） | `ABC` | Unicode **simple** 1:1 大小写映射；`to_upper(cp)` / `to_lower(cp)` 是逐码点入口。见 §"大小写映射" |
| `split` / `join` / `replace` / `index_of` 等 | 字节（只做整串匹配，不切割字符） | — | — | 多字节序列要么整体匹配要么整体不匹配，对 UTF-8 透明 |

### `split` 不吸收 `\r`，`trim_end` 吸收（H7）

**`split` 是对的。** 它按你给的分隔符切，LF 输入结果正确，给 `"\r\n"` 也正确。**它不处理行尾约定** —— 那是另一件事。逐行读要用 `line_at`（T108，见下节）。

Windows 文本按 `"\n"` 切，每个字段尾部留一个 `\r`（实测，interp/cpp 一致）：

```
len(split("a\r\nb", "\n")[0])  == 2     等价于 "a\r"
split("a\r\nb", "\n")[0] == "a"          false
split("a\r\nb", "\n")[0] == "a\r"        true
char_at(split("a\r\nb","\n")[0], 1) == 13   true   ← \r 是真实字节
```

**吸收它的是 `trim_end`，因为 `\r` 属于 `White_Space`**（H3 的码点集合包含 U+000D）：

```
trim_end(split("a\r\nb", "\n")[0]) == "a"      true
```

所以读 Windows 文本文件的标准写法是：

```miko
let parts: vec<string> = split(text, "\n");
let line: string = trim_end(parts[i]);      // 吸收 \r
```

或者直接按真实分隔符切：`split(text, "\r\n")` —— 两个字段都干净，不需要 trim。

**两个必须知道的后果：**

1. **`trim_end` 剥的是全部尾部 `White_Space`，不只是 `\r`。** 所以字段 `"a "` 会变成 `"a"` —— 那空格是内容，不是行尾。若要保留内容空白，用 `split(text, "\r\n")` 而不是 `trim_end`。`tests/diff/350` 的 A8 行把这条钉住。
2. **逐行读**用 `line_at` / `line_count`（T108，下节），它们**三引擎可用**（不返回 `vec`）。返回 `vec<string>` 的 `lines()` 会继承 tier-B 边界，所以没有做——建在 `split` 上的版本还会数错行尾换行（见下节实测）。若将来 `vec` tier B 关闭，可以纯增量补一个 `lines()`。

**为什么这不是缺陷而是边界**：`split` 的契约是"按给定分隔符切"。要求它同时吸收 `\r` 会让它无法按需保留行尾 —— 那才是丢能力。这一条由 `tests/diff/350_h7_split_cr_absorbed` 守护（`[backends=interp,cpp-llvm]`，vec 返回值）。

### 分类的单位：`code_point` / `code_point_advance`（H5）

**`char_at` 是字节索引，所以"逐字符分类"按构造就是错的。**

```
char_at("中", 0)            == 228      ← 0xE4，首字节
is_alpha_char(228)          == false    ← 而且永远是 false
code_point("中", 0)         == 20013    ← U+4E2D，真正的码点
```

**没有任何字节值能表达 CJK 字母**，所以这不是"集合太窄"——补多少字节范围都修不好。错的是**实参的单位**。修法是给调用方正确的单位，而不是改分类函数的判据。

新增两个函数（**纯增量**，不改任何现有签名）：

| 函数 | 返回 | 说明 |
|---|---|---|
| `code_point(s, at)` | `i64` | `at` 处字符的码点；`at` 越界或为负返回 **`-1`** |
| `code_point_advance(s, at)` | `i64` | 下一个字符的**字节索引**，用于逐字符遍历 |

```miko
let i: i64 = 0;
while i < len(s) {
    let cp = code_point(s, i);        // 这个字符的码点
    i = code_point_advance(s, i);     // 跳到下一个字符
}
```

**`at` 的单位是字节，和 `char_at` 一致** —— 所以它和用户已经会的 API 组合得起来。它**不是**字符下标：UTF-8 字符串没有 O(1) 的字符下标，这个函数也不假装有。

**`-1` 是哨兵值**，与 `utf8_char_count` 对"无定义答案"返回 `-1` 是同一个约定（一个约定，不是一个模块两套）。顺带的好处：忘了做越界检查的调用方会拿到一个任何码点都产生不了的值，而 `0` 会被读成 U+0000 悄悄混过去。

**它不拒绝畸形 UTF-8。** 底层解码器（`code_point_at`）就是 `reverse` 和 `pad_*` 用的那个，故意只做结构检查：overlong、代理区、超 U+10FFFF 都不检测，所以畸形序列会给出某个数字而不是报错。这与 `is_valid_utf8` 声明的边界相同（`tests/diff/55` 钉着）。要区分就先调 `is_valid_utf8`。

**为什么没有暴露 `code_point_at` / `code_point_step` 那一对**：`code_point_at(text, start, step)` 要求调用方先调 `code_point_step` 拿 `step`，于是公开一个**其接口假设调用方已经调用过一个私有函数**的函数。而且 `step` 是"这个字符占几个字节"，只在遍历内部有意义。所以：私有那对留着给 `trim` 用，公开面只给 `code_point` 与 `code_point_advance`。若将来确实需要字节级控制，正确的形状是 `code_point_advance`（返回下一个索引），而不是重新导出 `code_point_step`。

### 逐行读：`line_at` 是**迭代器**，不是 `vec<string>`（T108）

```miko
struct LineView {
    text: string,   // 这一行，已去掉行尾的 \r 与 \n
    next: i64,      // 下一行起始的字节偏移；作为下一次的 `at`
    done: bool,     // 没有更多行时为 true
}
pub fn line_at(text: string, at: i64): LineView
pub fn line_count(text: string): i64
```

```miko
let at: i64 = 0;
let going: bool = true;
while going {
    let v = line_at(text, at);
    if v.done { going = false; } else {
        use(v.text);
        at = v.next;
    }
}
```

**为什么不是 `lines() -> vec<string>`。** 两条理由,第一条是正确性,第二条才是可用性。

**① 建在 `split(text, "\n")` 上的 `lines()` 会数错。**

```
输入               split 建法   line_count   Go bufio.Scanner   Python splitlines
"a\nb\nc"             3            3              3                  3
"a\nb\nc\n"           4            3              3                  3     ← 错
""                    1            0              0                  0     ← 错
```

**行尾换行符"结束"最后一行，不会"开始"一个空行。** 一个以换行结尾的 3 行文件是 3 行，不是 4；空文件是 0 行，不是 1。这不是 Miko 的约定问题——Go 的 `bufio.Scanner`、Python 的 `str.splitlines()`、.NET 的 `StringReader.ReadLine` 三个独立实现全部给出 3/3/0。**这三个外部参照是 `tests/diff/352` 期望值的来源，不是从被测实现上读下来的。**

**② 急式（eager）建法要为"你不会读的行"付费。** 实测 1 MB / 20 万行，只要第一行：

```
迭代器读第一行      1 ms
迭代器读前十行      4 ms
split 出全部行   13097 ms
```

常见用法是读文件头（第一行、前 N 行、扫到某行为止），所以迭代器在主流用例上反而更快。

**`at` 是字节偏移，不是行号——这是刻意的。** 行号必须从头数起，那正是上面 13097 ms 的急式代价。代价是**没有随机访问**：`line_at` 是 O(从字符串开头到 at 的距离)，没有 `lines[i]`。需要随机访问的调用方自己收集一次（九行代码，见 `tests/diff/353`）——**只有调用方知道自己目标引擎有没有 `vec`**，所以这个决定属于调用点，不属于库。

**`line_count` 为什么单独有**：计数是迭代器唯一天然别扭的操作（要遍历一遍），也恰好是 `split` 建法错得最明显的地方。它的规则只有一句：**以换行结尾的文件，行数等于换行符个数；否则多一行。**

**行尾空白会被 `trim_end` 掉**，这顺带覆盖了 H7 的 `\r` 建议（Windows 文件的行直接是干净的）。代价写清楚：内容本身以空格结尾的行会丢掉那些空格。要逐字节保留字段的，用 `split`。

**单独的 `\r` 是内容，不是行终止符（T113）。** `\n` 终止一行；`\r` 只在**紧挨 `\n` 前或字符串末尾**时才被去掉（`trim_end`），出现在中间的 `\r` 留在文本里。所以：

```
line_count("a\rb")        == 1        "a\rb" 是一行，内容含那个 \r
line_at("a\rb", 0).text   == "a\rb"   len 3
line_count("a\r\nb")      == 2        两个终止符照常
line_at("a\r", 0).text    == "a"      末尾的 \r 被去掉
line_count("\r")          == 1        一行，内容为空
```

**这与 Go 的 `bufio.Scanner` 一致；.NET 的 `StringReader.ReadLine` 会把孤立的 `\r` 当终止符**（旧 Mac 约定），那是对"reader 面对三种行尾规格"的另一种取舍。两者都不是 bug，Miko 选两个终止符（`\n` / `\r\n`）这一边，并且由 `tests/diff/360` 钉住。

**三引擎可用**（`vec`-free，这是选这个形状的全部理由）。守护：`tests/diff/352`（三引擎，语义）+ `353`（两引擎，收集的逃生舱）。

**若 T89 关掉 `vec` tier B**，可以在不改 `line_at` 的前提下纯增量加一个 `lines(): vec<string>`。迭代器不必被推翻——这是现在选它的安全性质。

**`is_alpha_char` / `is_digit_char` 的单位没有变，这是决定不是遗漏。** 码点感知后 `is_alpha_char(233)`（é）**仍然是 `false`**，也就是错得一样，却看起来像修过了。用原地改单位换一次 H3 那样的 API 断裂、而不换来任何正确性，是最差的交易。所以 ASCII-only 保持不变，`code_point` 提供工具，真正的字母表由新增的 `is_letter(cp)` 回答（T112），不改任何旧函数。

### 两个 ASCII-only 分类函数到底答什么（T110）

**每个一句话，读到就明白，不会误读：**

> **`is_digit_char(code)`**：当且仅当 `code` 是十个 ASCII 数字 `0`–`9`（48–57）之一时为真，**仅此**。它回答的是"`str_to_i64` 会不会把这个字符当数字"，不是"这个字符在 Unicode 里是不是数字"。
>
> **`is_alpha_char(code)`**：当且仅当 `code` 是 52 个 ASCII 字母 `A`–`Z` / `a`–`z`（65–90、97–122）之一时为真，**仅此**。对 `_`、对任何带重音的字母、对任何非拉丁文字都是 `false`。

**两个函数都收 `code: i64`，但 `is_digit_char` / `is_alpha_char` 收的是字节，`is_space_char` 收的是码点。** 名字没有任何提示。H5 起的正确写法是先 `code_point(s, i)` 再分类。

**`is_alpha_char` 与编译器自己的 `is_alpha` 对 `_` 的答案相反——这是本项目里两处同名不同义。**

```
string.is_alpha_char(95)            == false   // '_' 不是字母
compiler/lexer.miko:58 is_alpha('_') == true   // '_' 是标识符起始字符
```

两个都不是 bug：词法器分的是"标识符字符"（`_` 属于），stdlib 分的是"字母"（不属于）。**但名字没告诉调用方这是两个问题。** 所以：**验证标识符请用编译器那条规则，别用 `is_alpha_char`**（它不含 `_`，也不含非 ASCII 标识符字符）：

```miko
fn is_ident_start(cp: i64): bool {
    return (cp >= 65 && cp <= 90) || (cp >= 97 && cp <= 122) || cp == 95;
}
```

**`is_digit_char` 的窄是正当的，因为它的消费者也窄。** 实测 `str_to_i64` 拒收阿拉伯-印度数字（`١٢٣`）与全角数字（`１２３`），接受前导空格与 `+`/`-`，拒收尾随空格、十六进制、下划线。所以对 `١` 返回 `false` 是**对"能不能解析"这个问题的正确答案**；把它放宽会让 `if is_digit_char(cp) { str_to_i64(...) }` 走进一个必然抛错的分支。**一个因为消费者窄而窄的分类函数不是缺陷。**

**字母侧的答案由新函数 `is_letter(cp)` 给出，它与 `is_alpha_char` 的边界如下（T112）。**

> **`is_letter(cp)`**：当且仅当 `cp` 是 Unicode 字母通用类别 **L**（`Lu`/`Ll`/`Lt`/`Lm`/`Lo`）中的一个**码点**时为真，**含星形平面**。表来自 .NET 10 携带的 **Unicode 16.0** 字符数据库：677 个连续区间、141 028 个码点（BMP 380 段 / 48 973 个，星形平面 297 段 / 92 055 个）。`cp < 0`、`cp > 0x10FFFF` 与代理项 U+D800..U+DFFF 都返回 `false`，不抛错。
>
> **`is_alpha_char(code)`**：见上文，**入参是字节**，答案只有 52 个 ASCII 字母。两个函数同名不同域，谁也不能代替谁。

| 输入 | `is_letter(cp)` | `is_alpha_char(code)` | 说明 |
|---|---|---|---|
| `65` / `97`（`A` / `a`） | `true` | `true` | 两者重叠，唯一一致的区域 |
| `233`（é）、`945`（α）、`20013`（中）、`0x10400`（𐐀） | `true` | `false` | 旧函数不是 Unicode 分类器 |
| `95`（`_`）、`48`（`5`）、`0x301`（组合音标） | `false` | `false` | 两者都不是字母；词法器的 `is_alpha('_')` 是**标识符**规则，答案是 `true`，不要拿来回答字母问题 |
| `0xD800`、`0xFFFF`、`0x110000`、`-1` | `false` | `false` | 新函数先排除非标量；`0xFFFF` 不是代理项，但也不在字母表里 |

**喂给 `is_letter` 的必须是码点，不是字节。** 字符串先 `code_point(s, i)` 解码，再 `is_letter(cp)`；直接传 `char_at(s, i)` 拿到的字节仍然会得到错误的 `false`，这与 `is_alpha_char` 的字节契约不是一回事。

**实现与 T112 规格的一处偏离，实测后作出。** 规格里的形式是一个函数局部 `[i64; 677]` 数组；它能编译，`clang -c` 也接受 IR，但 677 项带来 >5 KB 栈帧，clang 以 msvc target 发出 `__chkstk` 调用，而 difftest 的 mingw gcc 链接器没有该符号：实测 18 个导入 core.string 的 cpp 用例全部链接失败。尺寸探针显示 170 项能链接、340 项不能。所以同样 677 个打包区间拆成 170/170/170/167 四个函数局部数组，各自二分查找（is_letter 本体 9 行）。区间、覆盖范围和查找算法不变；本机 self IR 为 108 112 B（bare core.string probe 3 298 B，33×），远低于 677 项 if 链的 942 808 B。这个偏离不是省略星形平面：297 段星形区间全部留在表里。

`digit_value(cp)` 裁定为不加。 它现在没有消费者（T92 的依赖图会把它记成无调用者），等 Unicode 数字解析器真被需要时随之一起出现。

守护：`tests/diff/351_h5_classify_units`、`361_t112_is_letter_boundaries`、`362_t112_is_letter_astral`、`363_t112_letter_vs_alpha_char`（均为 `[backends=interp,cpp-llvm,self-llvm]`，vec-free，三引擎值断言；361/362 的期望值来自 .NET 10 Unicode 16.0 oracle）。

### 大小写映射：`upper` / `lower` 是 Unicode **simple** 映射（H4）

> **`upper(s)` / `lower(s)` — Unicode simple (1:1) case mapping.** Each code point of `s` is
> mapped using Unicode 16.0's simple uppercase / lowercase mapping (the `System.Text.Rune` table:
> `Rune.ToUpperInvariant` / `Rune.ToLowerInvariant`), then re-encoded with
> `to_string_code_point`. Same source: .NET 10.0.11, as T112.
>
> **Simple, not full.** There is no multi-code-point expansion and no context or locale rule:
> `upper("ß") == "ß"` (not `SS`), `upper("ﬁ") == "ﬁ"` (not `FI`), `upper("straße") == "STRAßE"`,
> `lower("ΟΣ") == "οσ"` (not final sigma), `to_upper(0x0130) == 0x0130`. These are boundaries,
> asserted by tests.
>
> **A mapping can move a byte.** Naive rules ("lead byte same, trailing byte −0x20") cover 61 of
> 468 two-byte mappings (13%); `ÿ → Ÿ` (U+00FF → U+0178, lead byte changes) and `µ → Μ`
> (U+00B5 → U+039C) are outside them. The table covers all 1449 upper / 1432 lower mappings.
>
> `to_upper(cp: i64): i64` / `to_lower(cp: i64): i64` — the same mapping at a code point.
> They return the mapped code point, or `cp` when there is no mapping. `cp < 0`,
> `cp > 0x10FFFF` and surrogate U+D800..U+DFFF come back unchanged (like `is_letter` returns
> false for them); these helpers do not throw.

**数据与成本，实测。** .NET 10.0.11（Unicode 16.0，与 `is_letter` 同一 oracle）全量扫描
0..0x10FFFF：upper 1449 个映射 / 683 个 constant-delta 区间（BMP 1189 + 星形平面 260；623 负 / 60 正），
lower 1432 / 667（BMP 1172 + 260；62 负 / 605 正）。每区间一个 i64 记录
`(lo * 2097152 + hi) * 131072 + (delta + 65536)`，按 T112 的 170 项数组上限切成 5+4 个
函数局部数组做二分查找（实测 IR 无 `__chkstk`，`clang -c` 两引擎 VALID）。全量求和与
oracle 一致：`sumU=620504129105 cntU=1449`、`sumL=620509566939 cntL=1432`。
`upper`/`lower` 用现有结构解码器 `code_point_step`/`code_point_at`（不新增校验）；映射为自身时用
`substring(text, i, step)` 原样拷贝原字节，不经过重编码。非法 UTF-8 内容照旧未定义
（与 `is_valid_utf8` 的边界一致）。

守护：`tests/diff/364_h4_upper_nonascii`、`365_h4_lower_nonascii`（判别）、
`366_h4_case_simple_boundary`（simple 边界）、`367_h4_case_point_helpers`（`to_upper`/`to_lower`
越界/代理项不抛错）、`368_h4_case_ascii_control`（ASCII 对照，改前改后同值，不具判别力）、
`369_h4_case_mixed_text`（混合文本）。均 `[backends=interp,cpp-llvm,self-llvm]`。

**`pad` 的 `width` 与 `len()` 不是同一单位，这是可执行的断言，不是说法。** `tests/diff/97_pad_width_codepoints` 在同一行同时断言两个数：

```
len(pad_start("中", 6, " "))             == 8     # 字节
utf8_char_count(pad_start("中", 6, " ")) == 6     # 码点 = 请求的宽度
```

只断言其中一个是不够的：单独看 `== 8` 说明不了单位选对了，单独看 `== 6` 说明不了 `len` 与它不是一回事。**两个数一起出现，才证明"两个单位不同且都正确"。**

**为什么要码点而不是字节或显示列**（详细论证见 `docs/T_PAD_WIDTH_PLAN.md` §1）：

* 字节：旧实现算 `repeat(pad, width - len(text))`，把"需要几个单位"当成"需要几个填充串"，于是**连纯 ASCII 都不成立** —— `pad_start("a", 6, "ab")` 给 11 字节，`pad_start("a", 6, "abcdefgh")` 给 41 字节。请求 6 得 41 不是单位选错，是 `width` 没有意义。
* 显示列：需要 East Asian Width 表，且其 `Ambiguous` 类的列数**取决于运行终端**；更硬的障碍是它对奇数剩余**无解** —— 2 列宽的填充单元在剩下 1 列时，任意整单元都到不了目标，规则只能悄悄少给（实测请求 6 交付 5）。

**非法 UTF-8 输入**：`pad_*` 的契约是**已定义长度、未定义内容**。它退化为按字节计数（`is_valid_utf8(s) == false` ⇒ `utf8_char_count` 返回 `-1` ⇒ 回退到 `len`），因此**不崩、不越界、长度可预测**，但**不承诺码点语义**。`tests/diff/99_pad_width_invariants` 只断言长度，不断言内容。

*边界说明*：`is_valid_utf8` 只做**结构**检查，overlong（`E0 80 80`）、代理区（`ED A0 80`）、超 U+10FFFF（`F4 90 80 80`）**都被它接受**（`stdlib/core/string.miko` 的注释与 `tests/diff/55` 均如此声明）。这些是**合法输入**，走码点规则。

### `is_space_char` 的语义变更（H3，**这是一次语义变更，不只是修 bug**）

**变更内容**：`is_space_char(code: i64)` 的**参数含义**从「一个字节值（0..255）」改为「一个 Unicode 码点」。名字与类型签名都没变，**变了的是那个 `i64` 装的是什么**。

**为什么必须变，而不是"把字节集合补大"**：按字节补会**破坏 UTF-8**。实测（三引擎一致）：

| 做法 | `trim_end("a" + NBSP)` 的结果 | 合法? |
|---|---|---|
| 按字节（把 `160` 加进集合） | `a\xC2` —— 尾字节 `A0` 被剥掉，留下无续字节的首字节 `C2` | **否**（`is_valid_utf8` = false） |
| 按码点 | `a` | 是 |

而且**没有任何字节值集合能表达"空白"**：NBSP = `C2 A0`（要加的是**续字节** `0xA0`）；U+3000 = `E3 80 80`（三个字节没有一个是空格专用）；U+0085 = `C2 85`（要加 `0x85`，而 `0x85` 又是西里尔 `U+0445`（`D1 85`）的续字节 —— 实测两者都是合法字符）。**空白是码点属性，在字节层面与普通字符的字节重叠。**

**受影响的调用方**：

| 谁 | 影响 |
|---|---|
| `trim` / `trim_start` / `trim_end`（本模块内） | **已同步改**，改为先解码再分类。H3 之前它们传 `char_at(...)` 的字节值 |
| **外部调用方** | **若你现在写 `is_space_char(char_at(s, i))`，行为会变。**`char_at` 返回的是字节；对多字节字符，那些字节值现在**不再**被当作空白（除了真落在集合里的）。正确写法是先解码码点 |

**`char_at` 的返回值不能直接传给 `is_space_char`。** 这是本条最需要记住的一句。`char_at` 是字节索引（既定设计，不改），`is_space_char` 收码点。

**集合是 Unicode `White_Space`，全部 25 个码点**：

```
U+0009..U+000D   (9..13)      TAB LF VT FF CR
U+0020           (32)         SPACE
U+0085           (133)        NEL
U+00A0           (160)        NBSP
U+1680           (5760)       OGHAM SPACE MARK
U+2000..U+200A   (8192..8202) EN QUAD .. HAIR SPACE
U+2028           (8232)       LINE SEPARATOR
U+2029           (8233)       PARAGRAPH SEPARATOR
U+202F           (8239)       NARROW NO-BREAK SPACE
U+205F           (8287)       MEDIUM MATHEMATICAL SPACE
U+3000           (12288)      IDEOGRAPHIC SPACE
```

**不含**（`tests/diff/99_h3_trim_invariants` 断言它们**不被**裁）：`U+FEFF`（BOM/ZWNBSP，不是空白）、`U+180E`（Unicode 6.3 起不再是空白）、`U+200B`（零宽空格，不是 `White_Space`）。

**为什么不选"只补常见几个"**：那个子集**没有出处** —— 它回答不了"`U+2007` 呢？`U+202F` 呢？"（后者是法语标点前的窄不换行空格）。而它的成本优势是**零**：全集和子集都是同一行区间判断。

**非法 UTF-8 输入**：判据是 `is_valid_utf8(s) == false`。`trim*` 的步长按 1 字节前进/后退，保证**终止、不越界**；契约是**已定义长度、未定义内容**，`tests/diff/99` 只断言长度。**不在 `trim` 里抛错**（纯 Miko 无错误通道）。

**验收证据**：`tests/diff/97_h3_trim_space_set`（判别，改前 12/13 红）、`98_h3_trim_ascii_control`（ASCII 对照，改前改后**逐字节相同**）、`99_h3_trim_invariants`（不变量，改前改后都绿）。三引擎逐字节一致。



矩阵里一个 ✓ 表示"我们主张它在那个引擎上可用"。**主张与证据是两件事**，下面说的是证据。

> **一个 ✓ 的可信度等于支撑它的证据的强度，而不是支撑它的证据的数量。**
> "能编译"与"跑对了"不是同一件事，把它们并列计数会让"能编译"的那些看起来和"跑对了"的一样。
> 不在这里写"几个里的几个"：那个数只能从下面的实测读数取，写进这句就会在我改动 stdlib 之后变成过期数字
> （本节 2026-11-30 就吃过一次：`9/57` 一路留住到 T21 落地后仍是 `9`，而真实覆盖早已是 50）。

证据只有三种，各有各的实际断言范围：

| 证据来源 | 该来源实际断言了什么 | 能支撑哪些引擎的 ✓ |
|---|---|---|
| `tests/diff` | 跑起来、比对 stdout（逐字节相等） | `interp`、`cpp-llvm`、`self-llvm`（按用例 `backends=` 声明） |
| `tests/stdlib` | 只有 interp 列比对 stdout；**原生列只验证"编译出 IR 且退出 0"** | 只有 `interp` 的值；原生列不构成本节的支撑 |
| `examples-gate`（T21） | `--run` 时比对 stdout（`.expected` 精确、`.pattern` 断言形状）；**cpp 路径只做 `--compile --emit-ir`，不链接不运行** | **只**支撑 `interp` |

按引擎分列的当前状况：

| 引擎 | 值断言覆盖 | 证据来源 | 该来源实际断言了什么 |
|---|---|---|---|
| `interp` | **52 / 62** | `tests/diff` + `tests/stdlib` interp 列 + `examples-gate --run` | 输出逐字节相等 |
| `cpp-llvm` | 少得多 | 仅 `tests/diff` 中声明 cpp 的用例 | 输出相等；`examples-gate` 与 `tests/stdlib` 只证明能编译，**不计入** |
| `self-llvm` | 最少 | 同上 | 同上；`vec` 一系整体不可用 |

按"被**真实调用**过"统计导出函数（只算调用，不算注释里提到的名字）。来源 = `tests/diff` + `tests/stdlib` + `examples` + `packages`，**2026-12-17 由 `tools/stdlib-depmap.ps1` 重算**（旧文本的 `52/59` 与 `7` 是 2026-11-30 读数，分母已过期）：

```
导出函数总数：69          （collections 18 + io 3 + math 16 + string 32）
有真实调用  ：63 / 69
无真实调用  ： 6 / 69
  collections.int_map_has、collections.int_map_remove、collections.map_keys
  io.eprint_line、string.is_space_char、string.string_eq
```

**这 6 个函数的 ✓ 没有任何执行支撑。**

**与旧读数的一处差异，记在这里以免有人以为是回归**：旧表列了 7 个，其中 `math.is_odd_i64` 现在**有**调用方 —— `tests/diff/62_gcd_lcm_at_min.miko:68`（`math.is_odd_i64(-3)`）。它是那次读数之后新增的，所以数量从 7 降到 6，不是扫描方法的差别。

**这组数的权威来源已改为生成物**：`docs/stdlib_dependency_map.json`（由 `tools/stdlib-depmap.ps1` 生成，`-Check` 守漂移）。本段是从它渲染的，改动大小写或增删调用方后重跑工具即可，不要手改上面的数字。

**为什么 `examples-gate` 只算 interp**：它的 `Invoke-Example` 是 `--run`（interp 值断言），`Test-Compiles` 是 `--compile --emit-ir`（cpp 只编译）。**两条路测的不是同一件事，而它们共用同一个"通过"字样** —— 这正是本节要把证据来源和"它实际断言了什么"分开写的原因。

`examples-gate` 落地后，`examples/std_math.miko`、`std_string.miko`、`std_collections.miko` 已经被执行并比对 stdout（它们现在都有 `.expected`）——之前它们不在任何列表里，这是本节数字从 `9/57` 变成 `50/57` 的原因。

换句话说：`core.math` 的 16 个函数现在在 interp 上有值断言，**在 cpp / self 上仍然只有"能编译"或没有**。这不是小事 —— 矩阵把它们标成三引擎 ✓，而只有一列经得起"值对不对"的追问。

**为什么把这块放进"唯一声明处"**：一个被看见的空白会有人去填，一个没被看见的空白会被当成已完成。
补法是继续把能力移进 `tests/diff` 的值断言（那里的用例三引擎都跑），而不是给 `examples-gate` 加引擎 ——
后者会变成第二套"值断言机制"，两套就会漂。

**数字是某一刻的读数**，改过 `tests/`、`stdlib/` 或 `examples/` 后必须重跑；统计方法见 `docs/T11_PLAN.md` §10。

> **一条被依赖、但尚未进规格的语言语义**：`string` 的比较按字节、**无符号**、字典序进行
> （实测 `"\x80" < "\xE4"` 为真；若按有符号比，`0xE4` = −28，结果会反过来）。
> T20 的 `reverse` / `is_valid_utf8` / `utf8_char_count` 全靠这条语义写出纯 Miko 实现，
> 而**该语义的权威声明待 T28**（应进 `docs/TYPE_RULES.md`，不是本文件）。
> 本文件记录它，是因为这里的标准库依赖它；**在 T28 落地前，请把上面这句当作实测事实而不是规格。**

`to_string_char` 越界那一行**曾经**是一条待修的不一致：解释器抛 `to_string_char code out of range`，两个编译后端按 `(char)value` 静默截断。T4b 已把它对齐 —— 三引擎现在都由 `miko_to_string_char` 报同一条错误（`runtime/miko_runtime.c` 里该函数与 `src/runtime/Interpreter.cpp` 的同一守卫），并由 `tests/diff/36_to_string_char_range`、`37_to_string_char_negative` 守护。理由是字节域 `0..255` 之外没有"近似正确"的答案，静默截断会让越界错误变成一个看起来合法的字符。

`gc_stat` 那一行是**能力边界**，不是待修项。解释器的字符串是 `std::string` + RAII，**没有"未回收的垃圾"这个概念**，所以 `live_bytes`/`free_bytes` 在那边没有可对应的量。若给它造一组数字，测到的是"活 Value 持有的字节"，与原生回收器的"未回收块字节"同名而不同义 —— 那比拒绝更坏，因为两个不同的测量会共用一个名字并诱发直接比较。因此解释器**抛可读错误**（`gc_stat: the interpreter has no garbage collector`）而不是返回 0 或 -1：一个数字会被算术静默吞掉。这条边界由 `tests/diff/42_gc_stat_interp_refusal` 守护（该用例断言"拒绝"这件事本身：它是 `.error` 用例，即"必须编译通过、然后在运行期失败"）。它声明 `[backends=interp]` —— 只对解释器作断言，两个原生引擎显示 `n/a`（不作断言）。

**两种判红机制要分清**：这个用例的 `.error` 标记意味着"解释器必须失败"，所以将来若解释器真有了回收器、`gc_stat` 开始返回数字，**是这条用例自己判红**（它的期望落空了）；而 `n/a` 的那两个引擎若通过，则是 `UNEXPECTED-PASS`（未被声明的引擎不该满足这条断言）。两条路都通向"声明过期被看见"，但红的名字不同，看报告时不能混。

### vec：为什么是能力边界而不是缺陷

`vec<T>` 与 `vec_*` 在 README 5.8 有文档、在 C++ 两引擎可用。自举后端**没有 vec runtime**，这是路线 c 的选择：等泛型（ROADMAP `#12`）落地再统一处理，而不是现在补一套半成品 runtime。

因此：

* `tests/stdlib/vec.expected` 声明 `backends=interp,cpp-llvm`——这条用例只对两个 C++ 引擎做断言。
* `stdlib-diff` 对未声明的引擎**不把失败计入缺陷**，但**把它意外通过计为 `UNEXPECTED-PASS`**。
* 自举前端拒绝 vec 时的诊断是能力边界措辞，不是"未知类型"：

```
error: vec<T> is not available in the self-hosted backend (P0-STD-003, a documented capability boundary)
 --> tests/stdlib/vec.miko:2:5
  |
2 |     let values: vec<i64> = vec_new();
  |     ^
```

这行诊断本身是可执行的声明：它说出限制、给出编号、指向本文档。

### vec 的元素类型：一条**引擎分歧**，用户会踩

上面矩阵里 `vec<struct>` / `vec<[string;N]>` / `vec<vec<T>>` 那三行，**interp 是 ✓ 而 cpp-llvm 是 ✗**，
这是本文档里唯一一处**同一段合法代码在两个引擎上一个能跑、一个编译不过**的地方。必须把后果说清楚，
因为它的形状和其余各行不同：

* 其余各行的 ✗ 都是"某个引擎整体没有这项能力"（`self-llvm` 没有 vec runtime、解释器没有收集器），
  用户可以据此选引擎。
* 这三行是"**cpp-llvm 暂时做不安全**"。同一段代码在 `miko prog.miko --run` 下结果正确，
  加 `--compile` 就报错。**这不是语言不支持，是这个后端还做不到**，所以它是待修项而不是设计决定。
* 修它的任务已经立了（**T16b，第一优先项**），理由正是这条分歧，不是内存泄漏。

**为什么会拒绝而不是"先接受着"**：接受会静默返回错误数据，有实测读数。64 个含 `string` 的
struct 推进 vec，churn 200k 个字符串后读回，`total` 是 `376`（应为 `175`）、
`items[1].name` 是 `136589`（应为 `"7"`）。只发生 1 次收集就够。详情见 `docs/T16_PLAN.md` §9。

**为什么 interp 是 ✓**：解释器的字符串是 `std::string` + RAII，没有回收器，也就没有"元素被提前释放"
这件事。所以这三个 ✓ 不是"解释器更厉害"，是"它没有这个失败模式"。

**当前防线状态**：三侧都有可执行证据。

* `46_vec_struct_interp_runs_it` 以 `[backends=interp]` 断言 interp 仍然正确（输出 `0`/`7`/`441`）。
* "cpp 必须拒绝"这一侧由 `44_vec_struct_element_rejected`、`45_vec_string_array_element_rejected` 承担：
  两者都在 `tests/diff`、都带 `.reject` 标记、都声明 `[backends=cpp-llvm,self-llvm]`，**已进入门禁**。
  （`.reject` 与 `.expected` 必须同时存在：前者说明"必须被拒"，后者说明"对哪些引擎作这个断言"。）

**这段曾经不是这样，记录在此以免有人照着旧描述去找文件**：`tools/bootstrap.ps1` 早期按"哪些文件存在"分类，
把"`.reject` + `.expected`"这种必要组合落到标记解析分支、当成正例送给编译器，于是编译期负例永远跑不过 ——
**错在工具链，不在用例**。`bootstrap 56edf9f` 把 `.reject` 判定提到最前，按用例语义而非伴随文件分类，
两条用例随后激活。`out/t16/pending_cases/` 里另存着当时待命用的副本（该目录被 git 忽略），
**它们只是留档，不是运行入口** —— 真正的用例在 `tests/diff/`。

---

## 用例元数据

`tests/stdlib/<name>.expected` 支持的键：

| 键 | 含义 |
|---|---|
| `kind=pass` / `kind=fail` | pass：退出 0 且 stdout 匹配；fail：退出非 0 且有诊断 |
| `stdout=<text>` | `kind=pass` 的期望 stdout |
| `backends=<a,b,c>` | 本用例对哪些引擎做断言。省略 = 三个全断言 |
| `symbols=<a,b>` | 自举 IR 里**必须**被定义的模块函数符号（`<module>__<fn>`） |
| `absent=<a,b>` | 自举 IR 里**必须不存在**的模块函数符号 |
| `ir=unvalidated` | 本用例的自举 IR **故意**不合法，不参与 IR 校验 |

`symbols=` / `absent=` 是模块拼接的断言面。没有它们，"按函数粒度拼接"只是关于没人检查的代码的一句话——三条 import 用例能证明编译单元能过，但证明不了选对了函数。

`ir=unvalidated` 目前只有一条用例使用（`prune_failopen`），因为 fail-open 的定义就是"模块调用了编译器放不下的名字"，那种 IR 必然带未定义符号。这是构造上的必然，不是豁免。

### 一个必须知道的机械约束：`backends=` 表达不了"我只断言 interp"

`stdlib-diff` 的聚合规则是：**未被声明的引擎如果 PASS，判 `UNEXPECTED-PASS`**。而 `tests/stdlib` 的原生列只验证"编译出 IR 且退出 0"，不链接、不运行、不比 stdout——判据由它自己打印：

```
cpp-llvm  = compiled to IR with exit 0; the module was not linked or run
self-llvm = compiled to IR with exit 0; the module was not linked or run
output equality across all three engines is difftest's job, not this harness's.
```

两条合起来产生一个结果：**只要某用例在某个原生引擎上能编译成功，它就被迫把该引擎写进 `backends=`**，否则门禁判红。所以

> `tests/stdlib` 里写着 `backends=interp,cpp-llvm` 的用例，`cpp-llvm` 那一项**不是作者的判断，是门禁逼出来的**。它主张的只是"能编译"。

**由此得到一条分流规则**（T16 期间实测得出，起因是 `stringmap_across_gc` 在该目录显示 `CppLLVM PASS` 而它要抓的损坏在那里不可见）：

> **凡主张"某原生引擎输出正确"的用例，必须住在 `tests/diff`。**
> `tests/stdlib` 的 `backends=` 意思是"该引擎能编译这个模块"，**不是**"该引擎输出正确"；该目录只有 interp 列比较 stdout。

该目录留下的用例因此都必须是**编译期或模块结构**的主张：`symbols=`/`absent=` 的模块裁剪（4 条 `prune_*`）、import 机制（`import_string`、`import_unused`）、类型错误（`len_i64`，`kind=fail` 在两个引擎上失败机制不同但都只主张"过不去"）、以及 `vec` 的"类型可用"。

值正确性的用例已经按这条规则搬到 `tests/diff`：`47_stringmap_across_gc`、`48_std_string_case`、`49_std_string_upper`（后两条原先在 `tests/stdlib`，注释里写着"asserts on the values"，而那个目录从来没人验过它们的值）。

---

## 依赖图：一个函数"碰到什么 C"（T92）

本文档上面的矩阵回答的是**某个能力在某个引擎上能不能用**。它不回答另一个问题，而那个问题决定了 `runtime/miko_runtime.c` 能不能删：

> **如果 C 运行时明天消失，哪些 stdlib 函数还有定义？**

答案是生成物，不是手写表：**`docs/stdlib_dependency_map.json`**，由 `tools/stdlib-depmap.ps1` 生成，`-Check` 守漂移。本节是从它渲染的；改 stdlib 或改后端之后重跑工具，不要手改下面的数字。

### 为什么必须是生成的

Miko 里 **编译器** 决定 `+`（string）走 `miko_str_concat`、`%` 走一条除零守卫并发出 `miko_runtime_fail`、`v[i]` 带越界检查。**这些在 `stdlib/core/*.miko` 里都不是内建调用**，源码扫描看不见。实测（负对照 NC3）：`math` 模块源码里**零个内建**，但 16 个函数里有 5 个碰到 C（`gcd_i64`、`lcm_i64`、`pow_i64`、`is_even_i64`、`is_odd_i64`）。一张按内建名 grep 出来的表会把整个 `math` 判成纯的，并且**安静地**错 5 个。

### 两个引擎不同，所以不能只测一个

同一个源函数在两个原生引擎上落到**不同的 C 符号**（实测）：

| 函数 | cpp-llvm | self-llvm |
|---|---|---|
| `io.print_line` | `printf`（**libc**） | `miko_print_str`（**own-runtime**） |
| `math.is_even_i64`（`%`） | `miko_runtime_error` | `miko_runtime_fail` |

这就是为什么 JSON 的行键是 `(module, function, engine)` —— 一个 engine-free 的 C 符号列，在它没测的那个引擎上就是错的。

### 本轮的读数（从 JSON 渲染）

`可编译 / 传递闭包内零 C`

| 模块 | 导出 | cpp-llvm | self-llvm |
|---|---|---|---|
| `core.string` | 25 | 25 / 3 | 23 / 3 |
| `core.math` | 16 | 16 / 11 | 16 / 11 |
| `core.io` | 3 | 3 / 0 | 3 / 0 |
| `core.collections` | 18 | 18 / 4 | 0 / 0 |

**18 / 62 个导出函数在 cpp 上传递闭包内零 C**（self 上 14 / 49 可达）。这 18 个是 `math` 的 11 个、`string` 的 3 个字符分类函数、以及 `collections` 的 4 个 `*_len`/`*_keys`。

**`collections` 那 4 个是本文档最该被记住的一行**：它们**零 C**（`len(vec)` 内联成 `gep`+`load`，没有调用），但在 self 上**不可用**（`vec<string>` 参数，tier B）。"碰到 C" 和 "这个引擎没实现" 是两件事，合并成一列会同时说错两种东西 —— 这正是依赖图要把它们分开的原因。

### 判据：什么算"纯"

**一个函数在引擎 E 上传递闭包内零 C，当且仅当** E 为调用它的探针发出的 IR 中，同模块调用的传递闭包没有触达任何**在编译单元内未解析**的被调者。

两条要点：

* **字符串分配、打印不算纯。** `+`、`==`、`substring`、`to_string_char` 都触达 `miko_str_*`；字符串就是从运行时来的。一个自己函数体里没有调用、但**产出一个字符串**的函数，仍然依赖 C。
* **整数字面运算算纯，除非运算符带编译器插入的守卫。** `/` 和 `%` 会发 `miko_runtime_fail`，`arr[i]` 带越界检查。

这条线是 Lead 裁定的（不是本团队偏好），理由是它回答的是真问题：一个调用 `miko_str_concat` 的函数，在 C 运行时消失后**不会有定义**。把"正在被重写的运行时"当作已经可用，正是让计划看起来比实际更靠前的循环论证。

**若把判据放宽到"分配/GC/守卫符号算可接受"，数字变成 27 / 62**，多出的 9 个是 `collections.map_new`（`miko_gc_alloc_object`）、`math` 的 5 个（`miko_runtime_error`）、`string.join`/`repeat`/`string_concat`（`miko_str_concat`）。这个数写在这里，因为它是决策的输入，读者应该看见它怎么动。

### `own-runtime` 与 `libc`：两种不同的"不纯"

范围裁定：要删的是**本仓库自己的 C/C++ 源**（`src/**/*.cpp`、`runtime/miko_runtime.c`）。libc 和 clang 是平台，发布物现实上要链接它们，自举不删它们。所以每个 C 符号带一个 `surface`：

* `own-runtime` —— 所有 `miko_*`。去掉它 = **用 Miko 重写**（自举工作）。
* `libc` —— `printf`、`malloc`、`realloc`、`free`、`sqrt/floor/ceil/round`。去掉它 = **让后端不再发它**（codegen 工作）。

两者都算不纯，所以 18/62 不变；变的是**谁去修**。`io.print_line` 在 cpp 上是 libc 不纯、在 self 上是 own-runtime 不纯 —— 一个 "impure" 布尔会把同一张工单发给两个团队。

---

## 变更这份文档的规矩

1. 把某能力在某个引擎上从 ✗ 改成 ✓，必须同时把对应用例的 `backends=` 改宽——否则 `UNEXPECTED-PASS` 会判红。
2. 把 ✓ 改成 ✗，必须给出编号与理由，并说明为什么这是决定而不是回归。
3. 不要把这里的能力边界搬进 `known-defects.psd1`。台账条目必须可清除，能力边界永不清除，混放会让台账失去意义。
4. **新增或修改一个 ✓，必须能指出支撑它的证据属于哪一种**（`tests/diff` 值断言 / 能力边界声明 / `examples-gate` 且仅限 `interp`）。
   **"这个函数有测试"不是一种证据** —— 要说得出那条测试断言了什么、在哪个引擎上。
5. **引用其他席位在飞的工作产物时，必须加"（X 落地后复核）"这类限定**，并在 X 落地后回来核。
   否则我们会积累一批"引用了中间态"的结论，而中间态从来没被任何人验收过。
   （本文件自己踩过：`examples-gate` 的边界在 T21 编辑期间就被改写了一次。）
6. **引用其他席位的产物时，先 `Test-Path`，再引用。** 与第 5 条配套：第 5 条治"**还没落地**"，
   本条治"**落地成了别的名字**"。
   （实测例：被交代的路径是 `tools/run-in-vs-env.cmd`，实际落地的是 `tools/run-in-vs-env.ps1` ——
   一个后缀之差，写出来的引用就指向不存在的东西。**先 `Test-Path` 再写，成本一次调用。**）
