# T93 交付记录 —— self 产物里「宣称有位置、实际零位置」的函数

**团队：frontend** 　**树：`miko-team-frontend`，基线 `adb35db`** 　**计划：`docs/T93_PLAN.md`**

**改动：`compiler/codegen_ll.miko`（`dwarf_finish`）、`tools/dwarfcheck.ps1`。** 新增测量工具 `tools/t93-dbgcount.ps1`。

---

## 1. 结论

| 判据 | 修复前 | 修复后 |
|---|---|---|
| 零位置函数（`t93-dbgcount.ps1`） | **62** | **0** |
| clang `-c` `inlinable function call` 警告 | **16** | **0** |
| clang `ignoring invalid debug info` | **1** | **0** |
| `DW_TAG_compile_unit` 中 producer 为 miko 的 | **无** | **有：`miko-self`，472 个 `DW_TAG_subprogram`** |
| `dwarfcheck.ps1` 谓词 fixture | **红（3 条失败）** | **绿** |
| T111 未定义符号 | 0 | 0 |
| difftest（3×） | — | 199 pass / 2 known / 1 fail（`47_stringmap_across_gc [cpp]`，既有，§8） |
| bootstrap 定点 | `549f552a5649cb9b` | **`21d1a7f53a6bd73c`**（IR 变了，收敛成立，§9） |

## 1.1 bootstrap 定点必然变化，且已收敛

```
bootstrap: gen1  5608592 bytes  131/131 cases  21d1a7f53a6bd73c
bootstrap: gen3  5608592 bytes  131/131 cases  21d1a7f53a6bd73c
bootstrap: IR fixed point holds: gen1 == gen2 == 21d1a7f53a6bd73c
bootstrap: converged, and every generation compiled every case correctly
```

哈希从 `549f552a5649cb9b` 变为 `21d1a7f53a6bd73c` 是**预期的**：`--self` 产物少了 62 个 `!dbg` 和 62 个 `DISubprogram`，IR 必然不同。判据是**相邻代恒等**，不是哈希不变。台账按纪律**新增条目**，不覆盖旧条目。

---

## 2. 缺陷记录里四个数字是旧树读数

`docs/T93_DWARF_ZERO_LOCATION_FUNCTIONS.md` 写的是 383 defines / 54 零位置 / 12 警告 / 142 无 `!dbg` 的 call。**那是一条更早的树上的读数，不是被替换掉的错误结论** —— 结论方向完全正确，只是树变了。本树（`adb35db`，`rebuild-stage0.ps1 -Check` → `current`）实测：

| 量 | 旧树读数 | 本树实测 | 怎么量的 |
|---|---|---|---|
| `define` 总数 | 383 | **450** | `grep -c '^define\b'` |
| 零位置函数 | 54 / 55 | **62** | `tools/t93-dbgcount.ps1` |
| clang `-c` 警告 | 12 | **16** | `clang -c -O2 -g` |
| 无 `!dbg` 的 call | 142 | **196** | 逐 call 归因 |
| 其中被调在本模块有 define | 12 | **16** | = 警告数，精确相等 |

两个集合仍然精确相关：**196 条无 `!dbg` 的 call 全部落在零位置函数里，无一例外**；其中 16 条可内联，与 clang 实测的 16 条警告精确相等。承载它们的零位置函数有 41 个。

## 3. 缺陷记录里有一条是错的：不是「0 个 compile unit」

原文：「`DW_TAG_compile_unit` 0 个，`DW_TAG_subprogram` 0 个」。

**实测（修复前）：`DW_TAG_compile_unit` 有 3 个，`DW_TAG_subprogram` 有 202 个。** 但那 3 个 CU 没有一个属于 Miko：

```
CU name=runtime\miko_runtime.c                 producer=clang version 22.1.8   subprograms=202
CU name=../../../libgcc/config/i386/cygwin.S   producer=GNU AS 2.46.0          subprograms=0
CU name=../../../libgcc/libgcc2.c              producer=GNU C23 15.2.0         subprograms=0
```

`main_ll.miko` 出现 **0 次**。

**这条更正比数字本身重要。** 一个「数 CU 的守卫」会被 libgcc 的 CU 喂饱而恒绿 —— 这与 T113（`--version` 的 commit 标记存在、但停在旧的）是同一族：**标记存在，但不是你以为的那个**。所以判据必须写成「存在 producer 为 `miko` 的 CU」，而不是「CU 数 > 0」。

---

## 4. 修法

`dwarf_finish` 原来在**看到 `define` 行时**就无条件追加 `!dbg !<subprogram>` 并输出 `DISubprogram`；位置则只在 `pending_line > 0` 时逐指令附加。**判据的时机错了**：能不能宣称有位置，要看**函数体**，而函数体在 `}` 才完整。

改动：函数的行先缓存在 `fn_text`，`define` 行拆成 `fn_head` / `fn_tail`，`DISubprogram` 先构造不输出。关闭函数时按 `fn_has_location` 决定：

- 有位置 → 照旧：`head + " !dbg !" + subprogram + tail`，并输出 `DISubprogram`；
- 无位置 → `head + tail` 原样输出，**不发 `!dbg`，也不发 `DISubprogram`**（没有引用的元数据会被 clang 丢弃，不必占位）。

### 4.1 为什么只做 A，不做 B

零位置函数共 62 个，其中 **60 个被别的函数调用**（`type__type_string` 6 处、`ast__line2` 29 处、`codegen_ll__st_terminate` 28 处……）。所以真正的风险是：**去掉了被调方 define 的 `!dbg` 之后，clang 会不会反过来要求调用点上的它「有位置」？**

**实测：不会。** 手工构造 A 的产物（只去掉 62 个 define 的 `!dbg`，其余一字不改）后链接：

```
inlinable warnings: 0
ignoring invalid:   0
CU:                 name=miko-self
```

A 单独成立，**B 不需要**。B（改 marker 发放时机）blast radius 覆盖其余 388 个正常函数的调试信息，且 `;@pend` 机制本身说明这个问题已被打过两次补丁 —— 应当单独一轮。

### 4.2 判据 3 的字面值与自举定点冲突（**取舍已记录**）

`compiler/main_ll.miko:5204-5209` 写死了 `"miko-self"`：

> `"miko-self"`, not prefix + ".miko": ... naming the output prefix made the debug info depend on where the caller writes its output — which broke the bootstrap fixed point, since gen1.miko and gen2.miko then differed by that one string and nothing else.

**所以「把 CU 名改成 `compiler/main_ll.miko`」与「bootstrap 收敛」直接冲突。** 本轮裁决：**保定点，不保名字的字面值**。判据 3 落为：

> 存在一个 `DW_AT_producer == "miko"` 的 `DW_TAG_compile_unit`，名字非空，且含 `DW_TAG_subprogram`。

今天它叫 `miko-self`。**这不是没人想过**：这是用一次定点破坏换来的教训，定点优先级高于调试信息的可读性。修复后该 CU 含 **472 个 `DW_TAG_subprogram`**（`token__append_token`、`miko_char_at` 等真实符号），行表映射 **3779 个不同源码行**。

---

## 5. `dwarfcheck.ps1` 的两处改动

1. **fixture 用「加」不用「换」**：在 `linecheck.miko` 中**保留** `add`/`main`，**追加**单语句谓词 `is_kw` 并在 `main` 里调用。替换掉旧 fixture 等于用新缺陷的语料换掉旧缺陷的语料。
2. **新增结构断言**：`define` 带 `!dbg` 而 body 零 `!dbg` 的函数数必须为 **0**。

第 2 条补上的是原有断言的一个真实缺口：原断言（`dwarfcheck.ps1:166-181`）要求「体内有**无 `!dbg` 的 call**」，而 62 个零位置函数里有 **21 个体内连 call 都没有**（`type__type_string` 就是 `getelementptr` + `ret`），它们从原断言下完全隐身。属性属于**函数**，不属于 call。

### 5.1 两向各证一次

**红-before**（新 fixture + 新断言，**修复前的编译器**）：

```
dwarf-check: FAILED
  - IR line 229: call without !dbg inside a function that has one - %t87 = call i32 @miko_str_cmp(ptr %t84, ptr %t86)
  - IR line 236: call without !dbg inside a function that has one - %t93 = call i32 @miko_str_cmp(ptr %t90, ptr %t92)
  - 1 function(s) whose define carries !dbg but whose body carries none: program__is_kw
exit=1
```

**绿-after**（同一 fixture + 同一断言，修复后的编译器）：

```
dwarf-check: IR carries compile unit, subprograms and locations
dwarf-check: requested tier: IR only (-IROnly)
exit=0
```

完整档（含产物断言）也绿：

```
dwarf-check: compile unit, subprograms and line maps present in the executable (20 distinct source lines)
exit=0
```

**负对照**（把修复前的 `--self` 产物喂给新断言，纪律 256/259）：

```
62 function(s) whose define carries !dbg but whose body carries none:
  token__byte_table, token__hex_digit_of, token__append_char_token, ast__line0, ast__line1 (+57 more)
```

消息指名了目标缺陷与正确数量（62），不是一句无关的拒绝。同一断言在修复后的产物上报 0。

---

## 6. 与其它任务的关系

- **不与 T89 合并验收**：T89 是 vec codegen，T93 是 DWARF pass，同属 `codegen_ll.miko`，但一条红会说错名字（纪律 68）。
- 本任务的**结构判据**（零位置函数 == 0）与 clang 的警告数是两个集合：后者只是前者中「被调可内联」的子集投影。判据用结构量（纪律 13）。

---

## 7. 一次误测的记录（Lead 用修好的二进制当未修基线）

本任务进行中，Lead 曾复核并得出「T93 症状已消失、62 已变 0、clang 0 警告」的结论，据此要求把任务改写成「补规则」而非「修红」。**该结论无效，已由 Lead 本人撤回。**

**成因：Lead 在 `miko-team-frontend` worktree 里读到了本轮**修复后**的 `dist/miko.exe`（1,117,696 B），却按主树的原始产物来解读。** 复现裁决所用的三条独立证据：

1. **`dwarf_finish` 不存在于 C++ host。** `src/*.cpp`、`include/*.h` 对 `dwarf_finish` / `DISubprogram` / `miko-self` 的引用数为 **0**。所以 dwarfdump 里的 `miko-self` 只能来自 **Miko 的 `--self` 路径**，不可能来自 cpp host。
2. **主树的 `compiler/`、`tools/` 与 `adb35db` 逐字节相同**（`git diff --stat adb35db -- compiler/ tools/` 只有 ledger 一行）。
3. **主树自己的 `dist/miko.exe`（1,117,184 B）实测**：`--self` 产物 `5611577 B`，450 个 define **全部带** `!dbg`，**0 个不带**；`t93-dbgcount.ps1` 报 **62**；`clang -c` 报 **16** 条警告 + 1 条 `ignoring invalid debug info`。

**误测里那个 `define carrying !dbg: 388 / without: 62` 的分布，是本轮修复产物的签名，未修树不可能出现。**

这是纪律 2「证据只对被量的那棵树有效」的又一实例，且是**同一个教训的第二次**：T113 是「标记存在但不是你以为的那个」，这里是「产物正确但不是你以为的那棵树」。

## 8. difftest 的两个 `[cpp]` 失败与本任务无关（已实测排除）

3× 运行出现 `47_stringmap_across_gc [cpp]` 稳定失败、`43_vec_string_across_gc [cpp]` 间歇失败（第 3 轮才出现）。两者都用**修复前**的编译器单独复测过：

- `47_stringmap_across_gc`：**修复前同样失败**，DIFF 完全一致 → **既有缺陷，非本轮引入**；
- `43_vec_string_across_gc`：**修复前单独跑通过** → **既有 flake**（与 `docs/GLOBAL_QUEUE.md` 记录的 T84 43/47 两例 flake 同族）。

两者都只出现在 **`[cpp]`** 引擎；本轮改动只作用于 Miko 的 `--self` 代码生成路径，不触及 cpp host 的语义。

同时按 T113 做了**完整 cmake 重配**重建 cpp host，difftest 的 identity 行从
`cpp=miko.exe @62adc423b9e1-dirty (INCONSISTENT)` 变为
`cpp=miko.exe @adb35dbcfc31-dirty (current)` —— 那个 `STALE-BUILD` 是假象，已消除。
