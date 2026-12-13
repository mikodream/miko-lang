# T91b — 不完整的 SDK 被报成"没有 C 编译器"

**状态**：已实现并实测
**归属**：toolchain（`dist/miko-link.bat`、`dist/miko-link.sh`）
**日期**：2026-12-14

---

## 1. 缺陷

`miko-link.bat` 在裸 shell 里失败，消息是：

```
runtime/miko_runtime.c:15:10: fatal error: 'stdio.h' file not found
```

**读起来像"这台机器没有 C 编译器"。它有一个。** 真相是 clang 选了一个不完整的 SDK 版本目录。

### 机制（实测，本机）

```
C:\Program Files (x86)\Windows Kits\10\Include\
  10.0.28000.0   has km\ shared\ um\  but NO ucrt\      <- 目录名最新
  10.0.26100.0   完整
```

clang 的 MSVC driver 读注册表 `KitsRoot10`，取 `Include\` 下**目录名最新**的那个，
**不检查它是否完整**。于是它搜索 28000，没有 `ucrt\`，报 `stdio.h not found`。

**`WindowsSdkDir`、`WindowsSDKVersion`、`KitsRoot10` 全都不能覆盖这个选择。**
实测四种组合，每一种都仍然选中真实的 `10.0.28000.0`：

```
WindowsSdkDir only       exit=1   chose=[10.0.28000.0]
+WindowsSDKVersion       exit=1   chose=[10.0.28000.0]
KitsRoot10               exit=1   chose=[10.0.28000.0]
all three                exit=1   chose=[10.0.28000.0]
```

vcvars 掩盖它，因为 vcvars 显式设INCLUDE/LIB，优先于 clang 的自动发现。所以这个缺陷只在
**裸 shell 或发布包**里出现。

**这是一个错误诊断，不是一个能力缺失。**

---

## 2. 决定：诊断，不回落。理由来自测量

Lead 问的是：不完整的最新版 + 完整的老版本（本机的形状），**拒绝还是回落到老的？**

**答案：拒绝。** 理由不是偏好，是两条实测：

### 2.1 回落是**可以实现的**

```
INCLUDE=<26100>\ucrt;<26100>\um;<26100>\shared;<MSVC>\include
LIB     =<26100>\lib\ucrt\x64;<26100>\lib\um\x64;<MSVC>\lib\x64
  -> link exit 0, exe produced
```

所以这不是"做不到只能拒绝"，是一个真实的选择。

### 2.2 但回落**需要 MSVC**，而那正是这个脚本刻意移除的依赖

只给 SDK、不给 MSVC 的 INCLUDE：

```
compile with SDK-only INCLUDE: exit=1
  26100\ucrt\corecrt.h:10:10: fatal error: 'vcruntime.h' file not found
```

`ucrt\corecrt.h` 需要 `vcruntime.h`，而它随 **Visual Studio** 发布，不随 SDK。
所以"回落到老 SDK"意味着"把 INCLUDE 指向 MSVC 的 include 目录"。

`dist/miko-link.bat` 的头注释（第 10–15 行）明说：

> This deliberately does not involve Visual Studio. An earlier version found vswhere,
> called vcvars64.bat and let clang drive the MSVC toolchain, which tied the released
> compiler to an install nobody else necessarily has.

**在一条没人要求的代码路径上，为了绕过一个诊断问题，悄悄把那个依赖重新引回来** ——
正是那段注释描述的错误的同一类。

### 2.3 "必须和裸 clang 产出同一个构建"这条论据其实很弱，记在这里

一个裸 `clang` 在本机**什么也不产出**。所以"回落的产物与裸 clang 会产出的不同"这句话
没有内容 —— 回落产物是**唯一可能存在的**产物。

**真正决定这一点的是 2.2，不是这条。** 写下来是为了不让一条弱论据被当成理由引用。

---

## 3. 消息

修好之后，本机裸 shell（真实 clang，非 fixture）：

```
miko: the link failed because the Windows SDK headers are incomplete.
miko:
miko:   clang selected:  C:\Program Files (x86)\Windows Kits\10\Include\10.0.28000.0
miko:   which has no:   ucrt\
miko:
miko: This is not a missing C compiler. A clang was found at "C:\Program Files\LLVM\bin\clang.exe"
miko: and it ran; it picked the newest directory under Include\ and that directory is
miko: incomplete. clang does not check for completeness and does not let WindowsSDKVersion
miko: override the choice - so it searched a directory that has no C runtime headers and
miko: reported 'stdio.h' file not found.
miko:
miko: To fix it, do one of these:
miko:
miko:   1. Repair or remove the incomplete SDK version. Everything under
miko:      C:\Program Files (x86)\Windows Kits\10\Include\10.0.28000.0\ belongs to one SDK
miko:      install; a complete one has ucrt\, um\, shared\ and winrt\.
miko:
miko:   2. Run from a Visual Studio developer prompt (vcvars64.bat). It sets INCLUDE and LIB
miko:      explicitly, which takes precedence over clang's own search and masks this selection.
miko:
miko:   3. Use llvm-mingw instead, which carries its own C runtime and headers and does not
miko:      read the Windows SDK at all. Set MIKO_CC to its clang.
```

三条 Lead 的要求都满足：

- **点名它选中的目录**（`10.0.28000.0`），不只是"缺 ucrt"；
- **说清缺的是 `ucrt\`**；
- **明说这不是缺少 C 编译器**，并说出编译器在哪里。

### 3.1 目录是从 **clang 自己的输出** 恢复的，不是扫盘猜的

`clang -v` 打印 `ignoring nonexistent directory "...\Include\<version>\ucrt"`，
脚本解析那一行。**扫盘会是"哪个版本最新"的第二种意见，而与 clang 不一致的第二种意见
比没有更糟** —— 消息会点名一个不是造成失败的那个目录。

---

## 4. 可注入的输入：为什么 fixture 是假编译器，不是假 SDK

**Lead 的约束**：不能在真实 SDK 上删 `ucrt/` 来伪造，所以输入必须可注入。
"一个只能在恰好坏掉的机器上跑的检查不是检查。"

**但 `-SdkRoot` 这个方案不成立，这是实测的**：clang 读注册表、忽略所有相关环境变量
（见 §1 的四行实测）。**所以 fixture SDK 无法影响 clang 的选择**，建立在它上面的测试
断言的是宿主机而不是 fixture。

**能注入的是编译器。** 链接脚本关于 SDK 的全部知识都来自 clang 打印的两行文字：
`ignoring nonexistent directory ...\ucrt` 与 `fatal error: '<hdr>' file not found`。
所以一个**吐出这些确切文本的 stub 编译器**，在 fidelity 上完整地演练了脚本的诊断逻辑 ——
在任何机器上，坏的或好的。

注入点是 **`MIKO_CC`**，脚本自己文档化的选择编译器的方式 ——
**用的是受支持的口子，不是测试专用口子。**

### 4.1 三个（加一个）用例，全部在 fixture 上成立

| # | 场景 | 期望 | 实测 |
|---|---|---|---|
| 1 | 最新版不完整，没有完整的可回落 | 拒绝，点名目录与 `ucrt\`，否定"没有编译器" | ✅ |
| 2 | 完整单版本 | **成功**，且**不输出任何**关于 SDK 的话 | ✅ |
| 3 | 最新版不完整 **+ 完整的老版本**（本机） | 拒绝并点名；**不静默回落** | ✅ |
| 4 | POSIX：缺头文件 | 诊断为"缺 C 开发头文件"，不说"没有编译器" | ✅ |

用例 2 的"沉默"是断言的一部分：一个成功的链接如果输出 SDK 警告，就是噪声，
而噪声教会读者跳过这个脚本的输出。

---

## 5. POSIX：问题不存在，但说清为什么

`dist/miko-link.sh` 加了同样的**诊断**，但用的是**不同的判据**，因为机制不同：

| 平台 | 机制 | 有没有"选了不完整的最新版"这种状态 |
|---|---|---|
| Linux | glibc 头在 `/usr/include`，在 clang 默认搜索里 | **没有** |
| macOS | 头来自 Xcode SDK，由 `xcrun`/`SDKROOT` **单次选择** | **没有** —— 不是"最新目录胜出"的扫描 |

所以 POSIX 上**没有"选中了但不完整"的目录可点名**。有的是同一个**症状**
（`stdio.h not found`）对应完全不同的修法：容器里缺 libc-dev，读者会以为编译器坏了。
所以 `.sh` 诊断为"缺 C 开发头文件"，并按平台给修法（`xcode-select --install` /
`libc6-dev` / `glibc-devel` / `musl-dev`）。

---

## 6. 实现中撞出的三个真缺陷（都不是设计问题，是"看起来对"的代码）

### 6.1 `set -e` 让整个诊断块成为死代码

`.sh` 第 25 行是 `set -e`。第一版写：

```sh
"$CC" ... -o "$out" -lm
miko_link_rc=$?
if [ "$miko_link_rc" -ne 0 ]; then
```

**链接失败时 shell 在第二行之前就退出了**，所以下面每一行都是死代码 ——
**诊断在源码里看起来存在，永不执行**。实测第一次跑，什么也没打印。

修法：`|| miko_link_rc=$?`。

### 6.2 `for /f` 块里的 `echo %%L | findstr` 被路径里的 `)` 截断

`.bat` 的逐行 `echo %%L | findstr` 有两个独立的错，都实测：

1. **路径含右括号会终止括号块**。真实 SDK 在 `C:\Program Files (x86)\...` ——
   循环体在 `(x86)` 处结束，赋值永不发生。
2. **`echo` 一行本身含引号和反斜杠时，经管道重新加引号**，模式不再匹配。

两处都让 `MIKO_UCRTLINE` 永远是空的。

修法：**对文件做 `findstr`**，不是对每一行 `echo` —— 没有逐行 echo，也没有块让 `)`
去关闭。

### 6.3 `MIKO_CC` 是 `.bat` 时，它的 `exit /b` 退出的是**调用者**

`.bat` 直接调用（不加 `call`）是**转移控制**而不是返回，所以 stub 的 `exit /b 1`
离开了 `miko-link.bat` 本身，诊断永远到不了。

**这一条是测试 stub 是 `.bat` 引起的**（真实 clang 是 `.exe`），但它暴露了脚本的一个
真实脆弱点：`MIKO_CC` **是用户可设的**，文档说"a user with two clangs needs a way to say
which one without editing PATH" —— 没有任何理由说它不能是 `.bat`。

修法：两处 `MIKO_CC` 调用都加 `call`。**实测 `call` 对真实 `.exe` 是无操作**
（clang.exe 经 `call` 正常返回、输出正常捕获），所以对绝大多数情况零成本，
对另一种情况正确。替代方案（文档写"MIKO_CC 不许是 .bat"）是一条**没有可观测理由的约束** ——
正是那种被违反之后又怪到脚本头上的约束。

---

## 7. 负对照

`tools/link-sdk-diagnosis-test.ps1`，注册为 `miko_link_sdk_diagnosis`，
标签 `harness-selftest`（它注入 stub，不需要构建树），TIMEOUT 180，成本 **~1 s**。

纪律 256 的两向各证一次在这里是**每个用例内部**完成的：

- 用例 1/3：坏输入 → 拒绝，且消息满足四个断言（点名目录、说 ucrt、不说"没有编译器"、
  明说"不是缺编译器"）；
- 用例 2：好输入 → 成功且**沉默**。

**用例 2 的沉默是关键的一半**：一个"永远输出 SDK 警告"的脚本能让用例 1 全绿。

### 7.1 真实主机上的两向验证（不是 fixture）

| 环境 | 结果 |
|---|---|
| 真实 clang + vcvars（INCLUDE/LIB 完整） | **exit 0，exe 产出，输出里没有任何 `miko:`** |
| 真实 clang + 裸 shell | **exit 1，点名 `10.0.28000.0` 与 `ucrt\`** |

**fixture 证明逻辑，真实主机证明它没有把好的情况弄坏。两者都要。**

---

## 8. 成本

| 项 | 实测 |
|---|---|
| `miko_link_sdk_diagnosis` | **~1 s** |
| 链接成功路径的额外开销 | **0** —— 诊断只在失败后运行 |
| 失败路径的额外开销 | 一次 `CC -c runtime.c -v`（一个 .c）+ 两次 `findstr`，**<200 ms** |

**成功路径零成本**是设计约束：一个每次链接都多花时间的诊断，会在两周内被绕过。

---

## 9. 不做什么

1. **不改 MSVC-vs-GNU 的目标偏好。** 那是 **T101**，排在 T91b 之后 ——
   撞上这个失败的用户必须**先被告知发生了什么**，然后才谈换链接器。
2. **不回落。** 见 §2。
3. **不改 clang 的选择。** 做不到（§1），且改了会与裸 clang 不一致。
4. **不给 `dist/miko-link.sh` 加 SDK 版本检测。** 那个状态在 POSIX 上不存在（§5）。
   加了会是"一个在守不存在的东西的守卫"。

---

## 10. difftest（Lead 要求三次）

```
run 1: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  163s
run 2: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  128s
run 3: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  123s
```

本轮只改 `dist/miko-link.*`（链接脚本，不参与 difftest 的编译路径）与新增一个测试，
所以这是预期结果 —— 但预期不是证据。
