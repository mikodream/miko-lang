# T114 —— 19 个重复的私有函数名，零判据

**状态：Lead 本轮实测。归属 frontend。不是新缺陷 —— 是一类缺陷的规模。**

---

## 1. 我为什么要数这个

stdlib 在写 T110 文档时发现 `is_alpha` 有**三处定义**，不是两处：`compiler/lexer.miko:58`、`compiler/type.miko:235`（**逐字节相同的副本**）、`stdlib/core/string.miko` 的 `is_alpha_char`。

它把这报告为"重命名要动两个文件四个调用点"。**那是对的，但它是症状，不是规模。** 我数了 `compiler/` 下全部 12 个 `.miko`：

```
重复的私有函数名：  19
  逐字节相同的副本： 10
  内容不同的副本：    9
```

## 2. 九个内容不同的，逐个看

| 名字 | 出现在 | 风险 |
|---|---|---|
| `next_line_index` | `codegen_c`, `codegen_ll` | 两后端各自的行遍历 |
| `line_at` | `codegen_c`, `codegen_ll` | 同上 |
| `main` | `build_compiler`, `main_ll`, `main` | 三个入口，预期的 |
| `rewrite_enum_types` | `codegen_c`, `codegen_ll` | **两后端各自改写枚举类型** |
| `collect_enums` | `codegen_c`, `codegen_ll` | 同上 |
| `is_array_type` | `codegen_c`, `codegen_ll` | **两后端各自的类型判定** |
| **`is_space`** | `lexer`, `type` | **见下** |
| `trim_spaces` | `codegen_c`, `codegen_ll`, `type` | 三处 |
| `find_plus` | `codegen_c`, `type` | |

**`codegen_c` / `codegen_ll` 之间的重复大多可以辩护** —— 两个后端本来就独立，一个已归档（`codegen_c` 不在 `--self` 的模块表里）。

**`is_space` 不能辩护。** 它是唯一一处两个**同引擎**模块对同一个问题给出不同答案：

```miko
lexer.miko   fn is_space(ch: char): bool { return ch <= ' '; }
type.miko    fn is_space(ch: char): bool { return ch == ' ' || ch == '\n' || ch == '\r' || ch == '\t'; }
```

**这两份在 baseline `b44a34e` 上就是不同的。** 一个把 0x00–0x20 全算空白（含 NUL、0x01、0x0B 垂直制表、0x0C 换页），另一个只算四个。

## 3. 为什么这一条比它看起来严重

`type.miko` 的 `is_space` 用于什么？它和 `is_alpha` 一起在 `type.miko:286` 扫标识符 —— 也就是说，**`type.miko` 有自己的一份词法扫描**，与 `lexer.miko` 并行，两者对"什么是一个空白字符"的答案不同。

T100 修好了 `lexer.miko` 的 `is_space`（`ch <= ' '` → 四个字符），**`type.miko` 那份本来就是对的**，所以 T100 让它们终于一致了 —— **但那是一致的巧合，不是被保证的一致。**

**没有任何判据在守这件事。** 我搜了 `tools/*.ps1`：无一处在比较两份副本是否相同。

### 具体的失败场景

假设下一个人改 `lexer.miko` 的 `is_space`（比如加 `\v`），而 `type.miko` 那份不动：

- `lexer` 认为 `\v` 是空白 ⇒ 词法阶段跳过它；
- `type.miko` 认为不是 ⇒ 标识符扫描把它当成标识符的一部分或边界；
- **两个阶段对同一个源文件给出不同的 token 边界**，而 `check_types` 工作在拼好的树上。

这不是假设 —— `docs/SELF_BACKEND_KNOWN_ISSUES.md` 的附录已经记录过一次同类的判断错误：*"`imp_starts(child, 'Expr ')` 为真，不代表这个节点有值"*，影响所有基于缩进 tree 的检查。

## 4. 这是什么形态（本项目已有的名字）

这是**「第二个契约」**的第 N 个实例，与下列同族：

- `tools/lib/miko-compiler-find.ps1` —— 六个 harness 各有一份编译器路径表，六份都错；
- `compiler_public_prototypes()` —— 手写的第二份原型契约，与 `token.miko` 的实际签名不符；
- `nr_is_vec_api` —— 八个名字照 README 抄，六个有实现（T109 本轮已证）；
- `.count` 数的是 Hashtable 键数（BENCH）；
- `MIKO_HEADER_SIZE` 抄成 2294 份字面量。

**共同形态：同一个事实写了两遍，而没有任何东西在比较它们。**

## 5. 建议的判据（不修代码，加一道门）

**这条能在今天的树上红，而且必须能指明是两个文件。**

`tools/duplicate-private-fn-test.ps1`：枚举 `compiler/*.miko` 里所有 `^fn <name>(`，对每个重名，比较函数体文本（归一化空白后）。要求：

- **每一对重名必须出现在一个显式的允许表里**，表里每个条目写明**为什么**允许（例如 `main` 三处是三个入口；`codegen_c`/`codegen_ll` 是两个独立后端）；
- 任何一个重名不在表里 ⇒ 红，并指名两个文件和行号；
- **`is_space` 这种"同引擎、不同答案"的条目必须在表里被单独标注**，且注明"若改动其中一份，另一份必须同步改"。

这个形状与 `harness-tests-registered.ps1` 的精确计数表同构：**一个必须被人显式承认的清单，而不是一个自动通过的检查。** 自动通过会让它变成永久豁免。

### 负对照（纪律 256）

- 好输入：当前树 → 绿，且打印允许表里 19 条的名字；
- 坏输入：给 `type.miko` 的 `is_space` 加一个分支让两份不同 → **红，且消息指名 `lexer.miko` 与 `type.miko` 的 `is_space`**。

**第二条必须实测，不能推断** —— 因为 `is_space` 的两份现在恰好相同，加个分支就不同，这是一个可构造的、与目标缺陷同形的最小变异（纪律 261）。

## 6. 不做的事

1. **不合并这 19 个名字。** 十个逐字节相同的副本里，有些是每个模块自足的选择；九个不同的里，`codegen_c`/`codegen_ll` 的差异是设计。合并是一个 blast radius 未测量的重构，而**加一道门不需要改任何代码**。
2. **不在这条任务里重命名 `is_alpha`。** stdlib 已测量了代价（两个文件、四个调用点），但那是 frontend 的域，且应当与 T114 的门一起做，让门在重命名之前就存在 —— 否则重命名本身没有判据保护。

## 7. 复现

```powershell
cd C:\Users\Administrator\project\miko\mikolang
# 19 个重名，10 相同 9 不同
$fns = @{}
foreach ($f in (Get-ChildItem compiler -Filter *.miko)) {
  $lines = Get-Content $f.FullName
  for ($i=0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^fn ([a-z_0-9]+)\(') {
      $n = $Matches[1]; $body=@(); $j=$i+1
      while ($j -lt $lines.Count -and $lines[$j] -notmatch '^\}') { $body += $lines[$j].Trim(); $j++ }
      if (-not $fns.ContainsKey($n)) { $fns[$n]=@() }
      $fns[$n] += [pscustomobject]@{File=$f.Name; Body=($body -join "`n")}
    }
  }
}
$dups = $fns.GetEnumerator() | Where-Object { $_.Value.Count -gt 1 }
"names: $($dups.Count); identical: $(($dups | Where-Object { ($_.Value.Body | Sort-Object -Unique).Count -eq 1 }).Count); differing: $(($dups | Where-Object { ($_.Value.Body | Sort-Object -Unique).Count -gt 1 }).Count)"
```
