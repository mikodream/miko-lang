# T102 — `BUILDINFO`：一个被检查的文件，和一个没人读的文件名

**状态**：已实现并实测（见 §12）
**归属**：toolchain
**日期**：2026-12-14
**写入作用域**：`tools/`、`CMakeLists.txt`、`.github/workflows/`

---

## 0. brief 里的前提，两条都只对了一半

brief 说：**`package-check.ps1` 要求 `BUILDINFO`，而 `release.yml` 从不产出它，所以每个真实
发布包都过不了仓库自己的打包检查。**

**第一半对。第二半对，但原因不是"少了一个文件"。** 实测之后有三个发现，其中两个 brief 没有。

| # | 发现 | 证据 |
|---|---|---|
| D1 | `release.yml` 里 `BUILDINFO` 出现 **0 次** | 正则计数 |
| D2 | `install()` 确实 ship 了 `BUILDINFO`，但**自我编译的编译器根本不读这个名字** | 见 §2 |
| D3 | `package-check.ps1` 用**调用者的 cwd** 跑 `--version`，所以它一直在读 **checkout**，不是包 | 见 §3 |

D2 与 D3 合起来意味着：**这道检查通过或不通过，都与它声称在检查的东西无关。**

---

## 1. 三个消费方，三套不同的名字

`BUILDINFO` 不是一份文件，是**两个不同的文件被叫了相似的三个名字**。

### 1.1 生产者

| 生产者 | 文件名 | 位置 | 何时 |
|---|---|---|---|
| CMake 的 `file(WRITE)`（`CMakeLists.txt:578`） | `BUILDINFO` | `${CMAKE_BINARY_DIR}/` | configure 时 |
| `install()`（`CMakeLists.txt:2071`） | `BUILDINFO` | 安装前缀根 | 安装时 |
| `rebuild-stage0.ps1`（`miko-stage0.ps1:553`） | `miko.buildinfo` | `dist/`（`Stage0Path` 旁边） | 每次重建后 |
| `dist-buildinfo.ps1 -Write` | `miko.buildinfo` | 任意（默认 `dist/`） | 手动 |
| `release.yml` | **无** | — | — |

### 1.2 消费者

| 消费者 | 读哪个文件 | 怎么找 |
|---|---|---|
| **自我编译的编译器** `build_version()`/`build_commit()` | 5 个候选名 | **从 cwd 相对路径**（`main_ll.miko:4350`） |
| **C++ 编译器** `--version` | **不读任何文件** | `MIKO_BUILD_COMMIT` 是编译期 `-D`（`main.cpp:1303,1533`） |
| `package-check.ps1` | `BUILDINFO`（前缀根，**硬编码**） | 传入 `-Prefix` |
| `tools/buildinfo.ps1` | `BUILDINFO` 或 `miko.buildinfo`（四个候选，**在 binary 旁边及其父目录**） | binary 路径 |
| `dist-buildinfo.ps1`（verify） | `miko.buildinfo` | 传入路径 |
| `difftest.ps1` | `build-vs-llvm/BUILDINFO`（**硬编码**） | repo 相对 |

**编译器认的 5 个名字**（`main_ll.miko:4350`，实测逐一验证）：

```
miko.buildinfo          READ
dist/miko.buildinfo     READ
build/miko.buildinfo    READ
dist/BUILDINFO          READ
build/BUILDINFO         READ
BUILDINFO               ignored     <-- 安装前缀根的那一个，没人读
```

**实测方法**：往包里放一个只有该名字的 `version: 9.9.9` 文件，看 `--version` 是否说出 `9.9.9`。

---

## 2. D2：`install()` ship 了一个自我编译器不读的名字

实测（一个满足 `install()` 布局的包）：

```
$ cd <package>
$ ./miko.exe --version
miko unknown (miko-implemented, LLVM IR backend)
commit: unknown
```

包里有 `BUILDINFO`，内容是 `version: 0.5.1 / commit: b44a34e387ac`。**编译器没读它**，
因为它不在那 5 个候选名里。

把同一份内容改名为 `miko.buildinfo`：

```
$ ./miko.exe --version
miko 0.5.1 (miko-implemented, LLVM IR backend)
commit: b44a34e387ac
```

**所以缺的不是"一个文件"，是"一个名字"。** 这个区别决定了修法（§4）。

### 为什么 C++ 编译器不受影响

`main.cpp` 的 commit 来自 `MIKO_BUILD_COMMIT`，一个 `target_compile_definitions` 注入的
编译期常量（`CMakeLists.txt:568`）。它**从不打开任何文件**，所以 cwd 无关、文件名字无关。

**这是一个真实的、已存在的不对称**：

```
C++  编译器：--version 自足（编译期常量）        任何 cwd 都能答
self 编译器：--version 依赖 cwd 里的 buildinfo    cwd 不对就答 unknown
```

实测确认：

```
$ cd C:\ ; build-vs-llvm/Release/miko.exe --version
miko 0.5.1 (LLVM enabled) ... commit: dab8b33c1a87-dirty     ← 答得出

$ cd C:\ ; dist/miko.exe --version
miko unknown (miko-implemented, LLVM IR backend)              ← 答不出
```

**这个不对称是 T91 §2.3 的 P3a 判据必须写成"含 `(miko-implemented)`"而不是"版本号等于
MIKO_VERSION"的根本原因。** 那条判据当时是对的，现在知道它为什么对了。

---

## 3. D3：这道检查一直在检查 checkout

`package-check.ps1:169`：

```powershell
$versionOut = & $binary --version 2>&1 | Out-String
```

**没有设置 `WorkingDirectory`**，所以子进程继承 `package-check.ps1` 自己的 cwd ——
而它的 cwd 是**仓库根**（谁在仓库里调用它，就是谁）。

对自我编译的编译器，`--version` 按 cwd 找 `miko.buildinfo`，于是在仓库根找到了
**`dist/miko.buildinfo`**（候选名 `dist/miko.buildinfo` 命中）。

### 让它自己承认的实测

把一个包的 `BUILDINFO` 写成 `version: 7.7.7`，然后跑 `package-check`：

```
package-check: FAILED: binary says version 0.5.1, BUILDINFO says 7.7.7
```

**`0.5.1` 是仓库的 `dist/miko.buildinfo` 的版本**，不是包的。包里的二进制从仓库 cwd 跑，
读的是仓库的文件。**检查比较的是"仓库的版本"与"包的 BUILDINFO"，然后把它当成
"二进制与它自己的 BUILDINFO 是否一致"。**

### 为什么它绿了几个月

因为**仓库里的 `dist/miko.buildinfo` 与 `build-vs-llvm/BUILDINFO` 恰好是同一个 `MIKO_VERSION`
和同一个 commit**。两个文件由同一个 `CMakeLists.txt` 变量产生，所以它们同意 ——
而这个"同意"被误读成"包自洽"。

**这与 T81 是同一类**：一个仪器在测别的东西，而它的输出看起来像结论。
T81 是"用自举编译器冒充 C++ 前端"，这里是"用 checkout 的版本冒充包的版本"。

### 还有第二个 cwd 泄漏，同一个形状

`tools/buildinfo.ps1:99` 同样用 `& $Binary --version`，无 cwd 设置。它在 ctest 里跑
（`miko_buildinfo_agrees`），ctest 的 cwd 是 build 目录，所以 C++ 二进制（不读文件）没问题 ——
**这条今天不出错，但它的正确性来自"C++ 二进制不读文件"这个巧合**，不是来自它做对了什么。
一旦有人把 `miko_buildinfo_agrees` 指向 self 二进制，它会立刻读错文件。

---

## 4. 三个候选修法，按"修好了什么"排序

brief 说它们不等价，并给出了判断标准：**"哪个发布产物应该能回答 `--version`"**。
实测之后答案是明确的：

| 修法 | package-check | 二进制能答 `--version`？ | 结论 |
|---|---|---|---|
| **A. `release.yml` 产出 `BUILDINFO`（根名）** | 绿 | **仍然 unknown** | **只修检查，不修产物** |
| **B. `package-check` 不再要求 `BUILDINFO`** | 绿（断言更少） | **仍然 unknown** | **把检查改窄** |
| **C. 发布路径产出编译器真正读的名字 `miko.buildinfo`** | 绿 | **答得出** | **两者都修** |

### 决定：C，并同时修 D3

**理由不是偏好，是"哪个发布产物应该能回答 `--version`"的答案**：

一个发布包的用户手里只有那个目录。`miko --version` 是他判断"我装的是哪一版"的唯一手段。
**一个装了版本信息却答 `unknown` 的发布包，比一个不带版本信息的包更糟** ——
后者诚实地说"没记录"，前者说了却读不到。

所以：**发布路径必须产出编译器读得到的名字。**

### 为什么不是 A

A 让 `package-check` 变绿，但**用户下载后仍然得到 `unknown`**。那正是 brief 警告的
"a check that looks like it is protecting something" 的镜像：一个**让检查变绿但不改善产物**的修法。
而且它需要 `release.yml` 从某处拿 commit —— 而 `release.yml` 的交叉编译作业**没有**
`build-vs-llvm/`（它清空重建），所以它得从 ledger 或 `git rev-parse` 拿，
后者在交叉编译里是错的（见 §5）。

### 为什么不是 B

B 把检查改窄以适配产物。**"检查不应该要求版本信息"是一个需要论证的主张，而实测反对它**：
`rebuild-stage0.ps1` 已经为开发路径写了 `dist/miko.buildinfo`，说明项目认为自我编译的编译器
**应该**能报版本。开发路径有、发布路径没有，是缺口不是设计。

---

## 5. C 的实现细节与一个必须绕开的陷阱

### 5.1 commit 从哪里来 —— 不能用 `git rev-parse HEAD`

`release.yml` 的 Windows 作业是**交叉编译**（在 Linux 上产出 Windows 包）。那个作业里
`HEAD` 是 Linux runner 的 checkout，**与产物的 commit 相同**（同一个 workflow run），
所以 `git rev-parse` 在**这个**场景下恰好是对的。

但 `rebuild-stage0.ps1` 已经踩过这个坑并写进了注释（`miko-stage0.ps1:535-540`）：

> The commit is the one checked out at build time, not at read time. [...] recording HEAD later
> would stamp a newer commit onto an older binary, and the binary would then report a distance
> of zero while being stale.

**所以正确的来源是"构建这个二进制时的 commit"，而这个事实只有构建它的那一步知道。**

在 `release.yml` 里，构建 stage 1 的那一步就是"relinking 的 IR 刚刚产出"的那一步，
它的 `github.sha` 就是那个 commit。**这不算"read time"** —— 它是同一个 workflow run 的
同一个 commit，而且**它是产物的一部分**（`stage1/miko` 就是在那个 commit 上构建的）。

### 5.2 完整修法（三处）

1. **`CMakeLists.txt` 的 `install()`**：除了 `BUILDINFO`，**也**装一份 `miko.buildinfo`。
   两个名字都留，因为：
   - `BUILDINFO` 是 `tools/buildinfo.ps1` 与 `difftest.ps1` 读的（开发路径）；
   - `miko.buildinfo` 是自我编译器读的（用户路径）。
   **两份内容相同**，由同一个 `MIKO_BUILDINFO` 变量产生，所以不会漂。
2. **`release.yml` 的两个装配步骤**（`Assemble the package` 与 `Cross-link and package`）：
   写出 `miko.buildinfo`，内容从 `CMakeLists.txt` 的 `MIKO_VERSION` + `github.sha` 来。
3. **`package-check.ps1`**：
   - 用**包的 cwd** 跑 `--version`（`WorkingDirectory = $Prefix`）；
   - 接受 `BUILDINFO` **或** `miko.buildinfo` 任一个；
   - **断言 `--version` 真的报出了版本**（`unknown` 算失败）。

第 3 条是让检查重新拥有一个真实的被测对象。**没有它，A/B/C 三个修法都只是让一个
没有对象的检查变绿。**

---

## 6. 这个检查是干什么的，以及"要不要让它跑在真实发布包上"

**这是 brief 的第 2 条约束，也是我认为更重要的一条。**

### 6.1 它现在的样子

`package-check.ps1` 的头部说它回答"is the installed tree complete, and does it agree with
itself"。它有三个断言组：

1. 必需路径存在且非空（`$required` 表）；
2. 链接脚本与 `miko.toolchain` 的名字一致；
3. **二进制与 `BUILDINFO` 的版本一致**。

### 6.2 它今天跑在什么上

`ctest -L packaging`（`gate.yml:343`），对象是 `package-check-red-test.ps1` 用
`cmake --install` 产出的前缀。

**`cmake --install` 的产物不是发布包。** 差别（实测）：

| | `cmake --install` 前缀 | `release.yml` 归档 |
|---|---|---|
| 二进制 | C++ 编译器（`build-vs-llvm/Release/miko.exe`） | **自我编译的** `stage1/miko` |
| `BUILDINFO` | 有（从 `CMAKE_BINARY_DIR`） | **无** |
| 位置 | 任意 prefix | 扁平，一个顶层目录 |
| `--version` 来源 | 编译期 `-D`（cwd 无关） | 读 cwd 文件（**cwd 相关**） |

**所以这道检查的对象从来就不是发布包，而它声称的正是发布包的完整性。**
`cmake --install` 的前缀上，断言 3 是有效的（C++ 二进制自足）；
在发布包上它**必然是错的**（自我二进制不读根 `BUILDINFO`）。

### 6.3 "要不要让它跑在真实发布归档上" —— 要

**理由：发布归档是用户拿到的东西，而它今天没有任何检查。**

T91 的发现（`package-assembly-contains-test.ps1` 的注释、plan §11.3）已经记过：
"发布包的完整性今天没有任何检查，连一个失败的检查都没有。"

所以修法必须包含**把检查指向它真正的对象**：

- `package-check.ps1 -Archive` 今天只支持 `.zip`（`Expand-Archive`），而**四个 Unix 平台发
  `.tar.gz`**。要支持 `tar`，否则六分之四的发布产物永远无法被检查。
- `release.yml` 在装配完之后、上传之前，**对自己的归档跑一次 `package-check -Archive`**。

### 6.4 但这是一个**行为改变**，需要 Lead 拍板

在 `release.yml` 里加一个"归档必须通过打包检查"的步骤，会让**下一次发布可能失败**。
这不是我能单方面决定的：它是发布路径的收紧。

**我的建议**：加，并且用与 T91 相同的 opt-in 形态（一个仓库变量），先观察一次发布。

---

## 7. 负对照（纪律 256 / 259）

每一条都必须能红，且消息与目标相关。

| # | 变异 | 期望 | 消息必须含 |
|---|---|---|---|
| **NC-1** | 包缺 `BUILDINFO` 且缺 `miko.buildinfo` | exit 1 | `BUILDINFO` 或 `miko.buildinfo` |
| **NC-2** | `miko.buildinfo` 的 `version` 与二进制报的不同 | exit 1 | 两个版本号 |
| **NC-3** | 二进制 `--version` 报 `unknown`（无任何 buildinfo） | exit 1 | `unknown` |
| **NC-4** | **cwd 隔离**：包在 A，`package-check` 从仓库根跑，包内 buildinfo 版本改掉 | exit 1 | 两个版本号（**今天这条会绿**，见 §3） |
| **NC-5** | `miko.toolchain` 指向不存在的脚本 | exit 1 | 文件名 |
| **NC-6** | 归档是 `.tar.gz` | 不因"不支持"而失败 | — |

**NC-4 是本任务的核心负对照**：它是 §3 那个缺陷的直接判据，而它**今天必须是红的
（即检查必须失败）**，修完必须变绿。

---

## 8. 成本

- `package-check.ps1`：一个 `--version` 调用 + 文件读取，**<1 s**；
- `cmake --install` 到一个临时前缀：实测 ~2 s（取决于树）；
- `release.yml` 对归档跑一次：解包 383 文件 + 检查，**~2–3 s**；
- 不影响 `difftest`、不影响 bootstrap、**不影响 T91 的 410 s**。

**这是本任务最便宜的一类改动：毫秒到秒级，且它替换掉的是一个撒谎的断言。**

---

## 9. 我不做什么

1. **不改 `compiler/main_ll.miko` 的候选名列表。** 那是 frontend/runtime 的作用域。
   而且**不该改** —— 那 5 个名字覆盖了开发路径的所有布局，缺的只是发布路径产出一个它们认的名字。
2. **不移除 `BUILDINFO` 这个文件名。** 它是 `difftest.ps1`、`tools/buildinfo.ps1`、
   `install()` 的既有约定，且工作正常（对 C++ 二进制）。
3. **不让 C++ 二进制也开始读文件。** 它的编译期 `-D` 是**更好的**设计（cwd 无关、
   文件名无关、不可能读到别人的 provenance）。不对称是真实的，但**方向是对的**：
   理想状态是自我编译器也变成编译期常量 —— 那是 §10 的事，不是这一轮的。
4. **不在这一轮改 `--version` 的 cwd 语义。** 见 §10：它需要 `compiler/*.miko`，且
   会改变自我编译器的行为，值得单独一轮。
5. **不修 `tools/buildinfo.ps1` 的同类 cwd 泄漏**（§3 末尾），因为它今天不出错。
   **但我会在文档里登记它**，因为它的正确性来自一个巧合。

---

## 10. 登记的两个后续项（不在本任务做）

### T102b —— 自我编译器的 `--version` 应当不依赖 cwd

今天：`build_version()` 读 cwd 里的 `miko.buildinfo`。C++ 编译器则是编译期常量。

**为什么这是缺陷**：`--version` 是用户判断"我装的是哪一版"的唯一手段，而它依赖一个
用户完全不知道的隐式条件（cwd 里有没有某个文件）。**一个 `cd` 就能让它从 `0.5.1` 变成
`unknown`。**

**修法方向**：在 `--self` 生成 IR 时把版本烧进去（与 `-DMIKO_VERSION` 同构），或让
`build_info_field` 也从**二进制所在目录**找而不只是 cwd。
**归属**：frontend/runtime（`compiler/main_ll.miko`）。

### T102c —— `tools/buildinfo.ps1` 与 `miko_buildinfo_agrees` 的 cwd 依赖

今天不出错，只因为被测的是 C++ 二进制。**一旦有人把它指向 self 二进制就会读错文件。**
判据：给它一个 `-WorkingDirectory`，或断言被测二进制不读文件；负对照是一条
"把 self 二进制交给它"的用例，它必须要么正确、要么明确拒绝。

---

## 11. 需要 Lead 决定

| # | 问题 | 我的建议 |
|---|---|---|
| D1 | 修法 C（发布路径产出 `miko.buildinfo`）而非 A/B | 是 |
| D2 | `install()` 同时装两个名字 | 是（同源，不会漂） |
| D3 | `package-check` 用包的 cwd 跑 `--version`，并断言不是 `unknown` | 是（这是让检查重新有对象的唯一办法） |
| D4 | **`release.yml` 对归档跑 `package-check`，opt-in** | 是，但这是发布路径收紧，需你拍板 |
| D5 | `package-check -Archive` 支持 `.tar.gz` | 是（否则 4/6 平台永远不可检查） |
| D6 | 立项 T102b / T102c | 是，都在本任务之后 |

---

## 12. 实现结果（已实测）

### 12.1 交付

| 文件 | 改动 |
|---|---|
| `CMakeLists.txt` | `install()` 同时装 `BUILDINFO` **与** `miko.buildinfo`（同一 `MIKO_BUILDINFO` 字符串，不会漂）；注册 `miko_release_provenance` |
| `tools/package-check.ps1` | `--version` 用**包的 cwd** 跑（Push/Pop-Location）；两个 provenance 文件名都读且必须互相一致；`unknown` 具名失败；`-Archive` 支持 `.tar.gz`；`BUILDINFO` 从 `$required` 移出（改由二进制自己能否读到决定） |
| `tools/package-check-red-test.ps1` | 修了一处**被我的改动弄坏的**负对照（见 12.3）；新增两个 provenance 负对照；`NamePattern` 与 `Expect` 支持 |
| `tools/release-provenance-test.ps1` | **新文件**。用**自我编译的**二进制装配 release 形状的包，三个方向 |
| `tools/harness-tests-registered.ps1` | `packaging` 4→5 |
| `.github/workflows/release.yml` | 两个装配步骤都写 `miko.buildinfo` + `BUILDINFO`（`printf`，非 heredoc —— YAML 缩进下 vs heredoc 终止符必须在第 0 列冲突） |

### 12.2 逐条验证

```
# install() 装两个名字
$ cmake --install build-vs-llvm --prefix <p>
  BUILDINFO      105 B
  miko.buildinfo 105 B      <- 新增, 同一份内容

# 包能报版本了
$ cd <p> ; ./miko.exe --version
  miko 0.5.1 (miko-implemented, LLVM IR backend)
  commit: b44a34e387ac

# 修复前的形状必须被拒
$ (只留根 BUILDINFO) ; package-check -Prefix <p>
  FAILED: the binary reports 'miko unknown': it found no provenance file in the package.
          It reads miko.buildinfo from the working directory; a package carrying only a
          root BUILDINFO is unreadable to it.

# 两个文件必须互相一致
  FAILED: miko.buildinfo says version 7.7.7 but BUILDINFO says 8.8.8; they are written
          from one variable and must agree

# .tar.gz 支持
$ package-check -Archive miko-0.5.1-test.tar.gz  ->  exit 0
```

### 12.3 我的改动弄坏了一个既有负对照（已修，且这条值得记）

`package-check-red-test.ps1` 的"把二进制移到 `bin/`"用例原本用：

```powershell
Get-ChildItem $prefix -File | Where-Object { $_.BaseName -eq 'miko' } | Select-Object -First 1
```

**`install()` 开始装 `miko.buildinfo` 之后，`BaseName -eq 'miko'` 同时匹配
`miko.buildinfo` / `miko.toolchain` / `miko.exe`**，而 `-First 1` 实测取到 **`miko.buildinfo`**。
于是这个变异把**provenance 文件**移进 `bin/`，二进制留在根 —— package-check 正确地报告
"包是完整的"，而这个负对照报告"检查器漏掉了它"。

**是负对照坏了，不是检查器坏了。** 与 T91 的 NC-8 同形：一个没有在测它声称在测的东西的测试。
修法：按扩展名选（`^miko(\.exe)?$`），并在选不到时 `throw` 而不是静默跳过 ——
"选不到目标所以什么都没做"必须失败，否则它会以绿色通过。

### 12.4 一个"负对照不成立"的诚实例外

我原本还加了一条：删掉 `miko.buildinfo` → 必须被拒。**它失败了，而失败是对的。**

`package-check-red-test.ps1` 的被测对象来自 `cmake --install`，那个二进制是 **C++ driver** ——
它的 commit 来自编译期 `-D`，**不打开任何文件**。实测：

```
只留 BUILDINFO:
  miko 0.5.1 (LLVM disabled) ... commit: 070dfaf4e36a-dirty     <- 答得出
```

**所以这个测试套件在结构上无法覆盖 T102 的缺陷**：它的对象是另一个二进制。

**这正是 T102 本身要说的那件事，高一层**：一个检查器的对象不是它声称的东西。
所以没有把这条删掉了事，而是：

- 在 `package-check-red-test.ps1` 里把它改成 `Expect = 0`（**断言仍然通过**），
  注释写明"C++ driver 对这个布局合法地无所谓，而 self 二进制不是"；
- 新增 `tools/release-provenance-test.ps1`，用**自我编译的**二进制装配包，
  三个方向全部断言（能报版本 / BUILDINFO-only 被拒 / 两文件不一致被拒）。

**并且那个新测试在跑之前先问二进制"你是不是 self"**（`--version` 含 `(miko-implemented`），
不是靠路径信任 —— 否则它自己就会变成"用 C++ driver 冒充发布产物"的第二个实例。

### 12.5 ctest 注册

```
packaging             : 5  (was 4)
harness-selftest      : 21
perf                  : 5
bootstrap-c           : 18
fast                  : 18
package-selfbootstrap : 2
harness-tests-registered: exit 0
```

### 12.6 成本

| 项 | 实测 |
|---|---|
| `package-check.ps1`（前缀） | **<1 s** |
| `miko_release_provenance`（装配 + 三方向） | **~2 s** |
| `package-check-red-test`（5 用例） | **~8 s** |
| `release.yml` 每平台多写两个文件 | **~0 ms** |

### 12.7 difftest（Lead 要求三次）

```
run 1: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  161s
run 2: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  167s
run 3: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  163s
```

**三次完全一致。** 本轮改动不触及 `compiler/`、`runtime/`、`stdlib/`，所以这是预期结果，
但预期不是证据 —— 所以跑了三次。

---

## 13. D4 已落地：发布归档必须通过仓库自己的打包检查

Lead 裁定：**"一个仓库自己的检查都不接受的发布归档，不应该被发布。"** 两条条件都满足。

### 13.1 位置：两个 lane 各一个步骤，都在 upload 之前

| lane | 步骤 | 行 | 之后是什么 |
|---|---|---|---|
| `build`（Unix ×4） | `The archive passes the repository's own packaging check` | 542 | `upload-artifact`（561） |
| `cross-windows`（×2） | `The archives pass the repository's own packaging check` | 690 | 四个 `upload-artifact`（765+） |

**实测位置正确**：`check line < upload line` 对两个 lane 都成立。

`publish` 作业的 `needs` 是 `[version, build, cross-windows, verify-windows, security, changelog]`
（1220 行），所以任一 lane 的检查变红 → 该 lane 失败 → `publish` 不启动 → **不会有 tag，
不会有归档**。这正是 Lead 要的"失败发生在发布之前而不是之后"。

### 13.2 成本（Lead 要求写进预算）

在**本机**对一个 release 形状的归档（385 文件 / 0.78 MB `.tar.gz`）连续测三次：

```
run 1: exit=0   850 ms
run 2: exit=0   789 ms
run 3: exit=0   798 ms
```

Windows `.zip`（同内容）：

```
[package-check windows-x64]   1.2 s  exit 0
[package-check windows-arm64] 1.0 s  exit 0
```

**所以：Unix lane 每个平台 +0.8 s，Windows lane 两个归档合计 +2.2 s。**
对照 `build` job 的 90 分钟上限与实测 12–18 分钟/平台，这是 **~0.07%–0.1%** ——
不是预算问题。**写下来是因为"加个检查"只有在知道数字时才是便宜的**；
如果它是 30 s，位置选择就完全不同了。

### 13.3 它抓什么 —— 用今天的缺陷证明

把同一个归档退回 **T102 之前的形状**（只有根 `BUILDINFO`，没有 `miko.buildinfo`）：

```
$ package-check -Archive miko-0.5.1-windows-arm64.zip
exit=1   875 ms
  FAILED: the binary reports 'miko unknown': it found no provenance file in the package.
          It reads miko.buildinfo from the working directory; a package carrying only a
          root BUILDINFO is unreadable to it.
```

**这就是本任务之前每一个真实发布归档的形状。** 也就是说：加了这一步之后，T102 那次发布
**会被自己的 CI 挡住**，而不是悄悄发出去一个答不出自己版本的包。

### 13.4 一个 lane 内的区分度实测

Windows lane 一次检查两个归档。把其中一个弄坏，另一个保持好：

```
windows-x64   exit=0
windows-arm64 exit=1
would throw: True   naming: [windows-arm64]
```

**好的那个不会因为坏的那个被误判，坏的那个被具名。** 这是那个循环的核心性质：
一个 `throw` 在循环外、失败目标被收集，而不是第一个失败就 `set -e` 退出 ——
否则"哪个 target 坏了"要靠人从日志里翻。

### 13.5 为什么这一条比它看起来更重要

`verify-windows` 作业（真 Windows runner）跑的是 `--self`，**不是 `--version`**：

```yaml
& .\miko.exe --self out\self    # 编译自身，检查 IR 大小
```

所以**在此之前，Windows 发布二进制的 provenance 从来没有被任何人检查过** ——
它在 Linux 上交叉链接，在 Windows 上只被要求能编译。加了这一步之后，
它是被检查的。

### 13.6 未覆盖的一档

`package-check -Archive` 的对象是**归档**，不是"解包后真的能跑"。运行验证仍然由
`Smoke test the package`（Unix）与 `verify-windows`（Windows）负责，两者各管一件事：

| 步骤 | 证明什么 |
|---|---|
| `package-check -Archive` | 归档**完整、自洽、能报出版本** |
| `Smoke test the package` | 解包后**能编译并运行一个程序** |
| `verify-windows` | 交叉产出的 Windows 二进制**在 Windows 上能跑** |

**三者不重叠，缺一不可。** 这也回答了"这道检查是不是重复了现有步骤"：
它查的是另外两件都不查的那件事。
