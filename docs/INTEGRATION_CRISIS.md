# 集成危机 —— 四个团队的分支从未合并

**状态：Lead 本轮发现。这是我的调度错误，不是任何团队的错误。**

---

## 1. 事实

四个工作树都是从 `b44a34e` detached 出来的。**每个团队在自己的分支上提交，但从未合并回任何地方。**

| 团队 | HEAD | 距 `b44a34e` |
|---|---|---|
| frontend | `85a263b` | 4 提交 |
| runtime | `44dfe82` | 4 提交 |
| toolchain | `91e3a70` | 5 提交 |
| stdlib | `5924788` | 11 提交 |
| **主树 `mikolang`（publish）** | `8899014` | **0 团队提交** |

**合计 24 个团队提交，全部未集成。**

## 2. 它刚刚造成了一次真实的阻塞

我让 runtime 做 T95 的切片，理由写的是「`extern fn` 已落地，`needs-ffi` 档的前提存在」。runtime 实测：

```
extern fn strlen(s: ptr): i64;
  runtime 树 : parse error: unexpected top-level token KwExtern
  frontend 树: success
```

**同一个源文件，两棵树给出相反答案。** runtime 正确地停下来问我，而不是绕过。

**前提在 frontend 的分支上成立，在 runtime 的分支上不成立。** 我引用的是「存在 `extern fn`」这个全局事实，而每个团队只能看见自己的树。

## 3. 依赖顺序是硬约束，不是偏好

这不是「先合并哪棵树都行」：

| 任务 | 需要什么 | 来自 |
|---|---|---|
| runtime T95 切片（`miko_write_file`、`miko_char_at`） | `extern fn` codegen | **frontend T88 Stage 3** |
| stdlib `is_letter` | `to_string_code_point` | **frontend T107** |
| frontend T117 | 独立 | — |
| toolchain T94 复核 | 独立 | — |
| **T93 / T111 / T115 的判据** | `codegen_ll.miko` | **runtime 的树** |

**所以合并顺序必须是 frontend → runtime → 其余**，且 runtime 的 `codegen_ll.miko` 与 frontend 的 `codegen_ll.miko` 都会改同一个文件 —— **冲突是必然的，不是可能的。**

## 4. 冲突面预判

| 文件 | 谁改了 |
|---|---|
| `compiler/codegen_ll.miko` | **frontend**（`extern` 降级、`miko_ptr`、stage 3）+ **runtime**（tier A vec、T109/T110、T115） |
| `compiler/main_ll.miko` | frontend（`ptr`、`extern` 检查）+ runtime（vec 实参检查、`check_types` 原始拼写） |
| `compiler/type.miko` | frontend（`is_space`、`is_alpha`）+ runtime（`vec_elem_type` 迁入） |
| `tests/diff/*` | **四个团队各自的号段**（200–249 / 250–299 / 300–349 / 350–399）—— 号段隔离生效，无冲突 |
| `tools/` | toolchain + stdlib（`stdlib-depmap.ps1`） |
| `.github/workflows/` | 仅 toolchain |

**号段隔离是对的** —— 我用它避免了测试文件冲突，这一点工作正常。**但源文件没有隔离，而我在调度时没有处理它。**

## 5. 这不是「忘记合并」那么简单

更准确地说：**我的调度模型默认「四个团队在同一个仓库上并行工作」，而实际执行的是「四个团队在四个仓库上并行工作」。**

- 我给了每个团队独立的 `dist/miko.exe` 与构建目录（为了避开 `fixedpoint-ledger.json` 的写入冲突）—— **这是对的**；
- 但我没有建立合并节奏 —— **这是错的**；
- 结果：**每个团队都通过了自己的验收，而没有任何东西在验证它们能一起工作。**

**这是本会话最严重的方法论错误**，因为它不会以红的形式出现。全部 24 个提交各自的验收都是真的，而「全部通过」与「可以一起工作」是两个不同的命题。

## 6. 立刻要做的

### 第 1 步：frontend 先合入主树

理由：`extern fn` 是 runtime 和 stdlib 的硬前提，且 frontend 的 4 个提交是全部 24 个里最靠上游的。

**判据**（合并后必须全绿，缺一不可）：
- `rebuild-stage0.ps1` current
- `bootstrap -Generations 3` 收敛
- `difftest` 三次
- `type-matrix` 17/17
- `T111 UNDEFINED == 0`（frontend 树还没跑过这个判据）
- `T93` 零位置函数数

### 第 2 步：runtime 变基到 frontend 之上，解冲突

`codegen_ll.miko` 与 `main_ll.miko` 的冲突是**语义冲突**，不是文本冲突：两边都改了同一批函数。**必须由 runtime 自己解**（他们最清楚 tier A 的改动），且解完后重跑全部判据 —— **包括 frontend 的**。

### 第 3 步：toolchain 与 stdlib

顺序无关（无共享源文件），但 stdlib 的 `is_letter` 需要 T107，所以 stdlib 的 11 个提交里有一部分功能在主树上尚不可用。**这是可以接受的**（`line_at` / `code_point` 不依赖 T107），但要在合并后确认 `difftest` 与 `stdlib-diff` 全绿。

### 第 4 步：确立合并节奏，防止复发

**规则：任何团队完成任务并发布后，立即合入主树，然后所有其他团队变基。**

代价：变基有成本，且已完成的工作需要重测。

**但另一个选项是现状** —— 24 个提交、四个互不知情的树，而任何跨团队的前提都只能靠我口头担保。**这个状态已经造成了一次真实阻塞，且它不会自己变好。**

## 7. 复现

```powershell
foreach ($t in 'frontend','runtime','toolchain','stdlib') {
  $p = "C:\Users\Administrator\project\miko\miko-team-$t"
  "$t : $(git -C $p log --oneline -1)  ($(git -C $p rev-list --count b44a34e..HEAD) ahead)"
}
cd C:\Users\Administrator\project\miko\mikolang
"main : $(git log --oneline -1)"
# main is 0 commits ahead of b44a34e in team work
```
