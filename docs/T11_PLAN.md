# T11 方案：`TUTORIAL.md` 的"信息面"与代码对齐

状态：**方案已裁定（Lead，2026-11-30）**。本文件不含实现代码，未修改 `TUTORIAL.md`、`stdlib/**`、`tests/**`、`src/**`。

**已生效的裁定**（本文件按其执行）：

1. **§15 编号一次定死**：§15 保持「模块和标准库」并重写其内容；「今天保证什么、不保证什么」作为**末尾新增一节**，
   取现有最后一节（`## 23. 学习路线`，`TUTORIAL.md:1097`）之后的下一个号 = **§24**，不占用 §15。
2. **边界节只放指针，不复写矩阵** —— 矩阵的唯一声明处是 `docs/STDLIB_API.md`。
3. **M6 移出本文档队列**，立成 **T19**（编译器缺陷，归 `miko-frontend`，优先级高于所有文档工作）。见 §4.1。
4. **原则**：*能在代码里修掉的，不要写进文档*。只有"今天不打算修"的（如 grapheme cluster）才进文档。
5. 夹具编码：**LF + 无 BOM 的 UTF-8**，且夹具必须**断言自身字节**（详见 `docs/REVERSE_UTF8_PLAN.md` §5.5）。
6. 实现顺序（Lead 修订）：**M2/M3（文档）→ §14/§15 重写 → §24 末尾节**；M6 不在本队列。

## 0. 结论摘要（含对任务前提的两处更正）

1. **§15 不是"缺"，是"存在但失真"**。`TUTORIAL.md:773` 已有一节 `## 15. 模块和标准库`。
   真正的问题是它列的 API 面（`:796-798`）是真实面的 **9 / 57**，且 `core.collections` 整模块未提。
   台账 `docs/TASK_QUEUE.md:88` 对 T11 的描述也是这个（"教程只列 9 个函数，实际 57 个"），不是"缺一节"。
2. **Lead 举的三个例子，今天全部已经不成立**（我逐一验过，见 §1.4；其中第一条我一开始判错了，纠错过程本身是 §4 的方法论教训）。
   这不是巧合：它们都是在 T3 把 `ctest` 与 label 接进 CI 的过程中被顺带修好的。所以 T11 的正确做法不是"把这些字改对"，
   而是**建立一处不会再次失真的机制**（§5、§6）——因为下一批失真会出现在没有门禁盯着的地方，也就是教程正文。

我同意 Lead 对内容的判断（"教程最后一节应该告诉读者边界在哪"），**但不同意把这个内容放进 §15**，
理由见 §2.2 —— 裁定已采纳此结论（放进 §24）。

---

## 1. 现状实测

### 1.1 §15 现在写的是什么

`TUTORIAL.md:796-798` 原文：

```text
core.math    max_i32, min_i32, abs_i32, clamp_i32
core.string  string_len, string_eq, string_concat
core.io      read_line, print_line
```

### 1.2 真实的公开面（统计，非估计）

| 模块 | 文件 | `pub fn` | `struct` | `pub struct` |
|---|---|---|---|---|
| `core.collections` | `stdlib/core/collections.miko` | 16 | 2 | **0** |
| `core.io` | `stdlib/core/io.miko` | 3 | 0 | 0 |
| `core.math` | `stdlib/core/math.miko` | 16 | 0 | 0 |
| `core.string` | `stdlib/core/string.miko` | 22 | 0 | 0 |
| **合计** | | **57** | 2 | **0** |

命令：`Select-String -Path stdlib\core\*.miko -Pattern '^pub fn '`

三处偏差：
* §15 列 9 个，真实 57 个（**覆盖率 16%**）。
* `core.collections`（16 个函数、2 个类型）**完全没有出现在教程里**。
* `core.io` 少了 `eprint_line`；`core.math` 少了 12 个；`core.string` 少了 19 个。

### 1.3 §14 与 §19/§20 的同类失真（比 §15 更严重）

`§14 内置函数`（`TUTORIAL.md:736-738`）原文只列三个：

```text
print(value)
len(value)
input()
```

实际内置 **43 个**（`docs/BUILTIN_SPEC_INVENTORY.md` 表格逐行统计）：

```text
print len input arg_count arg_at char_at substring read_file run_command write_file
file_open file_read file_write file_close file_is_open file_destroy
seed_i64 rand_i64
vec_new vec_push vec_pop vec_set vec_clear vec_reserve
to_string_i64 to_string_f64 to_string_bool to_string_char
str_to_i64 str_to_f64 str_index_of str_contains append_str
sqrt_f64 floor_f64 ceil_f64 round_f64 f64_to_i64
exit eprint file_exists clock_ms mono_ms
```

**覆盖率 3/43。** 一个读者照 §14 学习，会以为这门语言只有三个内置函数。

### 1.4 我核对了 Lead 给的三个例子：三个都已被修好（其中第一条我判错过）

| Lead 的判断 | 实测（2026-11-30） | 结论 |
|---|---|---|
| `tools/bench.ps1` 自称 "These gate CI"，实际未接 CI | **`miko_bench_t1` 已注册为 ctest**（`CMakeLists.txt:1592-1605`，`LABELS perf`），而 CI 的 label 循环含 `perf`（`gate.yml:313`），Windows 与 Linux 两条 lane 都跑 | **已被修好**。纠正见下方"我判错的那一步" |
| `docs/UNINSTALL.md` 写 `<prefix>/install_manifest.txt`，实际在构建目录 | `docs/UNINSTALL.md:57-59` 现在写的是 `<build>/install_manifest.txt`，并自述"**It is written into the build tree, not into the install prefix** — … this paragraph was wrong the first time it was written" | **已被修好**（提交 `1baa443`） |
| `tests/stdlib/example_std_string_case.miko` 注释称"三个引擎上断言值"，而该门禁只在 interp 比 stdout | 该路径**已不存在**；`tests/stdlib/` 现为 9 个用例（`import_string` `import_unused` `len_i64` `prune_*`×4 `vec`）。值断言已按 `docs/STDLIB_API.md:123` 的规则搬到 `tests/diff/48_std_string_case.miko`、`49_std_string_upper.miko`，二者 `[backends=interp,cpp-llvm,self-llvm]` 且由 difftest 真实链接运行后比 stdout | **已被修好**（T3/T18） |

**我判错的那一步，值得写进方法**：我先只 grep `.github/workflows/*.yml` 里的 `bench`，得到 0 命中，就断定"未接 CI"。
实际上 **ctest 是间接接线** —— CI 跑的是 `ctest -L <label>`，而 `miko_bench_t1` 带着 `LABELS perf`，`gate.yml:313` 的
`@('packaging','harness-selftest','perf')` 把它包含进来了。

> **教训：判断"某个检查是否 gate CI"，不能 grep workflow 里的脚本名，必须沿着 `add_test` → `LABELS` → workflow 的 label 列表走完三步。**

`CMakeLists.txt:1575-1578` 自己记着这件事的原貌，措辞比我写得好：

```
# bench.ps1 documents three tiers and says of T1, in its own header, "These gate CI". They
# did not: nothing registered the harness, so the assertion that high performance is real
# rather than claimed ran only when somebody remembered to run it by hand. A gate that is
# not wired is a claim with a test's name on it.
```

顺带纠正我自己上一轮的两个数据（**避免本方案建立在新旧混合的事实上**）：
* `tools/stdlib-diff.ps1` 今天 `10/10 exit 0`，并已在 `gate.yml:207-217` 接入 `ctest -C Release -L p0-stdlib`（含 `Skipped`→抛错）。
* 上一轮我记的 `to_string_char` 在 C++ 原生路径返回非托管字符串（`len()` 得 0、拼接得空、OOM）**已修**。
  今天三引擎实测一致：`len(to_string_char(65))`=`1`、`"" + to_string_char(65)`=`A`、`upper("miko")`=`MIKO`（interp / cpp-native / self-native 三份 stdout 相同）。

### 1.5 教程里完全没有的两件事

| 缺失 | 证据 | 后果 |
|---|---|---|
| **字符串是 UTF-8 字节序列、`len` 数字节** | `TUTORIAL.md` 全文 `char`、`UTF`、`Unicode` 命中 **0 次**；只有 `:1013` 出现"字节"（指 `input()` 上限）。而 runtime 自述 `runtime/miko_runtime.c:2256`："Strings in this language are UTF-8 byte sequences" | 中文用户必然踩 `len("中文")==6`；`reverse("中文")` 产出非法 UTF-8（见 `docs/REVERSE_UTF8_PLAN.md`） |
| **`char` / `byte` 类型** | §8 类型清单（`:338-344`）只有 `i32 i64 f32 f64 bool string void`；`char_at` 返回 `char`，但 `char_at` 本身也没被文档记载 | 用户无法声明 `let c: char`，也不知道 `char` 是 0..255 的字节 |

### 1.6 §19/§20 的两条**可证伪的错误陈述**（今天就错）

**M2：§19 说枚举未实现。** `TUTORIAL.md:980` 声称 `enum`（关键词见 `:977`）只是"词法分析器已经识别"，
"但当前解析器、语义分析和代码生成还没有完整实现它们。因此现在不要在实际程序中使用这些语法"，
并在 `:984` 把"枚举"列入未实现清单。实测（`out/t11-utf8/p7_enum.miko`）：

```
$ miko --run p7_enum.miko
other
red
```

源码用的是 `enum Color { Red, Green, Blue }`、`Color::Green`、`fn name_of(c: Color): string`。**枚举能用，且能作参数类型。**
（另有多条 `tests/diff` 用例与 `examples/enums.miko` 在跑，`parseEnum` 位于 `src/parser/Parser.cpp:281-308`。）

**M3：§20 说 LLVM 原生编译没有数组越界检查。** 这句话在教程里出现**两次**：`TUTORIAL.md:1014`（§20 限制清单）
与 `TUTORIAL.md:443`（数组章节，"越界访问属于未定义行为"）。实测（`out/t11-utf8/p8_bounds.miko`，`a[5]` 越界取 `[1,2,3]`）：

```
$ miko --run p8_bounds.miko
error: array index out of bounds
$ ./p8_bounds.exe            # cpp-llvm 经 clang+gcc 链接后运行
runtime error: array index out of bounds
exit=1
```

**有检查，两个引擎都有。** 这句话会让用户以为可以靠越界读取做"快速脏读"，是危险的反向指导。

### 1.7 M2/M3 的证据固化：两条都已有权威用例，不需要新写

结论先说：**M2 与 M3 都不需要新建用例 —— 仓库里已经各有一条权威用例在断言"代码的行为"，
而教程说的是相反的话。** 所以这两条的修法是**只改文档**，并且改完能被既有用例守住。

**定向实测读数（2026-11-30，Lead 授权只跑这三条，非全量）** —— 这一节的主张是**读数**，不是从台账推断：

```text
$ pwsh -NoProfile -File tools/difftest.ps1 -RepoRoot . -Filter 13_enums
difftest: known-defect ledger=.../tools/known-defects.psd1 (2 entries)

Case     Interp Cpp Self Status
----     ------ --- ---- ------
13_enums ok     ok  ok   pass
difftest: 1 pass, 0 known, 0 fail, 0 env-unready  (1 cases)
exit=0

$ pwsh -NoProfile -File tools/difftest.ps1 -RepoRoot . -Filter 32_bad_enum_member
Case               Interp Cpp    Self   Status
----               ------ ---    ----   ------
32_bad_enum_member reject reject reject pass
difftest: 1 pass, 0 known, 0 fail, 0 env-unready  (1 cases)
exit=0

$ pwsh -NoProfile -File tools/difftest.ps1 -RepoRoot . -Filter 10_array_bounds
Case            Interp Cpp   Self  Status
----            ------ ---   ----  ------
10_array_bounds fails  fails fails pass
difftest: 1 pass, 0 known, 0 fail, 0 env-unready  (1 cases)
exit=0
```

**这三份输出的意义**（逐条读，不合并成一个"都绿了"）：

* `13_enums` 三引擎 **`ok`**：枚举不是"仅被词法识别"，三个后端都能编译并打印正确成员名。
* `32_bad_enum_member` 三引擎 **`reject`**：成员检查是**真的在跑**并且拒绝得对 —— 这条堵住了"枚举只是能解析、检查很松"的辩解。
* `10_array_bounds` 三引擎 **`fails`**：三引擎都**先编译成功、再在运行期失败**，这正是 `.error` 语义
  （`tools/difftest.ps1:18-20`）要求的形状。**如果越界没有检查，这里不会出现 `fails`，而会在 `Cpp`/`Self` 列出现 `diff`（打出一个值）。**

`env: control: compiler -> clang -> binary -> run: ok` 这行在三次输出里都出现，所以这不是"环境未就绪被算成通过"
（`ENV_UNREADY` 的六种 `Kind` 见 `tools/difftest.ps1:46-47`）。**读数可信的前提是这条控制行**，我在报告里保留它是为了这个。

| # | 权威用例 | 它断言什么 | 机制 | 如果代码回退会怎样 |
|---|---|---|---|---|
| **M2** | `tests/diff/13_enums.miko` + `13_enums.expected`（`red`/`green`/`blue`） | 枚举可用、成员值正确、能打印 | 正例：三引擎 stdout 必须逐字相同 | 枚举若回退成"仅词法识别"，三条引擎都在编译期拒绝 → 判 `REJECT` → **红**（实测今天 `ok/ok/ok`） |
| **M2⁻** | `tests/diff/32_bad_enum_member.miko` + `.reject` | 不存在的枚举成员必须被拒 | 负例：前置拒绝 | 若枚举成员检查失守 → `ACCEPTED` → **红**（实测今天 `reject/reject/reject`） |
| **M3** | `tests/diff/10_array_bounds.miko` + `.error`（0 字节标记）+ `.expected`（空） | 越界访问必须**编译通过、运行期失败**并给出诊断 | `.error` 标记（`tools/difftest.ps1:18-20`）：三引擎都要能编译，然后以非零退出 + stderr 非空 + stdout 匹配 | 若越界检查被移除，程序会打印一个值（stdout 不匹配）或崩溃且 stderr 为空（`NOMSG`）→ **红**（实测今天 `fails/fails/fails`） |

`10_array_bounds.miko` 的内容与我在 §1.6 用的探针**逐字同形**：

```miko
fn main() {
    let a = [1, 2, 3];
    let i = 5;
    print(a[i]);
}
```

**这两条用例都不在台账里**（`tools/known-defects.psd1` 只有 `module_private_error`、`module_alias_error` 两条，都是 `self`/`ACCEPTED`），
且**本文上方已给出定向实测的 `pass` 读数**。也就是说：**"越界有检查"这件事已经被一条实测通过的用例钉住，
而 `TUTORIAL.md:1014`/`:443` 说没有。** 文档是被自己的测试套件反驳的，这是最干净的固化形态。

**两条诚实标注**：

1. **读数的作用域**：上表三份读数只覆盖 `13_enums`、`32_bad_enum_member`、`10_array_bounds` **三条用例**。
   它们证明的是"**这三条**今天在三个引擎上按预期通过"，**不**代表 `tests/diff` 其余 47 条、更不代表全量门禁的状态
   —— 后者按 Lead 的约束没有跑，且树上有另两个席位的在飞改动。
2. **`.error` 不断言失败原因**（`tools/difftest.ps1:70-75`：只断言"失败且说了话"，不比 stderr 文本）。
   所以 M3 的用例证明的是"**发生了运行期失败**"，而不是"因为越界"。对一个有越界检查的实现两者等价，
   但**更严的写法**（若将来要加固）应按 `tools/difftest.ps1:90-95` 的规矩：把界内访问的事实先打到 stdout，
   让"没有检查的实现"在 stdout 上就露出来，而不是靠 stderr 非空。这条只是加固建议，不是 M3 的前置条件。

**关于 `substring` 的"未复现分歧"，措辞按 Lead 的裁定收紧**：我按 `substring("abc",1,100)`、`("abc",3,5)`、`("abc",0,0)`
三种输入在三个引擎上测过，**结果一致**（`bc` / 空 / 空）。这是"**我测过的这三种输入上一致**"，
**不是**"这里没有分歧" —— 未测输入没有被这句话覆盖。同类收紧适用于本文所有"实测一致"的表述。

---

## 2. §15 应该写什么

### 2.1 我同意的部分

教程的收尾应当回答"边界在哪"，而不是再教一个语法 —— 这个方向对。理由不是风格，而是**用户的失败模式**：
读完一篇教程的人，失败几乎总发生在"文档没说这不行"的地方，而不是"语法没学会"。语法有编译器报错兜底，
边界没有。**一份不写边界的教程，把最贵的那类错误留给用户自己去撞。**

### 2.2 我不同意的部分：这个内容不该放在 §15

三条理由：

1. **位置错了。** §15 在 `## 14. 内置函数` 与 `## 16. 作用域` 之间，读者此刻还没写过第一个完整程序。
   而"引擎差异"只有在**决定用哪个引擎**、或**编译产物行为不对**时才需要。放在 §15，需要它的人（已经在编译的人）
   早翻过去了；不需要它的人（还在学 `let`）读了也留不住。Lead 的原话是"教程的**最后一节**应该告诉读者边界在哪"——
   按这个意图，它就该是**末尾新增的一节**，而不是 §15。
2. **会和 `docs/STDLIB_API.md` 形成第二份真相。** 那份文档已经在 136 行里把"能力边界 vs 缺陷"、
   `backends=` 元数据、`UNEXPECTED-PASS` 语义讲清了，并且**声明自己是唯一声明处**（`STDLIB_API.md:3`）。
   在教程里复写一份矩阵，等于给自己造一个会漂移的副本 —— 本任务存在的理由就是消灭这种副本。
3. **§15 有它自己的活没干。** 真实公开面 57 个函数、2 个类型、`import` 的两种形式、包的查找顺序，
   这些是"模块和标准库"必须讲的东西，而现在是 9 个函数。把 §15 让给边界矩阵，这活就没人干了。

### 2.3 我的建议（分工，已按裁定定稿）

| 位置 | 内容 | 与现状的关系 |
|---|---|---|
| §8 补一段 | 字符串是 UTF-8 字节序列；`len`/`char_at`/`substring` 的单位是**字节**；`char` 是 0..255 的字节 | **新增**。这是类型章节该说的话，放到最后去说太晚 |
| §14 重写 | 43 个内置按类别分组（I/O、字符串、转换、数学、随机、时间、vec、进程），每组一句用途 | **替换** 3 个函数的清单 |
| §15 重写 | 真实的模块面（4 模块 / 57 函数 / 2 类型）+ `import` 两种形式 + 包查找顺序 + **指向 `docs/STDLIB_API.md` 的一句话** | **替换** 9 个函数的清单 |
| **§24 新增** | "今天保证什么、不保证什么"：引擎差异（**只放指针**）+ 静默错误区 + 变更纪律 | **新增**，排在 `## 23. 学习路线`（`:1097`）之后 |

**编号已定死**（裁定一）：§15 保持「模块和标准库」，§24 承载边界内容，不占用 §15 的号。
现有末节是 `## 23. 学习路线`（`TUTORIAL.md:1097`，全文 1112 行），故新节为 **§24**。
若此后有人再插入新节，**只许改 §24 之后的号，不许再动 §15**。
而 §14 本身已经有 43 个内置要讲。**我建议保留 §15 的语义、把边界放末尾，并把编号问题在评审时定死。**

---

## 3. 新增末节的大纲（每节：标题 + 一句话要点）

> 假设插在 `## 23. 学习路线` 之后，成为 `## 24`。以下只有标题与一句话，不进正文。

### 24. 今天保证什么、不保证什么

- **24.1 三个引擎与它们的差别** —— 同一份源码可以走解释器、C++ LLVM、自举 LLVM，三者**不保证**同样可用；
  一张表说明哪个引擎能用什么，并指向 `docs/STDLIB_API.md`（唯一声明处），教程不再复写矩阵。
- **24.2 你今天可以依赖的事** —— 三引擎输出逐字节一致（difftest 保证）、静态错误带 `file:line:col` 与插入符、
  自举编译器相邻代固定点；这些是"被门禁钉住的承诺"，不是宣传。
- **24.3 能力边界（不是缺陷）** —— `vec<T>` 在自举后端不可用是**决定**（路线 c），`gc_stat` 在解释器拒答是
  因为解释器没有回收器；两者的共同点：**声明在文档里、可被用例证伪**，用户可以据此选引擎。
- **24.4 已知缺陷（会修）** —— 与边界分开：有 owner、有清除任务、修好后用例转绿；
  指向 `tools/known-defects.psd1` 与 `docs/MATURITY.md`，并说明"转绿"和"覆盖面变宽"在数字上长得不一样。
- **24.5 静默错误区（最该先读的一段）** —— 会**不报错地给出错误数据**的行为清单：`vec<struct>` 在 cpp-llvm
  当前被拒（而不是静默坏掉，这是有意的）、`reverse` 的字节语义（见下一条）、GC 降级模式；
  判据是"宁可拒绝不可静默错"。
- **24.6 字符串是字节，不是字符** —— `len("中文")` 是 6；`char_at` 给一个字节；
  哪些函数按**字节**（`len`/`char_at`/`substring`/`pad_*`）、哪些按**码点**（`reverse`）、`reverse_bytes` 是显式字节版；
  指向 `docs/REVERSE_UTF8_PLAN.md` 的结论。
  **排序约束**：本条描述的是 `reverse` 修好之后的语言。若 §24 先于 `reverse` 的修复发布，本条必须写成当时的真实状态，
  否则就是我在自己的文档里制造 M2/M3 那类"文档说 A、代码是 B"。**要么等修复，要么按现状写并标注 §24.4 指向台账。**
- **24.7 包与工程组织** —— `packages/<name>/src/*.miko` 的查找顺序、`import` 的两种形式、包的解析优先级，
  以及"没有包描述文件"这一现状。**不写 M6**：T19 是要在代码里修掉的缺陷，不把缺陷写进教程（裁定四）。
  若 §24 发布时 T19 仍未修，由 §24.4 指向台账承担说明责任，而不是在教程里教用户绕开。
- **24.8 这份文档怎么才算对** —— 教程里每条断言都应指向一个可执行用例；没有用例的断言视为注释；
  文档与代码冲突时以用例为准，并开票修文档。

---

## 4. `docs/` 与代码不符之处（逐条：位置 + 正确说法 + 验证方式）

> 只列**今天仍然错**的。已修的（bench.ps1 的 CI 接线、UNINSTALL 的 manifest 路径、example_std_string_case 的位置）
> 在 §1.4 说明，不重复计入。**下表全部集中在 `TUTORIAL.md` 里** —— 这不是我挑的，是筛完之后剩下的：
> 门禁盯着的文档（`STDLIB_API.md`、`MATURITY.md`、`UNINSTALL.md`）已经被对齐，而教程没有门禁盯着。

| # | 位置 | 现在的说法 | 正确的说法 | 验证方式 |
|---|---|---|---|---|
| **M2** | `TUTORIAL.md:976-984`（§19） | `enum` 仅被词法识别，"解析器、语义分析和代码生成还没有完整实现"，"现在不要在实际程序中使用"，`:984` 把"枚举"列入未实现清单 | **枚举已可用**：`enum Color { Red, Green, Blue }`、`Color::Red`、可作参数类型与比较 | `miko --run out/t11-utf8/p7_enum.miko` → `other` / `red`；`src/parser/Parser.cpp:281-308` |
| **M3** | `TUTORIAL.md:1014` 与 `:443` | "LLVM 原生编译当前还没有数组越界检查"，`:443` 进一步说"越界访问属于未定义行为" | **有检查**，interp 与 cpp-llvm 都报错并以非零退出 | `p8_bounds.miko`：interp `error: array index out of bounds`；cpp-native `runtime error: array index out of bounds`, exit 1 |
| **M4** | `TUTORIAL.md:736-738`（§14） | 内置只有 `print` `len` `input` | **43 个**（`docs/BUILTIN_SPEC_INVENTORY.md`） | 该表逐行统计：`^\|\s*`(\w+)`` → 43 |
| **M5** | `TUTORIAL.md:796-798`（§15） | 3 模块 9 个函数；无 `core.collections` | **4 模块 57 个 `pub fn` + 2 个 `struct`**；`core.collections` 16 个函数 | `^pub fn ` 计数：16/3/16/22 |
| **M7** | `TUTORIAL.md:996-1005`（§20） | "已经验证可编译"列 8 个 examples | `examples/` 实有 **43 个** `.miko`；该清单既旧又未说明验证方式 | `(Get-ChildItem examples -Filter *.miko).Count` → 43 |
| **M8** | `TUTORIAL.md:338-344`（§8） | 基础类型只有 7 个，无 `char`/`byte` | `char`（0..255 字节）与 `byte` 都是真实类型；`char_at` 返回 `char`。且全文 `char` 命中 0 次，`char_at` 无任何记载 | 全篇 grep `char` → 0；`Interpreter.cpp:149-162`、`src/codegen/NativeCompiler.cpp` 的 `TypeKind::Char`/`Byte` |
| **M9** | `TUTORIAL.md` §8.4 | "字符串支持常见转义" 仅示例 `\n`、`\"`、`\\` | 实际支持 `\n` `\t` `\xHH`（两位十六进制）；**不支持 `\u{...}`**，实测 `invalid token` | `src/lexer/Lexer.cpp:19-24`、`:333-359`；`out/t11-utf8/p3_proto.miko` 曾因 `\u{301}` 报 `invalid token` |
| **M10** | `tests/diff/*.reject`（8 个，各 25 字节） | `tools/difftest.ps1:16`/`:18` 与 `:158-159` 都称标记文件是 **empty file** | 8 个 `.reject` 实际含一行 `rejected by every engine`；harness **只 `Test-Path`**（`:648-649`），内容从未被读取 —— 无功能影响，但注释与事实不符，且那句有用的说明被丢掉了 | `Get-ChildItem tests\diff\*.reject \| ? Length -gt 0` → 8 个；`difftest.ps1:648-649` 只判存在 |

**为什么这张表比 §15 本身更有价值**：M2、M3 是**反向指导**（照做会写错程序）。这类错误的共同点是：
**读者无法通过"再读一遍"发现它** —— 只有跑一次才知道。

注意 M1 的缺位：Lead 提的第一类（instrumentation 谎言：自称 gate CI 却没接线）**今天在仓库里已经找不到活例**，
因为 `ctest` + label 把这类东西一个个接上了。这不等于以后不会再有，只说明**这一类已经被门禁机制本身治住了**；
没被治住的是教程正文，因为它没有对应的门禁。这正是 §6 判据 1、2 要补的东西。

**M6 已移出本表**：它不是文档失真，是编译器缺陷，立成 **T19**，见 §4.1。

### 4.1 T19（原 M6）：self 拒绝字符串路径 import，却报告成功

**裁定**：归 `miko-frontend`，**优先级高于所有文档工作**；本席位移出队列，只在本文件记录验收要求。

**现象（实测，三路对照）**——用例 `out/t11-utf8/mod/main_rel.miko`：

```miko
import "helper.miko" as helper;
fn main() { print(helper.greeting()); }
```

| 引擎 | stdout/stderr | exit | 产出 |
|---|---|---|---|
| interp | `from-helper` | 0 | — |
| cpp-llvm | `from-helper` | 0 | 合法 IR，链接后运行正确 |
| **self-llvm** | `miko: cannot find module '"helper.miko"'` **然后 `success`** | **0** | **非法 IR** |

三条独立事实，任何一条单独都是缺陷：

1. **报错文本暴露了根因**：`'"helper.miko"'` 带引号 —— 自举前端把**字符串路径当成了点分标识符**去解析
   （`compiler/main_ll.miko` 的 `imp_resolve`/`imp_gather` 把带引号的原文直接拼进点分路径）。
2. **失败后仍然宣布成功**：`print("success")` 且 `exit 0`。一个编译器在拒绝输入之后报告成功。
3. **产出了非法 IR**：报错路径继续写 `<prefix>.ll`，里面是被调用却没有定义的符号。

**与 T18 的关系**：同族（静默），但**更严重**。T18 至少编出了一个能跑的程序（跑错）；
T19 是**编出了一个不存在的东西还报告成功** —— 用户拿到的是"成功"+"不可链接的产物"，错误暴露点被推迟到链接期，
且链接期的报错指向 IR，而不是指向用户那行 `import`。

**验收要求（裁定给的四条，实现归前端）**：

1. self 必须**要么解析字符串路径 import，要么响亮失败** —— 不许"半懂不懂地继续"；
2. **不许在失败后打印 `success` / `exit 0`**（这条独立于第 1 条：即使决定不支持，也必须失败）；
3. **不许产出非法 IR** —— C++ 侧有 `verifyModule` 级别的校验，self 侧要有等价物，或用 `llvm-as` 兜底；
4. **红证据必须记录三条**：`success` 字样、`exit 0`、IR 非法（`clang -c` / `llvm-as` 拒绝），三条都要落到用例输出里。

**红用例形态建议**（供前端席位参考，本席位不实现）：
`tests/diff` 一条正例（三引擎都必须打印 `from-helper`）+ 一条 `10_array_bounds` 式的失败用例
（若最终决定不支持，则用 `.reject` + 断言"不得 `success`"）。**关键是第 4 条常被漏掉**：
只断言"退出非零"是抓不到今天的 bug 的，因为今天它**退出零还打印 success**。

### 4.2 实例：改文档前必须逐条核代码（Lead 要求保留的自省）

`§19` 的"未实现"清单当时是这样：

```text
- 枚举
- `else if` 专门语法
- 函数重载
- 泛型
- 类
- 闭包
- 异常
```

**如果按"这些看起来都还没做"的印象一次性删掉，我会把唯一正确的那几条也一起删掉。** 逐条核过之后才是这样：

| 项 | 核法 | 结果 | 处置 |
|---|---|---|---|
| 枚举 | `tests/diff/13_enums` 定向 difftest | **ok/ok/ok**，且 `enum Color{...}`+`Color::Red` 实测可作参数类型 | **删**（已实现） |
| `else if` 专门语法 | 写 `if/else if/else` 实测 + `tests/diff/06_else_if` 在跑 | 输出 `two`，**可用** | **删**（已实现） |
| 函数重载 | 同名两个 `fn f` 实测 | `error: function 'f' is already declared` | **保留** |
| 泛型 | `src/parser/Parser.cpp` 搜 `KwGeneric`/`template` | 0 命中；`vec<T>` 是内置类型 | **保留**（并加注"`vec<T>` 不算用户泛型"） |
| 类 | `Lexer.cpp` 关键字表（`:585-602`）+ Parser | `class` 连关键字都不是，0 命中 | **保留** |
| 闭包 | 同上搜 `lambda`/函数值 | 0 命中 | **保留** |
| 异常 | 同上搜 `try`/`catch` | 0 命中 | **保留** |
| **`extern`**（不在上述清单，在 `:976`） | `Lexer.cpp:599` 有条目；`Parser.cpp` 搜 `extern` **0 命中**；实测 `extern fn f();` | `error: expected declaration` | **保留，且不可删** |

**最后一行是这次自省的要点**：`extern` 与 `enum` 在原文里**并排出现**在同一个"词法器已识别"代码块里（`:975-978`）。
如果按"同一个块里的东西一起处理"的直觉，删 `enum` 时会把 `extern` 一起删掉 —— 而 `extern` 恰恰是真没实现的那一个。
**同一个列表里的两项，状态可以相反；"列在一起"不构成"状态相同"的证据。**

**教训写进流程**：改任何"未实现/不支持/仅识别"的断言，逐项落到三种证据之一 ——
① 一条能跑/能拒的用例；② 解析器或词法器里的代码位置；③ 一次实测输出。**凭印象的清单，改一次就会引入新错。**

### 4.3 同族残留全局扫描（Lead 条件④）

按裁定对 `TUTORIAL.md` 全文扫描"未实现/不支持/不要使用/仅词法"一族措辞（`Select-String -Pattern '还没有|暂不支持|未实现|不要使用|仅词法|不支持|无法|不能|尚未|暂未'`），
10 条命中逐条核实：

| 位置 | 原文（节选） | 核实方式 | 处置 |
|---|---|---|---|
| `:240` | 原生编译时，`main` 当前不能带参数 | 实测 `fn main(argc: i64)` → `error: function 'main' called with wrong number of arguments` | **保留** |
| `:419` | `"age=" + 18` 暂不支持（两边必须都是 `string`） | 实测 `"a" + 1` → `error: operator '+' cannot be applied to 'string' and 'i32'` | **保留** |
| `:474` | 当前还不支持字段赋值，例如 `point.x = 1;` | 实测多行声明下 `p.x = 10;` → `error: expected ';' after expression, got Equal` | **保留** |
| `:736` | 当前不支持默认参数、可变参数、函数重载 | 默认参数实测 → `expects 2 argument(s), got 1`；重载实测 → `already declared` | **保留** |
| `:860` | `y` 只在 `if` 的块中有效 | 语言作用域规则，非能力断言 | **保留** |
| `:980` | ~~词法器识别 extern 与 enum，都未实现~~ | difftest + 实测（§4.2） | **已改**：只留 `extern` |
| `:1010` | 当前也还没有实现：枚举 / `else if` … | 同上 | **已改**：删掉枚举与 `else if` 两项 |
| `:1013` | 泛型（`vec<T>` 是内置类型…） | Parser 0 命中 | **保留**（新增该行，把边界说清） |
| `:1038` | 字符串拼接暂不支持字符串和数字自动拼接 | 实测 `"a" + 1` 被拒 | **保留** |
| `:1014`→**已删** | LLVM 原生编译当前还没有数组越界检查 | `10_array_bounds` 定向 difftest `fails/fails/fails` + 实测 | **删**（M3，与 `:443` 是同一断言的第二处） |
| `:443` | 解释器会检查越界；原生还没有越界检查 | 同上 | **已改**为"两者都检查，措辞不同" |

**M3 掉了两次**（`:443` 与 `:1014`），这是 Lead 指出的"同一断言多处复述"的实例：删一处留一处比不删更坏，
读者会把两处矛盾读成"两种情形"。**全文只留一处权威表述，其余处只能是指针。**

**扫描中发现的一条观察（不是文档错误，不进改动）**：单行 `struct P { x: i64 }` 解析失败
（`expected ';' or ',' after struct field`），而 `enum Color { Red, Green, Blue }` 不需要尾分隔符。
教程 §8.6 用的是 `x: i32;` 分号多行写法，**原文可跑通**（实测输出 `10/20/30`），所以文档没写错。

### 4.4 独立发现 F1：`struct` 与 `enum` 的尾分隔符规则不同（交给前端席位裁）

**不写进文档**。理由是裁定四：能在代码里修掉的不进文档；而这条今天**连"该不该修"都还没有依据**。

| 项 | 实测 | 证据 |
|---|---|---|
| `enum Color { Red, Green, Blue }` | **通过**，三引擎输出 `red`/`blue` | `tests/diff/13_enums` 定向 difftest `ok/ok/ok`；§9.2 实测 |
| `struct P { x: i64 }`（单行，无尾分隔符） | **失败**：`expected ';' or ',' after struct field, got RightBrace` | 实测 `out/t11-utf8/p21_struct1line.miko` |
| `struct Point { x: i32; y: i32; }`（分号分隔） | **通过** | 教程 §8.6 原文实测 `10/20/30` |

**为什么算"不一致"而不是"两种语法各自的规定"**：两者都是花括号声明、都用标识符成员、都在同一个类型系统里，
但一个允许最后一个成员后直接 `}`，另一个不允许。从别的语言过来的人写 `{ x: i64 }` 是最自然的写法，
撞上的是一个只说"expected ';' or ','"的错误 —— 报错文本描述的是解析器期待什么，没有告诉用户"这是本语言的规则"。

**明确不下的结论（重要）**：这是**解析器细节**（顺手写成"要求分隔符"）还是**刻意的语法设计**（成员列表必须显式终止），
**今天没有依据判断**。可能的设计依据（例如"允许将来加字段默认值/属性，所以要求终止符"）我在仓库里没找到成文说明，
也不去猜。**这条需要前端席位给出裁定**，处置归 T9（类型系统规格）或前端任务。

**给后继者的提醒**：如果最终判定是"解析器细节"，修的方向是让 `struct` 也接受 `}` 收尾；
如果判定是"刻意设计"，那 `enum` 反而应与 `struct` 对齐（否则两个声明形状不一致，才真正需要写进文档）。
**在裁定之前，两侧都不许改** —— 单边改动只会把不一致挪个位置。

---

## 5. 与 `docs/STDLIB_API.md` 的分工（防止第二份真相）

| 文档 | 回答什么 | 不该出现什么 |
|---|---|---|
| `docs/STDLIB_API.md` | **某能力在某引擎上可不可用**（唯一声明处，含 `backends=`/`UNEXPECTED-PASS` 语义） | 教学示例、函数用法 |
| `TUTORIAL.md` §15 | **怎么用**：模块怎么导入、真实函数面、命名与单位约定 | 引擎矩阵（只放一句指针 + 一个"见另一文档"的超链接） |
| `TUTORIAL.md` §24 | **边界在哪**：指向上两者的导航 + 静默错误区 + 变更纪律 | 复制粘贴的矩阵行 |
| `docs/MATURITY.md` | **今天的质量读数**（数字 + 变化解释） | 教学 |
| `tools/known-defects.psd1` | **待修缺陷台账**（owner + 清除任务） | 能力边界（永不清除） |

一句话规则，建议直接写进 §24.8：**"同一事实只允许有一处权威表述；其余处只能是指针。"**

---

## 6. 验收判据（能红）

T11 的完成定义不该是"§15 看起来对了"（那不可判）。三条可执行判据：

1. **文档里的每条断言都能指向一个用例，且该用例真的存在并被执行。**
   判据形态：给每个 `TUTORIAL.md` 的代码块加稳定标记（或维护一张 `示例 → 用例` 的映射表），
   门禁检查"映射表里的每个用例路径都存在且属于 difftest/ctest 的收集范围"。
   **能红的构造**：故意把某条映射指向不存在的文件 → 门禁必须失败（与仓库既有的 `UNEXPECTED-PASS`/`STALE-LEDGER` 同一思路：
   声明过期要判红）。
2. **函数清单与实际导出面一致，且不一致时门禁失败。**
   判据形态：把 `^pub fn ` 的实际计数与 §15 的清单条目数比对，或直接由 `docs/BUILTIN_SPEC_INVENTORY.md` + stdlib 导出
   生成清单片段，文档引用生成物而非手写。
   **能红的构造**：在 `stdlib/core/math.miko` 加一个 `pub fn` 而不改文档 → 门禁失败。
3. **M2/M3 这类"反向指导"不新建用例 —— 它们已有权威用例。**
   * M2：`tests/diff/13_enums.miko`（正例，`red`/`green`/`blue`）+ `32_bad_enum_member.miko` / `.reject`。见 §1.7。
   * M3：`tests/diff/10_array_bounds.miko` + `.error`（0 字节标记）——"编译通过、运行期失败"由标记语义钉住。
   * **两条都不在台账里**（`known-defects.psd1` 只有 `module_private_error`、`module_alias_error`），按台账语义**期望绿**。
   **能红的构造**：让枚举成员检查或越界检查失效 → 上述用例分别转 `REJECT`/`DIFF`。
   **因此 M2/M3 的修法只是改文档**：代码侧的证据已经存在且被门禁执行，文档是被自己的测试套件反驳的。
4. **第四步（§8.4 字节语义）改完后：字节语义的解释全文只能出现一次。**
   判据形态：`grep -c 'UTF-8 字节序列\|字节，不是字符' TUTORIAL.md` 之类的计数，**权威处 1 次 + 其余为指针**。
   **为什么单列为判据**：M3 出现两次（`:443` 与 `:1014`）就是同一句话被复述的结果 ——
   **复述不是强调，是两份会各自漂移的副本**。这一条把"只留一处权威表述"从口号变成可数。
   **能红的构造**：在原处补第二份解释 → 计数变 2 → 门禁失败。
   **债务状态：已销账（第 4 步，2026-11-30）**。之前 §14.2 就地承担字节说明，因为 §8.4 还没有该内容 ——
   那是有意的技术债，不是遗漏，理由是"§14.2 不能指向一个还不存在的小节"。
   第 4 步给 §8.4 补上权威段后，§14.2 与 §14.8 同日改为指针，债务清除。
   **保留这段记录的原因**：下一个人看到 §14.2 只有指针，会问"为什么这里不讲"，答案在这里；
   而如果只删掉债务标记、不留"当初为什么那样做"，同样的取舍下次会被重新发明一遍（或者更糟：被当成疏漏补回去）。
   **销账后的实际形态**：权威 1 处（§8.4）、指针 2 处（§14.2、§14.8）。
   **判据 4 的三类"看起来违规但应当保留"**（否则下一人跑 grep 会误判）：
   | 形态 | 例子 | 为什么保留 |
   |---|---|---|
   | 逐函数的单位标注 | §14.2 表格里的"返回**字节**数""第 `i` 个**字节**" | 这是**函数的属性**，不是总则复述。判据 4 管"解释出现几次"，不管"某个函数用什么单位" |
   | 不同事实里的同一个词 | §14.1 `input` 单次最多 4096 **字节**；§20 同一条 | 那是**缓冲区上限**，与字符串的单位无关 |
   | 缺陷登记 | §24.4 里 `reverse` 的字节语义 | 缺陷的家是缺陷清单。它说的是"这个函数坏了"，不是"字符串按字节算" |

**明确不接受的判据**：文档 diff 走过、字数增加、`markdownlint` 通过。这些都不能证明"文档说的是代码做的事"。

---

## 7. 风险

| # | 风险 | 影响 | 应对 |
|---|---|---|---|
| R1 | **文档在飞**：过去 12 小时里 `UNINSTALL.md`、`MATURITY.md`、`STDLIB_API.md`、`TASK_QUEUE.md` 都在改；本方案写作过程中 Lead 提的三个例子全部落地修复，其中一条我判错过 | 高（本方案可能一落地就部分过期） | 实现前先 `git log --since` 复核 §4 的全部条目；声称任何数字都先重跑对应命令。**判断"是否 gate CI"必须走 `add_test` → `LABELS` → workflow label 列表三步**（§1.4 教训） |
| R2 | **与 `docs/STDLIB_API.md` 重复表述导致漂移** | 高 | §5 的分工表 + §24.8 的"唯一权威"规则；§24 只放指针 |
| R3 | **§14 的 43 个内置逐个写会重新失真** | 中 | 从 `BUILTIN_SPEC_INVENTORY.md` 生成，不手写；加 §6 判据 2 |
| R4 | **编号被后来者再次搅动**（裁定一已定死：§15 不动，边界进 §24） | 低 | 已定死；若须插入新节，只许改 §24 之后，不许再动 §15。**不许边写边改** |
| R5 | **UTF-8 示例进入教程后，Windows 控制台显示乱码**，被误当成文档错 | 中 | 教程里的字节示例一律给 hex（如 `E4 B8 AD`）+ 说明"控制台代码页可能显示异常，字节是对的" |
| R6 | 教程变长后读者不读 | 低 | §24 每节 ≤ 5 行，矩阵全部指向 `STDLIB_API.md` |
| R7 | **§24 与 `reverse` 修复的先后**：§24.6 描述的是修好之后的语言；若 §24 先发布，它会在发布当天就是错的（正是 M2/M3 那种形态） | 中 | §24.6 已写排序约束：要么等修复，要么按现状写并标注 §24.4 指向台账 |
| R8 | **把 T19 写进教程**的诱惑：T19 是"今天不可用"的真实限制，很容易被写成"注意：自举引擎不支持相对路径 import" | 中 | 裁定四禁止。能在代码里修掉的不进文档；由 §24.4 指向台账承担说明责任 |

---

## 8. 边界声明与建议的首个实现步

- 本轮**只写了 `docs/REVERSE_UTF8_PLAN.md` 与 `docs/T11_PLAN.md`**；未改 `TUTORIAL.md`、`stdlib/**`、`tests/**`、`src/**`，
  未重建任何二进制，未跑全量门禁（只用现有二进制做单点观测）。观测脚本与产物在 git-ignored 的 `out/t11-utf8/`。
- **实现顺序（按裁定六，Lead 修订）**：
  1. **M2 + M3**（文档，会让人写错程序）—— 先改这两处；它们的证据已固化在既有用例里（§1.7），**不需要新建用例**。
  2. **§14 重写 + §15 重写**（由 `BUILTIN_SPEC_INVENTORY.md` 与 stdlib 导出生成，不手写）。
  3. **§24 新增** + §8 的字节语义补段（`docs/REVERSE_UTF8_PLAN.md` 的结论是它最好的例子）。
  - **M6 不在本队列**：已立成 **T19**，归 `miko-frontend`，见 §4.1。理由（裁定四）：能在代码里修掉的，不要写进文档。
- 与 T3/T16 的关系：本方案**不新增能力边界**。`reverse` 的修复按裁定一进 `tools/known-defects.psd1`
  （登记形态与结构错配见 `REVERSE_UTF8_PLAN.md` §4.1：台账按单 Backend 匹配，三引擎同错需登记三条并写明单一根因），
  **不进** `docs/STDLIB_API.md` 的矩阵 —— 因为能力矩阵表达不了"能跑但给出非法数据"。
- **本轮交付状态**：两份方案已按四条裁定更新完毕，可直接提交（它们是方案，不是代码）。
  `reverse` 的实现**等联合验收之后**再做（现在 runtime 与工具链正在取门禁读数，改 `stdlib/core/string.miko` 会换树）。

---

## 9. 实施记录：第一步（M2/M3）+ 第二步（§14）已完成

只改 `TUTORIAL.md`。`git diff --stat`：**1 file changed, 181 insertions(+), 22 deletions(-)**，五个改动点，无越界编辑。

### 9.1 改了哪几处（行号：改前 → 改后）

| # | 位置（改前） | 位置（改后） | 改了什么 |
|---|---|---|---|
| 1 | `:443`（§8.5 数组） | `:443-450` | 删掉"原生编译还没有越界检查、越界属未定义行为"，改为"两引擎都检查、措辞不同"并给出两种原文 |
| 2 | `:738-778`（§14 全文，41 行） | `:738-914`（177 行） | 从"3 个内置 + 3 段示例"重写为"43 个内置 / 9 组（14.1–14.8）" |
| 3 | `:953`（旧 §19 首段） | `:1114-1142` | 删 `enum`，只留 `extern`；补可跑的枚举示例与 `else if` 说明 |
| 4 | `:962-966`（旧"未实现"清单） | `:1144-1150` | 删"枚举"与"`else if` 专门语法"；其余 5 项保留并加实测报错原文 |
| 5 | `:1014`（§20 限制清单） | **已删除该行** | M3 同一断言在全文的第二处（Lead 条件④指出的"多处复述"） |

### 9.2 每个新增示例都实跑过（否则就是在教编不过的代码）

| 示例 | 位置 | 实测结果 |
|---|---|---|
| `print` 四种类型 | §14.1 | `123` / `3.14` / `true` / `hello`（原文示例，原样可跑） |
| `input` 读一行 | §14.1 | 喂 `miko` → `name?` / `hello miko` |
| 字符串六函数 | §14.2 | `4` / `3` / `b` / `bcd` / `1` / `-1`（与文档声称逐个相符） |
| `str_to_i64` 非法输入 | §14.3 | `before` 后报 `error: invalid integer 'notanumber'`，后续语句不执行 |
| `f64_to_i64` 截断 | §14.3 | `3.7`→`3`，`-3.7`→`-3` |
| vec 六函数 | §14.4 | `2` / `1` / `2` |
| 同种子同序列 | §14.5 | 两次 `seed_i64(12345)` 后 `rand_i64()` 相同 |
| 枚举示例 | §19 | 三引擎（interp / cpp / self）都是 `red` / `blue` |

**两个"写之前以为对、实测是错"的例子**（这就是每个示例都要跑的理由）：
* 我原打算写"`eprint` 输出到标准错误，**不带换行**"。实测 `eprint("A"); eprint("B")` 的 stderr 是 `A\nB\n` —— **带换行**。已按实测写。
* 我原打算写"`let v = vec_new();`"。实测报 `cannot infer type for variable 'v'`，**必须显式标注** `let v: vec<i64>`。已按实测写并单独强调。

**被自己拦下的一处交叉引用错误**：初稿在 §14.2 写"字节单位的原因见 §8.5"，但 §8.5 是**数组**，
真正讲字符串的是 §8.4，而字节语义要到第四步才写进去。指向还不存在的内容，正是本轮要消灭的毛病。
改为在 §14.2 **就地给出事实 + 例子**，不放假指针。

### 9.3 "43 个内置全覆盖"的对照（脚本生成，不手写）

用脚本从 `docs/BUILTIN_SPEC_INVENTORY.md` 的表格首列抽取内置名，再从 `TUTORIAL.md` 截取 `## 14.` 到 `## 15.`
之间的正文逐名比对：

```text
清单内置数: 43
§14 行范围: 738 .. 913
清单: 43 项；§14 覆盖: 43 项
缺失: 无 —— 43 个内置全部出现在 §14
含内置名的表格行: 43
```

分组计数（同脚本统计，逐组累加）：

```text
14.1 控制台: 3      14.5 数学与随机: 6
14.2 字符串与字节: 6 14.6 文件与句柄: 9
14.3 类型转换: 7     14.7 进程与时间: 6
14.4 vec: 6          14.8 三条约定: 0（约定，不是函数）
合计: 43
```

编码检查（新增内容含中文，必须确认没把 LF 弄成 CRLF）：**BOM: 无；CRLF 数: 0**。

### 9.4 定向 difftest 原文

见 §1.7 的三段完整输出。要点：`13_enums` `ok/ok/ok`、`32_bad_enum_member` `reject/reject/reject`、
`10_array_bounds` `fails/fails/fails`，三次均 `1 pass, 0 known, 0 fail, 0 env-unready`、`exit=0`，
且都带 `env: control: compiler -> clang -> binary -> run: ok`（排除环境未就绪被算成通过）。

### 9.5 本轮未做的事（第三步、第四步）

`§15` 重写、`§8.4` 字节语义补段、`§24` 末尾新增节 —— 按裁定本轮不动。
`§14.2` 目前就地承担字节单位的说明；等 `§8.4` 补上之后，`§14.2` 应改为**指针**，
全文只留一处权威表述（§4.3 末尾那条规矩）。

---

## 10. 生成脚本（Lead 要求：脚本本身必须记下来，否则"生成"退化成手抄）

三段脚本都是在仓库根目录跑的 PowerShell，无外部依赖。**它们不是 `tools/` 下的工具**（本席位无 `tools/**` 写权限），
但正文足够复制粘贴即用。建议由工具链席位提升为 `tools/doc-coverage.ps1`，并接进门禁（见 §6 判据 1、2）。

### 10.1 内置覆盖率（§14，从 `BUILTIN_SPEC_INVENTORY.md` 生成）

```powershell
$inv = 'docs\BUILTIN_SPEC_INVENTORY.md'; $tut = 'TUTORIAL.md'
$names = @()
foreach ($line in (Get-Content $inv -Encoding UTF8)) { if ($line -match '^\|\s*`([a-z0-9_]+)`\s*\|') { $names += $Matches[1] } }
$names = $names | Sort-Object -Unique
$t = Get-Content $tut -Encoding UTF8
$s = ($t | Select-String -Pattern '^## 14\. ' | Select-Object -First 1).LineNumber
$e = ($t | Select-String -Pattern '^## 15\. ' | Select-Object -First 1).LineNumber
$sec = ($t[($s-1)..($e-2)]) -join "`n"
$missing = @()
foreach ($n in $names) {
  if ($sec -match ("``" + [regex]::Escape($n) + "``") -or $sec -match ("``" + [regex]::Escape($n) + "\(")) { } else { $missing += $n }
}
"清单: $($names.Count) 项；§14 覆盖: $($names.Count - $missing.Count) 项"
if ($missing.Count) { "缺失: $($missing -join ', ')" } else { "缺失: 无" }
```

### 10.2 stdlib 导出覆盖率（§15，从 `stdlib/core/*.miko` 生成）

```powershell
$t = Get-Content 'TUTORIAL.md' -Encoding UTF8
$s = ($t | Select-String -Pattern '^## 15\. ' | Select-Object -First 1).LineNumber
$e = ($t | Select-String -Pattern '^## 16\. ' | Select-Object -First 1).LineNumber
$sec = ($t[($s-1)..($e-2)]) -join "`n"
$names = New-Object System.Collections.Generic.List[string]
foreach ($f in 'collections','io','math','string') {
  # 注意：Select-String 不填充 $Matches，必须读 $_.Matches
  foreach ($h in (Select-String -Path "stdlib\core\$f.miko" -Pattern '^pub fn ([a-zA-Z0-9_]+)')) { $names.Add($h.Matches[0].Groups[1].Value) }
}
$names = $names | Sort-Object -Unique
$missing = @()
foreach ($n in $names) { if ($sec -notmatch ('\b' + [regex]::Escape($n) + '\b')) { $missing += $n } }
"stdlib 导出总数: $($names.Count)；§15 覆盖: $($names.Count - $missing.Count)"
if ($missing.Count) { "缺失: $($missing -join ', ')" } else { "缺失: 无" }
```

**踩过的坑记在这里**：第一版写成 `foreach ($m in (Select-String ...)) { $names += $Matches[1] }`，
输出"导出总数 0、缺失无"——`Select-String` **不填充 `$Matches`**（那是 `-match` 的行为），
于是把"文档漏了 57 个函数"和"脚本抽不出名字"显示成了同一个结果。
**一个报"全部覆盖"的检查，必须先证明它有能力报"没覆盖"** —— 见 §6 判据 1 的能红构造。

### 10.3 示例块抽取 + 三引擎执行（§14/§15 通用）

```powershell
# 抽取某节内的所有 ```miko 块并逐个跑（interp / cpp / self）
$t = Get-Content 'TUTORIAL.md' -Encoding UTF8
$s = ($t | Select-String -Pattern '^## 15\. ' | Select-Object -First 1).LineNumber
$e = ($t | Select-String -Pattern '^## 16\. ' | Select-Object -First 1).LineNumber
$sec = $t[($s-1)..($e-2)]
$blocks = @(); $cur = $null; $inmiko = $false
foreach ($line in $sec) {
  if ($line -match '^```miko') { $inmiko = $true; $cur = @(); continue }
  if ($inmiko -and $line -match '^```') { $inmiko = $false; if ($cur.Count) { $blocks += ,@($cur) }; continue }
  if ($inmiko) { $cur += $line }
}
"代码块数: $($blocks.Count)"   # 逐个写盘 → interp / cpp(clang -c + gcc link) / self(--emit-ir + link)
```

**为什么要有这一段**：§15 一共 5 个 `miko` 块，其中 1 个是模块片段（不是程序，文档已注明），
4 个是程序。**手工挑着跑会漏**，而"漏跑"正是本轮所有文档失真的共同成因。

---

## 11. §15 实施记录（第三步）

`§15` 从 64 行（`:915-978`）重写为 **152 行（`:915-1066`）**，五小节：

| 小节 | 内容 | 依据 |
|---|---|---|
| 15.1 标准库有什么 | 4 模块 / **57 导出函数** / 2 映射表类型；逐模块列全名；`map_*`/`int_map_*` 成对；两个类型**不导出**（别写 `let m: StringMap`）+ 可跑的 collections 示例；`vec<string>` 边界（self 上明确报错） | 脚本 §10.2；`stdlib/core/*.miko`；`STDLIB_API.md` P0-STD-003 |
| 15.2 import 的写法 | 模块名形式 / 显式别名 / 字符串路径形式（`text` 块）；字符串路径在 self 上**会失败**（T19），措辞落在实现而非语法 | 实测三引擎；`T11_PLAN.md` §4.1 |
| 15.3 导出与私有 | `pub fn` 才导出；越界调用报 `does not export function`；指向 `packages/acme/src/math.miko` 这个真实实例 | 实测 |
| 15.4 包的查找顺序 | `packages/` 是**标准库根的兄弟目录**；`src/` 优先再包根；`main.miko` 规则；**向上找 + 双哨兵 + 不兜底 cwd**；**不要把自己的目录命名为 `stdlib`**；可跑的包示例 | `src/main.cpp:461-473`（双哨兵）、`:475-502`（向上/不兜底/抛错）、`:520-556`（顺序）；实测 |
| 15.5 引擎差异看哪里 | 指针：唯一声明处 `docs/STDLIB_API.md` | 分工表 §5 |

### 11.1 每个示例的实跑输出（原样抽取，三引擎）

```text
块 1 import core.collections as c;   interp: 1 / v      cpp: 1 / v      self: 无 IR，exit=1
                                                                        诊断: codegen_ll: vec<T> is not supported by the LLVM IR backend
块 2 import core.math;               interp: 10         cpp: 10         self: 10
块 3 import core.math as m;          interp: 9          cpp: 9          self: 9
块 4 pub/私有片段                    模块片段，非程序（文档已注明），不执行
块 5 import acme.math as pkg;        interp: 24         cpp: 24         self: 24
```

块 1 的 self 行为是**已声明边界**（`vec<T>` 无运行时），且是**响亮失败**：无 IR、exit 1、两条诊断，
没有 `success`、没有非法 IR。这正是 §15.1 里那句话的实测依据。

### 11.2 57/57 覆盖（脚本输出）

```text
§15 行范围: 915 .. 1066（共 152 行）
stdlib 导出总数: 57
§15 覆盖: 57 / 57
缺失: 无 —— 57/57 全部出现
core.collections : 16    core.io : 3    core.math : 16    core.string : 22
```

### 11.3 硬约束遵守（Lead 裁定二）

按"只展示一个，什么都不说"处理：§15 每个 `miko` 示例都只 import 一个模块。
全文检查（在 §15 范围内 grep）：`多模块` / `多个模块` / `只能导入` / `只能导` / `一次导入` / `多个 import` / `导入多个`
—— **全部 0 命中**。既没有暗示"多模块不可用"，也没有宣称"可以导入多个模块"。

### 11.4 待办台账的两条（格式备好，请 Lead 决定由谁落笔）

`docs/TASK_QUEUE.md` 头部写明"Lead 维护"，且该文件**未纳入 git**（`git ls-files` 不认它）。
本席位不擅改他人维护且无版本保护的文件，因此把两条按该文件的列格式（`| 编号 | 任务 | 席位 | 问题 | 验收 | 状态 |`）备好：

```text
| T19b | 自举前端多模块导入丢模块体：同文件内导入两个模块时，**后导入者**的函数被调用但不生成定义，
        产物 IR 非法（`use of undefined value '@string__string_concat'`），却仍打印 `success`、exit 0 | frontend |
        多模块程序在 self 上产出非法 IR 且无诊断，属"失败后宣布成功"族（T18 找错根 / T19 路径没解析 / T19b 丢模块体） |
        两个模块以两种顺序导入，各自 IR 合法且运行正确；任一顺序产非法 IR 即红；且不得出现 `success` |
        已立（Lead，排在 T19 之后） |

| F1 | `struct` 与 `enum` 的尾分隔符规则不一致：`enum C { A, B }` 可省尾分隔符，`struct P { x: i64 }` 不行
        （`expected ';' or ',' after struct field`） | frontend / T9 |
        用户（尤其来自其他语言者）会写 `{ x: i64 }`；两种花括号声明形状不一致 |
        **需前端席位裁定这是解析器细节还是刻意语法设计**；裁定前两侧都不许单边改 |
        待前端裁 |
```

**为什么不进 `tools/known-defects.psd1`**：那份台账的键是 **(用例名, 单个 Backend, Kind)**
（`tools/difftest.ps1:782-783` 逐条等值匹配）。F1 与 T19b 目前**都没有对应用例**，
硬塞进去会立刻触发 `STALE-LEDGER`（`:794-799`）。**先有用例，才有台账条目** —— 顺序不能倒。
