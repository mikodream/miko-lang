# T19 证据边界：能证明什么，不能证明什么

冻结窗口结束后交的收尾清单。**目的不是总结做完了什么，而是标出每一条证据的射程** ——
让下一个人能拿这份文件质疑 T19 的每一个结论。

T19 的五个提交：

| 步 | sha | 内容 |
|---|---|---|
| 1 | `d6916a2` | `imp_gather` → `ImpResult`，`compile_file` 加检查点（失败通道） |
| 2 | `f6d4504` | 字符串字面量 import 相对导入文件解析（引号分支） |
| 3 | `b3faf4c` | `imp_stdlib_root` 按内容向上找（双哨兵，不兜底）+ `reason` 字段 |
| 4 | `5b65299` | `imp_resolve` 不再返回没找到的路径，`looked for` 列出全部候选 |
| 5 | `1e3f882` | `--self` 报告自己的失败（`i32` + 退出码传播），静态检查**未接**（T31） |

---

# 一、能证明的

## 1.1 定点交叉验证：**本窗口最硬的证据**

我第 5 步 `--self` 直调预览的产物，与工具链 STEP 2 三代自举的产物，**逐字节相等**：

```
前端预览（--self 直调，我的第 5 步编译器）
  DD0D1DE8D0745D55C6D8DE30CB051E88A221CE7059A3AB742EAB9893620B3274   3859028 字节

工具链 STEP 2（rebuild-stage0 新种子 + 三代自举）
  gen1:dd0d1de8d0745d55…  gen2:dd0d1de8d0745d55…  gen3:dd0d1de8d0745d55…
  同 3859028 字节
```

**两条路径的差异是本质性的**，不是同一个脚本跑两遍：

| | 前端预览 | 工具链 STEP 2 |
|---|---|---|
| 种子 | 我的第 5 步编译器 | `rebuild-stage0` 用 **C++ 前端**从源码重建的 stage0（`sha256 d7039194b12376ab…`，1001472 字节） |
| 路径 | `--self <prefix>` 一次 | 三代自举，每代重新编译自己 |
| 输入树 | 我的工作树 | 冻结树（`sourceFingerprint 6d8817bb…`） |

**含义**：定点在这棵树上相当稳固，不是"某个种子碰巧走到的地方"。
换一个从 C++ 前端重建的种子、走三代，落点完全相同 —— 这是"`compiler/` 里的源与它生成的编译器互相自洽"的强证据。

**边界**：它证明的是**定点稳固**，不证明**定点正确**。一个稳定但错误的定点同样会给出这个结果（T29 的 fail-open 就可以稳定复现）。**正确性要靠判据，不靠定点。**

## 1.2 五个提交各自的红→绿（每一步都有可复现的读数）

| 步 | 红（改前） | 绿（改后） |
|---|---|---|
| 1 | 找不到模块时 `stdout=success`、`exit=0`、写出 `.ll` | `stdout=failed`、`exit=1`、无 `.ll`、stderr 两行 |
| 2 | `import "../x.miko"` 被改写成 `../stdlib/"///x/miko".miko` 后报"找不到" | 正常解析、链接、运行、打印 **42** |
| 3 | 同一源在仓库根绿、在 `tests/diff` 红（cwd 决定结果） | 三处深度全绿且指向同一个 stdlib；无 stdlib 时响亮失败 |
| 4 | `acme.nosuchmodule` → `exit=0`、只报一个路径 | `exit=1`、三个候选全部列出 |
| 5 | 缺模块时 `exit=1` 但消息是 C 运行时的 `failed to open file 'compiler/token.miko'`，stdout 无 `failed` | `exit=1`、`stdout=failed`、说清缺哪个模块（`token`） |

**第 2 步那条最重要**：原始 T19 复现用例 `import "../x.miko"` 里的 `../x.miko` **一直存在**。
"cannot find module" 从来不是"模块不存在"，是编译器把路径搞坏后把自己的错误报成用户的。
所以 T19 的第一性质不是"诊断不可信"，是**合法程序被拒绝**（charge 1 高于 charge 2）。

## 1.3 `stdlib-diff` 四方对照：我的改动零影响

| 编译器 | 结果 |
|---|---|
| 基线 `dist/miko.exe`（未含 T19 任何改动） | `pass=9/9` |
| 第 3 步编译器 | `pass=9/9` |
| 第 4 步编译器 | `pass=9/9` |
| 第 5 步编译器 | `pass=9/9` |

四次均 `real-defects=0 unexpected-pass=0 environment-unready=0 ir-invalid=0 ir-unvalidated=1`，**逐列完全一致**。

**这证明的是"没让任何东西变红"，仅此而已。** 见 §二.3。

## 1.4 R9-d 比要求的更强（方法学，值得留下）

批下来的动作是"造一个有 `stdlib/` 但没有哨兵文件的树，断言**找不到**"。
实际做法是"断言**诱饵被拒，且搜索继续向上找到真的 stdlib**"。

差别：前者的断言会被一个"立即放弃"的实现通过（那也是"找不到"）；后者要求实现必须**继续向上**。
同一条判据，后者更强。**今后凡是"必须找不到"的判据，都要问一句"放弃得太早的实现会不会也通过"。**

## 1.5 两个独立实现收敛到同一行为

C++ 编译器（T18 之后）在同一"无 stdlib 树"里报：

```
error: stdlib not found: miko needs a directory containing core/collections.miko
       and core/string.miko (searched upward from <path>)
```

与我新写的 self 侧实现**同形**（同样两个哨兵、同样 "searched upward from"）。
**不是照抄文案，是两边独立走到同一个可观察行为** —— 这是"该行为是对的"能拿到的最强一类证据。

---

# 二、不能证明的（每条都要能被质疑）

## 2.1 三代门禁：我本人只跑过 2 代预览

我交的每一句"收敛"都是 `--self` 直调 **`gen1 == gen2`**（两代），**不是** `bootstrap -Generations 3`。

**三代严格判据是冻结窗口给的**（§1.1），不是我跑的。
所以：**若没有这次冻结，T19 的"收敛"只有两代支持。** 两代相等不等于三代相等 —— 只是这次恰好三代也相等。

## 2.2 跨步字节数比较混入了别人对 `compiler/` 之外的改动

我的四次数值：

```
3800954 → 3820036 → 3840002 → 3848905 → 3859028
```

**这不是一条"我的改动引起的增长"曲线。** 期间其他席位陆续提交，HEAD 从 `ff52e3e` 一路到 `b9f48fe`。

**方法学为什么仍然成立**：每一步我都核过 `git status --porcelain -- compiler/` 为 clean、且只含我的改动，并重新 `--self` 构建。

**但这个前提必须写出来让人能质疑** —— 它意味着：**任何一步的字节数对比都不能当作"这一步的代价"来引用。** 要单独定价，得在纯净树上逐 commit 重建。

## 2.3 `stdlib-diff` 的绿，含义被限定过

第 3 步时它的 `self-llvm` 判据是"编出 IR 且 exit 0"，**不做符号定义检查**，而 self 后端**对未定义函数符号 fail-open**。
所以那时的 `pass=9/9` **只证明"没让它变红"**。

证据在它自己的用例表里：`prune_failopen` 一行 `Interp=FAIL CppLLVM=FAIL SelfLLVM=PASS` 而 Status 判 PASS —— **用例名字里就写着 failopen，它把 fail-open 当期望行为记录了。**

**第 4 步期间任务 B 落地后**，列变成 `IR_UNVALIDATED`，`ir-invalid=0 ir-unvalidated=1`。
**所以第 4、5 步的读数比第 3 步强**：9 例中 8 例经 IR 校验，1 例如实标注未校验。
**第 3 步的读数永远是弱的那一档，不能事后追认为强。**

## 2.4 静态检查没有接上（T31）

`--self` **不调用** `check_static_rules`。原因不是遗漏：

```
is_space 在 lexer.miko:3 与 type.miko:39 各定义一次，都是模块私有
check_static_rules 的重复检查用扁平 seen_fns 列表，无模块作用域（main_ll.miko:2131-2136）
compile_file 只对用户单文件调它（import 拼接之前）⇒ 扁平名字空间在那里是对的（:3183）
combine_modules 把多个模块拼成一棵树，同名私有函数必然触发误报（:102）
```

调了就会误报：`error: function 'is_space' is defined more than once`。

**"一件没做的事"有两种可能：忘了做，或者做了会坏。** 我们之前所有"注释里写了但代码没做"的判例都假定是前者。
所以 `compile_self_to` 里的注释写的是 **`do not "fix" this by adding the call back` 见 T31** —— 挡的是"做错方向"，不是"忘了做"。

**边界**：`--self` 至今没有静态检查。它生成的编译器**从未被静态规则检查过自己的源**。

## 2.5 `imp_gather` 覆盖不到跨模块未定义符号（T29）

`imp_gather` 只知道自己有没有拿到模块。
它**不知道**最终 IR 里有哪些符号被引用而没有 `define` —— 那是 `generate_ir` 之后的、跨模块的全局检查。

**T19b 是"模块体没被 splice 进来"导致符号缺失，T29 是"符号从来没被定义"导致缺失**，两者都表现为"IR 里有 `call @x`，程序里没有 `define x`"。

**我的通道覆盖不到它，也不该假装覆盖。**

## 2.6 CLI 形态：两个同名 `miko.exe`，我本人搞混过

```
self : dist/miko.exe                 --emit-ir <src> <prefix>
C++  : build-vs-llvm/.../miko.exe    <src> --compile --emit-ir -o <full-filename>
```

**self 吃前缀**（自己拼 `prefix + ".ll"`），**C++ 吃完整文件名**。
本轮我误把 `dist/miko.exe` 当成 C++ 侧用（它无参运行等于 `--self out/whole_program`），
执行 `dist/miko.exe out\t19s3\dirprobe.miko` 得到 `failed to open file 'compiler/out\t19s3\dirprobe.miko.miko'` —— 那是 `combine_modules` 在读 `compiler/<name>.miko`。

**self 的 `--emit-ir` 有三个消费者**：`release.yml:505`、`stdlib-diff.ps1:356`、`dwarfcheck.ps1:105`。
`dwarfcheck.ps1:105` 一度被标为"可能是 self"，已核清（`:63` 默认 `dist/miko$(exeSuffix)`）。

**两个同名可执行文件 + 不同 CLI 形态 = 一个必然会被再搞混一次的坑。**

---

# 三、给下一个人的三条

1. **判据要区分"有没有说"和"说得对不对"。** `exit≠0` 只证明前者。旧编译器在缺模块时也是 `exit=1`，但消息是 C 运行时的路径、stdout 没有 `failed`。**同在"响亮"这一档里，还有合格与不合格的区别。**

2. **读数失败 ≠ 被测对象失败。** 本轮三次踩到：我造夹具时 `miko` 子进程无法写仓库外路径（PowerShell 写同一路径成功）、工具链的 `%TEMP%`、标准库的 `stdio.h`。**三次都是先做对照才定归属。** 我没做那个 PowerShell 对照的话，会报一条不存在的 `write_file` 缺陷。

3. **进程 eq 断言的强度要写清。** `gen1 == gen2` 是两代；`gen1 == gen2 == gen3` 是三代。**前者不能追认为后者**，即使这次结果相同。
