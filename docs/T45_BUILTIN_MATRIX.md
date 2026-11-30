# T45 — 44 个内建与四个后端的实际集合差

判据（Lead）：**内建清单（44 个）与各后端实际提供的全集差为空，逐条列出差集成员。**

---

## 一、权威清单

`include/miko/Builtins.h:71` — `kBuiltinSpecs`，`std::array<BuiltinSpec, 44>`，并有
`static_assert(kBuiltinSpecs.size() == 44, ...)` 守着（`:118`）。

44 个名字（按表中顺序）：

```
print len input arg_count arg_at char_at substring read_file run_command write_file
file_open file_read file_write file_close file_is_open file_destroy
seed_i64 rand_i64
vec_new vec_push vec_pop vec_set vec_clear vec_reserve
to_string_i64 to_string_f64 to_string_bool to_string_char
str_to_i64 str_to_f64 str_index_of str_contains append_str
sqrt_f64 floor_f64 ceil_f64 round_f64 f64_to_i64
exit eprint file_exists clock_ms mono_ms gc_stat
```

---

## 二、四个后端各自的差集

| 后端 | 提供 | 差集 | 判定方式 |
|---|---|---|---|
| **interp** | 44 / 44 | **∅** | `src/runtime/Interpreter.cpp` 的派发链里有 44 个 `builtinName == "…"` 分支 |
| **cpp-llvm** | 44 / 44 | **∅** | `src/codegen/NativeCompiler.cpp` 的派发链里有 44 个分支 |
| **self** | 44 / 44 | **∅** | `main_ll.miko` 6 个（`vec_*` 六个）+ `codegen_ll.miko` 38 个，**并集 = 44** |
| **codegen_c** | 10 / 44 | **34** | 见 §三 |

**"44/44" 的口径必须说清**：它指**该后端对 44 个名字都有真实分支**，不是"名字在文件里出现过"。
两者的区别不是学究式的 —— 我第一版用 `starts_with_at(trimmed, 0, "name(")` 这种**模式**去搜，
得到 `codegen_c` "缺 37 个、连 `print` 都缺"，而 `print` 显然是被处理的（它发 `printf`），
只是用了另一种写法。**一次模式搜索给出了一张错的差集表，而差集表正是本任务的交付物。**

所以本文件的判定改为**朴素出现计数 + 逐个核对上下文**。抽查两例：

```
interp gc_stat     :115  if (builtinName == "gc_stat") { … throw "the interpreter has no garbage collector"; }
                          —— 按 Builtins.h:115 的契约"拒绝而不是报告另一个量"，这是真实分支
interp run_command :195  if (builtinName == "run_command") { … 真实执行并返回退出状态 }
```

**self 的分工是真实的、不是漏检**：`vec_new/vec_push/vec_pop/vec_set/vec_clear/vec_reserve`
只出现在 `main_ll.miko`（类型检查侧），其余 38 个只出现在 `codegen_ll.miko`（IR 侧）。
两个文件的并集正好 44，无一重复、无一遗漏。

**残留的不确定**：interp 与 cpp-llvm 的 44/44 是"分支存在"级别的证据，不是"每个内建都跑过一次"。
本任务只判"差集是否为空"，分支存在即满足；**逐条跑通属于另一件事**，本文件不下这个结论。

---

## 三、`codegen_c` 的 34 个差集成员，分三层 —— **它们不是同一种失败**

`codegen_c` 不按清单派发内建。它对一次调用的处理分两步，**两步各自会失败，而失败的样子不同**：

### 第 1 层：类型推断表认识，且生成的 C 里有实现 —— **10 个**

```
print  len  input  arg_count  arg_at  char_at  substring  read_file  write_file  exit
```

生成示例（`len`）：`long long r_len = strlen(1);`

### 第 2 层：类型推断表不认识 ⇒ 发出 `unknown` 作类型名 —— **28 个**

```
run_command file_open file_read file_write file_close file_is_open file_destroy
seed_i64 rand_i64
vec_new vec_push vec_pop vec_set vec_clear vec_reserve
to_string_i64 to_string_f64 to_string_bool to_string_char
str_to_i64 str_to_f64 str_index_of str_contains append_str
eprint file_exists clock_ms mono_ms gc_stat
```

生成示例：
```
unknown r_append_str = append_str("s", "s");
unknown r_vec_push   = vec_push(vec_new(), 1);
unknown r_eprint     = eprint("s");
```

**`unknown` 不是一个 C 类型**，所以 clang 报的是 `use of undeclared identifier 'unknown'`
—— **诊断指向一个不存在的类型名，不指向缺失的内建**。

### 第 3 层：推断给出一个类型，但生成的 C 里根本没有这个函数 —— **6 个，全部 f64**

```
sqrt_f64  floor_f64  ceil_f64  round_f64  f64_to_i64  to_string_f64
```

生成示例与 clang 原文：
```
long long r_sqrt_f64 = sqrt_f64(1.0);
error: call to undeclared function 'sqrt_f64'; ISO C99 and later do not support implicit function declarations
```

---

## 三之二、第 2 层的 28 个里，**22 个的实现已经在运行时里了** —— 缺的是名字映射

这一条决定第 2 层"补表"到底有多大，所以单独查了。

`runtime/miko_runtime.c` 里有 **158 个 `miko_*` 函数**。把第 2 层的名字按 `name` / `miko_name` /
`miko_name_*` 去对，**22 个对上了**：

```
run_command  → miko_run_command        file_open    → miko_file_open
file_read    → miko_file_read          file_write   → miko_file_write
file_close   → miko_file_close         file_is_open → miko_file_is_open
file_destroy → miko_file_destroy       seed_i64     → miko_seed_i64
rand_i64     → miko_rand_i64
to_string_i64/f64/bool/char            → miko_to_string_*
str_to_i64   → miko_str_to_i64         str_to_f64   → miko_str_to_f64
str_index_of → miko_str_index_of       str_contains → miko_str_contains
eprint       → miko_eprint_str / miko_eprint_i64
file_exists  → miko_file_exists        clock_ms     → miko_clock_ms
mono_ms      → miko_mono_ms            gc_stat      → miko_gc_stat
```

**⇒ 这 22 个不是"要写实现"，是"要有一张内建名 → `miko_` 名的映射，加上类型推断条目"。**
工作量与"28 个缺口"给人的印象完全不同。

### 剩下 7 个在运行时里也没有

```
vec_new  vec_push  vec_pop  vec_set  vec_clear  vec_reserve    ← vec 家族六个
append_str                                                     ← 但 codegen_c 已有 miko_str_concat helper
```

- **`vec_*` 六个是真的没有**，而它们正好就是 self 里只出现在 `main_ll.miko`（类型检查侧）的那六个 ——
  两个事实指向同一件事：**vec 的低层实现在这个后端没有落点。**
- **`append_str` 不是缺失，是缺一个别名**：`miko_str_concat` 已经是 codegen_c 发射的 19 个 helper
  之一，字符串的 `+` 就走它。

### codegen_c 自己发射的 19 个 helper（这个后端"能调用什么"的真实边界）

```
char_at contains_text find_plus input leading_identifier len lower_expr
miko_char_at miko_input miko_read_file miko_str_concat miko_substring miko_write_file
normalize_expr read_file split_binary_expr struct_literal_to_c substring write_file
```

**19 个 helper + 运行时 158 个 = 这个后端真正能调用的全部。** 一个内建要用起来必须三件事同时成立：
①推断表认识它（给出正确 C 类型）②它或它的 `miko_` 对应物在上述集合里 ③两者类型对得上。
第 2 层全部缺 ①，其中 22 个的 ② 已经满足。

---

## 三之三、**撤回原件**：第一版差集表是错的，留在这里（纪律 187）

第一版我用**模式搜索**内建名，得到的结果是：

```
~~codegen_c 缺 37 个，missing = print, input, run_command, file_open, … （含 print）~~
```

~~**连 `print` 都缺**~~ ← **这一行是错的。** `print` 被正常处理，它发 `printf`，只是匹配的写法不同
（`c_expr_from_line` 里的单独分支，不是 `starts_with_at(trimmed, 0, "print(")`）。

**错在哪**：模式搜索只能找到**用那一种写法**实现的成员。同一个后端里，
`len`/`char_at`/`substring` 走一种写法，`print` 走另一种，`exit` 走第三种
（`exit(9)` 次出现但无 `exit(` 前缀匹配）。**模式越精确，漏掉的写法越多，而漏掉的部分看起来就像"缺失"。**

**这个读数的荒谬程度本身就是信号**：一个语言后端不缺 `print`。**我当时该停在那里。**
改成朴素出现计数 + 读上下文，才得到 §三 那张表。

---

## 四、第 3 层的根因：**`codegen_c` 完全不支持 f64**

```
compiler/codegen_c.miko 里 "f64"   出现 0 次
compiler/codegen_c.miko 里 "double" 出现 0 次
map_type() 的分支只有 i32/i64/long long → long long、bool → int、string → const char*、char → char，
其余 return ty   ⇒ f64 会被原样当成 C 类型名 "f64" 发出去
```

**⇒ 6 个 f64 内建缺失不是 6 个独立缺口，是"这个后端没有 f64"这一件事的 6 个面。**
把它们当 6 条分别修，会得到 6 个仍不能用的函数。

---

## 五、与先前"5 个内建未声明"读数（`append_str` 56 次 / `eprint` 8 / `file_exists` 7 / `run_command` 4 / `str_to_i64` 1）的关系

**那 5 个是第 2 层的子集**，不是另一张清单。原因：

```
一个内建只有在 compiler/*.miko 里被调用过，才可能出现在"未声明"报错里。
第 2 层有 28 个成员，但编译自身源码只用到其中 5 个 —— 所以只见 5 个报错。
其余 23 个同样缺失，只是没有调用者为它们喊出来。
```

**⇒ 用"编译自身源码时的报错数"当内建的缺失数，会低报 28 → 5。** 这正是纪律 177 的形状：
**一个受调用方覆盖面限制的数字，不是全集的数字。**

---

## 六、判据结论

```
interp    差集 ∅            ✓ 满足
cpp-llvm  差集 ∅            ✓ 满足
self      差集 ∅            ✓ 满足（两文件并集 = 44）
codegen_c 差集 34           ✗ 不满足
           ├─ 第 2 层 28 个：推断表缺 ⇒ 发出 "unknown" 类型
           └─ 第 3 层 6 个：生成的 C 里无实现（整族 f64 缺失）
```

**`codegen_c` 的差集不为空，因此 T45 的判据今天不满足。** 两层的修法不同：

- **第 2 层**：补推断表（T39 就是这两张表本身）。补上之后这些内建**仍然未必能用** —— 只解决了类型名，
  生成的 C 里还需要同名实现（`append_str` 之类目前由运行时或本地 helper 提供，须逐个核对）。
- **第 3 层**：要么给 `codegen_c` 加 f64（`map_type` 分支 + 6 个实现），要么把 f64 记为这个后端的
  **能力边界**并写进车道声明 —— 与 43/44 用 `[backends=...]` 声明边界的做法一致。

**两条都不该在 T45 里一起做**：第 2 层是表的完整性，第 3 层是一个缺失的类型。

---

## 七、本文件所有读数对应的产物

```
C++ 驱动     build-vs-llvm/Release/miko.exe  36386816 B  mtime 2026-11-30 09:25:13
self         dist/miko.exe  sha256 64fb730ce55f…  1008128 B  mtime 2026-11-30 09:54:07
C 后端       解释执行 compiler/main.miko，随工作树即时生效
HEAD         d9f2d7d
测量方式     ① 名字计数：对每个内建名在实现文件里做朴素出现计数（不是模式匹配 ——
               早先一次用 starts_with_at 模式搜索，把 print 误判成"缺失"，因为
               它用另一种写法处理；朴素计数避免了这类误判）
             ② 实证：由 Builtins.h 的 arity 与参数类别自动生成一个调用全部 44 个的
               程序 out/t45/probe_all.miko，经 codegen_c 生成 out/t45/probe.c，
               再 clang -fsyntax-only -ferror-limit=0，按诊断原文分组
```
