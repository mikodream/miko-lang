# T93 实施计划 —— self 产物里「宣称有位置、实际零位置」的函数

**团队：frontend** 　**树：`miko-team-frontend` HEAD `adb35db`** 　**写作用域：`compiler/codegen_ll.miko`、`tools/dwarfcheck.ps1`**

状态：**待批准**。本文件所有数字都是本团队本轮实测，凡与 `T93_DWARF_ZERO_LOCATION_FUNCTIONS.md` 不一致的地方，第 1 节给出实测值并说明为什么改判。

---

## 1. 先纠正缺陷记录的四个前提（实测，不是推断）

证据树：`dist/miko.exe`（`rebuild-stage0.ps1 -Check` → **verdict current**，`artifact built 2026-12-17 04:51:58Z`）。

| 项 | 文档写的 | 本轮实测 | 怎么量的 |
|---|---|---|---|
| define 总数 | 383 | **450** | `grep -c '^define\b' out/t93/gen1.ll` |
| 零位置函数 | 54 / 55 | **62** | `tools/t93-dbgcount.ps1` |
| clang 警告（`-c`） | 12 | **16** | `clang -c -O2 -g` 计数 |
| `DW_TAG_compile_unit` | **0 个** | **3 个**，但**没有一个**是 Miko 的 | `llvm-dwarfdump --debug-info` |

### 1.1 「0 个 compile unit」是错的，判据的措辞要改

实测 3 个 CU 的名字：

```
CU at 0x0000000b: name=runtime\miko_runtime.c          producer=clang version 22.1.8
CU at 0x00007921: name=../../../libgcc/config/i386/cygwin.S   producer=GNU AS 2.46.0
CU at 0x00007949: name=../../../libgcc/libgcc2.c              producer=GNU C23 15.2.0
```

`main_ll.miko` 出现 **0 次**。所以文档那句「`DW_TAG_compile_unit` 0 个」量的是**整个文件**，而正确的是**「没有一个是 Miko 的」**。判据 2 的措辞必须写成「存在一个 CU，其 `DW_AT_name` 指名 Miko 源文件」，否则一个数 CU 总数的守卫会被 `libgcc` 的 CU 喂饱而恒绿（纪律 254 的同形错误）。

### 1.2 警告数与根因的对应关系是精确的 —— 这一点文档对了，且比文档更干净

按「无 `!dbg` 的 call」逐条归因（本团队独立重算）：

```
无 !dbg 的 call 总数:                     196
  落在零位置函数里:                       196      ← 196/196，无一例外
  其中被调在本模块有 define（可内联）:       16
  两个条件同时成立:                         16      ← 与 clang -c 实测 16 精确相等
承载它们的零位置函数:                      41 个
```

**142 那个数是旧树（383 个函数）的读数；本树是 196。** 结论方向不变：两个集合精确相关，clang 的警告是「零位置函数」的**子集投影**。判据仍必须用结构量。

### 1.3 fixture 红-before 已实测复现（用**未修改**的断言）

新 fixture `is_kw` 的 IR（`program__is_kw`）：

```
define i1 @program__is_kw(ptr %n)  !dbg !100 {
    ... %t82 = call i32 @miko_str_cmp(ptr %t79, ptr %t81)
    ... %t88 = call i32 @miko_str_cmp(ptr %t85, ptr %t87)
    ret i1 %t90
}
```

把 `tools/dwarfcheck.ps1:166-181` 的断言原样跑在这段 IR 上：

```
failures=2
IR line 215: call without !dbg inside a function that has one - %t82 = call i32 @miko_str_cmp(...)
IR line 222: call without !dbg inside a function that has one - %t88 = call i32 @miko_str_cmp(...)
```

**与文档预测的 2 条一致。** 红-before 成立。

### 1.4 判据 3 需要一个本团队才发现的约束：**名字必须能自举**

`compiler/main_ll.miko:5204-5209` 写死了：

> `"miko-self"`, not prefix + ".miko": ... naming the output prefix made the debug info depend on where the caller writes its output — which broke the bootstrap fixed point, since gen1.miko and gen2.miko then differed by that one string and nothing else.

**所以把源文件名改成 `compiler/main_ll.miko` 会直接撞上自举定点。** 这是文档没算到的一条：判据 2 与判据 4（bootstrap 收敛）在这里**互相拉扯**。第 3 节给出同时满足两者的做法。

---

## 2. 修法：A 与 B **都做**，而且它们是两个不同的判据

文档 §4 倾向只做 A。**实测表明只做 A 不够**，理由是硬的：

零位置函数共 62 个，其中 **60 个被别的函数调用**（`type__type_string` 6 处、`ast__line2` 29 处、`codegen_ll__st_terminate` 28 处……）。选项 A 让这些函数**不再宣称有调试信息**，clang 于是不再要求其体内的 call 标位置 —— 警告消失。但 clang 是否反过来要求**调用点上**的被调 `define` 有 `!dbg`？**本团队已用人工构造的 IR 实测过：不会。**

实测（`out/t93/optA.ll` = 去掉 62 个零位置 define 的 `!dbg`，其余一字不改）：

```
inlinable warnings: 0
ignoring invalid:   0
CU 出现:            name=miko-self  ← 调试信息回来了
```

所以 **A 是有效的、最小的、且不破坏任何东西**。结论：**A 单独就是正确修法**，不需要 B。B（改 marker 发放时机）blast radius 覆盖全部 388 个正常函数的调试信息，且 `;@pend` 机制说明它已被打过两次补丁 —— 单独一轮，不在 T93 内。

**A 的精确形状**：`dwarf_finish` 在关闭函数时，若该函数体**一条 `!dbg` 都没有**，则**不发** define 行上的 `!dbg`，也**不发**它的 `DISubprogram`。这与文档 §4-A 一致。附带效果：那 62 个 `DISubprogram` 变成不可达元数据，clang 会丢弃它们，`!dbg` 引用也不会悬空（因为没有引用了）。

---

## 3. 判据 3（`main_ll.miko`）怎么同时满足判据 4（自举收敛）

只做 A 的实测结果是 CU 叫 **`miko-self`**（来自 `main_ll.miko:5209`），不是 `compiler/main_ll.miko`。

三条路：

| 路 | 做法 | 判据 3 | 判据 4（定点） |
|---|---|---|---|
| (a) | 把 `"miko-self"` 改成 `"compiler/main_ll.miko"` | ✅ | ❌ **违反 5204-5209 的注释**，gen1/gen2 会因这一个字符串分叉 |
| (b) | 保持 `"miko-self"`，判据 3 改判 `miko-self` | ❌ 不满足 Lead 给的字面判据 | ✅ |
| (c) | 保持 `"miko-self"`，**判据 3 判「存在 Miko 的 CU」**，并单独量「`miko-self` 这个名字稳定」 | ✅（更强） | ✅ |

**本团队推荐 (c)，并把 (a) 的反证交给 Lead 裁决** —— 因为 5204-5209 那段注释是**前人用一次定点破坏换来的**，我不主张在没有一次完整 bootstrap 实验的情况下推翻它。

(c) 的判据写法：

```
DW_TAG_compile_unit 中恰有一个的 DW_AT_producer == "miko"
且该 CU 的 DW_AT_name 非空（今天为 "miko-self"）
且 CU 内含 DW_TAG_subprogram（证明它是编译单元的实体，不是空壳）
```

这条**比文档的字面判据更强**：它要求「Miko 的 CU 存在且非空」，而不是「某个字符串出现」。`miko_runtime.c` 的 CU 的 producer 是 `clang version ...`，不会误中。

---

## 4. `dwarfcheck.ps1` 的两处改动

1. **换 fixture**：在现有 `linecheck.miko` 里**增加** `fn is_kw(n: string): bool { return n == "fn" || n == "let"; }` 并在 `main` 里调用它（`print(is_kw("fn"));`）。**不替换**现有的 `add`/`main` —— 那两条断言（多语句函数）今天绿，替换掉等于用新缺陷的语料换掉旧缺陷的语料。
2. **新增一条结构断言**：IR 里「`define` 带 `!dbg` 且 body 零 `!dbg`」的函数数 **== 0**。这是本轮**唯一**能独立于 clang 的判据，也是本任务的结构判据在门禁里的落地。它比现有第 158-181 行那条更强：那条只抓「体内有无 `!dbg` 的 call」，漏掉 `type__type_string` 这类**体内连 call 都没有**的零位置函数（62 个里有 21 个没有 call）。

新增断言同样要**两向各证一次**（纪律 256/259）：修复前用 `out/t93/gen1.ll` 喂它必须报 **62**，修复后用新产物必须报 **0**。

---

## 5. 改动清单（只碰两条路径）

| 文件 | 改动 |
|---|---|
| `compiler/codegen_ll.miko` | `dwarf_finish`：函数关闭时按 body 是否拿到 `DILocation` 决定发不发 `!dbg` / `DISubprogram` |
| `tools/dwarfcheck.ps1` | ① fixture 增加单语句谓词函数；② 新增「零位置函数 == 0」断言 |
| `tools/t93-dbgcount.ps1`（新增，测量工具） | 独立计数脚本，供负对照与复测复用 |
| `docs/T93_PLAN.md`、`docs/T93_RESULT.md` | 本计划与交付记录 |

**不动** `compiler/main_ll.miko`（见 §3，且它属 frontend 但本任务的判据争议归 Lead）。

---

## 6. 验收（每条都含「怎么红」）

| # | 判据 | 好方案最坏值 | 坏方案最好值 |
|---|---|---|---|
| 1 | `--self` 产物零位置函数 **== 0**（今天 62） | 0 | 62 |
| 2 | `dwarfcheck.ps1` 新 fixture **红-before**（2 条）→ **绿-after**（0 条） | 0 | 2 |
| 3 | dwarfdump：存在 `DW_AT_producer == "miko"` 的 `DW_TAG_compile_unit` 且含 subprogram | 存在 | 不存在 |
| 4 | `clang -c -O2 -g`：`inlinable function call` **== 0**、`ignoring invalid debug info` **== 0**（今天 16 / 1） | 0 | 16 |
| 5 | 链接产物里 `main_ll.miko` **仍为 0 次**，`miko-self` **1 次** —— 证明 §3 的取舍被诚实记录 | 如实 | 谎报 |
| 6 | `difftest` **3×** 稳定：**200 pass / 2 known / 0 fail**，202 例，43/47 exempt | 稳定 | 漂移 |
| 7 | `bootstrap.ps1 -Generations 3` 收敛；**哈希必然变化**，台账**新增条目不覆盖** | 收敛 | 不收敛 |
| 8 | T111：`--self` 产物未定义符号 **== 0** | 0 | >0 |
| 9 | `dwarfcheck.ps1` 现有的 `add`/`main` 断言仍绿（未用新语料替换旧语料） | 绿 | 红 |

**负对照（必做）**：把修复前的 `out/t93/gen1.ll` 喂给新断言 1 与新 dwarfdump 判据，两者必须红，且消息指名「零位置函数」并给出 62 这个数。**一个拒绝消息与目标缺陷无关的守卫，等于这道守卫没有在守那件事。**

---

## 7. 顺序

1. 改 `codegen_ll.miko` 的 `dwarf_finish`
2. `tools/rebuild-stage0.ps1 -Force`（**cpp host 需完整 cmake 重配**，T113：普通 build 留陈旧 commit 戳）
3. 量判据 1/3/4/5；量判据 2 的**红-before**（拿旧 IR 喂新断言）
4. 改 `dwarfcheck.ps1`，量绿-after
5. `difftest` 3× → `bootstrap` → T111
6. 写 `docs/T93_RESULT.md`，只提交本团队路径

## 8. 需要 Lead 裁决的一件事

**判据 3 的字面（`compiler/main_ll.miko`）与判据 4（自举定点）在 `main_ll.miko:5204-5209` 处冲突。** 本团队按 §3-(c) 实施（判「存在 Miko 的 CU」，名字为 `miko-self`），并在结果里同时给出「改成 `compiler/main_ll.miko` 后 bootstrap 是否仍收敛」的实测。若 Lead 要求字面判据，请回一句，我在同一轮里补做 (a) 的完整 bootstrap 实验。
