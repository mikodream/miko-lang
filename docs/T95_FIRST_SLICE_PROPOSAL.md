# T95 第一切片提案 —— 按使用量选，不按难度选

**状态：提案，零实现。等 Lead 批准后才动。**
**依据**：`docs/T94_RUNTIME_MIGRATABILITY_GRADING.md` 的分级 + 本轮实测的消费量。

---

## 0. 一句话

**建议的切片是 4 个函数、约 46 行 C、覆盖编译器自身 313 次调用 + stdlib 16 次。**

依据不是"它们最容易"，是**它们在编译器自己身上被调用最频繁** —— 而编译器的自我编译是
T89/T111 已经证明最容易被漏掉的路径。

---

## 1. 选法：三个必要条件，缺一不可

Lead 的要求是"按使用量选，不按难度选"。我把这句话拆成三条可判定的条件：

| # | 条件 | 为什么 |
|---|---|---|
| **A** | 在 `needs-ffi` 档（`extern fn` 已落地，前提存在） | 不在这一档就不是"第一切片"，是别的任务 |
| **B** | 被**生成代码**声明（`ir_runtime_decls` 里有它） | 否则搬了也没有调用者，无法验证 |
| **C** | 消费量按实测排序 | 这是 Lead 的原话 |

**外加一条否定条件**：**不选"函数体就是一句 `printf`"的那些**（`print_*` 五个、`eprint_*` 两个、
`run_command`）。理由见 §4 —— 那七个**搬了等于没搬**。

---

## 2. 消费量实测

**度量方式**：`miko_*` 对应到语言内建名，数它在 `compiler/*.miko`（编译器自身）与
`stdlib/**/*.miko`（标准库）里出现的次数。

| 函数 | 分级 | 行数 | compiler | stdlib | 合计 |
|---|---|---|---|---|---|
| **`miko_char_at`** | needs-ffi | 9 | **308** | 15 | **323** |
| `miko_print_i64` | needs-ffi | 3 | 165 | 6 | 171 | ← 排除，见 §4 |
| **`miko_write_file`** | needs-ffi | 15 | **27** | 1 | **28** |
| **`miko_file_exists`** | needs-ffi | 8 | **18** | 1 | **19** |
| **`miko_str_index_of`** | needs-ffi | 19 | 4 | 3 | **7** |
| `miko_str_to_i64` | needs-ffi | 9 | 6 | 0 | 6 |
| `miko_str_contains` | needs-ffi | 3 | 4 | 1 | 5 |
| `miko_str_to_f64` | needs-ffi | 9 | 4 | 0 | 4 |
| `miko_str_cmp` | needs-ffi | 13 | 2 | 0 | 2 |

**注意 `miko_char_at` 的 308**：编译器自己在用 `char_at` 处理 tree 文本 —— 那是它的主要工作方式。
**这是全表最高的一项，且高出一个数量级。**

---

## 3. 建议的切片：4 个函数

| 函数 | 行数 | 消费量 | 迁移动机 |
|---|---|---|---|
| `miko_char_at` | 9 | **323** | 逻辑（长度检查 + 有符号转换）+ 一次 `exit` |
| `miko_write_file` | 15 | **28** | 逻辑（打开/写/关）+ stdio |
| `miko_file_exists` | 8 | **19** | 逻辑（stat/FILE 尝试）|
| `miko_str_index_of` | 19 | **7** | **纯逻辑**（唯一 FFI 是 `memcmp`）|
| **合计** | **51 行** | **377 次调用** | |

### 3.1 为什么这四个在一起

**它们共享同一个 FFI 面**：`fprintf`/`fopen`/`fwrite`/`fclose`/`memcmp`。
一个 `extern fn` 声明块就能覆盖全部四个，**不需要为每个函数各发明一套 FFI 用法**。
这是"一个切片"而不是"四个任务"的理由。

### 3.2 `miko_str_index_of` 是这组里最有价值的

它的 19 行里，**唯一的外部依赖是 `memcmp`**，而 `memcmp` 在 Miko 里可以直接用
`char_at` 循环表达（`char_at` 就在同一个切片里）：

```c
if (text[at] == needle[0] && memcmp(text + at, needle, m) == 0)   // C
```

```miko
if char_at(text, at) == char_at(needle, 0) && slice_eq(text, at, needle)   // 目标
```

**⇒ 搬完之后 `memcmp` 这个依赖从它身上消失**，切片内部自洽。这是四个函数里唯一
**搬完就不再需要 FFI 的**。

---

## 4. 为什么排除 `print_*` / `eprint_*` / `run_command`（7 个）

它们的函数体各自只有一句：

```c
void miko_print_i64(long long value) { printf("%lld\n", value); }
void miko_print_str(const char* value) { printf("%s\n", value); }
```

**函数体就是 FFI 调用本身。** 搬到 Miko 只能写成：

```miko
extern fn printf(fmt: string, ...) -> i32;
pub fn print_i64(v: i64) { printf("%lld\n", v); }
```

**多了一层 Miko 包装，一行 C 换成一行 Miko，FFI 调用数量不变，可执行文件不变，
唯一的变化是这行代码所在的文件。** 这不是迁移，是搬家。

**而 `miko_print_i64` 消费量 171，是第二高的** —— 正因如此更要说清：
**"使用量高"和"值得搬"是两个条件，这个函数满足前者、不满足后者。**

> 这与 T94 §3.1 记的先例同形：`miko_vec_header_bytes` 分级是纯计算、**但留在 C 是对的**。
> **分级、使用量、该不该搬，是三个问题。**

---

## 5. 如果其中一个错了，会碎什么

Lead 要求"what breaks if one of them is wrong"。逐个说：

| 函数 | 错了会怎样 | 能否被发现 |
|---|---|---|
| **`miko_char_at`** | **最危险**。它是编译器读 tree 文本的唯一入口；错一位，整个编译器读错自己的 AST。 | **能被发现**：编译器的自我编译会立刻失败（`--self` 或 bootstrap 崩）。但**运行期**的错（越界返回 0 而不是报错）会静默传播。判据必须在 IR 层断言越界分支仍在。 |
| `miko_write_file` | 编译器写出的 `.ll`/`.ast` 截断。 | **能被发现**：`difftest` 每个用例都要编译器写文件。 |
| `miko_file_exists` | `miko.toolchain` 查找失败 → 走回退链接路径 → **表现为"编译器拒绝合法代码"**（`SELF_BACKEND_KNOWN_ISSUES.md` 问题 2 记录过这个坑）。 | **难发现**：这个失败伪装成别的问题。 |
| `miko_str_index_of` | `str_index_of` 返回错位置 → stdlib 的 `split`/`find` 错。 | **能被发现**：stdlib 有 7 处直接调用，且 `difftest` 有 `str_index_of` 用例。 |

**`miko_file_exists` 是四个里最难发现的一个**，因为它的失败形状是已知的误导性诊断。
**如果切片要缩小，我建议从它开始砍，而不是从 `char_at`。**

---

## 6. 我建议**不**在这个切片里做的

1. **不搬 `miko_str_len`**（虽然它是 `pure-computation`、且被 `char_at` 调用）。
   它读 `MikoStringHeader` 布局，搬它需要 C 与 Miko 共享 header —— **那是另一个决定**（T94 §3.1）。
   `char_at` 搬过去之后仍然调 C 的 `miko_str_len`，**这不影响切片成立**。
2. **不动 `miko_runtime_fail`**（`char_at` 越界时要调它）。它自己的分级是 needs-ffi
   （`fprintf` + `exit`），**留在 C**，切片里当外部依赖。
3. **不改生成代码**。`ir_runtime_decls` 的 `declare` 不变 —— 迁过去的函数仍在 C 里，
   只是实现文件换了。**符号名必须一字不改**，否则 T111 会在 `--self` 里报未定义。

---

## 7. 验证计划（每步可停）

| 步 | 内容 | 判据 |
|---|---|---|
| S1 | 只搬 `miko_str_index_of`（最自洽，7 次调用） | `difftest` 三次；T111==0；T93 ≤ 55 |
| S2 | 加 `miko_char_at`（323 次，最高） | 同上 + **bootstrap 必须收敛**（这是 S2 级别的教训） |
| S3 | 加 `miko_file_exists` + `miko_write_file` | 同上 + 三引擎 `file_exists`/`write_file` 用例 |

**S2 是唯一有真实风险的一步**，因为它动的是编译器读自己 AST 的路径。
**S2 之前我会先单独测 `char_at` 的越界行为在三引擎上一致。**

---

## 8. 待 Lead 确认的三点

1. **切片大小 4 个 / 51 行 / 377 次调用** —— 接受，还是先只做 `str_index_of`？
2. **排除 `print_*` 那 7 个** 的判断（§4）—— 这是"搬了等于没搬"，如果你认为这七行仍值得搬（例如为了"没有 C 行数"这个指标），我照做，但要先记下这是指标驱动不是收益驱动。
3. **`miko_file_exists` 是否留在切片内**（§5）—— 它的失败形状最难发现，我倾向砍掉它、放在第二批。
