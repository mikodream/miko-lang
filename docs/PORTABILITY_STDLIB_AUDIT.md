# `stdlib/` 平台假设审计（全量，无抽样）

**范围**：`stdlib/` 下全部 `.miko` 文件，**N = 4**，逐行读完，再按模式全量扫一遍做交叉确认。

```
stdlib/core/collections.miko   224 行
stdlib/core/io.miko             16 行
stdlib/core/math.miko          130 行
stdlib/core/string.miko        339 行
                     合计      709 行
```

**N 的取得方式**：`Get-ChildItem stdlib -Recurse -Filter *.miko` 计数，不是估计。`stdlib/` 下只有 `core/` 一个子目录。

**判据**：每一处“会静默错”都必须有**实测读数**支撑（三引擎跑出来），不是读完代码推断出来的。读数在 §3。

---

## 1. 命中汇总

| # | 类别 | 文件:行 | 代码 | 在哪个平台会错 | 会静默错 |
|---|---|---|---|---|---|
| H1 | 整数宽度 / 溢出 | `math.miko:20-25` | `abs_i32`: `return -value;` | **所有平台**，且 cpp 与 interp/self **实测分叉** | **是** |
| H2 | 整数宽度 / 溢出 | `math.miko:51-56` | `abs_i64`: `return -value;` | 所有平台（三引擎今天一致，仍为 UB） | **是** |
| H3 | locale / 编码 | `string.miko:38-40` | `is_space_char`: `code==32‖9‖10‖13` | 所有平台一致（**不是**平台差异，是编码假设） | **是** |
| H4 | locale / 编码 | `string.miko:82-112` | `upper`/`lower`: `code>=97&&code<=122` | 所有平台一致 | **是** |
| H5 | locale / 编码 | `string.miko:42-48` | `is_alpha_char`/`is_digit_char` 按**字节** | 所有平台一致 | **是** |
| H6 | 宽度语义 | `string.miko:307-327` | `pad_start`/`pad_end`: 宽度按**字节**计 | 所有平台一致 | **是** |
| H7 | 换行约定 | `string.miko:135-154` | `split` 不处理 CRLF（`trim` 处理了） | 所有平台一致 | **是** |
| H8 | 尺寸假设（历史） | `collections.miko:24-37` | `Lookup{value,found}` 为 T37 规避 | 原为 64 位 Linux 风险 | 已缓解，**回滚条件已满足** |

**“在哪个平台会错”这一列的意义**：H3–H7 在三个平台上**行为一致**，所以它们不是“换个平台就变”，而是“一个编码/宽度假设被三个引擎共同贯彻”。按纪律 54，一致不是正确性。H1、H2 是真正的平台相关项（C++ 有符号溢出为 UB，不同编译器/优化级别可给不同结果）。

---

## 2. 零命中的类别，以及它们为什么**可能**是非零

每个 0 都附扫描模式。**一个报 0 的类别，只有在能说清它为什么可能是非 0 时才有意义。**

| 类别 | 扫描模式 | 命中 | 为什么可能是非 0 |
|---|---|---|---|
| 1 路径分隔符 | 代码中的 `'/'` 与 `'\'`（排除 `//` 注释前缀） | **0** | `stdlib` **完全没有路径函数**（无 `path_join`/`basename`/`file_ext`）。任何一个落地就会立刻引入 |
| 2 绝对路径 | `/usr/`、`/tmp`、`/etc`、`C:`、`%TEMP%`、`$HOME` | **0** | `io.miko` 只有 3 个转发包装，路径由调用方传入。一旦加 `temp_dir()` 类函数就会引入 |
| 5 字节序 | `endian`、`byte.?order`、`bswap`、`<<8`、`>>8`、`0xFF` | **0**（唯一点击是注释里的 "byte-order operation"） | `stdlib` **没有任何整数↔字节序列化**。`reverse_bytes` 是字节级、与序无关。加一个 `read_i32_le` 就会引入 |
| 7 文件名合法性 | `CON`/`PRN`/`AUX`/`NUL`/`COM1`/`LPT1`/`basename`/`dirname`/`extname` | **0**（`CON` 的点击全是 `contains`/`continuation`/`concat` 假阳性） | Windows 保留名只在**构造路径**时才是问题；`stdlib` 不构造路径 |
| 8 环境变量 / 分隔符 | `env`、`PATH`、`HOME`、`getenv`、`;`、`:` | **0** | `stdlib` 无环境访问。加 `env_get` 或 `path_split` 就会引入 `;` 与 `:` 的分歧 |
| 9 时间 / 时区 | `time`、`date`、`clock`、`UTC`、`timezone`、`now()` | **0**（唯一点击是注释里的 "at a time"） | `stdlib` 无时间函数。加任何 `now()` 都要立刻决定 UTC 还是本地 |
| 10 锁 / 并发 | `lock`、`mutex`、`thread`、`sync`、`concurren`、`atomic` | **0** | `stdlib` 无文件锁、无线程。`map_*` 全是单线程假设（见 §4） |

**模式扫的假阳性必须报出来**，否则“N 处命中”会把 `contains` 当成 Windows 保留名。上表括号里写的就是被我排除掉的假阳性。

---

## 3. 实测读数（三引擎，逐个值）

被测物身份：

```
cpp   build-vs-llvm/Release/miko.exe   e75b4e9e52c01d5da0e3263ec518d75c9ac578af5043a4e482707fae99f3c959
self  dist/miko.exe                    d7039194b12376ab28624c088c3098ebea6eac2569763c8af0a92589be495fea
interp 内建，无二进制身份
```

### H1/H2 整数溢出

| 表达式 | interp | cpp | self |
|---|---|---|---|
| `abs_i32(INT32_MIN)` | **2147483648** | **-2147483648** | **2147483648** |
| `abs_i64(INT64_MIN)` | -9223372036854775808 | -9223372036854775808 | -9223372036854775808 |
| `gcd_i64(INT64_MIN, 2)` | 2 | 2 | 2 |

**H1 是三引擎分叉，且是 UB**：`abs` 返回负数已经违反函数契约（`abs` 的结果必须非负），但**没有任何一个引擎报错**。interp/self 给出 2147483648，是一个**超出 `i32` 值域的数**——也就是说它们把 `i32` 的溢出算成了 `i64` 的值，然后返回给一个声明返回 `i32` 的函数。cpp 给出 `-2147483648`（`INT_MIN` 自反）。

**两个答案都错，且都静默。** 这不是“一个引擎坏了”，是三个引擎都没有定义“`abs` 在类型边界上应该做什么”。

### H3 空格集合

| 输入（`trim` 后长度，`a` 两侧各一个字符） | 实测 | 说明 |
|---|---|---|
| `"\x0B"+a+"\x0B"` (VT) | **3** | 未裁剪 |
| `"\x0C"+a+"\x0C"` (FF) | **3** | 未裁剪 |
| `"\xC2\xA0"+a+"\xC2\xA0"` (NBSP) | **5** | 未裁剪 |
| `"\xE3\x80\x80"+a+"\xE3\x80\x80"` (U+3000) | **7** | 未裁剪 |
| `"\r\n"+a+"\r\n"` (CRLF) | **1** | **裁剪正确** |

**CRLF 那条是正面对照**：它证明 `is_space_char` 里的 `13` 是有用的，`trim` 对 Windows 行尾是对的。**这也说明 H3 不是“忘了加换行”，而是一个明确定义的空格集合。**

### H4 大小写

| 表达式 | 实测 |
|---|---|
| `upper("é")` 是否改变 | **false**（`é` 原样返回） |
| `len(upper("ß"))` | **2**（`ß` 原样返回；真大写是 `SS`，长度会变成 2 **字节**但语义是 2 个字符） |
| `upper("a")` | `A` ✅ |

**正面对照**：因为 `upper`/`lower` 只在 ASCII 区间内做算术，它们**不会破坏 UTF-8**——这与 T20 修好之前的 `reverse`（逐字节反转，产出非法 UTF-8）形成对比。**同样的逐字节实现，一个安全一个危险，区别在于是否只改 ASCII 区。**

### H5 逐字节分类

| 表达式 | 实测 |
|---|---|
| `is_alpha_char(char_at("中", 0))` | **false**（取到的是字节 `0xE4`，不是码位） |

`char_at` 是**字节索引**（既定设计），所以对多字节文本逐“字符”分类必然错。**这里还有一层**：`is_alpha_char` 接受 `i64`，调用处传 `char`，靠**隐式提升**（`docs/TYPE_RULES.md` 已载“`char` 可以提升到数值类型”）。所以“没有 `char`→`i64` 内建”是真的，但**隐式提升存在**——分类能绕过 `to_string_char` 直接用码值，这一点我在 T20 的注释里写窄了，本条更正。

### H6 填充宽度

| 表达式 | 实测 | 应为 |
|---|---|---|
| `len(pad_start("中", 3, " "))` | **3** | 显示宽度 2，补 1 空格 |
| `len(pad_start("中", 6, " "))` | **6** | 显示宽度 2，补 4 空格 |
| `len(pad_start("a", 6, "中"))` | **16** | 宽度 6，实际 16 字节 |
| `len(pad_end("中", 6, " "))` | **6** | 同 H6 |

`pad_start("a", 6, "中")` 是最严重的一格：`repeat(pad, 6-1=5)` 拼 5 个 `中` = 15 字节，加 `a` 共 16。**请求宽度 6，得到 16**，无任何提示。多字节填充字符让 `width` 参数失去意义。

### H7 CRLF 与 split

| 表达式 | 实测 |
|---|---|
| `len(split("a\r\nb", "\n")[0])` | **2**（即 `"a\r"`） |
| `len(split("a\r\nb", "\n"))` | 2 |

`split` 按调用方给的 `\n` 切开，**`\r` 留在每个字段尾部**。这不是 `split` 的错（它按给出的分隔符工作），但它是**用户读 Windows 文本文件时必然踩到的形状**，而 `stdlib` 没有 `lines()` 来吸收它。

---

## 4. 不算命中但必须写的两条

**① `map_*` 全是单线程假设。** `map_set` 是“查找 + 追加/覆盖”两步，`map_remove` 是“查找 + 前移 + pop”。没有锁，也没有文档说它不可重入。**今天没有并发设施，所以这不是缺陷；一旦有线程，这是数据竞争。** 记在这里是因为“没命中”和“假设安全”是两件事。

**② `Lookup` 的字段顺序可以回滚了。** `collections.miko:24-37` 的 `{value, found}` 是 T37 的规避，注释里写着回滚条件：“When the backend copies whole values, restore the natural order”。**该条件已满足**：`56_struct_copy_size` 在 `e75b4e9e` 上 `ok ok ok pass`，台账条目已由读数授权删除。所以这是一件**可以做的清理**，不是平台缺陷。

回滚要同时改 `Lookup` 与 `IntLookup`，并重跑 `50/51/52/56`；因为 `56` 是**自己构造** `{bool,i64}` 而不经过这两个类型，改动不会让 `56` 失去证据（那条纪律当初就是为此写的）。

---

## 5. 审计之外顺带发现的两条（都是响亮错，不计入审计命中）

**① self 后端：同时 import 两个 stdlib 模块 ⇒ 符号未定义。**

```
import core.string as string;
import core.math as math;
```
```
self: out\...\two_import_self.ll:194:21: error: use of undefined value '@math__abs_i64'
      miko: linking failed with exit status 1
```

最小复现 ~8 行。cpp 跑同一份源码正常。**单模块 import 正常**（`import core.math` 单独可用），所以触发条件是两个模块**同时**被引用，且被引用的是**第二个**模块里的函数。这是把错误交给 clang 的形状之一（与 H1 无关）。

**② self 后端：IR 缺 `!dbg` 位置。**

```
inlinable function call in a function with debug info must have a !dbg location
  %t75 = call ptr @core__trim_start(ptr %t74)
```
编译器最后仍 `success`，但这属于 IR 质量问题，`-emit-ir` 侧的校验应当看见它。

---

## 6. 结论与建议的处置

**会静默错的命中：H1–H7，共 7 处。** 按 Lead 的判据，这些够立项。

优先级建议（理由按“用户能不能发现”排）：

1. **H1（`abs_i32` 三引擎分叉）** —— 唯一同时满足“静默”“跨引擎不一致”“UB”三条的一项。**跨引擎不一致意味着用户换后端就换答案**，这是最难查的一类。
2. **H6（`pad_start` 多字节填充 16 vs 6）** —— 数值偏差最大，且填充是排版代码的必经之路。
3. **H3（空格集合缺 NBSP/U+3000/VT/FF）** —— 从 Word/HTML/东亚文本来的数据必然含 NBSP，`trim` 会静默留白。
4. **H4（大小写只 ASCII）** —— 静默但可预期；补全需要 Unicode 表，工作量大。
5. **H5（逐字节分类）** —— 与 `char_at` 的既定字节语义一致，属于**文档缺一句**而非实现错。
6. **H7（split 留 `\r`）** —— 加 `lines()` 即可吸收，或文档写明。
7. **H2（`abs_i64(INT64_MIN)`）** —— 与 H1 同族，但三引擎今天一致，风险低于 H1。

**H1/H2 的修法方向**（两选一，需语言层决定，不是 stdlib 能单独定的）：`abs` 在类型边界上要么**饱和**（返回 `INT_MAX`）、要么**报错**。**当前状态是最坏的第三种：返回一个错的数，还说谎说它是绝对值。**

---

## 7. 复现方式

探针在 `out/audit/`（git 忽略，不是交付物）：

```
probe_math.miko   整数溢出、模、gcd、pow
probe_str.miko    空格集合、大小写、逐字节分类、填充宽度
two_import.miko   双模块 import 的最小复现
run-cpp.ps1 / run-self.ps1  两种编译器签名不同，脚本分开
```

**注意**：`probe.miko`（第一版）把 `string.split` 也放进来，而 `split` 返回 `vec<string>`，**self 后端无法降低 `vec<T>`**——所以三引擎版必须 vec-free。这与 `tests/diff/52` 只登记 `interp,cpp-llvm` 是同一个原因，不是巧合。

**探针自己错过两次**，记下来：① `--compile` 不是 `dist/miko.exe` 的签名（它要 `<src> <prefix>`）；② `run-in-vs-env.ps1` 自带 `-Mode` 与 `-RepoRoot` 两个参数，我的脚本用同名参数会被它吞掉。**两次都是“被测对象没坏，是我的探针坏了”**——与 T20 那次 `Expected` 算错同一族。
