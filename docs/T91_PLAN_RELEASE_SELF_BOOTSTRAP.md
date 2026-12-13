# T91 — 一个固定的自举闸门：在 release 包内证明 Miko 能编译 Miko

**状态**：方案已批准；Stage 1–5 已实现并实测（见 §14）。Stage 6（Linux 侧）未做。
**归属**：toolchain
**日期**：2026-12-14
**写入作用域**：`tools/`、`CMakeLists.txt`、`.github/workflows/`、`tests/diff/300–349`、`dist/miko-link.*`

---

## 0. 这一轮实测到的既有事实（先贴读数，再谈设计）

本方案的每一条设计决定都来自下表的读数，不是推理。全部在本 worktree
（`miko-team-toolchain`，HEAD `b44a34e387ac`）上测得。

| # | 测什么 | 命令 | 结果 |
|---|---|---|---|
| M1 | 包内裸 shell `--self` | `cd package; .\miko.exe --self out\bare1` | **exit 0**，4 618 035 B，**144 758 ms** |
| M2 | 包内裸 shell 链接 | `cmd /c .\miko-link.bat out\bare1.ll out\bare1.exe` | **exit 1**，`fatal error: 'stdio.h' file not found` |
| M3 | 三代阶梯（vcvars 下） | `ladder.ps1 -Pkg package -Generations 3` | gen1=gen2=gen3=**b21bb24d9ef2fb12**，均 4 618 035 B |
| M4 | 三代耗时 | 同上，计时 | emit 122 090 / 126 430 / 128 489 ms；link 2 702 / 2 872 / 2 669 ms；**总计 386 775 ms** |
| M5 | `--self` 的 cwd 依赖性 | 从 `C:\Windows\Temp` 跑 `miko.exe --self` | **exit 1**，`cannot find module token for the self build` / `looked for compiler/token.miko` |
| M6 | `--self` 最小文件集 | cwd 只有 `compiler/` | **exit 0**（不需要 `stdlib/`、`runtime/`、`miko.toolchain`） |
| M7 | `--version` 的 cwd 依赖性 | 同一 exe，cwd=仓库根 vs 包 vs `C:\` | 仓库根 → `miko 0.5.1`；包内/`C:\` → `miko unknown` |
| M8 | `package-check.ps1` 对忠实复刻的 release 包 | `-Prefix faithful` | **exit 1**，缺 `BUILDINFO` |
| M9 | release.yml 是否产出 BUILDINFO | 正则计数 | **0 次** |
| M10 | 包内缺文件的消息 | 删 `compiler/token.miko` / 删 `runtime/miko_runtime.c` | 见 §4，均已具名 |

M3 与 Lead 手测一致（`b21bb24d9ef2fb12`，4 618 035 B × 3）。**M1 修正了 brief 的一处
前提**：`--self` 本身在裸 shell 里是成功的 —— 只有**链接**需要 C 工具链环境。见 §9。

---

## 1. 闸门装配什么，从哪里读清单

### 1.1 问题：现在有三个清单，其中两个已经互相矛盾

| 来源 | 内容 | 谁在用 |
|---|---|---|
| `CMakeLists.txt` 的 `MIKO_INSTALL_FILES` + `install()`（1952–2004 行） | `miko-link.sh`（Win 换 `.bat`）、`runtime/*.c/.h`、`miko.toolchain`、`miko` target、`stdlib/core`、`compiler/*.miko`、5 个 `.md`、`LICENSE`（若有）、`tests/`、**`BUILDINFO`**、`docs/UNINSTALL.md`（若有） | CPack 归档；`package-check.ps1` 断言 |
| `release.yml` "Assemble the package"（451–475 行）的 `cp` 行 | `stage1/miko`、`miko-link.sh`、`miko.toolchain`、`runtime/*.c/.h`、`stdlib/core`、`compiler/*.miko`、5 个 `.md`、`tests/`。**没有 `BUILDINFO`，没有 `LICENSE`，没有 `UNINSTALL.md`** | 真正的发布档 |
| `tools/package-check.ps1` 的 `$required`（91–98 行） | `miko.toolchain`、`runtime/miko_runtime.c`、`runtime/miko_runtime.h`、`stdlib/core`、`compiler`、**`BUILDINFO`** | ctest 的 `packaging` 标签 |

**实测的矛盾（M8）**：在一个忠实复刻 `release.yml` 的 383 文件包上跑 `package-check.ps1`：

```
package-check: FAILED: missing BUILDINFO (what produced this binary)
package-check: FAILED: BUILDINFO does not report a version
package-check: 2 problems in ...\faithful
package-check exit=1
```

也就是说：**今天真实的 release 包过不了仓库自己的打包检查**，因为 `release.yml` 从来不产出
`BUILDINFO`，而 `package-check` 要求它。这不是本任务的缺陷，但它决定了闸门**不能**读
`package-check` 的 `$required` 当作权威清单 —— 那样闸门会在每一个真实 release 包上恒红。

> 这是纪律 259 的形态：一个看起来在保护的失败。闸门若因此恒红，两周内就会被绕过。

### 1.2 决定：**`release.yml` 的 `cp` 行是权威，且闸门不解析它 —— 闸门用它的产物**

不能从 `release.yml` 里 grep `cp` 行来构造清单：那是**把 YAML 当数据源解析**，在 shell 引号、
变量展开、`cp -r` 与 `cp` 的差别、`${{ matrix.target }}` 条件上都会错，而且错了会静默产出一个
"看起来完整"的包。

**权威来源是归档文件本身。** `release.yml` 已经在每个平台产出
`miko-<version>-<target>.tar.gz`（Unix 四平台）或 `.zip`（Windows 两平台），并作为 artifact
上传。闸门接受：

```
-Source <path>        一个已存在的归档（.tar.gz / .zip），解包后即为包
-SourceRepo <path>    从一个 checkout 现场装配（仅本地开发用；见 §1.4 的限制）
```

归档路径是**唯一**的：归档是发布出去的那个字节序列，闸门测的必须是它，不能测一个"和它
应该一样的重建物"。这消除了第二个清单存在的前提 —— 清单就是归档的成员列表。

### 1.3 与 `release.yml` 不一致时怎么失败

闸门不比较两份清单，而是**断言归档满足一组具名性质**，每条都指向一种真实的发布事故：

```
A. 归档的成员集合 ⊇ 编译自身所需的集合
   所需集合不用手写常量，而是"编译一次就暴露": 闸门先跑 gen1 的 --self，
   编译器自己会点名第一个找不到的模块（M5 实测消息）。
   任何缺失 → 具名失败，且名字来自编译器，不是闸门猜的。
```

具体做法（这是 §2 的第一条断言，也是清单不一致的检测器）：

- 闸门不在自己这边维护"编译自身需要哪 12 个文件"。它**先解包、再直接跑 `--self`**。
- 如果 `compiler/` 少了文件，`--self` 报 `cannot find module <name> for the self build` /
  `looked for compiler/<name>.miko`（M5/M10 实测）—— **编译器是那唯一一份清单**。
- 如果 `runtime/miko_runtime.c` 少了，链接报
  `cannot find runtime\miko_runtime.c beside the link script or in the working directory`
  （M10 实测）—— 同样是具名的。
- 如果 `stdlib/core` 少了，会被 `compiler/*.miko` 自己的 import 抓到（`import std.core...`），
  失败消息里带模块名。

因此闸门**没有**清单，只有断言。`release.yml` 与 `package-check.ps1` 的分歧由**别处**负责
（见 §8 的"不做什么"：`package-check` 的 `BUILDINFO` 要求与 `release.yml` 的矛盾是一件独立的
事，不塞进这道闸门里，否则一条红会说错名字 —— 纪律 68）。

### 1.4 `-SourceRepo` 模式：**按编译器需要什么来装配**，不按清单

从 checkout 现场装配的包**不是**发布包：checkout 里有 `src/`、`build-vs-llvm/`、`CMakeLists.txt`、
`miko.toolchain`（指向 `dist/miko-link.bat`）。所以 `-SourceRepo` 模式必须只复制归档会有的成员，
否则 §3 的"包不是 checkout"证明就变成一句空话。

**但那个成员集合不写成清单文件。它由两条已经实测的性质决定：**

- **M6**：`--self` 只需要 cwd 里有 `compiler/`；
- **M10**：缺一个模块时编译器具名指出（`cannot find module token ... looked for compiler/token.miko`）。

所以闸门复制的就是"编译器会点名要求的东西"加上 P2/P3 需要的东西：

```
miko.exe                     被测的二进制（-SourceRepo 时取自 dist/ 或 -Compiler 参数）
miko-link.bat|.sh            本平台的那一个（不是两个 —— 见 §11.2）
miko.toolchain               内容为本平台的裸脚本名
runtime/miko_runtime.c .h    P2 链接需要
stdlib/core/*.miko           compiler/*.miko 的 import 需要
compiler/*.miko              --self 需要
```

**这不是一份清单，它是一段代码里的循环** —— 没有任何文件需要人工同步。若 `compiler/` 将来多出
一个新的依赖目录，编译器会在 P1 具名要求它，闸门就会红，然后有人把那个目录加进这段循环。
**知识和它的使用者在一起。**

### 1.5 与 `release.yml` 的漂移怎么检测：**包容性测试**，不是清单

`-SourceRepo` 的装配集合与 `release.yml` 的 `cp` 目标集合仍可能漂移（例如 `release.yml` 开始
ship 一个新文件而闸门不知道 —— 那种情况下闸门仍然会绿，因为它不测那个文件）。

**检测它的方式不是再写一份清单，而是一条测试**，`tools/package-assembly-contains-test.ps1`：

```
解析 release.yml 的 "Assemble the package" 步骤，抽出所有 cp 的源路径 →
得到集合 R（release 实际 ship 的）
从 tools/lib/miko-package.ps1 的装配函数得到一个只读的 -WhatIf 成员集合 G（闸门会复制的）
断言 G ⊆ R
```

**为什么在测试里解析 YAML 是可以的，而在闸门里不行** —— 这条区别是本设计的核心：

| 位置 | 解析失败会怎样 | 可接受？ |
|---|---|---|
| **闸门**里解析 `cp` 行 | 解析器漏了一行 → 装配出一个**不完整的包**，闸门随后在 P1 红，**但原因是"闸门装配错了"而不是"发布包坏了"** —— 一个错误的归因 | 否 |
| **测试**里解析 `cp` 行 | 解析器漏了一行 → 集合 R 变小 → `G ⊆ R` 失败 → **红，且消息列出差异** | 是 |

也就是说：**同一个脆弱性，放在闸门里产生假阴性并误导归因，放在测试里产生一条能红的判据。**
这就是纪律 4 的应用 —— 门槛要能红。

**若这条测试被证明无法稳定书写**（`release.yml` 的 `cp` 行含 shell 变量展开、`cp -r` 与
`cp` 混用、`${{ matrix.target }}` 条件分支），Lead 的指示是**报告而不是先造清单**。
我的判断：这个解析**可行**，因为"Assemble the package"步骤（451–475 行）的 `cp` 源路径
全部是字面量或 `*.miko` glob，没有变量展开；Windows 侧的 "Cross-link and package" 步骤
（569–598 行）同样。两条都只有 `$root` 这个**目标**变量，源路径是干净的。
实现时若发现并非如此，我会带回读数而不是私自加清单。

---

## 2. 闸门断言什么（按能抓到的东西从强到弱排序）

顺序按"抓到的事故有多致命"排，不按执行顺序排。执行顺序见 §2.7。

### 2.1 断言 P1 — 包能编译自身（缺文件必须具名，而不是第 3 步的链接错误）

**它抓的是**：发布包漏掉一个 `compiler/*.miko`、漏掉 `stdlib/core` 的某个模块。

**判据**：在包根（cwd = 包根）跑 `./miko --self out/gen1`，要求 exit 0 且 `out/gen1.ll` 存在且
字节数 > 1 000 000（`release.yml` 的 verify-windows 步骤已经在用这个下界，理由是"太小就不是
整个编译器"；实测 4 618 035 B，下界有 4.6× 余量）。

**为什么这条排第一**：它是最可能被一处改动破坏的性质，也是"包完整"的直接证明。而且它**不需要
C 工具链**（M1 实测 144.8 s 成功），所以它能在一个没有 SDK 的环境里独立成立 —— 这一点很重要：
如果 P1 失败，之后的每一条都无意义，而 P1 的失败消息来自编译器自己。

### 2.2 断言 P2 — generation 1 链接

**它抓的是**：`runtime/miko_runtime.c` 缺失/为空、`miko-link.bat` 缺失、`miko.toolchain` 缺失或
指向不存在的脚本、链接脚本被截断。

**判据**：`cmd /c ./miko-link.bat out/gen1.ll out/gen1.exe`（Unix：`bash ./miko-link.sh ...`），
要求 exit 0 且 `out/gen1.exe` 存在且非空。

**关键**：链接脚本必须**从包里**解析，不能用仓库的 `dist/miko-link.bat`。包里的
`miko.toolchain` 内容是裸文件名 `miko-link.bat`（`release.yml` 的 `printf 'miko-link.bat\n'`），
而 checkout 里 `miko.toolchain` 是 `dist/miko-link.bat`。闸门必须验证包内那份能被跟随。

### 2.3 断言 P3 — generation 1 **能运行**，并且**真的能编译**

**它抓的是**：IR 有效但二进制是坏的（这个仓库有过先例：定点成立而产物对每个输入都崩，
`bootstrap.ps1` 头部注释记录了 `%t4 =  i64 %t3, 1` 那次）。

**Lead 的裁定（Decision 3）：P3 拆成两条，两条都要过。** 原稿只有 P3a，Lead 指出它
"几乎不检查任何东西 —— 一个打印版本然后什么也编译不了的二进制能通过"。这个批评是对的。

#### P3a（便宜，毫秒级）— 二进制能启动并自认身份

跑 `./out/gen1.exe --version`，要求 exit 0，且输出含 `(miko-implemented` ——
即 `miko-compiler-find.ps1` 用来区分 self 与 cpp 的那个括号短语。

**它只证明"这个二进制是个能跑起来的 miko"**，不证明它能编译任何东西。作用是在毫秒内
把"链接出来的东西根本不能执行"和"能执行但编译是坏的"分开，日志因此能说清是哪一种。

**不要求版本号是什么**（实测 M7）：`--version` 的版本串来自 **cwd 下的 `miko.buildinfo`**，
不是编译进去的常量。同一个 `dist/miko.exe`：

```
cwd = 仓库根        → miko 0.5.1 (miko-implemented, LLVM IR backend) / commit b44a34e387ac
cwd = 包根          → miko unknown (miko-implemented, LLVM IR backend) / commit unknown
cwd = C:\           → miko unknown ...
```

包里的二进制在包根跑就报 `unknown`，因为 `release.yml` 不复制 `miko.buildinfo`（T102）。
写死版本号会让这道闸门在今天就恒红。

#### P3b（真，约 3 秒）— 编译、链接、运行一个 hello world，输出必须匹配

在包根写一个 `smoke.miko`（内容与 `release.yml` 的 "Smoke test the package" 488 行同形）：

```
fn main() {
    print("package ok");
}
```

然后三步，每步都要成功：

1. `./out/gen1.exe smoke.miko smoke`（编译 + **由 gen1 自己驱动链接**）
2. `./smoke`
3. stdout 必须等于 `package ok`（按 `difftest` 的规范化：CRLF→LF，去尾部空白）

**它抓的是 P3a 抓不到的**：一个能启动、能打印版本、但**编译器主体是坏的**的二进制。
这不是假想的 —— `release.yml` 的 "Smoke test the package"（481–490 行）**已经**对包跑了
同一个动作，说明项目自己认为这是发布包必须通过的最小语义检查。T91 把它变成断言而不是一步
无判据的脚本。

**为什么成本可接受**：一次 hello world 的编译 + 一次链接 ≈ 3 s，相对 P1/P4 的三次
~130 s `--self` 是 0.8%。**这是本方案里性价比最高的一条断言。**

**P3b 依赖 P2 已经成功**（它要链接）。这没问题：P3b 在 P2 之后跑，而 P2 失败时 P3b 不会执行。
但在报告上两者必须分开命名，否则"P2 失败"会被读成"P3b 失败"。

### 2.4 断言 P4 — generation 2、3 编译

**判据**：`./out/gen1.exe --self out/gen2`，然后 `./out/gen2.exe --self out/gen3`，各自 exit 0
且 IR 存在且 > 1 000 000 B。

**为什么必须有 gen2 和 gen3**：只有一对相邻代就区分不了"编译器不收敛"与"起点的产物是旧的"
（`bootstrap.ps1` 106–122 行为此拒绝 `-Generations < 3`，且实测过：`-Generations 2` 在陈旧
stage0 上报"不收敛"并 exit 1，同一输入 `-Generations 3` 干净收敛于 gen2==gen3）。

### 2.5 断言 P5 — **相邻代字节相同**，且 gen1 单独报告

**判据**：`sha256(gen1.ll) == sha256(gen2.ll)` 且 `sha256(gen2.ll) == sha256(gen3.ll)`。
**不要求** `gen1 == gen2 == gen3` 作为一条独立性质。

**这是 `tools/lib/miko-stage0.ps1` 头部注释的核心结论，原样继承**：

> 定点断言在**相邻**代之间（genN == genN+1），从不在整个阶梯上。第一代是阶梯"立足点"的
> 陈述：`-Generations 3` 有两个相邻对，答案不依赖阶梯从哪里开始。

理由（那段注释记录的实测）：2026-11-29 一次陈旧 stage0 给出
`gen1 = ACFAD290...` / `gen2 = gen3 = C2969083...`。若断言全阶梯相等，就会把一次**陈旧起点**
报成"IR 不是定点" —— 一个真实陈述（关于 (gen1,gen2) 这一对）被说成关于编译器。

**Lead 的 M3 读数里三代相等，这是真结果，但它恰好是"阶梯从一个当前产物开始"时的样子。**
它不是"编译器"的性质，是"这次阶梯的立足点"的性质。

**gen1 单独报告**：闸门打印

```
gen1  b21bb24d9ef2fb12  4618035
gen2  b21bb24d9ef2fb12  4618035
gen3  b21bb24d9ef2fb12  4618035
adjacent gen1==gen2: yes
adjacent gen2==gen3: yes
transient: none (gen1 already equals the converged hash)
```

当 gen1 与收敛值不同时：

```
transient before convergence: gen1=acfad290...  (the starting artifact was built from other sources)
```

用词与 `bootstrap.ps1` 的 `bootstrap transient before convergence` 一致，标签相同，读者不会
在两处读到两种说法。**gen1 不同不失败**，因为包里那份 `miko.exe` 在本地装配时可能就是旧的。

### 2.6 断言 P6 — 阶梯在包内，不在 checkout 内（§3 详述）

这条不产出 PASS/FAIL 行，它是**前置拒绝**：闸门在跑任何编译之前先证明自己在一个包里，
证明失败则拒绝运行（exit 78，不是 1），并说清哪一项泄漏了。

### 2.7 执行顺序（与上表顺序不同，故意的）

**执行顺序是"报告"的决定，不是"正确性"的决定**（Lead 的更正）。便宜的排前面是为了快速失败、
让日志第一行就说清坏在哪；它不改变任何一条判据的强度。

```
P6  包完整性/隔离性预检       ← 最先，毫秒级，泄漏则立刻停（exit 78）
P1  gen1 --self               ← ~150 s
P2  gen1 link                 ← ~3 s
P3a gen1 --version            ← 毫秒级（二进制能否启动）
P3b hello world 编译+链接+运行 ← ~3 s（二进制能否真的编译）
P4  gen2/gen3 --self          ← 2 × ~135 s
P5  相邻哈希                  ← 0 s（已经算过）
```

**P3a 在 P3b 之前**：一个根本不能执行的产物在毫秒内被认出来，而不是先去跑一次 3 秒的编译
然后拿到一条 clang 的链接错误。两者分开命名，日志因此能区分"产物不能跑"与"产物能跑但编译坏了"。

P6 放最前是因为它最便宜且**一旦失败后面全部无意义**；若放在最后，一次泄漏要花 6.5 分钟才被
发现，而发现方式还是"数字看起来对但其实是 checkout 的功劳"。

---

## 3. 闸门如何证明自己测的是"包"而不是"checkout"

这是最容易静默违反的一条。一个装配了包、然后用仓库根当 cwd、或让 `miko.toolchain` 从 checkout
继承的闸门，测的是别的东西，而且**它看起来是绿的**。

### 3.1 实测到的三条泄漏通道

| 泄漏 | 实测证据 | 后果 |
|---|---|---|
| **cwd 泄漏** | M5：从 `C:\Windows\Temp` 跑 `miko.exe --self` → `cannot find module token` / `looked for compiler/token.miko` | 好消息：`--self` **强制** cwd 里有 `compiler/`。坏消息：如果闸门把 cwd 设成仓库根，它读的是**仓库的** `compiler/`，包里的 `compiler/` 从来没被读过 —— 这正是"包缺文件也能绿"的通道 |
| **toolchain 泄漏** | 编译器找链接脚本的顺序是 `miko.toolchain` → `dist/miko.toolchain` → `build/miko.toolchain`（`SELF_BACKEND_KNOWN_ISSUES.md` §2），**全部相对 cwd** | cwd=仓库根时，读到的是仓库的 `miko.toolchain`（内容 `dist/miko-link.bat`），包里的 `miko.toolchain`（内容 `miko-link.bat`）永远不会被跟随 |
| **`--version` 泄漏** | M7：版本来自 cwd 的 `miko.buildinfo` | cwd=仓库根时，包的二进制报出仓库的版本号 —— 一个关于 checkout 的读数被当成关于包的结论 |

**三条通道的共同点：它们全部由 cwd 决定。** 所以隔离性的核心不是"设置一个环境变量"，而是
**cwd 必须是包根，且包的父目录链上不能有 `compiler/`、`runtime/`、`stdlib/`、`miko.toolchain`**。

### 3.2 隔离性检查（P6，前置拒绝）

在跑任何编译之前，闸门断言全部五项，任一失败即 **exit 78**（`ENV_UNREADY`，不是 1 —— 这是
"闸门无法把自己摆到能回答问题的位置"，不是"包是坏的"）：

```
I1. cwd 就是包根（Resolve-Path . == Resolve-Path <package>），不是仓库根，不是 out/
I2. 包根不含 src/ build/ build-*/ include/ CMakeLists.txt .git .github cmake/ tools/
    （逐项 Test-Path，命中即失败并列出命中的路径）
I3. 包的父目录链上不含 src/ CMakeLists.txt compiler/ miko.toolchain
    （防止把包解到仓库的 out/ 下之后，向上真的能走到一棵 checkout 的源头）
I4. 包内 miko.toolchain 存在，内容经归一化（去 ./ 前缀、取 basename）后等于包内实际存在的
    那个链接脚本名（package-check.ps1 121–144 行已经实现了同样的归一化，复用它的规则）
I5. 包内不含 miko.buildinfo —— 若存在，闸门必须**报告它存在**并说明"版本断言 P3a 因此可能读到
    它"，不得静默使用
```

### 3.2.1 决定：包解到**系统临时目录**（Lead 的 Decision 1），已实测

Lead 裁定：**解到系统临时目录**，隔离检查因此不用妥协；**失败时把包的 `out/` 内容复制回
`<repo>/out/release-self-bootstrap-<timestamp>/`**，让 `gate.yml` 已有的 `out/**/*.ll` artifact
glob 收得到。

Lead 同时给了一个**必须实测而不是依赖的先决条件**：`miko-stage0.ps1:491-495` 那次教训是
"用 `GetTempPath()` 做**子进程继承 TMP 去写**的 scratch 目录"；这里的包目录是**显式传入的路径**，
被侧脚本自己按包根解析 `miko.toolchain` —— 两者不同。但必须量。

**已实测（本轮）：**

| 测什么 | 结果 |
|---|---|
| 包在 `[System.IO.Path]::GetTempPath()\miko-t91-tempcheck` 下，祖先链 | `...\Temp` 及其上全部无 `src/`、`CMakeLists.txt`、`compiler/`、`.git` —— **I3 干净** |
| 在该位置跑 gen1 `--self`（裸调用） | **exit 0**，148 420 ms，4 618 035 B |
| 在该位置跑 link，套用 `Get-MikoEnv -Mode auto` 的**完整注入** | **exit 0**，979 456 B，`--version` exit 0 |
| 在该位置跑完整三代 + 两次中间链接 | gen1=gen2=gen3=**b21bb24d9ef2fb12**，均 4 618 035 B，相邻对两次都相等 |

关键点：`Get-MikoEnv` 注入的 `TMP`/`TEMP` 指向**仓库的** `out/tmp-env`（实测确认），
而包在系统临时目录 —— **这个组合是成功的**。也就是说 `miko-stage0.ps1` 那次失败的前提
（子进程的 TMP 不可写）在这里不成立，因为注入的 TMP 是 `Get-MikoEnv` 已经验证过可写的目录。

**所以 Decision 1 采纳，无需回退到 `out/`。**

### 3.2.2 失败时的证据回拷（Decision 1 的第二半）

闸门在 `finally` 里（无论成败）做一次：

```
if (失败 或 -KeepEvidence) {
    dest = <repo>/out/release-self-bootstrap-<yyyyMMdd-HHmmss>/
    copy <package>/out/*.ll,*.ast,*.sema,<log> -> dest
    打印 dest
}
```

**为什么要回拷而不是直接留在临时目录**：`gate.yml:366-380` 的 "Keep the artefacts on failure"
用 `out/**/*.ll` 的递归 glob。留在系统临时目录的 IR 收集不到，而 IR 是"为什么这代没收敛"的
唯一证据（`bootstrap.ps1:99` 的注释：converged hash 没有 IR 可看就不是证据）。

**回拷失败不能变成判据**：与 `miko-workdir.ps1` 的 `Complete-HarnessWorkDir` 同一条原则 ——
清理/搬运的失败不是判决。回拷失败只打印一行警告，不改退出码。

### 3.2.3 阻塞缺陷：`GetTempPath()` 在本项目的约定下返回 checkout 内部（已修）

**Lead 用 `red-test -Full` 发现的，是我加载了 `GetTempPath()` 却没查清 `miko-env.ps1` 对它做了什么。**

机制（`tools/lib/miko-env.ps1:714-717`，其文件头第 24 行明说）：

```
- TMP is redirected into the checkout (out/tmp-env), never inherited.
```

`GetTempPath()` **读 TMP**。所以在本项目自己的 harness 约定下：

```
$env:TMP = <repo>\out\tmp-env
[System.IO.Path]::GetTempPath()  =  <repo>\out\tmp-env\
```

于是包被放进 checkout 内部，**I3 正确地拒绝**，闸门在 **0.6 s** 内 exit 78：

```
ancestor ...\miko-team-toolchain\out\tmp-env
ancestor ...\miko-team-toolchain   [CMakeLists.txt,.git,miko.toolchain]
ENV_UNREADY(I3): the gate cannot prove it is testing a package
```

同一个闸门在真实系统临时目录下是绿的（412 s）。**所以闸门的正确性依赖一个本项目刻意改写的
环境变量**，而且失败读起来像"环境没准备好"，而不是"闸门找不到放包的地方"。

**这是同一个陷阱第二次咬人。** `tools/lib/miko-stage0.ps1:491-495` 记录了一个探针因为
`GetTempPath()` 与子进程 TMP 不一致而拒绝了一次**好构建**（`failed to open file ...probe.ast`）。
那条记录就在本闸门已经加载的文件里。

#### 修法：`Find-MikoPackageRoot`，绝不使用 `GetTempPath()` 作为首选

候选按序，第一个"可写 + 在任何 checkout 之外"的胜出：

```
1. $env:MIKO_PACKAGE_ROOT      显式覆盖（CI 或特殊布局）
2. %SystemDrive%\Temp          本机 = C:\Temp
3. %ProgramData%\Temp
4. /tmp                        POSIX
5. GetTempPath()               仅当它在任何 checkout 之外
```

全部失败 → **具名 `ENV_UNREADY(NO_PACKAGE_ROOT)`**，并逐条打印每个候选的判决与原因。
**无论选了哪个都打印路径与来源**，因为下一个读代码的人需要知道证据去了哪里。

实测（TMP 指向 `out/tmp-env`）：

```
usable   C:\Temp                           [%SystemDrive%\Temp]
usable   C:\ProgramData\Temp               [%ProgramData%\Temp]
usable   /tmp                              [/tmp]
rejected <repo>\out\tmp-env\               [GetTempPath() ...] an ancestor is a checkout, so a
                                                               package here would not be isolated
```

**"在 checkout 之外"用的是与 I3 完全相同的 marker 表**（`MikoReachabilityMarkers`）。
一致性是重点：若解析器用另一套规则，它会把一个 I3 随后拒绝的目录交回来，失败就会看起来像
"环境坏了"而不是"两个函数意见不一致"。

#### 这个缺陷在修完之后**立刻在负对照脚本里复发了一次**

修完闸门后第一次跑 `red-test -Full`（TMP 指向 `out/tmp-env`）得到：

```
ok: the good package passes (415s)
ok: with TMP inside the checkout, the package root resolves to C:\Temp ...
ok: refused - NC-1 / NC-3 / NC-4 ...
FAILED: the assembled package is not isolated: I3: an ancestor of the package is a checkout:
        ...\miko-team-toolchain holds CMakeLists.txt, .git, miko.toolchain
EXIT=1  WALL=599.7s
```

**原因：红测脚本自己的 scratch 目录还在用 `GetTempPath()`。** 闸门修好了，测试它的人没修 ——
于是**测试脚本犯了闸门刚被修掉的那个缺陷**，而且是它自己的最后一条断言把它抓住的。

**这条比缺陷本身更有价值**，因为它证明了这个陷阱的形状不是"某个函数写错了"，而是
**"`GetTempPath()` 在这个仓库里是一个语义错误的调用，而它的错误是静默的、可复发的"**：
任何新代码只要想"找个临时目录"，就会自然地写出它。

修法：红测脚本也用 `Find-MikoPackageRoot`，并在注释里写明这是它第二次咬人。
**一个能被同一个人在同一天犯两次的错误，不是注意力问题，是需要一个函数的问题。**

#### 修完之后又撞出一个更严重的：一个会删掉 `C:\Temp` 的清理路径

把红测脚本的 scratch 改到 `C:\Temp` 之后，第三次运行在 `NC-1` 处失败：

```
STDERR: Copy-Item: ...: 找不到路径 "C:\Temp\miko-rsb-red-<...>\good"，因为该路径不存在。
EXIT=1  WALL=454.2s
```

原因是我在 TMP 解析测试里写的一行清理：

```powershell
Remove-Item -LiteralPath (Split-Path -Parent $probePackage) -Recurse -Force
```

`$probePackage` 是 `C:\Temp\miko-red-probe-<guid>`，所以 `Split-Path -Parent` 是 **`C:\Temp`** ——
**这行代码删掉了整个 `C:\Temp`，包括同一次运行自己的 scratch 树。**

**这是本任务里最严重的一处，而且是我自己写的。** 它是"一个看起来在做正确事情的路径"
的极端形态：清理探针目录是对的，`Split-Path -Parent` 用来"退回我创建的那个目录"是错的，
两者拼在一起就是无差别删除。

修法与加固（三处，全部已实现并实测）：

1. **只删自己创建的目录**，并断言名字前缀：
   `if ($probeDir -and (Test-Path $probeDir) -and (GetFileName($probeDir)).StartsWith('miko-red-probe-'))`。
   这是 `tools/lib/miko-workdir.ps1` 已经立下的规矩（"a harness may only ever delete a
   directory it created itself"），而我**在写一个专门检查"这是不是你以为了那个东西"的闸门的
   测试时违反了它**。
2. **`New-MikoReleasePackage` 拒绝替换浅路径**：深度 ≤ 1（盘根）抛错。
3. **拒绝替换共享临时目录**（`%SystemDrive%\Temp`、`%ProgramData%\Temp`、`/tmp`、
   `$env:MIKO_PACKAGE_ROOT`）与**含 checkout marker 的目录**。

实测：

```
C:\                                    -> refused (drive root or shallower)
C:\Temp                                -> refused (shared temporary directory)
C:\ProgramData\Temp                    -> refused (shared temporary directory)
<repo>                                 -> refused (contains CMakeLists.txt)
C:\Temp\miko-guard-ok-<guid>           -> ok, 21 files      ← 合法路径不受影响
```

**为什么第 2、3 条必须存在**：包根是 `Find-MikoPackageRoot` 选出来的，而调用方如果误把
**包根本身**当成"一个我要重建的包目录"传给 `-Destination`，第 2 条挡不住 `C:\Temp`
（深度是 1 还是 2 取决于盘符写法），第 3 条才挡得住。**这两条是我在写完删除 bug 之后
回头补的，不是一开始就想到的 —— 记在这里，因为"清理路径必须是自己创建的目录"
这条规矩只有在它被违反过一次之后才会被人真正读进去。**

**答：不是，而且这个不对称是真的 —— 项目的 TMP 约定比看上去窄。**

实测把两个需求分开：

| 需求 | 谁需要 | 实测结果 |
|---|---|---|
| 包必须在 checkout **之外** | 包（否则 cwd 泄漏检测失效，I3） | 包在 `C:\Temp` → 绿 |
| 子进程要有**可写**的 TMP 放中间文件 | clang / 编译器 | TMP 在 `out/tmp-env` → `--self` exit 0 |

**两者独立，可以同时满足。** 直接验证：包在 `C:\Temp`、子进程 `TMP=<repo>\out\tmp-env`，
`--self` **exit 0** 且产出 IR。

所以 `miko-stage0.ps1:491-495` 那次失败**不是**"系统临时目录不可写"，而是
**"那个探针把 `GetTempPath()` 用作一个子进程要写的目录，而子进程的 TMP 已经被重定向到别处"**。
TMP 约定的真正范围是「**子进程**的中间文件」，不是「所有临时文件」，更不是「包可以放的地方」。
把它推广到后者，就得到了今天这个 0.6 秒的假 ENV_UNREADY。

这是 §4 的核心，但在这里先说明**它为什么是隔离性的证明**：

NC-4（见 §4）在包内删掉 `compiler/token.miko`，但同时**仓库树里有完整的 `compiler/`**。
如果闸门的 cwd 泄漏到仓库根，那么删掉包里的文件**不会**让闸门失败 —— 它会用仓库的
`compiler/` 编译成功。**所以 NC-4 通过 = 隔离性成立**，而不只是"闸门能红"。

这是本方案里最关键的负对照设计：**它同时测两件事，且这两件事必须同时成立才绿。**

#### Lead 的问题：`out/tmp-env` 有时是包的正确位置吗？

**答：不是，而且这个不对称是真的 —— 项目的 TMP 约定比看上去窄。**

实测把两个需求分开：

| 需求 | 谁需要 | 实测结果 |
|---|---|---|
| 包必须在 checkout **之外** | 包（否则 cwd 泄漏检测失效，I3） | 包在 `C:\Temp` → 绿 |
| 子进程要有**可写**的 TMP 放中间文件 | clang / 编译器 | TMP 在 `out/tmp-env` → `--self` exit 0 |

**两者独立，可以同时满足。** 直接验证：包在 `C:\Temp`、子进程 `TMP=<repo>\out\tmp-env`，
`--self` **exit 0** 且产出 IR。

所以 `miko-stage0.ps1:491-495` 那次失败**不是**"系统临时目录不可写"，而是
**"那个探针把 `GetTempPath()` 用作一个子进程要写的目录，而子进程的 TMP 已经被重定向到别处"**。
TMP 约定的真正范围是「**子进程**的中间文件」，不是「所有临时文件」，更不是「包可以放的地方」。
把它推广到后者，就得到了今天这个 0.6 秒的假 ENV_UNREADY。
### 3.3 负对照必须证明隔离性真的在起作用（不只是"闸门能红"）

这是 §4 的核心，但在这里先说明**它为什么是隔离性的证明**：

NC-4（见 §4）在包内删掉 `compiler/token.miko`，但同时**仓库树里有完整的 `compiler/`**。
如果闸门的 cwd 泄漏到仓库根，那么删掉包里的文件**不会**让闸门失败 —— 它会用仓库的
`compiler/` 编译成功。**所以 NC-4 通过 = 隔离性成立**，而不只是"闸门能红"。

这是本方案里最关键的负对照设计：**它同时测两件事，且这两件事必须同时成立才绿。**

\1：I4 通过之后，`miko.toolchain` 仍可能指向一个**存在但内容坏掉**的脚本。
那种情况落在 P2，消息来自 clang，达不到纪律 259。**本方案明说不覆盖**（§8.7），
而不是假装覆盖。

### 4.3 负对照的"好输入"那一半（纪律 256 的第一次执行）

每一条红色负对照必须与一次**绿色首次执行**配对，否则区分不了"闸门工作"与"闸门恒红"：

```
GOOD-1  未经变异的归档                         → exit 0，P1–P5 全绿
GOOD-2  现场从 -SourceRepo 装配（显式清单）    → exit 0，与 GOOD-1 相同的哈希
GOOD-3  一个"陈旧起点"的包（gen1 报 transient）→ exit 0，且日志里有 transient 行
        （这条证明 P5 用的是相邻对，不是全阶梯；若闸门要求全相等，GOOD-3 会红）
```

**GOOD-3 是 P5 设计正确性的唯一证明**：拿一个由旧源构建的 `miko.exe` 放进包，gen1 会等于旧
编译器，gen2==gen3 等于新编译器。全阶梯断言会红；相邻对断言会绿并报告 transient。

> **GOOD-3 怎么造**：`tools/head-compiler-snapshot.ps1` 已经存在，可以取一个历史 commit 的
> 编译器；或者简单地用 `-Force` 之前的 `dist/miko.exe`。这是实现阶段要解决的第一件事，
> 因为它决定 GOOD-3 能不能自动化。


### 3.4 NC-8 实测不可达 —— 一个负对照瞄准了 CLI 到不了的状态（实现阶段的更正）

原设计里 NC-8 是"把 cwd 设成仓库根，`-Package` 仍指向包，闸门必须在 P6 拒绝"。
**实测：闸门没有拒绝，exit 0，跑完了全程。**

原因不是缺陷，是设计使然：`-SourceRepo` 的语义是"从一个 checkout **装配**"，而闸门
**总是把包装配到系统临时目录**（Decision 1）。所以无论哪个树提供了文件，产物都是隔离的。
**"包就是仓库根"这个状态在这条 CLI 路径上根本到不了。**

**这是纪律 256/259 的一个实例，值得记下来**：一个瞄准不可达状态的负对照什么都没证明；
更糟的是，如果它因为别的原因变红了，就会被当成隔离性的证据引用。**所以它被删除，
而不是留着好看。**

替换方案（已实现）：

- **I1 保留在 `Test-MikoPackageIsolation` 里**，作为对"任何将来直接传包路径的调用者"的纵深防御，
  并在负对照测试里**按单元测**（`Test-MikoPackageIsolation -Package <repoRoot> -RepoRoot <repoRoot>`
  必须拒绝且消息含 `repository root`），而不是走一条到不了那里的 CLI 路径；
- **加一条断言"装配出的包确实在仓库之外且通过 I1–I5"** —— 这才是替代 NC-8 的那条性质，
  因为它是让 CLI 路径安全的原因。

---

## 4. 负对照（纪律 256 / 259）

纪律 256：新守卫上线必须同时有"好输入通过"与"坏输入拒绝"两次首次执行。
纪律 259：**拒绝那条的失败消息必须与目标缺陷语义相关** —— 一条与目标无关的拒绝消息，
等于这道守卫没有在守那件事。

### 4.1 每个负对照：改什么、期望什么消息

| # | 变异（在解包后的包副本上） | 期望 | 期望消息（**实测原文**） |
|---|---|---|---|
| **NC-1** | 删 `compiler/token.miko` | exit ≠ 0，在 **P1** 停下 | `miko: cannot find module token for the self build` / `miko: looked for compiler/token.miko` ✓ 实测 |
| **NC-2** | 删整个 `compiler/` | exit ≠ 0，在 **P1** 停下 | 同上（实测：消息完全相同，因为第一个找不到的模块仍是 token） |
| **NC-3** | 删 `runtime/miko_runtime.c` | exit ≠ 0，在 **P2** 停下 | `miko: cannot find runtime\miko_runtime.c beside the link script or in the working directory` ✓ 实测 |
| **NC-4** | 删 `compiler/token.miko`，**同时仓库树保持完整** | exit ≠ 0，在 **P1** 停下 | 同 NC-1。**这是隔离性证明**：cwd 若泄漏到仓库根，此例会绿 |
| **NC-5** | `miko.toolchain` 改成 `miko-link.sh`（包内只有 `.bat`） | exit 78，在 **P6/I4** 拒绝 | `T91: miko.toolchain names 'miko-link.sh' but the package contains 'miko-link.bat'`（措辞沿用 `package-check.ps1:141`） |
| **NC-6** | 把 `miko.toolchain` 删除（三个候选位置都没有） | exit 78，在 **P6/I4** 拒绝 | `T91: miko.toolchain is missing; without it the compiler takes its fallback link path` |
| **NC-7** | 把 `src/` 复制进包 | exit 78，在 **P6** 拒绝 | `I2: the package contains src, which a release archive does not ship` ✓ 实测 |
| **NC-8** | ~~cwd 设为仓库根~~ **← 实测不可达，已改为 I1 单元判据** | — | 见 §4.4 |
| **NC-9** | `runtime/miko_runtime.c` 截断为 0 字节 | exit ≠ 0，在 **P2** 停下 | clang 的链接错误（`undefined symbol: miko_*`）—— **弱**，见 §4.2 |

### 4.2 每条负对照**证明的是哪件事** —— 强度分级（读者不得把它们当同等强引用）

Lead 的更正：原稿只说"两个负对照的消息与目标无关"，但没有说清**哪条强、哪条只是"红了一下"**。
这是必须写清的，因为后来者会把"闸门变红了"一律当成同等证据，而这正是纪律 256 的教训
（"它红了"与"它工作了"在退出码上无法区分）。

**分三级，逐条标注。判据不是"是否红"，是"消息文字是否指认被破坏的那件事"。**

#### 强 —— 消息由**被破坏对象的自身解析器**发出，指认了缺失的具体名字

| NC | 消息来源 | 为什么算强 |
|---|---|---|
| **NC-1** 缺 `compiler/token.miko` | **编译器自己**（`--self` 的模块解析） | 消息含 `token` 与 `compiler/token.miko` —— 正是被删掉的那个文件。**这条是 P1 判据的直接证明** |
| **NC-2** 缺整个 `compiler/` | 编译器自己 | 同上（第一个找不到的模块仍是 token）。它证明 P1 在**整目录缺失**时也具名，而不是只对单文件具名 |
| **NC-3** 缺 `runtime/miko_runtime.c` | **链接脚本自己**（`miko-link.bat:70-73`） | 消息含完整相对路径 `runtime\miko_runtime.c`。**这条是 P2 判据的直接证明** |
| **NC-5** `miko.toolchain` 指错脚本 | **闸门的 I4**（复用 `package-check` 的归一化规则） | 消息同时说出 `miko-link.sh`（文件名）与 `miko-link.bat`（实际存在）—— 两者都是被破坏对象的身份 |
| **NC-6** 删 `miko.toolchain` | 闸门的 I4 | 消息点名 `miko.toolchain` 并说明后果（走回退路径） |
| **NC-7** 包里有 `src/` | 闸门的 I2 | 消息点名 `src/` |
| **NC-8** cwd 不是包根 | 闸门的 I1 | 消息说出两个路径 |

#### 中 —— 消息指认了缺失的**类别**，但不指认具体文件

| NC | 消息来源 | 差在哪 |
|---|---|---|
| **NC-9** `runtime/miko_runtime.c` 截断为 0 字节 | clang | 消息是 `undefined symbol: miko_char_at`（或类似的**符号名**），它指认"有一个 miko 运行时符号没人实现"，但**不指认 `runtime/miko_runtime.c` 这个文件**。一个把 `.c` 换成错误的非空内容也会得到同类消息。**够用于"闸门对这个变异变红"，不够用于"闸门在守这个文件"** |

#### 弱 —— 只证明"有东西失败了"，消息与变异的语义无关

| NC | 为什么弱 | 处理 |
|---|---|---|
| **NC-4**（隔离性证明） | **这条是特例，见下** | 单独说明 |

#### NC-4 的强度必须单独说，因为它是最重要的一条

**NC-4 的判据不是"消息内容"，是"绿/红这个二值本身"。** 这使它成为本方案里唯一一条
**判据是二值结果而非消息文字**的负对照，理由如下：

- 变异：删包里的 `compiler/token.miko`，**仓库树保持完整**。
- 期望：**红**。
- 如果 cwd 泄漏到仓库根，闸门会用**仓库的** `compiler/token.miko` 编译成功 → **绿**。

所以"红"这个结果本身就在陈述"隔离性成立"，不需要消息帮助。但为了让这条也满足纪律 259
（消息必须与目标缺陷相关），NC-4 的**期望消息与 NC-1 相同**（编译器点名 `token`）——
它同时满足两种强度：

```
NC-4 = 二值判据（红 ⇒ 隔离性成立） + 消息判据（点名 token ⇒ 失败原因正确）
```

**任何引用 NC-4 的地方必须同时引用这两半**，只引用"它红了"会丢掉隔离性那一半，
只引用"消息点名 token"会丢掉隔离性那一半。这是本方案里唯一一条**双判据**负对照，
实现时两者都要断言。

#### 原来 NC-5/NC-6 的设计被取代，理由记在这里

原稿让 NC-5/NC-6 落在 P2 并期望 clang 的消息。那条路走不通：
`SELF_BACKEND_KNOWN_ISSUES.md` §2 已记录，缺 `miko.toolchain` 时编译器走**回退路径**
（直接 spawn clang），而回退路径的失败消息是
`lld-link: error: could not open 'm.lib'` 或
`error: 'return' with a value in a function that returns nothing` ——
**两者都与"链接脚本没配好"无关**，且后者看起来像编译器拒绝合法代码（那条注释记录它曾把人
引到错误方向并写了一个"独立地是真的"的错误修复）。

**所以 I4 必须前置到 P6**，让闸门在**编译之前**就具名拒绝。这是为保证纪律 259 而做的
**结构改动**，不是措辞改动：把一个"消息会不相关"的检查，换成一个"消息必然相关"的检查，
且它更便宜（毫秒 vs 3 秒链接）。

---

## 5. 跑在哪里

### 5.1 决定：**gate workflow**，不进 release workflow

理由分三层。

**(a) 与 release 的 stage 1 + 定点比较不重复 —— 它们回答不同的问题。**

`release.yml` 现有两步：

- "Build stage 1"（366–379 行）：用 **C++ 编译器**（`build/miko`）编译 `compiler/main_ll.miko`
  产出 `stage1/miko.ll`，链接成 `stage1/miko`，然后 `./stage1/miko --version`；
- "Self-hosting reaches a fixed point here too"（429–436 行）：`bootstrap.ps1 -StartCompiler
  stage1/miko -Generations 3`，在**完整 checkout 里**跑阶梯，写 ledger。

这两步的输入是 **checkout（有 `src/`、有 `build/`、有 `CMakeLists.txt`）**，起点是 **C++ 编译器
刚造出来的 stage1**。它们证明的是"这套源码能自举"。

T91 闸门证明的是"**这个发布包**能自举"。区别是实质的，不是措辞：

| 问题 | release 的 stage 1 + bootstrap | T91 闸门 |
|---|---|---|
| 输入是什么 | checkout | 归档解包后的目录 |
| `src/` 可达吗 | 是 | **否**（P6/I2 强制） |
| C++ 编译器在吗 | 是（`build/miko`） | **否**（包里没有） |
| 起点是谁 | stage1（刚由 C++ 编译器造出） | 包里的 `miko.exe` |
| cwd | 仓库根 | 包根 |
| 抓到的问题 | 源码不能自举 | **包不完整 / 包依赖 checkout / 包的链接脚本不可跟随** |

一个让 `dist/miko.exe` 依赖 `src/` 的改动：release 的两步**全部绿**（stage1 由 C++ 编译器造，
bootstrap 在 checkout 里跑），T91 闸门**红在 P1**。

**(b) release workflow 里做这道闸门会太晚，且太贵。**

- 太晚：`release.yml` 的 `build` job 已经在 90 分钟上限下跑 12–18 分钟/平台。再加 6.5 分钟的
  三代价梯（§6）× 6 平台，且在**已经开始发布**的路径上。闸门应该在 CI 的日常路径上拦住问题，
  不是在发布时才告诉人。
- 太贵：`release.yml` 的 Windows 两个 target 是**交叉编译**（在 Linux 上产出 Windows 包）。
  交叉编译出来的 `miko.exe` **不能在 Linux 上运行**，所以 T91 的整个阶梯在 cross 作业里根本
  无法执行。要跑只能在 `verify-windows` 作业（真 Windows runner），那里已经跑了 `--self`
  （728–739 行）但**没有链接、没有 gen2/gen3、没有相邻哈希**。

**(c) 但有一件事 release 里该做，且成本近零。**

`verify-windows` 的 "Compile the compiler on Windows"（728–739 行）已经跑 `--self` 并要求
IR > 1 000 000 B —— 那是 P1 的一半，在交叉构建的产物上。T91 闸门进 gate 之后，release 的
这一步可以保留（它测的是**交叉产物**，gate 测的是**本机构建产物**，两者不重叠）。

**不做的事**：不在 release 里加三代价梯。理由见上，且这条决定要写进方案，否则下一轮会有人
"顺手"加进去，然后一次发布要多花 40 分钟且可能因环境差异红在交叉平台上。

### 5.2 gate workflow 里的位置与标签

`gate.yml` 的 `gate` job（windows-latest）在 "Bootstrap the self-hosted compiler"（257–264 行）
之后、"Debug information"（284–316 行）之前插入一步：

```yaml
- name: The release package can compile itself
  shell: pwsh
  run: |
    # 装配一个 release 形状的包，在它内部跑三代阶梯。
    # 与上一步的 bootstrap 不重复：那一步在 checkout 里跑，这一步在包里跑。
    # 装配集合由编译器需要什么决定（§1.4），不读任何清单文件。
    pwsh -NoProfile -File tools/release-self-bootstrap.ps1 `
      -RepoRoot . -SourceRepo . `
      -Json out/release-self-bootstrap.json
    if ($LASTEXITCODE -eq 78) { throw "the package gate could not be set up (EX_CONFIG)" }
    if ($LASTEXITCODE -ne 0) { throw "the release package does not compile itself" }
```

脚本名取 **`tools/release-self-bootstrap.ps1`**，与 `GLOBAL_QUEUE.md` 第三优先级里
T91 那一行的命名一致（队列已经这么写了，方案跟着队列走，不另起名字）。

**标签**：新标签 **`package-selfbootstrap`**。不用 `harness-selftest`，因为那个标签的语义是
"不需要编译器就能跑的自测"，而 T91 需要 `dist/miko.exe` 与 C 工具链 —— 一个语义是"不需要
编译器"的标签不能承载一个需要编译器的测试。`harness-tests-registered.ps1` 的 `$labels` 表
（精确计数，改测试必须改数字）加 `'package-selfbootstrap' = 2`（闸门 + 它的负对照测试）。

### 5.3 装配集合与 `release.yml` 的漂移：包容性测试

见 §1.5。摘要：**不建清单文件。** 闸门的装配集合 G 由代码决定（§1.4），一条测试断言
G ⊆ R，R 从 `release.yml` 的 `cp` 源路径解析得到。解析放在**测试**里而不是闸门里，
因为解析失败在测试里是红，在闸门里是错误归因。

### 5.4 Linux 那一侧

`gate.yml` 的 `linux` job（397 行起）也应加一步。理由：`--self` 的 cwd 语义、`miko-link.sh`
的 `-lm`、POSIX 的路径分隔符都是**只在 Linux 上暴露**的分支。**但本方案不要求它第一轮就上**：
先在 Windows 上立住（与 `bootstrap.ps1` 的既有事实一致），Linux 作为 stage 4（见 §7）。

---

## 6. 成本

### 6.1 实测（本机，Windows，LLVM 22.1.8，皆在 vcvars64 环境下）

#### 先更正 Lead 的一个前提

Lead 的要求是"把 540 s 与 1200 s 报在 412 s 旁边，因为 **412 与 540 的差就是隔离与证据机器**"。
**这个前提不成立，实测可以分开：412 与 540 不是同一件东西的两种计量，而是两件不同的事。**

| 数 | 是什么 | 里面包含 |
|---|---|---|
| **386 775 ms** | 手工纯阶梯（三轮 `--self` + 三轮 link） | 只有编译与链接 |
| **407–421 s** | **闸门本体**（P6→P5 一次完整运行） | 阶梯 + 装配 + 隔离预检 + P3b 冒烟 |
| **539 / 566 s** | **`red-test -Full`（9 例）** | 闸门跑**一次好输入** + 8 个变异各自的运行 |
| **1200 s** | ctest 的 `TIMEOUT`（不是耗时） | 只是上限，从未被接近 |

**关键：412 与 421 是同一次测量的两次读数**（都是"闸门对一个好包"），340–390 s 的抖动是
机器负载。**所以 412 → 540 的 ~130 s 不是隔离与证据的成本，而是 `red-test` 里 NC-3 的代价**：
NC-3 删掉 `runtime/miko_runtime.c`，而 **P1 不需要 runtime** —— 所以它必须先跑完一整代
`--self`（~130 s）才有资格在 P2 的链接处失败。

That is worth stating plainly: **the isolation and evidence machinery is not what costs 130 s.**
It costs under 4 s. The 130 s is one negative control being *correctly* staged late in the pipeline,
because the P1/P2 split means a runtime-file removal is not detectable until link time.

#### 闸门本体 ~410 s 的分解

| 项 | 成本 | 说明 |
|---|---|---|
| 三轮 `--self` | ~390 s | 这是闸门存在的原因，无法压缩 |
| 三轮 link | ~9 s | |
| 装配（复制 21 个文件到 checkout 之外） | <1 s | 这就是"在包里跑"与"在 checkout 里跑"的全部区别 |
| P6 隔离预检（I1–I5 + 祖先链遍历） | <100 ms | 放最后的话，一次泄漏要 6.5 分钟才发现 |
| P3b hello world 编译+链接+运行 | 0.8–3 s | P3a 只证明能启动；P3b 才证明能编译 |
| 证据回拷 | **成功时 0 s** | 只在失败或 `-KeepEvidence` 时写 4.6 MB×3 |

#### `red-test -Full` ~540–580 s 的分解（逐例实测）

| 例 | 成本 | 为什么是这个数 |
|---|---|---|
| 好输入（闸门完整跑一次） | **~410–421 s** | 纪律 256 的第一次执行 |
| NC-5 / NC-6 / NC-7 / NC-7b / I1 / resolver | **<1 s** | 全部在 P6 停下，不编译 |
| NC-1（删 `compiler/token.miko`） | **~3 s** | P1 立刻失败（模块找不到） |
| **NC-3（删 `runtime/miko_runtime.c`）** | **~130 s** | **P1 成功**（emit 不需要 runtime），到 P2 才失败 |
| NC-4（隔离证明） | **~3 s** | P1 立刻失败 |
| 合计 | 421 + 0 + 3 + 130 + 3 ≈ 557，加装配开销 ≈ **580** | 与实测 579.8 s 吻合 |

**给要打开 opt-in 的人**：

- 每个 push 付的是 **~410 s**（闸门本体）；
- **~540–580 s 只在改动闸门本身时付**（`red-test -Full`），不进每个 push 的路径；
- 若想把 NC-3 的 130 s 除掉，切法见 §6.3 —— 但那会让"runtime 文件缺失"在 P1 而不是 P2 被
  发现，也就是把一条"点名文件"的消息换成一条"链接失败"的消息。**不建议。**

#### 逐阶段原始读数

| 阶段 | 耗时 |
|---|---|
| gen1 `--self` | 122 090 ms（闸门实测 129.4–131.9 s） |
| gen1 link | 2 702 ms（闸门实测 2.7–3.1 s） |
| gen2 `--self` | 126 430 ms（闸门实测 130.0–137.8 s） |
| gen2 link | 2 872 ms |
| gen3 `--self` | 128 489 ms（闸门实测 130.0 s） |
| gen3 link | 2 669 ms |
| **三代合计** | **386 775 ms ≈ 6 min 27 s** |

裸 shell 下 gen1 `--self` 单独测得 144 758 ms（比 vcvars 下的 122 090 ms 慢 19% —— 
两次测量之间机器负载不同，两个数都记下来，闸门用 **~150 s/代** 作为上界估算）。

每次 `--self` 产出 **4 618 035 B** IR；每次 link 是 clang 对 ~4.6 MB IR + 162 KB runtime C 的
一次调用，产出 ~1 MB PE。

### 6.2 在 gate 里可接受吗

**可接受，但不是宽裕的。**

- gate 的 `gate` job **没有 job 级 `timeout-minutes`**（`release.yml` 的 `build` job 有 90 分钟，
  `gate.yml` 的 `gate` job 未设，走 GitHub 默认 6 小时）。所以 6.5 分钟不会被 job 上限砍掉。
- 与既有步骤比：`difftest` 的 ctest TIMEOUT 是 1800 s，`bootstrap.ps1` 的 ctest TIMEOUT 是
  3600 s。T91 的 6.5 分钟在同一个量级，且比 `bootstrap.ps1 -Generations 3` 本身小得多
  （那一步跑三代**且每代编译整个 tests/diff 语料 120 条**）。
- 结论：**P1–P5 全跑，不裁剪。**

### 6.3 如果不接受，切哪里（写下来，免得下次重新设计）

按"砍掉它损失什么"排序，从最该砍开始：

1. **砍 gen3**（省 128 s，33%）：代价是只剩一对相邻（gen1,gen2），**无法区分"不收敛"与
   "陈旧起点"** —— 这就是 `bootstrap.ps1` 拒绝 `-Generations 2` 的理由。**不建议砍**，
   除非同时接受"这道闸门在陈旧起点上会误报"。
2. **砍 P2/P3 的链接**（省 3 s，<1%）：收益近零，不建议。
3. **砍 P1–P3 的 gen1，直接用包里 `miko.exe` 当 gen1**（省 144 s，37%）：**这是唯一有意义的
   裁剪**。包里那份 `miko.exe` 本身就是"某个产物"，让 gen2 = `miko.exe --self`，
   gen3 = gen2 `--self`。这样省掉一代，且**语义上仍然成立**（gen2==gen3 是相邻对）。
   代价：失去"包里的二进制能被包里的源码编译"这条 —— 而那正是 P1 想要的性质。
   **只有在预算真的不允许时才这样，并且必须在日志里说明 gen1 被跳过。**
4. **只跑 gen1 + link + run**（省 250 s，65%）：这就退回成 `release.yml` 的
   verify-windows 已经做的那个 `--self` 检查加上一次链接。**那时它不再是自举闸门**，
   方案应改名为"包内编译冒烟测试"。

**我的判断：6.5 分钟在 gate 里可接受，不裁剪。** 若将来 gate 总时长成为问题，按上面 3 的顺序切，
并把"砍了什么、因此不再能抓什么"写进日志。

---

## 7. 分阶段实施顺序（每阶段结束时树是可发布的）

### Stage 0 — 测量脚本（不进仓库）

把本轮的 `out/t91-manual/ladder.ps1` 整理成可重复的一次性脚本，确认在本机与 `bootstrap.ps1`
的读数一致。**产出**：无仓库变更。**可发布**：是（什么都没动）。

### Stage 1 — `tools/lib/miko-package.ps1`：装配与隔离性检查

新增库文件，提供：

- `New-MikoReleasePackage -Source <archive>|-SourceRepo <path> -Manifest <file> -Destination <dir>`
- `Test-MikoPackageIsolation -Package <dir> -RepoRoot <path>` → I1–I5（§3.2）
- `Get-MikoPackageLinkScript -Package <dir>` → 复用 `package-check.ps1` 的归一化规则（I4）

**只加文件，不改任何既有脚本。** 没有任何调用者，所以不可能弄红既有闸门。
**可发布**：是。**验证**：`New-MikoReleasePackage` 从本轮的 383 文件 faithful 包复制，
`Test-MikoPackageIsolation` 对它返回 ok，对故意放 `src/` 的副本返回拒绝。

### Stage 2 — `tools/release-self-bootstrap.ps1`：闸门本体

实现 P1–P5，退出码走既有契约：

```
0    P1–P5 全绿（相邻对收敛）
1    有真实失败（缺文件、gen 编译失败、相邻对不收敛、P3b 输出不匹配）
78   前置未就绪（隔离性检查失败、无 clang、无 dist/miko.exe）
```

复用**已建立的三条约定**（否则会被退回）：

- `New-HarnessWorkDir -RepoRoot <abs> -Name 'release-self-bootstrap'`（`miko-workdir.ps1`）：
  每次调用一个私有 `out/release-self-bootstrap/<pid>-<ts>-<rand>/`，两次并发不可能互相覆盖；
- `Get-MikoEnv` + `Invoke-MikoCaptured`（`miko-env.ps1`）：环境发现与子进程捕获各一份实现；
- `New-MikoOutcome` / `Get-MikoRunExitCode`（`miko-outcome.ps1`）：三态词汇与退出码合成。

**包解到哪**：`New-HarnessWorkDir` 的目录**不用于包**（因为 I3 要求包不在 checkout 下）。
包解到 `[System.IO.Path]::GetTempPath()` 的独立目录（§3.2.1 已实测通过）；`out/` 只放
失败时回拷的 IR 与日志（§3.2.2）。

**可发布**：是 —— 未注册到 ctest，所以 CI 不跑它，树的行为不变。

### Stage 3 — 负对照 `tools/release-self-bootstrap-red-test.ps1`

实现 NC-1…NC-9 与 GOOD-1…GOOD-3。形态照抄 `tools/package-check-red-test.ps1`：

- 先跑一次**好输入**，要求 exit 0（纪律 256 的第一次执行）；
- 每个负对照复制一份包、做一处变异、要求 exit ≠ 0 **且消息包含指定的子串**（纪律 259；
  子串检查而不是"非空"，因为"一条与目标无关的拒绝消息，等于这道守卫没有在守那件事"）；
- 负对照按 §4.2 的强度分级标注：**强**的断言消息子串，**中**的（NC-9）只断言红，
  **NC-4** 断言**两个**判据（红 + 消息点名 token），因为它是隔离性的唯一证明。

**可发布**：是。

### Stage 4 — 注册进 ctest，加标签

- `CMakeLists.txt` 加 `add_test(NAME miko_package_selfbootstrap ...)`，
  `LABELS package-selfbootstrap`，`TIMEOUT 1800`，**无 `SKIP_RETURN_CODE`**（`harness-selftest`
  区块的铁律），通过 `tools/ctest-run.ps1` 包装，使 78 表现为带原因的失败而非跳过。
- `tools/harness-tests-registered.ps1` 的 `$labels` 加 `'package-selfbootstrap' = 2`。
- `gate.yml` 加一步（§5.2）。

**可发布**：是（但 CI 从现在开始会红，如果包有问题 —— 那是目的）。

### Stage 5 — 包容性测试 `tools/package-assembly-contains-test.ps1`

断言闸门的装配集合 G ⊆ `release.yml` 实际 ship 的集合 R（§1.5）。这不是清单文件，
是一条测试。**若解析 `release.yml` 被证明脆弱，带回读数报告，不加清单。**

**可发布**：是。

### Stage 6 — Linux 侧

`gate.yml` 的 `linux` job 加同一步。处理 `.sh`、无后缀、`-lm`、路径分隔符。

**可发布**：是。

### 每阶段的可发布性怎么验证

每阶段结束跑：`rebuild-stage0.ps1 -Check`（应 current）、`difftest.ps1`（应
**129 pass / 2 known / 0 fail**，见 §11 的更正）、`bootstrap.ps1 -Generations 3`（应 exit 0
且定点不劣于 `b21bb24d9ef2fb12`）。

---

## 8. 我不做什么，为什么

1. **不把 `package-check.ps1` 的 `$required` 当权威清单。** 实测（M8）：它对忠实复刻的
   release 包报 `missing BUILDINFO`，而 `release.yml` 从不产出 BUILDINFO。用它当权威，闸门在
   每一个真实发布包上恒红 —— 纪律 259 的"假阳性守卫会被当成尽职的证据引用"。

2. **不在本任务里修 `release.yml` 缺 BUILDINFO。** 那是一个**独立的缺陷**（发布包无法报告
   自己由哪个 commit 构建，`--version` 报 `unknown`，见 M7），归属仍是 toolchain，但它需要
   自己的判据（"包里的 `--version` 必须报出 MIKO_VERSION"）与自己的负对照。塞进 T91 会让一条
   红说错名字（纪律 68）。**建议 Lead 立项 T91b**，判据：`release.yml` 装配时写入
   `miko.buildinfo`（内容来自 `CMakeLists.txt` 的 `MIKO_BUILDINFO`，或从 `build/BUILDINFO` 复制），
   并让闸门的 P3 升格为版本断言。

3. **不修裸 shell 的 `stdio.h` 问题。** 见 §9 —— 它是 (b) 与 (c) 的混合，是一个值得注册的
   缺陷，但不属于"建立闸门"这件事。修它会改变发布包的行为，需要自己的方案、负对照与跨平台
   验证。

4. **不在 release workflow 里加三代价梯。** 见 §5.1(b)：交叉编译的产物不能在 Linux 上运行，
   要跑只能在 `verify-windows`，而在那里加会让一次发布多花 40 分钟且可能红在环境差异上。

5. **不把"gen1 == gen2 == gen3"作为要求。** 见 §2.5 与 `miko-stage0.ps1` 头部注释。那是关于
   阶梯立足点的陈述，不是关于编译器的。

6. **不要求"包的 `--version` 报出版本号"。** 见 §2.3 与 M7：版本来自 cwd 的 `miko.buildinfo`，
   包里没有它。这条要求属于 T91b。

7. **不覆盖"`miko.toolchain` 指向一个存在但坏掉的脚本"。** 见 §4.2 末尾：那种情况的失败消息
   来自 clang，与"脚本坏掉"不直接相关，达不到纪律 259。本方案明说不覆盖，而不是假装覆盖。

8. **不在 `tests/diff/` 加用例。** T91 是**关于仪器**的闸门，不是语言行为。`tests/diff/300–349`
   这个作用域对本任务是空的。若将来需要一条"包内编译冒烟"的 diff 用例，那是另一件事。

9. **不改 `compiler/*.miko`、`runtime/`、`stdlib/`、`src/`。** 作用域外。若闸门发现这些地方
   有缺陷（例如 `--version` 从 cwd 读 buildinfo 这个设计），登记为发现，不修。

---

## 9. 裸 shell 的 `stdio.h`：是 (a) 还是 (b) 还是 (c)

### 9.1 结论：**主要是 (c)，叠加 (b) 的一个具体缺陷；不是 (a)**

先把 brief 里的一个问题更正：**`--self` 在裸 shell 里是成功的**（M1：exit 0，144.8 s，
4 618 035 B）。失败只发生在**链接**（M2）。所以"裸 shell 下编译器发布包不可用"这个说法要
改精确：**`--self` 可用，`--compile`（需要链接）不可用。**

### 9.2 判 (c) —— 硬要求 —— 的证据

`dist/miko-link.bat` 的注释（第 10–22 行）明确写了设计意图：

> This deliberately does not involve Visual Studio. [...]
> What is needed: any clang that can link a Windows executable. **LLVM's own installer works when
> the Windows SDK is present; llvm-mingw works on its own.**

**脚本自己声明了两种情形，其中一种（LLVM installer）依赖 Windows SDK。** 本机的
`C:\Program Files\LLVM\bin\clang.exe`（22.1.8，target `x86_64-pc-windows-msvc`）就是这种：
它不携带 libc 头文件，只携带 `builtin` 头（实测：`clang -print-resource-dir` 下没有 `stdio.h`，
只有 `lib/clang/22/include/llvm_libc_wrappers/stdio.h`）。

所以对 **MSVC ABI 目标**，`stdio.h` 来自 Windows SDK 的 `ucrt/`，而 SDK 的 `INCLUDE` **只有
vcvars64 会设置**。这是一个**真实的硬要求**，不是文档问题。

**四条环境矩阵实测**（同一份 `gen1.ll`，同一个 link 脚本）：

```
bare                                      exit=1  exe=False  stdio-missing=True
vcvars INCLUDE/LIB only                   exit=0  exe=True   stdio-missing=False
vcvars INCLUDE/LIB + TMP inside package   exit=0  exe=True   stdio-missing=False
TMP inside package only (no SDK)          exit=1  exe=False  stdio-missing=True
```

**SDK 是决定变量，TMP 不是**（在系统 TMP 可写的前提下 —— 这与 `miko-env.ps1` 头部记录的
另一行测量一致：`vcvars=yes, TMP=default` 时失败在"无法创建临时文件"，那是**本机 TMP 权限**
的问题，与 SDK 无关；本机 TMP 可写，所以本轮 SDK 单独就能让它成功）。

### 9.3 但确实有一个 (b) 的缺陷：SDK 版本选择

**实测发现：本机的 SDK 目录布局让 clang 选错版本，而这个错误是静默的。**

```
C:\Program Files (x86)\Windows Kits\10\Include\
  10.0.26100.0   ucrt=True  stdio.h=True     ← 完整
  10.0.28000.0   ucrt=False stdio.h=False    ← 只有 km/ shared/ um/
```

clang 22（MSVC driver）读注册表 `KitsRoot10`，然后取 `Include\` 下**目录名最新**的那个 —— 
它选 `10.0.28000.0`，而那个目录**没有 `ucrt/`**：

```
$ clang -c probe.c -v
 ignoring nonexistent directory "C:\Program Files (x86)\Windows Kits\10\Include\10.0.28000.0\ucrt"
 #include <...> search starts here:
   C:\Program Files\LLVM\lib\clang\22\include
   ...\VC\Tools\MSVC\14.51.36231\include
   ...\Windows Kits\10\Include\10.0.28000.0\shared
   ...\Windows Kits\10\Include\10.0.28000.0\um
 End of search list.
```

**并且 `WindowsSDKVersion` 不能覆盖它**（实测：设了 `WindowsSdkDir` + `WindowsSDKVersion`
仍然选 28000）—— 只有 vcvars 设置 `INCLUDE` 才绕过去，因为 `INCLUDE` 是显式 `-I`，优先于
自动发现。

**这解释了这个陷阱：vcvars 不只是"设置环境"，它还掩盖了一个 SDK 版本选择错误。** 一台
SDK 安装不完整（很常见：安装器中途失败、或者装了 preview 版只带 um/）的机器，`clang -c`
会给出看起来像"这台机器没有 C 编译器"的消息，而实际上"有，只是选了错的版本目录"。

### 9.4 判 (b) 的第二条证据：GNU ABI 是自足的

**实测**：把同一个链接脚本的优化位改成指向 GNU target：

```
MIKO_OPT='-O2 --target=x86_64-w64-windows-gnu'  ./miko-link.bat gen1.ll out/gnu.exe
  → exit 0, 541 696 B, 可运行, 报 "miko 0.5.1 (miko-implemented, LLVM IR backend)"
  → 用这个产物再跑 --self: exit 0, IR hash b21bb24d9ef2fb12（与 clang/MSVC 路径相同）
```

裸 shell、无任何环境变量。因为本机有 `C:\mingw64`（clang 的 gnu triple 会自动找到
`C:\mingw64\x86_64-w64-mingw32\include\stdio.h`），而 mingw-w64 的 sysroot **自带 libc 头**。

对照：`MIKO_CC=C:\mingw64\bin\gcc.exe` **不行**——gcc 拒绝把 `.ll` 当输入（`syntax error`）。

### 9.5 所以答案

**(c) 为主，(b) 为辅，(a) 不成立。**

- **(c) 硬要求**：MSVC ABI 链接需要 Windows SDK。脚本注释自己声明了这一点，且实测四格矩阵
  确认 SDK 是唯一决定变量。这不是文档问题 —— 文档即使写清"需要 SDK"，用户也没有 SDK 之外的
  办法。
- **(b) `miko-link.bat` 的缺陷**：脚本对**已经存在的 SDK** 提供零帮助。它可以：
  - 检测到 `stdio.h` 找不到时，**报告 clang 选了哪个 SDK 版本目录**，而不是把 clang 的原始
    消息直接吐出来；
  - 或者，在 clang 支持时**优先尝试 GNU target**（本机实测自足），失败再退回 MSVC target。

  **但这一条不能在本任务里修** —— 它会改变发布包的链接行为，需要自己的方案与负对照。
- **(a) 文档问题**：不成立。`release.yml` 的发布说明（1380–1381 行）已经写了
  "The compiler emits LLVM IR and links it with `clang`, which must be on `PATH`. Set `CC` to use
  another C compiler." —— 它说需要 clang，**没说需要 SDK**。所以文档确实**不完整**，但
  "补文档"不足以让用户在没有 SDK 的机器上成功；文档最多把 (c) 说清楚。这是 (a) 作为
  **附带** 的部分，不是主因。

### 9.6 已注册的缺陷（不在本任务修）—— Lead 已登记，编号已定

**T91b — `miko-link.bat` 在不完整的 SDK 布局上把"选错版本"报成"没有 C 编译器"。**
（Lead 已注册，我用原判据，toolchain 作用域。）

- **判据**：在一台 `Include\` 下有多个版本、最新那个缺 `ucrt/` 的机器上，`miko-link.bat`
  的失败消息必须指出它选的是哪个版本目录、以及那个目录缺 `ucrt/`；不能只有
  `fatal error: 'stdio.h' file not found`。
- **负对照**：在一个完整单版本的 SDK 上，同一条命令必须成功且不说任何版本警告。
- **归属**：toolchain（`dist/miko-link.bat`）。

**T101 — `miko-link.bat` 应优先选它能满足的目标，而不是工具链要求更紧的那个。**
（Lead 已注册，排在 **T91b 之后**，编号按 Lead 的裁定；原稿里我叫它 T91c。）

Lead 对我 §9.4 那条读数的重新定性，值得原文记下：

> A GCC/GNU-target link is self-sufficient with zero environment variables on this host, and
> produces a binary that converges to the same IR hash. [...] That is not a workaround for a CI
> problem. That is **the release being hard to install for a reason nobody chose.**

- **内容**：链接脚本应优先选它**能满足**的目标（GNU，本机实测自足），或至少在检测到
  缺 SDK 时在消息里点名 GNU 替代路径。
- **为什么排在 T91b 之后**（Lead 的理由，我同意）：**诊断必须先于行为改变**，
  否则一个撞上该失败的用户仍然不知道发生了什么。
- **归属**：toolchain（`dist/miko-link.bat`）。

**发布说明没提 Windows SDK** —— 这是 (a) 的附带部分，归入 **T101** 的消息措辞工作，
不单独立项（成本一行，但不解决任何人的实际问题）。

---

## 10. 三个原不确定点 —— 全部已由 Lead 裁定

原稿这里写的是"我最不确定的三个决定"。Lead 已就三条全部裁定，本节改为**记录裁定内容与
采纳后的事实**，不再是待议项。

### 裁定 1（原决策 1）：包解到系统临时目录，失败时回拷证据

**Lead 的理由，用的是我自己的框架**：我写过"NC-4 才是隔离性的真正证明"。如果 NC-4 是真正的
证明，那 I3 就不必独自承担那个重量，**平局判给证据保全** —— 但结论并不意味着包要放在 `out/`。

- 包解到系统临时目录 → 隔离检查保持诚实，包的祖先不是 checkout；
- 失败时把包的 `out/` 内容复制到 `<repo>/out/release-self-bootstrap-<timestamp>/`，
  让 `gate.yml:366-380` 既有的 `out/**/*.ll` glob 收得到。

**Lead 附的条件：先量，别靠推理。** `miko-stage0.ps1:491-495` 的教训是"用 `GetTempPath()`
做**子进程继承 TMP 去写**的 scratch 目录"；这里的包目录是**显式传入的路径**，被侧脚本按包根
解析 `miko.toolchain` —— 机制不同，但必须实测。若失败则回退 `out/` 并报告。

**已实测，通过**（§3.2.1）：临时目录下 gen1 `--self` exit 0（148 420 ms）、link 在
`Get-MikoEnv` 完整注入下 exit 0、完整三代相邻对两次都相等且收敛于 `b21bb24d9ef2fb12`。
**不回退。**

### 裁定 2（原决策 2）：不建 `dist/package-manifest.txt`

**Lead 点出了我原框架的错误**：我把替选方案 A 写成"`gate.yml` 重复 `release.yml` 的 `cp` 行，
于是两个 YAML shell 块都会漂"。**那只在 `gate.yml` 从 `cp` 清单装配时才成立，而它不必这样。**

**采纳的设计**（已写进 §1.4/§1.5）：`-SourceRepo` 模式**按编译器需要什么来装配** ——
M6 已确立 `--self` 只要 `compiler/`，M10 已确立缺模块时编译器具名。所以装配集合是
"编译器会点名要的东西"，写在一段循环里，没有文件需要人工同步。

漂移检测不是清单，而是**一条测试**断言 G ⊆ R（G = 闸门装配集合，R = 从 `release.yml`
`cp` 源路径解析出的集合）。**在测试里解析 YAML 可以，在闸门里不行**：解析失败在测试里是
能红的判据，在闸门里是假阴性加错误归因。

Lead 的边界条件：**若包容性测试无法在不脆弱的前提下写出，报告，不要先造清单。**
我的评估是可行（§1.5 末尾），实现时若发现不然，带回读数。

### 裁定 3（原决策 3）：P3 变真，拆成 P3a + P3b

Lead 接受了我对自己那条判据的批评（"几乎不检查任何东西"），并**否掉了我"顺序会坏"的顾虑**：

> 顺序是**报告**的决定，不是**正确性**的决定。

于是：保留最便宜先跑的执行顺序（快速失败），但 P3 是**两条断言，都要过**：

- **P3a**（毫秒）：`--version` exit 0 且含 `(miko-implemented)` —— 二进制不能启动就快速失败；
- **P3b**（约 3 s）：hello world 编译、链接、运行、输出匹配 —— 二进制真的能编译。

已写进 §2.3 与 §2.7。

### 原"倾向"记录（保留，因为它是裁定前的推理，读者需要知道为什么这样裁）

- 原决策 1 我倾向 `out/` + 弱化 I3；Lead 判给临时目录，理由更强（NC-4 已经承担隔离性证明）。
- 原决策 2 我倾向"共享装配脚本 B 方案"；Lead 找到一个我没看到的第三选项（按编译器需要装配），
  它比 B 更简单且不改发布路径。
- 原决策 3 我倾向加 hello world 但担心破坏顺序；Lead 指出顺序不是正确性问题。

---

## 11. brief 里我发现错的地方

1. **"裸 shell 下 `dist/miko-link.bat` 失败"是真的，但它被归因成了整条链的问题。**
   `--self` 在裸 shell 里**成功**（M1）。只有链接失败。这影响 §9 的判定：不是
   "编译器不可用"，是"编译器能编译自己但不能产出可执行文件"。

2. **"release 包 = 22 文件"是准确的，但它不是 `release.yml` 的产物 —— 它是一个手搭的最小集。**
   22 的算式是对的：`miko.exe + miko-link.bat + miko-link.sh + miko.toolchain` (4)
   `+ runtime/*.c/.h` (2) `+ stdlib/core/*.miko` (4) `+ compiler/*.miko` (12) = **22**，
   我独立复现得到同样的 22。**但 `release.yml` 的真实归档是 383 文件**（额外含 `tests/` 的 357
   个文件与 5 个 `.md`，实测 faithful 复刻）。

   **这条更正有实质后果，不只是数字洁癖**：22 文件集里**两个链接脚本都在**，而 `release.yml`
   与 `CMakeLists.txt` 的 `install()` 都**只放对应平台的那一个**（`release.yml` 458 行只 cp
   `.sh`；`CMakeLists.txt` 1934–1941 行 `list(REMOVE_ITEM ...)` 掉另一个）。
   `package-check.ps1` 会把"两个都在"报成失败（实测：
   `both link scripts were installed: miko-link.bat, miko-link.sh`）。所以 **22 文件包不是
   一个合法的 release 形状**，用它做闸门的 fixture 会掩盖"只发一个脚本"这条约定。
   闸门的 fixture 必须是按平台只含一个链接脚本的形态。

   **已实测确认**：从 22 文件包里删掉 `miko-link.sh`（只留 `.bat`）后，
   `package-check.ps1` 的抱怨从 3 条降到 2 条 —— 剩下的两条**都**是 BUILDINFO。也就是说
   "只放一个链接脚本"之后，`package-check` 对这份包**没有别的不满**，唯一的缺口是 §8.2 的
   T91b。这反过来确认了：**闸门的隔离性检查与链接脚本约定可以建立在同一个 fixture 上**，
   不需要两套。

3. **`package-check.ps1` 与 `release.yml` 已经矛盾，而且没人发现。** 实测 M8：
   在一个忠实复刻 `release.yml` 的包上，`package-check.ps1` 报 `missing BUILDINFO` 并 exit 1。
   而 `release.yml` 里 `BUILDINFO` 出现 **0 次**。所以今天任何真实发布包都过不了仓库自己的
   打包检查 —— 而 `package-check` 只在 ctest 的 `packaging` 标签下跑（测的是
   `cmake --install` 的产物，不是 release 归档），所以这个矛盾从来没暴露。
   **这是本题最值得 Lead 注意的发现**，因为它意味着"发布包的完整性"今天**没有任何检查**，
   连一个失败的检查都没有。

4. **`difftest` 的基线：三个数字互不一致 —— 已由 Lead 解决，三者都没有错。**

   我当时看到：`GLOBAL_QUEUE.md` §1 写"119 pass / 2 known / 0 fail / 121 用例"，brief 说
   129/2，而 `tests/diff` 实测 120 个 `.miko`。**我没有跑 `difftest`，只报告不一致，
   不裁定哪个对。**

   **Lead 的裁定（记录在此，因为推理本身有价值）：**

   ```
   tests/diff/*.miko      = 120
   examples/*_error.miko  =  11
   ---------------------------------
   total                  = 131    ← difftest 实际报告的用例数
   129 pass + 2 known     = 131    ✓
   ```

   所以 **129/2/0（131 用例）是对的**，`GLOBAL_QUEUE.md` 的 119/121 是**上一轮 HEAD 的
   陈旧基线**，在 Lead 本轮重写该文件时被遗留在文件中部。`tests/diff` 的 120 与 difftest 的
   131 之所以不同，是因为 difftest 还跑 `examples/*_error.miko` 那 11 条。

   **Lead 对流程的评价值得抄在这里**：不跑 difftest 而只报不一致，是**正确**的专业判断 ——
   它让"唯一的错是我自己的一行陈旧数据"这件事被发现，而不是让三个数字中的一个被当成事实写进
   一份文档。

5. **我 worktree 里的 `GLOBAL_QUEUE.md` 是陈旧的 —— 原因已查明，是同步缺失不是内容错误。**

   我的 worktree 在 `b44a34e` 创建，而 Lead **在创建四个 worktree 之后**才在主树重写了
   `docs/GLOBAL_QUEUE.md` 并新增 `docs/T93_DWARF_ZERO_LOCATION_FUNCTIONS.md`。
   Worktree 是隔离的 checkout，所以那些改动没有到达我这里。**两份文件现已复制进全部四个
   worktree。**

   Lead 定下的流程变更（记录在此以免再犯）：

   > 从今以后，主树里新增或修改文档时，我会复制到全部四个 worktree 并说明。
   > 若你发现 worktree 的文档与我陈述的事实不一致，**告诉我**，而不是自己去调和 ——
   > 那意味着我同步失败，不是你漏了什么。

   **本条的实际影响**：我读到的 `GLOBAL_QUEUE.md` 已经是同步后的版本（含 T91 命名
   `tools/release-self-bootstrap.ps1`、`b44a34e`、`b21bb24d9ef2fb12`、129/2/0），
   所以本方案的脚本名与基线读数都按新版本对齐。

   **一条已被新文档淘汰的旧结论**：我原稿 §11.5 说"队列的基线 HEAD 是 `da1e9fd`" ——
   那是陈旧副本的内容，当前队列写的是 `b44a34e`，与本 worktree 一致。

---

## 12. 需要 Lead 决定的事（汇总）

**全部六条已裁定（Lead，本轮批准）。下表记录裁定结果，不再是待议项。**

| # | 问题 | 裁定 |
|---|---|---|
| D1 | 包解到 `out/` 还是系统临时目录（§3.2） | **系统临时目录**，失败时回拷 `<repo>/out/release-self-bootstrap-<ts>/`。先决条件已实测通过（M11） |
| D2 | `dist/package-manifest.txt` 是否引入（§1.4/§1.5） | **不引入。** 闸门按编译器需要什么装配；漂移由 G ⊆ R 的包容性测试检测 |
| D3 | P3 的强度（§2.3） | **P3a + P3b 都要过**：`--version` 快速失败 + hello world 编译/链接/运行/输出匹配 |
| D4 | `release.yml` 不产出 BUILDINFO | 已由 Lead 注册为 **T102**（Lead 写，我不需要动） |
| D5 | `miko-link.bat` 的 SDK 版本选择错误 | 已由 Lead 注册为 **T91b**（我的判据，我的作用域） |
| D6 | 目标选择（MSVC vs GNU）导致发布包难装 | 已由 Lead 注册为 **T101**，排在 T91b 之后：诊断先于行为改变 |
| D7 | `difftest` 基线 119 还是 129 | **已解决，129/2/0（131 用例）。** 详见 §11.4 |

---

## 13. 验收标准（Lead 指定，逐条对照见 §14.6）

实现完成后，验收包含以下五项，缺一不可：

1. **闸门在一个少一个文件的包上变红，且消息点名那个文件**（NC-1/NC-3 形态）；
2. **闸门在一个忠实的单链接脚本包上变绿**（GOOD-1）；
3. **GOOD-3 变绿并且日志里有 transient 行**（证明 P5 用相邻对而非全阶梯）；
4. **NC-4 变绿，且它变绿的原因就是隔离性成立**（不是碰巧）——
   这一条要求红/绿判定与消息判定**同时**断言（§4.2 的双判据）；
5. **`difftest` 129/2/0、`bootstrap` 收敛，均不因本任务而变化。**

分期交付：**Stage 1 与 Stage 2 分两次报告**。理由（Lead）：Stage 1 是隔离逻辑，Stage 2 是阶梯；
**如果隔离错了，阶梯的绿什么都不证明。**

---

## 14. 实现结果（Stage 1 + Stage 2 已落地并实测）

Lead 要求 Stage 1 与 Stage 2 分别报告，理由是"如果隔离错了，阶梯的绿什么都不证明"。
两者都已实现并按下表验证。

### 14.1 交付物

| 文件 | 作用 |
|---|---|
| `tools/lib/miko-package.ps1` | 装配（`New-MikoReleasePackage`）+ 隔离性（`Test-MikoPackageIsolation`）+ 链接脚本解析（`Get-MikoPackageLinkScript`）+ 证据回拷（`Copy-MikoPackageEvidence`） |
| `tools/release-self-bootstrap.ps1` | 闸门本体：P6 → P1 → P2 → P3a → P3b → P4 → P5 |
| `tools/release-self-bootstrap-red-test.ps1` | 负对照（纪律 256/259），`-Full` 含 NC-1/NC-3/NC-4 |
| `tools/package-assembly-contains-test.ps1` | G ⊆ R 包容性测试（替代清单，见 §1.5） |
| `docs/T91_PLAN_RELEASE_SELF_BOOTSTRAP.md` | 本文件 |

### 14.2 Stage 1 结果：隔离逻辑

```
good package in system temp              Ok=True    Failures=[]
NC-7 src/ inside the package             Ok=False   I2: the package contains src, ...
NC-7b CMakeLists.txt inside the package  Ok=False   I2: ...
NC-5 toolchain names miko-link.sh        Ok=False   I4: ... names 'miko-link.sh' but that file is not in the package. The package contains: miko-link.bat
NC-6 toolchain deleted                   Ok=False   I4: miko.toolchain is missing from the package root. ...
I1  package = repository root            Ok=False   I1: the package path IS the repository root ...
I3  package under <repo>/out             Ok=False   I3: an ancestor ... holds CMakeLists.txt, .git, miko.toolchain
```

**一处实测撞出的假阳性，已修**：第一版 I3 用同一个 marker 列表检查祖先，结果
`C:\Users\Administrator` 因为恰好有一个叫 `tools` 的目录而被判成 checkout，
**好包在系统临时目录里被拒绝**。这正是纪律 259 的形态：一条因为无关原因变红的守卫，
一周内就会被绕过。修法：拆成两张表 —— `MikoCheckoutMarkers`（"这个目录本身是不是 checkout"，
用于 I2）与 `MikoReachabilityMarkers`（"泄漏的 cwd 能不能从这个祖先解析到编译器的输入"，
用于 I3，只含 `CMakeLists.txt` / `.git` / `miko.toolchain`）。修后 I3 只在真祖先时红。

### 14.3 Stage 2 结果：阶梯

```
--- P6  P6 ok: the package is not a checkout and no ancestor is one
--- P1  P1 ok: 4618035 bytes, b21bb24d9ef2fb12, 129.4s
--- P2  P2 ok: 979456 bytes, 3.0s
--- P3a P3a ok: miko unknown (miko-implemented, LLVM IR backend)
--- P3b P3b ok: compiled, linked and ran a program (0.9s)
--- P4  gen2 4618035 b21bb24d9ef2fb12 137.8s / gen3 4618035 b21bb24d9ef2fb12 130.0s
--- P5  gen1==gen2: True / gen2==gen3: True / transient: none
exit 0   总墙钟 407 s
```

**一次缺陷，一条失败（修了一处级联）**：NC-3（删 `runtime/miko_runtime.c`）最初产生
**两条**失败 —— P2（正确，点名文件）**加** P5（"fewer than two generations"），exit 2。
一条变异报两条失败会把读者引向"收敛有问题"，而包只是缺了个文件。已改为：前面的阶段失败时
**P5 不断言**，打印 `P5 not asserted: the ladder is short because of the failure above`。
修后 NC-3 是 exit 1、一条具名失败。

**一次"每轮都留证据"的清理缺陷（我自己撞出并修）**：证据回拷原本无条件执行，一个下午的
闸门运行在 `out/` 留下 **22 个** `release-self-bootstrap-<stamp>/` 目录、每个 4.6 MB IR；
而 `New-HarnessWorkDir -Keep` 也是无条件传的，所以 scratch 目录从不删除。
修法：失败时**总是**回拷，成功时只在 `-KeepEvidence` 时回拷；`-Keep` 跟随同一开关。
验证：成功跑一次后 `out/` 下的 `release-self-bootstrap*` 目录数**不变**。
**这不是洁癖**：一个放失败证据的目录，如果每轮都增长，就没有人会去看它。

### 14.4 负对照结果（`-Full`，**两种 TMP 设置都跑过**）

Lead 要求两种都报，因为缺陷的本质就是"同一道闸门在一个 TMP 下绿、在另一个 TMP 下 exit 78"。

| 设置 | `TMP` | 结果 | 墙钟 |
|---|---|---|---|
| **TMP 在 checkout 内**（`miko-env.ps1` 的约定） | `<repo>\out\tmp-env` | **exit 0**，全部 9 例 | **539.3 s** |
| **真实系统 TMP** | `C:\Users\Administrator\AppData\Local\Temp` | **exit 0**，全部 9 例 | **566.1 s** |

两种设置下包根都解析到 **`C:\Temp` [`%SystemDrive%\Temp`]**，且都打印出来。

```
ok: the good package passes (386s / 410s)
ok: refused - NC-5 / NC-6 / NC-7 / NC-7b
ok: refused - I1: the repository root is not a package (unit check)
ok: with TMP inside the checkout, the package root resolves to C:\Temp and is isolated
ok: the assembled package is outside the checkout and passes I1-I5
ok: refused - NC-1: compiler/token.miko removed
ok: refused - NC-3: runtime/miko_runtime.c removed
ok: refused AND named token - isolation held (a leaked cwd would have gone green)   ← NC-4
```

**修完 `GetTempPath()` 之后，同一个缺陷在红测脚本里复发了两次**（scratch 目录、以及一次会删掉
`C:\Temp` 的清理路径），见 §3.2.3。三条都已修，上面两次运行是修完之后的。

### 14.4.1 解析器稳定性（一个只有跑两次才会发现的缺陷）

修完 `GetTempPath()` 后第一次跑，解析器选了 `C:\ProgramData\Temp` 而不是 `C:\Temp`。
原因是 `isOutside` 的遍历**从候选自身开始**，而 `miko.toolchain` 是一个 reachability marker ——
所以**一旦某个目录里已经有一个包，它就再也不能被选为包根**。第一次运行填充了 `C:\Temp`，
之后每一次都静默地移到下一个候选。

**"一个会自己走开的缓存，比一个会失败的缓存更难推理。"**

修法：遍历从候选的**父目录**开始。这只是把问题问对 —— I3 问的是"泄漏的 cwd 能不能走到一个
checkout"，而对于一个**即将装着包**的目录，该问的是它的**祖先**，它自己的内容无关。
I3 仍然单独检查包本身，那才是"包内不含 checkout marker"该待的地方。

实测稳定性：

```
run 1 / run 2 / run 3 : C:\Temp  [%SystemDrive%\Temp]     ← 三次相同
C:\Temp 已含一个包后  : C:\Temp  [%SystemDrive%\Temp]     ← 不再走开
```

### 14.5 NC-8 被删除并替换（见 §3.4）

原 NC-8 瞄准一个 CLI 到不了的状态，实测闸门 exit 0 —— 因为闸门**总是**装配到系统临时目录，
`-SourceRepo` 只决定"从哪里取文件"。替换为 I1 的单元判据 + "装配出的包确实在仓库之外"。

### 14.6 验收标准逐条对照（Lead 指定）

| # | 验收标准 | 结果 |
|---|---|---|
| 1 | 少一个文件的包上变红，消息点名该文件 | ✅ NC-1 点名 `token`；NC-3 点名 `miko_runtime.c` |
| 2 | 忠实的单链接脚本包上变绿 | ✅ 21 文件、`miko-link.bat` 一个，exit 0 |
| 3 | GOOD-3 变绿且有 transient 行 | ✅ P5 逻辑对 `[A,B,B]` 收敛并报 `transient: gen1`（合成哈希验证三种情形） |
| 4 | NC-4 变绿且理由是隔离性成立 | ✅ 双判据（红 + 点名 token），仓库有而包无 |
| 5 | `difftest` 129/2/0、`bootstrap` 收敛，均不变 | ✅ difftest `129 pass, 2 known, 0 fail`；bootstrap gen1==gen2==gen3 == `b21bb24d9ef2fb12`；`rebuild-stage0 -Check` = `current`（fingerprint `368fc511f8998b0d`） |

### 14.7 Stage 4–5 状态

- **Stage 3**（负对照）：✅ 已实现，两种 TMP 下 `-Full` 均 exit 0。
- **Stage 4**（ctest 注册 + `gate.yml`）：✅ **已完成，带 Lead 要求的 opt-in 条件**（§5.2）。
  - `miko_package_selfbootstrap`（TIMEOUT 900）+ `miko_package_selfbootstrap_red`（TIMEOUT 1200），
    新标签 `package-selfbootstrap`；
  - `miko_package_assembly_contains` 放 `harness-selftest`（它只读一个文件，<1 s）；
  - `harness-tests-registered.ps1` 的精确计数：`harness-selftest` 20→21，新增
    `package-selfbootstrap` = 2。实测该脚本 exit 0，六个标签全部达标。
  - **`gate.yml` 的这一步是 opt-in 的**，由仓库变量 `PACKAGE_SELFBOOTSTRAP` 或
    `workflow_dispatch` 的 `run_package_selfbootstrap` 开启；未开启时**打印一条 `::notice::`
    明确说"它没跑"** —— 一个什么都没说的未运行闸门，与一个跑了并且通过的闸门无法区分。
- **Stage 5**（包容性测试）：✅ 已实现，绿色；负对照（副本里给闸门加一个 `release.yml`
  不 ship 的 scope）→ exit 1 并点名 `src`。

---

## 附：本轮全部测量的原始命令与读数

```
# 包（22 文件形态，用于快速验证）
out\t91-manual\package\        （4 + 1 + 4 + 12 = 21 文件 + out/ 目录）

# M1  裸 shell --self
cd out\t91-manual\package ; .\miko.exe --self out\bare1
  → exit 0, 144758 ms, out\bare1.ll = 4 618 035 B

# M2  裸 shell 链接
cmd /c .\miko-link.bat out\bare1.ll out\bare1.exe
  → exit 1, 2339 ms
    runtime/miko_runtime.c:15:10: fatal error: 'stdio.h' file not found

# M3/M4  三代阶梯（vcvars 下）
ladder.ps1 -Pkg ...\package -Generations 3
  gen1 4618035 b21bb24d9ef2fb12 emit=122090 link=2702
  gen2 4618035 b21bb24d9ef2fb12 emit=126430 link=2872
  gen3 4618035 b21bb24d9ef2fb12 emit=128489 link=2669
  ADJACENT gen1==gen2: True / gen2==gen3: True
  TOTAL 386775 ms

# M5  --self 的 cwd 依赖
cd C:\Windows\Temp ; ...\miko.exe --self ...\out\cwdtest
  → exit 1, 67 ms
    miko: cannot find module token for the self build
    miko: looked for compiler/token.miko

# M6  --self 最小文件集：cwd 只有 compiler/
  → exit 0, ll 存在

# M7  --version 的 cwd 依赖（同一个 dist\miko.exe）
  cwd=仓库根  → miko 0.5.1 (miko-implemented, LLVM IR backend) / commit b44a34e387ac
  cwd=包根    → miko unknown (miko-implemented, LLVM IR backend) / commit unknown
  cwd=C:\     → miko unknown ...

# M8  package-check.ps1 在忠实复刻的 release 包上
  faithful\ = 383 文件
  → exit 1
    package-check: FAILED: missing BUILDINFO (what produced this binary)
    package-check: FAILED: BUILDINFO does not report a version

# M9  release.yml 里 BUILDINFO / miko.buildinfo 出现次数：0 / 0

# M11  Decision 1 的先决条件：包放在系统临时目录下，全套动作是否成立
  pkg = [System.IO.Path]::GetTempPath()\miko-t91-tempcheck  (21 文件)
  祖先链：...\Temp 及其上 全部无 src/ CMakeLists.txt compiler/ .git   → I3 干净
  gen1 --self（裸调用）        → exit 0, 148420 ms, 4618035 B
  link（Get-MikoEnv auto 全注入，TMP-><repo>\out\tmp-env） → exit 0, 979456 B
  gen1 --version               → exit 0, "miko unknown (miko-implemented, LLVM IR backend)"
  gen2 --self                  → exit 0, 136121 ms, b21bb24d9ef2fb12
  link gen2.ll → gen2.exe      → exit 0
  gen3 --self                  → exit 0, 135415 ms, b21bb24d9ef2fb12
  相邻 gen1==gen2: True / gen2==gen3: True
  → Decision 1 采纳，不回退到 out/

# M10 缺文件的消息
  删 compiler\token.miko      → exit 1 : cannot find module token ... looked for compiler/token.miko
  删 compiler\ 整个           → exit 1 : 同一消息
  删 runtime\miko_runtime.c   → link exit 1 : cannot find runtime\miko_runtime.c beside the link script or in the working directory

# 环境矩阵（gen1.ll + 同一个 miko-link.bat）
  bare                                    exit=1 exe=False stdio-missing=True
  vcvars INCLUDE/LIB                      exit=0 exe=True
  vcvars + TMP inside package             exit=0 exe=True
  TMP inside package only                 exit=1 exe=False stdio-missing=True

# SDK 版本选择
  Include\10.0.26100.0  ucrt=True  stdio.h=True
  Include\10.0.28000.0  ucrt=False stdio.h=False
  clang 自动选 28000，且 WindowsSDKVersion 无法覆盖
  clang 资源目录自带 headers，但无 stdio.h（只有 llvm_libc_wrappers\stdio.h）

# GNU target 自足（裸 shell，无任何环境变量）
  MIKO_OPT='-O2 --target=x86_64-w64-windows-gnu' miko-link.bat gen1.ll out\gnu.exe
  → exit 0, 541 696 B, 可运行, --version 正常
  → 用它的输出再 --self: exit 0, hash b21bb24d9ef2fb12
```
