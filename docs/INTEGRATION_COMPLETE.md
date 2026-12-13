# 集成完成报告

**Lead，2026-12-14。四个团队、24 个提交、四个分支，全部集成完毕。**

---

## 1. 之前的状态

```
frontend   85a263b   4 提交
runtime    44dfe82   4 提交
toolchain  91e3a70   5 提交
stdlib     ee1f3ea  11 提交
main        0 团队提交
```

**24 个提交，零集成。** 每个团队都通过了自己的验收，而没有任何东西在验证它们能一起工作。

它造成过一次真实阻塞：我告诉 runtime「`extern fn` 已落地」，runtime 实测在自己的树上 `parse error: unexpected top-level token KwExtern`。**同一文件，两棵树相反答案。**

## 2. 合并结果

| 分支 | 合并提交 | 冲突 | 说明 |
|---|---|---|---|
| frontend | `78dee22` | **无** | 4 提交 |
| runtime | `071d13a` | 1 个：`docs/T115`（两边都新增） | 保留主树版本（含 runtime 自己的 Q1/Q2 发现） |
| toolchain | `a74563a` | **无** | 写作用域不重叠 |
| stdlib | `bb63bca` | **无** | 写作用域不重叠 |

**唯一冲突是一个文档，两个源文件（`codegen_ll.miko`、`main_ll.miko`）自动合并成功。**

这验证了一件事：**写作用域隔离是有效的**（toolchain 与 stdlib 零冲突），**而 frontend 与 runtime 共享 `codegen_ll.miko` 却也没冲突** —— 因为它们改的是不同函数。

## 3. 最终验证（全部实测）

```
difftest         158 pass / 2 known / 0 fail   三次全同（会话开始是 129）
bootstrap        gen1 == gen2 == 9cad833e2e8012a2   收敛
T111             411 module-local called / 0 undefined
案例总数         145（129 → 158 通过，新增 29 个用例）
```

### 四分支功能在一个程序里全部工作

```miko
import core.string as s;
extern fn strlen(p: ptr): i64;

fn main() {
    let v: vec<i64> = vec_new();
    vec_push(v, 0x4E2D);          // tier A vec (runtime) + hex fix (runtime)
    print(to_string_i64(len(v)));
    print(to_string_i64(v[0]));   // 20013 — 不是 double
    print(to_string_i64(s.code_point("中", 0)));   // H5 (stdlib)
    let line = s.line_at("a\r\nb", 0);             // H7 (stdlib)
    print(to_string_i64(len(line.text)));
}
```

```
cpp  : 2  20013  20013  1
self : 2  20013  20013  1     ← 逐字节相同
```

**`extern fn`（frontend）、tier A `vec`（runtime）、`code_point`/`line_at`（stdlib）、十六进制修复（runtime）—— 四条分支的产出在一个程序里共存且正确。**

## 4. 这次事故的教训

**我的调度模型默认「四个团队在同一个仓库上并行工作」，而实际是「四个团队在四个仓库上并行工作」。**

- 给每个团队独立的 `dist/miko.exe` 与构建目录（避开 `fixedpoint-ledger.json` 写入冲突）—— **对的**；
- **测试号段隔离**（200–249 / 250–299 / 300–349 / 350–399）—— **对的，零冲突**；
- **但没有建立合并节奏，也没有事先判定源文件冲突面** —— **错的**。

**最危险的地方是它永远不会变红。** 24 个提交各自的验收都是真的；「每个都对」和「能一起工作」是两个命题，而只有第二个才是目标。

## 5. 已确立的规则

**规则：任何团队完成任务并发布后，立即合入主树，然后其他团队变基。**

代价是变基成本与重测。**另一个选项是刚才那个状态** —— 24 个提交、四个互不知情的树，任何跨团队的前提只能靠我口头担保。

## 6. 现在的树

**主干 `publish` 在 `bb63bca`**，包含：

| 来源 | 内容 |
|---|---|
| frontend | `ptr` 类型、`extern fn`（声明+类型检查+codegen）、T100 Invalid 记号、T117 sema 四脊柱修复、`&&`/`||` 扁平化 |
| runtime | tier A `vec<T>` 八操作、vec API 真值表、`vec_pop` 结果类型、T115 十六进制修复、T94 分级 |
| toolchain | release 包内自举门禁、`BUILDINFO` 修复、SDK 诊断、GNU 重试、`package-check -Archive` |
| stdlib | 依赖图 + `-Check` 门禁、`line_at`/`line_count`、`code_point`、oracle 审计 |

## 7. 仍未做的

按优先级：

| 任务 | 层 | 当前上限 |
|---|---|---|
| **T117b**（算术链 `+ - * / %`） | codegen | **700 项崩溃**，已记录未修 |
| **T117c**（`evalExpr`） | interp | 1000 通过 / 2000 崩溃，单独任务 |
| T107（`to_string_code_point`） | frontend | 待做；stdlib 已撤回依赖（二分查找不需要它） |
| T4c / T108 / T116 / T114 | frontend | 待做 |
| T95 首片（3 函数 / 36 行 / 358 调用） | runtime | 前提已解除，可开工 |
| T96 / T97（slab、收集器） | runtime | 需 T104 位运算 |
| **T104 / T105**（位运算 / 全局变量） | frontend | **未开始，收集器的硬前提** |

## 8. 一个我必须写下来的观察

**这一轮修好的每一个缺陷，都是团队在执行任务时撞到的，不是评审出来的。**

- T115（十六进制）：frontend 写 UTF-8 编码器时撞到
- T116（`f().field`）：stdlib 写 `line_at` 测试时撞到
- T117（栈溢出）：stdlib 测 677 区间表的编译上限时撞到
- T113（`vec_pop(getv())`）：runtime 被我要求补测嵌套时撞到
- T103（vec 实参检查）：runtime 移除错误理由后暴露

**评审抓到的是设计问题（T88 的 `miko_ptr` 冲突、T107 的假前提）；撞到的是实现问题。**

两个都需要，但这一轮的比例说明：**让团队去用他们做的东西，比让他们去论证它更有产出。**
