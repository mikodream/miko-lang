# self 后端已知问题

**这是给使用者和新人的记录。** 代码注释写给改代码的人，这份写给别人。

三条，都是**已知、有记录、暂不修**的。每条写明为什么不修，因为"已知但没说不修"等于"忘了"。

---

## 1. `vec<vec<T>>` 的诊断文本里有多余空格

**现象**：诊断里显示 `vec<vec < i64 >>` —— 外层尖括号紧凑，内层带空格。

```
$ dist\miko.exe probe.miko out
error: vec<vec < i64 >> is not GC-safe in the self-hosted backend: ...
```

**原因**：tree 渲染器对内层类型加空格（`vec < i64 >`），对最外层不加。这是渲染器的既有行为，
不是 vec 解析引入的。

**为什么不修**：**它不影响任何判断。** `tc_vec_elem_type` 用配平尖括号的方式解析，
两种拼法都得到同一个元素类型（`out/tp0/vec_elem_parse_test.miko` 里
`vec < string >` 与 `vec<string>` 都断言过）。要修它得改 tree 渲染，
而渲染影响**所有类型**的诊断文本，那是单独一轮的 blast radius。

**会给使用者造成什么困扰**：可能以为类型名里真的有空格。

---

## 2. 缺 `miko.toolchain` 时走回退路径，而回退路径的行为看起来像编译器的错

**这是本文最重要的一条**，因为它在同一轮里咬了两次，两次都被误判成别的东西。

`miko --compile` 找链接脚本的顺序是 `miko.toolchain` → `dist/miko.toolchain` →
`build/miko.toolchain`。**三个都没有时它走回退路径：直接 spawn clang。** 回退路径与
`miko-link.bat` 的行为不同，而命令看起来一模一样。

### 实例一：看起来像「编译器拒绝裸 `return;`」

在任何缺 `miko.toolchain` 的目录里单文件编译 `compiler/main_ll.miko`：

```
error: 'return' with a value in a function that returns nothing
 --> compiler/main_ll.miko:1317:9
```

**看起来像自举失败了。** 实际是回退链接路径的行为——同样的命令在有一个 `miko.toolchain`
的地方，`--self` 成功产出 4.5 MB IR。

> 这一条把我引到了错误的方向：我据此写了一个「`return;` 被误判」的修复，
> 而那个修复**独立地是真的**（tree 把裸 `return;` 表示成空 payload 的 `Expr`，
> 见下面的附录）——**两个问题叠在一起，先用错的理由解释了正确的现象。**

### 实例二：看起来像「缺 `m.lib`」

手工或回退路径链接时：

```
lld-link: error: could not open 'm.lib': no such file or directory
```

**原因**：两条链接路径的参数不同，而且是有意的：

| 脚本 | 平台 | 是否带 `-lm` |
|---|---|---|
| `dist/miko-link.bat` | Windows | **不带** |
| `dist/miko-link.sh` | POSIX | 带 |

回退路径带 `-lm`，Windows 上 clang 把它转给 `lld-link`，而 Windows 没有 `m.lib`。

### 检查方法

在你编译的那个目录里：

```
dir miko.toolchain
dir dist\miko.toolchain
```

**两个都没有，你就在回退路径上**，接着看到的任何诊断都要先怀疑它。

> **规律**：缺 toolchain 会伪装成很多别的问题，因为回退路径失败在最不可疑的地方。
> 看到「编译器好像拒绝了合法代码」或「链接器找不到系统库」，先查这个。

---

## 3. `tc_declared_type` 对数组返回元素类型，对 vec 返回整体

**这是一条已知的契约矛盾。**

`tc_declared_type` 的契约是「回答声明的是什么类型」：

- `vec < string >` → `vec < string >`（整体）
- `[ i32 ; 2 ]` → **`i32`（元素）** ← **违反上面的契约**

**为什么保留**：数组与元素在这个检查器里**在 vec 存在之前就被混在一起**了，
多处调用点依赖「`[ i32 ; 2 ]` 回答 `i32`」。改它是单独一件事，blast radius 不同。

**为什么 vec 不能照做**：`vec<i64>` 与 `i64` 是**真正不同的类型**。把它们混为一谈
曾产生四处看起来像「类型不匹配」的错误（声明检查、`locals`、`cur_ret`、`codegen_ll`），
详见 `compiler/main_ll.miko` 里 `tc_declared_type` 的注释。

**给改代码的人的指引**：要元素类型请用 `tc_array_elem_type` / `tc_vec_elem_type`，
不要指望 `tc_declared_type` 回答它（数组除外，那是历史）。

---

## 附：一条不在这里、但同类的判断错误

**`imp_starts(child, "Expr ")` 为真，不代表这个节点有值。**

tree 把裸 `return;` 表示成一个**标记后为空**的 `Expr` 子节点：

```
[dbg] Return at i=24 indent=4 j=38 childIndent=6 child=[Expr ] cur_ret=[void]
```

所以基于前缀的判断必须再看 `tc_payload(child)` 是否为空。这个错误曾让**每个**裸
`return;` 都被拒绝（`collections.miko:168` 就是第一例）。

**这一条影响所有基于缩进 tree 的检查**，不只 `return`。`check_static_rules`、
`check_const_assignments` 之类都可能犯同一个错。

（修复在 `compiler/main_ll.miko` 的 Return 分支，注释里写了完整推理。）
