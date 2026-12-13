# T101 — 优先选 clang 会选的目标，只在它不可用时才换 ABI

**状态**：已实现并实测
**归属**：toolchain（`dist/miko-link.bat`、`dist/miko-link.sh`）
**日期**：2026-12-14

---

## 0. 先修正我自己在 T91 §9.4 里的一个说法

我当初写：

> GNU-target self-sufficiency, including that it converges to the same `b21bb24d9ef2fb12`.

**"self-sufficient" 是错的，至少不能那样写。** 实测：

```
GNU triple 的头文件搜索路径：
  C:\Program Files\LLVM\lib\clang\22\include
  C:\mingw64\x86_64-w64-mingw32\include        <-- 来自 C:\mingw64
  C:\mingw64\include
```

它在这台机器上"零环境变量可用"，**只是因为 `C:\mingw64` 恰好存在，clang 自动发现了它。**
把 sysroot 指到不存在的路径：

```
clang --target=x86_64-w64-windows-gnu --sysroot=<nonexistent> -c probe.c
  fatal error: 'stdio.h' file not found
```

而 LLVM 官方安装器**不携带** mingw sysroot（`C:\Program Files\LLVM` 下只有
`llvm_libc_wrappers\stdio.h`，那不是 sysroot）。

**所以 GNU target 需要 mingw-w64 sysroot，与 MSVC target 需要 Windows SDK 是同一类依赖，
只是依赖的东西不同。** 这个更正直接决定了 T101 的形状（§1）。

---

## 1. 决定：MSVC/默认目标优先，GNU 仅在 SDK 失败且可证明可用时作为第二步

Lead 要求的是"一个带理由的偏好顺序，不是一个碰巧能用的回落链"。写成一个有序列表：

| 序 | 目标 | 何时使用 | 为什么在这个位置 |
|---|---|---|---|
| **1** | clang 默认目标（LLVM installer → MSVC ABI；llvm-mingw → GNU ABI） | **总是先试** | 这台机器上一个裸 `clang` 会产出什么，这个脚本就产出什么。这是链接脚本存在的理由（见 `miko-link.bat` 头注释：拒绝发明工具链） |
| **2** | GNU ABI（`x86_64-w64-windows-gnu`） | 仅当 ① 步因 **SDK 原因**失败，**且** ② 一个 56 ms 探针证明 GNU sysroot 真的可用 | 用户**总是**被告知 |

### 1.1 为什么不把 GNU 放第一位 —— 即使它不需要 Windows SDK

因为它**需要 mingw-w64 sysroot**，而 LLVM 安装器不提供（§0）。

- 把 GNU 放第一位，等于**把依赖搬了个地方**，而不是去掉依赖；
- 而且是对**所有**用户这样做，包括那些 MSVC 路径本来好好的用户。

**这是本任务最重要的一个判断**：T91 §9.4 那条读数会让"GNU 是自足的"看起来成立，
而它只对一台已经有 mingw sysroot 的机器成立。**一条只在自己机器上成立的读数，
不能拿来改所有机器上的默认行为。**

### 1.2 为什么先探针再承诺

回落如果在切换之后失败，会产生**两个错误，且都不指向真正原因** —— 比只有一条好的诊断
严格更糟。所以先编译一个平凡翻译单元（实测 **56 ms**）：

- 探针通过 → 重试 GNU；
- 探针失败 → 用户得到 T91b 的诊断，**逐字保留**，并额外说明为什么没有可回落的东西。

**回落只承诺它能交付的东西。**

---

## 2. 两个 ABI 的产物不互换 —— 这是第 1 步必须留在前面的实测理由

同一份编译器 IR，两种 ABI：

| ABI | 大小 | 空 PATH 下可运行 | `--self` 输出的 IR 哈希 |
|---|---|---|---|
| MSVC | 669 696 B | 是 | `b21bb24d9ef2fb12` |
| GNU | 541 696 B | 是 | `b21bb24d9ef2fb12` |

**两个二进制不同，IR 相同。** 所以：

- 回落对开发是**安全的**（自举产物一致）；
- 但它**不该成为默认**（同一个项目在不同机器上产出不同字节的二进制）。

独立复核了 Lead 的读数：GNU 链接出来的编译器 `--self` 确实收敛到 `b21bb24d9ef2fb12`，
与仓库定点一致。

---

## 3. 消息：诊断必须活下来

Lead 的约束 1：**T101 改行为，T91b 加诊断。不能用一个替代另一个。**

实测（真实主机，真实 clang，裸 shell，本机不完整 SDK）：

```
miko: the link failed because the Windows SDK headers are incomplete.
miko:
miko:   clang selected:  C:\Program Files (x86)\Windows Kits\10\Include\10.0.28000.0
miko:   which has no:   ucrt\
miko:
miko: This is not a missing C compiler. A clang was found at "...\clang.exe" and it
miko: ran; it picked the newest directory under Include\ and that directory is
miko: incomplete. ...
miko: To fix it, do one of these:
miko:   1. Repair or remove the incomplete SDK version. ...
miko:   2. Run from a Visual Studio developer prompt (vcvars64.bat). ...
miko:   3. Use llvm-mingw instead, ...
miko:
miko: Retrying with the GNU ABI, which does not read the Windows SDK.
miko: The resulting binary is NOT interchangeable with an MSVC-ABI build: measured,
miko: the same IR links to a different size under each ABI. It runs, and its
miko: self-compilation output is byte-identical, but if other machines in your team
miko: build MSVC-ABI then fixing the SDK above will make your builds match theirs.
miko: Linked with the GNU ABI.
```

**两段都在。** 用户既知道发生了什么，也知道产物与同事的不同。

---

## 4. 四个结局，全部在 fixture 上断言

`tools/link-sdk-diagnosis-test.ps1` 扩展到 7 个用例。T101 新增的三个：

| 用例 | 场景 | 断言 |
|---|---|---|
| **5** | MSVC SDK 失败，GNU 探针通过 | 重试、**成功**、且**诊断与切换两者都被报告** |
| **6** | MSVC SDK 失败，GNU 探针失败 | 拒绝，且说出"没有可回落的"与原因（mingw sysroot） |
| **7** | MSVC SDK 失败，探针通过但 GNU 链接失败 | 两个失败**都**被报告，不把两个归成一个 |

（用例 2 兼作 T101 的"第 0 种结局"：MSVC 成功时**不探针、不输出任何 GNU 文本**。）

用例 5 是证明约束 1 的那一条 —— 构建最终经由另一条路成功，但**点名不完整 SDK 的那段话
仍然必须出现**。

---

## 5. POSIX：T101 不适用，理由是关于机制而不是"跳过"

`dist/miko-link.sh` 的注释里写明了：

> T101 adds a GNU-ABI retry as a second target when the first one's SDK is unusable. On POSIX
> the ABI is not a choice — the platform has one C runtime and one set of headers, and there
> is no alternative target whose toolchain might be satisfiable when the first is not. A retry
> would have nothing to retry with.

这与拒绝造 `-SdkRoot` 是同一条原则：**不要为一个不可能发生的状态建测试或建代码。**

---

## 6. 实现中撞出的两件事

### 6.1 我自己的 fixture stub 用延迟展开，静默地不生效

写 stub 时第一版用：

```bat
for %%A in (%*) do (
  if "%%A"=="--target=..." set "ISGNU=1"
  if "%%A"=="-c" set "ISC=1"
)
if defined ISGNU exit /b 1
```

**在同一个括号块里，`!ISGNU!` 的赋值晚于后面的 `if`**，所以 stub 表现得像没收到 target。
用例因此"通过"了一个错的路径。改用 `echo %* | findstr` 判定。

**这与 T91b 的第三条是同一类**：测试代码自己的选择逻辑是缺陷，而它给出的结论看起来正常。

### 6.2 插入块时 `>&2` 被写坏成 `>>&2`

一次 `edit` 的替换文本里混入了多余的 `>`，导致那行成为 `>>&2 echo ...`。
**没有跑就发现的**（读回插入区域），列在这里因为它是"编辑没有语法检查就会静默写坏"的实例 ——
而 `>&2` 在 `echo` 前面写错**不会报错，只会把那行输出到文件**。

---

## 7. 成本

| 项 | 实测 |
|---|---|
| 成功 MSVC 路径 | **0** —— 探针与回落都不运行 |
| SDK 失败 + GNU 可用 | **+56 ms 探针** + 一次 GNU 链接（实测 2.2 s 对 4.6 MB IR） |
| SDK 失败 + GNU 不可用 | **+56 ms** |
| `link-sdk-diagnosis-test`（7 用例） | **~2 s** |

---

## 8. 不做什么

1. **不把 GNU 变成默认。** 见 §1.1、§2。
2. **不在 POSIX 加回落。** 见 §5。
3. **不因为回落成功就吞掉诊断。** 见 §3。

---

## 9. 一条被丢弃的论证，记在这里以免被引用

T91b 的文档里记了一条（Lead 要求把它变成常规做法）。T101 也有一条：

> 被丢弃的论证：**"用 GNU 会让发布包更难装，因为它需要 mingw"** —— 不成立。
> 一个已有 mingw 的用户用 GNU 是零成本的；一个没有的用户得到清楚的"没有可回落的"消息，
> 与今天得到的诊断一样好。**所以"更难装"不是拒绝把它放第一位的理由。**

**真正的理由是 §1.1 那条：把 GNU 放第一位等于对所有用户改变默认产物，
而证据只来自一台恰好有 mingw 的机器。** 以及 §2：两种 ABI 的产物不同。

**为什么记下来**：这两条读起来都合理，但只有第二条有测量支撑。第一条如果被引用，
会让"为什么不默认 GNU"这个决定看起来建立在一个不成立的成本论据上。
**一个听起来合理却证明不了任何事的论证，是错误归因的前一步。**

---

## 10. difftest（三次）

```
run 1: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  146s
run 2: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  142s
run 3: exit=0  129 pass, 2 known, 0 fail, 0 stale-ledger, 0 env-unready  (131 cases)  151s
```
