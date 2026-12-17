# T107 方案与交付记录：`to_string_code_point(cp: i64) -> string`

**状态**：已实现，三个引擎（interp / cpp-llvm / self-llvm）均通过新增用例。
**基准树**：`miko-team-frontend` worktree，HEAD `e0de40e`，任务开始前 `git status` 只有 Lead 的 `tools/fixedpoint-ledger.json` 改动。
**本文件取代早先草稿**：草稿里正确的部分保留，错误或被后续实测推翻的部分在 §1 逐条更正。

---

## 1. 草稿与任务简报里需要更正的部分

### 1.1 草稿成立的判断，保留

- `to_string_char` 是**字节构造器**，不是 UTF-8 编码器。`to_string_char(233)` 产出单字节 `0xE9`，`string.utf8_char_count` 返回 `-1`；`to_string_char(20013)` 被拒绝。新增内置是新名字，**不扩宽** `to_string_char`，`tests/diff/36`、`37` 一字未改。
- “Miko 写不出编码器”和“表不可表达”都不是事实。纯 Miko 用 `/` 与 `%` 四行就能拼出合法 UTF-8；草稿里的 `enc` 探针实测对 `0x4E2D`、`0x1F600`、`0x00E9`、`0x41` 都给出 `string.utf8_char_count == 1`。
- 因此 T107 的理由是**把码位编码连同三条拒绝收敛到一处**。每个调用者各自复制一份四行编码器，每份都要自己记住三条边界；复制得越多，漏掉拒绝的那份越难被发现。这是唯一不可替代的理由，比“让表可表达”弱，但是真的。

### 1.2 需要更正的三处

1. **`utf8_char_count` 不是内建，而是 `core.string` 的导出函数。** 简报里写的 `utf8_char_count(s)` 直接编译会得到 `error: unknown function 'utf8_char_count'`。正确写法是 `import core.string as string;` 之后 `string.utf8_char_count(s)`。所有新增用例按正确写法落地。
2. **基线读数不能取单一样本。** 本轮在**实现前**用同一棵树、同一对二进制实测：`difftest: 158 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready (160 cases)`。`docs/GLOBAL_QUEUE.md` 记的是 `156/2/2`（同一对 flake 触发时）。两者都对：`43_vec_string_across_gc` 与 `47_stringmap_across_gc` 是 `docs/T84_2_DIFFTEST_BASELINE_IS_NOT_STABLE.md` 记载的 cpp 列保守 GC flake。**本报告只给自己的三次读数，不把任一次称作“修正过的真值”。**
3. **前一轮 T107 的 165 用例 / 163 pass 属于已消失的树**，其改动在 worktree 变基到 `e0de40e` 时丢失。本树基线 160，新增 9 条（204–212），完整运行应为 169 用例。

### 1.3 草稿里两处措辞定稿

- **报文数字进制**：具体输入用十进制，Unicode 边界同时给 `U+` 写法与十进制，`U+D800` 一类代理项额外给十六进制，方便与规范对照。三引擎逐字一致。
- **“out of range”只用于 `cp > 0x10FFFF`**。代理项在范围内，报 `surrogate` 与 `not encodable`；负数报 `negative code point` 与 `not a code point`。三者是三个独立 `if`，不是一个合并条件配同一条报文。

---

## 2. 语义

```miko
to_string_code_point(cp: i64): string
```

| 输入 | 结果 |
|---|---|
| `0..0x7F` | 1 字节，`0xxxxxxx` |
| `0x80..0x7FF` | 2 字节 |
| `0x800..0xFFFF` | 3 字节，**含 `0xFFFF`** |
| `0x10000..0x10FFFF` | 4 字节 |
| `cp < 0` | 拒绝，负数不是码位 |
| `0xD800..0xDFFF` | 拒绝，代理项在范围内但不可编码 |
| `cp > 0x10FFFF` | 拒绝，超出 Unicode 范围 |

编码按 RFC 3629 的分段进行，没有 overlong 形式；`0` 合法，产出长度 1、内容为裸 NUL 的托管字符串（`19_embedded_nul` 已证明字符串可携带 NUL）。`char` 到 `i64` 的隐式提升沿用既有类型规则，`to_string_code_point('A')` 可用，`tests/diff/212` 守护。

### 2.1 三条报文（三引擎逐字一致）

| 分支 | 报文 |
|---|---|
| `cp < 0` | `to_string_code_point: negative code point -1 is not a code point` |
| 代理项 | `to_string_code_point: surrogate code point 55296 (U+D800) is not encodable as UTF-8` |
| `cp > 0x10FFFF` | `to_string_code_point: code point 1114112 is out of range: above the Unicode maximum U+10FFFF (1114111)` |

代理项报文在 `0xDFFF` 处给出 `(U+DFFF)`；上界报文里的 `1114111` 是 `0x10FFFF` 的十进制，紧随 `U+10FFFF` 之后出现，避免只印一个裸大整数。

---

## 3. 实现位置

| 文件 | 改动 |
|---|---|
| `runtime/miko_runtime.c:3460` | 新增 `char* miko_to_string_code_point(long long value)`；三个独立拒绝分支 + `miko_str_alloc(exact_length)` 填字节。**Additive only**，紧邻 `miko_to_string_char` 之后，未移动任何既有函数。 |
| `runtime/miko_runtime.h:284` | 新增同名声明；Lead 明确批准这一处 additive 改动。 |
| `include/miko/Builtins.h:100` | 新增一行 `(i64) -> string` 的 builtin spec，数组与 `static_assert` 44→45。 |
| `src/sema/Sema.cpp:1035` | 把新名字加进“一个整数参数、返回 string”的既有检查。 |
| `src/runtime/Interpreter.cpp:474` | 纯 C++ 实现同一编码与同样三条报文；不是转发到 C 运行时，解释器里的字符串是 `std::string`。 |
| `src/codegen/NativeCompiler.cpp:410,2271,2796,3165` | 声明 `miko_to_string_code_point(ptr(i64))`、emit 时 `convertValue(..., I64)` 后调用、类型推断返回 `string`、成员字段。 |
| `compiler/codegen_ll.miko:2135,3362,4575` | `is_builtin_name` 注册；`lower_builtin_call` 用 `coerce_i64` 后 emit `call ptr @miko_to_string_code_point(i64 ...)`；`ir_runtime_decls` 发出 `declare ptr @miko_to_string_code_point(i64)`。 |
| `docs/TYPE_RULES.md` | 记录码位/字节之别与三条报文。 |

**写作用域**：`compiler/codegen_ll.miko` 与 `runtime/miko_runtime.c/.h` 属 runtime 团队，本次由 Lead 明确授予临时 additive / localized 权限。codegen_ll 的三处改动全部落在 builtin 名表、builtin lowering 与 IR 声明；未触碰 runtime3 的 T95 函数。**未写** `docs/GLOBAL_QUEUE.md` 与 `tools/fixedpoint-ledger.json`；两者在 `git status` 里保留为 Lead 的未暂存改动。

**为什么必须 `long long`**：`miko_to_string_char` 的 `int` 形参若被复用，`1114112` 会先截断成 `-1`，报文于是写出调用者从未传入的数字，并走错分支。`i64` 从 builtin spec、sema、两个 codegen 到 C 函数签名首尾一致。

---

## 4. 判据与负对照

### C1 — 三字节码位是真 UTF-8

`tests/diff/204`：`to_string_code_point(20013)` 的 `len == 3`、`string.utf8_char_count == 1`、等于字面量 `"中"`；`233` 的 `len == 2`、count `1`、等于 `"\xC3\xA9"`。

**负对照（火）**：`out/t107/negative_controls.miko` 里的 `byte_truncation(cp) = to_string_char(cp % 256)` 实测：

```
C1_bad_len=1
C1_bad_count=-1
```

两行都与断言相反，所以 C1 是独立判据。

### C2 — 四字节分支存在

`tests/diff/205`：`128512` 与 `1114111` 的 `len == 4`、count `1`，前者等于 `"😀"`。

**负对照（火）**：`three_bytes_only` 漏掉 `cp >= 0x10000` 分支，实测 `C2_bad_len=3`、`C2_bad_count=-1`。

### C3 — 三条拒绝、三条报文

`tests/diff/206`、`207`、`208`、`210` 是四份 `.error` 用例（负数、`0xD800`、`0x110000`、`0xDFFF`）。difftest 的 `.error` 不比较 stderr（`tools/difftest.ps1:70–75`），所以另用 `out/t107/message_criterion.ps1` 比较报文：三句互异、负数句含 `negative`/`not a code point`、代理句含 `surrogate`/`not encodable` 且**不含** `out of range`、上界句含 `out of range` 与 `U+10FFFF`。

实测三引擎逐字一致：

```
error: to_string_code_point: negative code point -1 is not a code point
error: to_string_code_point: surrogate code point 55296 (U+D800) is not encodable as UTF-8
error: to_string_code_point: code point 1114112 is out of range: above the Unicode maximum U+10FFFF (1114111)
error: to_string_code_point: surrogate code point 57343 (U+DFFF) is not encodable as UTF-8
```

**负对照（火）**：`-Mode collapsed` 把三条都写成 `to_string_code_point: out of range`，检查器 `verdict=FAIL`，`exit=1`，列出五条失败原因。这条负对照证明“分开三条报文”不是 C1/C2 的重复判据。

### C4 — `0xFFFF` 不是代理项

`tests/diff/209` 逐点断言 `0/127/128/2047/2048/55295/65535/65536` 的长度与 count，`65535` 期望 `3/1`。

**负对照（火）**：`out/t107/negative_controls.miko` 里把代理范围误写成 `0xD800..0xFFFF`，实测 `C3_bad_guard_rejects_ffff=true`；同一程序里真内置给出 `C3_real_len=3`。差一个边界就红。

### C5 — `to_string_char` 完全不变

`tests/diff/36`、`37` 未改一字且仍绿；新增 `211` 断言 `to_string_char(233)` 仍是单字节 `0xE9`、`string.utf8_char_count == -1`、不等于 `"\xC3\xA9"`。

**负对照（火）**：同一负对照程序给出 `C4_char_is_single_byte=true`；若有人顺手扩宽 `to_string_char`，`36`/`37`/`211` 同时红。

---

## 5. 验证读数

### 5.1 clang -c 校验 IR

编译器 `exit 0` 不是 IR 合法性证据。`tests/diff/205` 由两个后端分别 emit，再走 `tools/ircheck.ps1`（内部就是 `clang -c`）：

```
cpp emit=0 / self emit=0
VALID  ...\out\t107\205.cpp.ll     cpp clang-c=0
VALID  ...\out\t107\205.self.ll    self clang-c=0
```

两份 IR 都含 `declare ptr @miko_to_string_code_point(i64)` 与对应 `call`。

### 5.2 difftest 三次

三次完整运行，同一棵最终树、同一对二进制；只列汇总行：

```
run 1: difftest: 167 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (169 cases)
run 2: difftest: 167 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (169 cases)
run 3: difftest: 167 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (169 cases)
```

`2 known` 是 `module_alias_error` 与 `module_private_error` 两条台账项。T84 的两条 cpp 列 flake（`43_vec_string_across_gc`、`47_stringmap_across_gc`）在这三次里都未触发；它们没有计入 `known`，也没有计入 `fail`。实现前同树基线实测 `158/2/0 (160 cases)`，所以新增 9 条用例把 `pass` 从 158 抬到 167、分母从 160 抬到 169，两处变化一一对应。

### 5.3 自举定点

最终树重新执行 `bootstrap.ps1 -RepoRoot <abs> -Generations 3 -NoLedger`：

```
gen1  5207338 bytes  108/108 cases  7c5c968169b93bdf
gen2  5207338 bytes  108/108 cases  7c5c968169b93bdf
gen3  5207338 bytes  108/108 cases  7c5c968169b93bdf
bootstrap: IR fixed point holds: gen1 == gen2 == 7c5c968169b93bdf
bootstrap: converged, and every generation compiled every case correctly
```

相邻两对代际都相等；哈希会随编译器源变化，本任务判的是**邻接恒等 + 每代用例正确**，不是复刻旧哈希。

---

## 6. 不做的事

1. 不改 `to_string_char`，理由见 §1.1、C5。
2. 不做反向 `code_point_at` / 码位迭代器；没有测量依据，另立任务。
3. 不生成 677 项区间表；那是 stdlib 的 H4，T107 只提供它需要的内置。
4. 不做性能声明；内建与纯 Miko 拼接的差异未做交错 A/B 测量，不写结论。
5. 不动 `docs/GLOBAL_QUEUE.md` 与 `tools/fixedpoint-ledger.json`。

---

## 7. 复现命令

```powershell
$repo='C:\Users\Administrator\project\miko\miko-team-frontend'
pwsh -NoProfile -File tools\difftest.ps1 -RepoRoot $repo
pwsh -NoProfile -File tools\difftest.ps1 -RepoRoot $repo -Filter '20*' -KeepArtifacts
pwsh -NoProfile -File tools\ircheck.ps1 -Ir out\t107\205.cpp.ll
pwsh -NoProfile -File tools\ircheck.ps1 -Ir out\t107\205.self.ll
pwsh -NoProfile -File out\t107\message_criterion.ps1 -Mode actual
pwsh -NoProfile -File out\t107\message_criterion.ps1 -Mode collapsed
& "$repo\build-vs-llvm\Release\miko.exe" --run out\t107\negative_controls.miko
pwsh -NoProfile -File tools\bootstrap.ps1 -RepoRoot $repo -Generations 3 -NoLedger
```
