# T89 方案 —— self 后端的 `vec<T>` codegen（P0-STD-003，C 档 → A 档）

**状态：方案，零实现代码。`compiler/`、`runtime/`、`src/` 未改动。**
**基线**：worktree `miko-team-runtime`，HEAD `b44a34e387ac`，`dist/miko.exe` = `miko 0.5.1 (miko-implemented, LLVM IR backend)`。
**读数**：本轮实测。探针在 `out/t89/`（git-ignored）。

---

## 0. 摘要，以及三处必须由 Lead 先裁的事

**做 A 档，不做 B 档。** A 档 = 无托管指针元素（`i64`/`i32`/`f64`/`bool`/`char`/`enum`/无指针 struct）。
B 档 = `vec<string>`。本轮只做 A。理由不是"先做简单的"，而是 **A 才能让 B 的判据有意义**：A 落地后
`miko_vec_new` / `miko_vec_reserve` 这一对调用路径被证明可用，B 只是换一个 header 分配函数加注册
`miko_gc_scan_vec`；反过来先做 B，一旦 T84 复现，红的是 GC 还是 vec codegen 无法分开（纪律 68）。

**但本方案有一个硬前提不在我的写作用域内，请 Lead 先裁**（§2）。如果这条不裁，T89 的 codegen 写完了
self 仍然拒绝每一个 `vec`，只是拒绝得更有道理 —— 那不是交付。

三处需要 Lead 拍板：

| # | 事项 | 我的建议 | 为什么必须你裁 |
|---|---|---|---|
| **D1** | `compiler/main_ll.miko` 的 vec 拒绝闸门要按档放行 | **允许**（这是 T89 的定义性改动） | 该文件不在 runtime 写作用域。见 §2 |
| **D2** | `miko_vec_reserve` 是否新增 `miko_vec_header_bytes()` | **新增**，一函数 | 在 `runtime/`（我的域内），但会动 `miko_runtime.h` 的公开面，且 T46 有先例 |
| **D3** | `len(v)` 是否本轮一并接通 | **接通**，`vec_len` 不是语言 API | `stdlib` 用的是 `len()`；不接通则 `collections.miko` 仍编不过 |

**另一个必须现在说的事实（§7）**：`vec` codegen **不会**增加 T93 的 DWARF 计数，而 `--self` 的
4.6 MB IR 上那 12 条 warning 的实际成因，与 brief 里写的机制**不是同一个**。这不是顺带的观察，
它直接决定 T93 该怎么修。

---

## 1. 档位边界，写成可执行的判据

### 1.1 三档的定义（沿用 `P0_STD_003_SELF_VEC_PLAN.md` §1.1，不改）

| 档 | 元素 | 需要什么 |
|---|---|---|
| **A** | 无托管指针：`i64` `i32` `f64` `bool` `char` `enum` 无指针 struct | 只要 buffer，不要 scan callback |
| **B** | `string` | buffer + 通用 `miko_gc_scan_vec` + collector 分配的 header |
| **C** | 含指针 struct / 嵌套 `vec` | 每种类型一个 scan callback |

### 1.2 本轮实现 A 档。接受的元素类型，逐条列，不留隐含

`fn vec_elem_tier(elem: string, structs: string): i64` —— 返回 `1`=A，`2`=B，`3`=C。

```
A 档（本轮生成代码）：
  i64  i32  f64  bool  char
  enum 名（rewrite_enum_types 已把它们改写成 i64，见 §5.4 —— 这一条本身就是 A 档，不是新档）
  无指针 struct（tc_type_holds_pointer == false）
  [T; N]，其中 T 是 A 档          ← 见 §1.4，这一项我建议本轮不接受

B 档（本轮明确拒绝，诊断保持现状原文）：
  string
C 档（本轮明确拒绝，诊断保持现状原文）：
  含指针 struct、vec<...>、泛型未实例化
```

**A 档元素的实际宽度，实测（cpp 后端 IR，`out/t89/el_*.ll`、`out/t89/x_*.ll`）：**

| 元素 | `cap.bytes` 步长 | GEP 的元素类型 |
|---|---|---|
| `i64` | `mul i64 %n, 8` | `i64` |
| `i32` | `mul i64 %n, 4` | `i32` |
| `f64` | `mul i64 %n, 8` | `double` |
| `bool` | `mul i64 %n, 1` | `i1` |
| `char` | `mul i64 %n, 4` | `i32` |
| `enum` | `mul i64 %n, 4` | `i32`（**cpp**）|

**枚举这一行是跨后端不一致，且是本轮会踩到的**（§5.4）。

### 1.3 边界必须被强制，不是被描述

**要求**：`vec_elem_tier` 是**唯一**的档位判定点。三个拒绝点（Let 声明、返回类型、codegen backstop）
都调它，不各自判断。`tc_vec_refusal` 已经这么做了 —— 本轮不改它的**文本**，只改**谁被拒**：

```miko
// main_ll.miko，两处调用点（:3002 返回类型、:3084 Let 声明）
// 现在：tier A/B 一律拒绝（"a gap rather than a boundary"）
// 本轮：tier 1 (A) 放行；tier 2/3 保持拒绝，文本一字不改
let tier = tc_vec_tier(vec_elem, structs);
if tier > 1 {
    return at_node(tc_vec_refusal(vec_elem, structs), tree, i);
}
```

**为什么"放行 A"不是放宽边界**：`tc_vec_refusal` 的现有文本自己写了这件事 ——
tier A/B 是 `a gap rather than a boundary`（缺口），tier C 是 `is not GC-safe`（边界）。
本方案把缺口里的一档补上，边界一个字都不动。**这是对既有分类的执行，不是重新分类。**

**为什么 B 档必须继续拒**：B 需要一个 collector 分配的 header。而 `docs/GC_VISIBILITY_CONTRACT.md`
§1.2 明确记录：**header 只在寄存器里、或只在收集器不扫的内存里时，会被回收**。B 档把 header 放进
collector，就把它放进了 T84 的射程。A 档用 malloc header **根本不在射程内**（§3）。这个顺序不是
工作量排序，是**风险排序**。

### 1.4 `vec<[T; N]>`：我建议本轮不接受，理由是一条实测

`vec<[i64; 2]>` 在 self 上现在报的是 A 档缺口（`out/t89/m_arr.miko` 实测），在 cpp 上**报的是另一个错**：

```
cpp: error: cannot convert '[i32; 2]' to '[i64; 2]' in native codegen
```

**同一个程序，self 说"这是缺口"，cpp 说"我编不出来"。** 若本方案把 `vec<[T; N]>` 算进 A 档，
就会在 self 上生成一个**cpp 从未成功生成过**的形状，而判据要求"三引擎一致"时没有参照物。

**所以：`[T; N]` 元素本轮判 tier 3（拒绝），诊断沿用 tier C 原文，并在注释里写明这是本轮的
自限，不是语言边界。** 这一条是可逆的：`ir_type_for` 已经能正确算 `array_ir_type`，元素 stride
也能算；等 cpp 那条 `cannot convert` 修好之后单独开一档。

### 1.5 本轮不接受的形态，附诊断

| 形态 | 诊断（原文不改） | 依据 |
|---|---|---|
| `vec<string>` | `vec<string> is not available in the self-hosted backend yet: this element type is one that can be supported, and the code generation is what is missing (P0-STD-003, a gap rather than a boundary)` | B 档，本轮不做 |
| `vec<Q{name:string}>` | `vec<Q> is not GC-safe in the self-hosted backend: ...` | C 档 |
| `vec<vec<i64>>` | `vec<vec < i64 >> is not GC-safe ...` | C 档（多余空格是已知问题 1，不修） |
| `vec<[i64; 2]>` | tier C 原文，**新增** | §1.4 |
| `vec<f32>` | `vec<f32> is not available ... a gap ...` | **保留 gap 措辞但继续拒**，见 §1.6 |
| 泛型 `vec<T>` 未实例化 | 现状 | 无法在泛型体里决定 |

### 1.6 `f32`：一个今天就已经不一致的格子，本轮不碰

实测（`out/t89/m_f32.miko` 走 self 得到 gap 文本）：

```
interp : REJECT  (T86 方案 §0.1 已记录：f32 三引擎三种态度)
self   : vec<f32> is not available ... a gap rather than a boundary
cpp    : ?（未测到 vec<f32>，但 is_float_ty 只认 f64）
```

`tc_is_primitive` 认 `f32`，`ir_type_for` 把它映射成 `float`，但 `is_float_ty`（`:2133`）只认 `f64`。
**把 `f32` 算进 A 档，会把 T86b 的缺陷（`is_float_ty` 不认 f32）从标量搬进 vec。** 本轮明确排除，
并把上面这句写进代码注释 —— 这是 T86 方案留下的教训：**兜底/白名单的缺口必须枚举，不能靠撞。**

---

## 2. 硬前提：拒绝闸门不在我的写作用域内 —— **请先裁 D1**

**这是本方案最重要的一条，因为它决定 T89 是否可交付。**

`vec<T>` 的拒绝发生在 `compiler/main_ll.miko`，三处（实测 `Select-String` 全量）：

| 行 | 位置 | 触发形态 | 实测 |
|---|---|---|---|
| `:3002` | `Function` 的 `ReturnType` | `fn f(): vec<i64>` | `error: vec<i64> is not available ...` |
| `:3084` | `Let` 的声明类型 | `let v: vec<i64> = vec_new();` | 同上 |
| `:482` | `codegen_ll.ir_type_for` backstop | 参数声明 `fn first(v: vec<i64>)`、struct 字段 `vals: vec<i64>` | `codegen_ll: 'vec < i64 >' is a vec ...` |

**我复现了第三条，它是一条独立通路**（`out/t89/ref_param2.miko`、`ref_field.miko`）：

```miko
fn first(v: vec<i64>): i64 { return v[0]; }   // 没有任何 vec_new
```
```
codegen_ll: 'vec < i64 >' is a vec, which the self-hosted backend does not support yet
```

**⇒ 只改 `codegen_ll.miko`（我的域）不会让任何一个 vec 程序编过。** `ir_type_for` 在 `:469-484`
无条件 `exit(1)`，而它的调用者 `collect_funcs` / `struct_type_decls` / `ir_type_for_table` 遍布全后端。
即使我把 `ir_type_for` 改成认识 `vec<T>`，`main_ll.miko:3002`/`:3084` 仍在更早的 pass
（`check_static_rules` 在 `:4161`，`generate_ir` 在 `:4197`）拒绝。

**所以 T89 必须包含 `compiler/main_ll.miko` 的改动。** 那条改动本身很小（把两处 `if elem != ""`
换成 `if tier > 1`），但它落在 frontend 团队的写作用域里。

**请 Lead 裁**：
- **(a) 授权 runtime 改 `compiler/main_ll.miko` 那两处**（推荐）—— T89 自足，一次评审；
- **(b) frontend 团队按本方案 §1.3 的规格先改那两处**，runtime 再做 codegen —— 两个任务，两次验收；
- **(c) 本轮只交 codegen，闸门不动** —— 我不建议：那会产出**无法被任何程序执行到**的代码，
  判据只能靠 IR 文本断言，不能靠运行。**T86 的教训正是"能编"与"编对"要分开验，而这里连"能编"都做不到。**

如果裁 (b) 或 (c)，本方案 §6 的判据要重写为"IR-only"，且**必须**在文档里写明 self 仍拒绝所有 vec。

---

## 3. IR 形状（全文），已用 clang 验证

### 3.1 先说一条：**手写草案第一版是错的**

我按 cpp 的 phi 形态写第一版 IR，`clang -c` 直接拒绝：

```
error: invalid LLVM IR input: Instruction does not dominate all uses!
  %dat2 = load ptr, ptr %datp2, align 8
  store ptr %dat2, ptr %dp, align 8
```

**原因**：`%dat2` 定义在 `push.grow` 块里，被用在 `push.app`（从 `push.have` 也能到达）。
cpp 用 `phi` 解决；self 后端**没有 phi 支持**（`dwarf_takes_dbg` 的注释提到 phi，但 emit 侧没有）。
修法是把选择结果落到一个 **alloca**，再从 alloca 读 —— 这正是 `parse_and`/`parse_or`（`:3384-3399`）
已经在用的手法，**不引入新机制**。

**这一条进 §9 的"我不会做什么"**：不引入 phi。

### 3.2 全文（`out/t89/tierA.ll`，`clang -c -O0` exit 0）

```llvm
%miko.vec_header = type { i64, i64, ptr }

declare i64 @miko_vec_header_bytes()
declare ptr @miko_vec_new(i64)
declare ptr @miko_vec_reserve(ptr, i64, i64)
declare void @miko_runtime_fail(ptr, ptr, ptr)
declare void @miko_print_i64(i64)

@.bo   = private unnamed_addr constant [24 x i8] c"vec index out of bounds\00"
@.grow = private unnamed_addr constant [19 x i8] c"failed to grow vec\00"
@.pop  = private unnamed_addr constant [23 x i8] c"vec_pop from empty vec\00"

define i32 @main() {
entry:
  %v  = alloca ptr
  %dp = alloca ptr
  ; ---------- construction:  let v: vec<i64> = vec_new();
  %hb = call i64 @miko_vec_header_bytes()
  %h0 = call ptr @miko_vec_new(i64 %hb)
  store ptr %h0, ptr %v

  ; ---------- push(v, 7)
  %h1    = load ptr, ptr %v
  %lenp  = getelementptr %miko.vec_header, ptr %h1, i32 0, i32 0
  %capp  = getelementptr %miko.vec_header, ptr %h1, i32 0, i32 1
  %datp  = getelementptr %miko.vec_header, ptr %h1, i32 0, i32 2
  %len1  = load i64, ptr %lenp
  %cap1  = load i64, ptr %capp
  %dat1  = load ptr, ptr %datp
  %has   = icmp slt i64 %len1, %cap1
  br i1 %has, label %push.have, label %push.grow
push.grow:
  %x2    = mul i64 %cap1, 2
  %z     = icmp eq i64 %cap1, 0
  %next  = select i1 %z, i64 4, i64 %x2
  %h2    = call ptr @miko_vec_reserve(ptr %h1, i64 %next, i64 8)
  %capp2 = getelementptr %miko.vec_header, ptr %h2, i32 0, i32 1
  %datp2 = getelementptr %miko.vec_header, ptr %h2, i32 0, i32 2
  %cap2  = load i64, ptr %capp2
  %dat2  = load ptr, ptr %datp2
  %grew  = icmp sge i64 %cap2, %next
  br i1 %grew, label %push.grew, label %push.fail
push.grew:
  store ptr %dat2, ptr %dp
  br label %push.slot
push.have:
  store ptr %dat1, ptr %dp
  br label %push.slot
push.fail:
  call void @miko_runtime_fail(ptr null, ptr @.grow, ptr null)
  unreachable
push.slot:
  %d      = load ptr, ptr %dp
  %slot   = getelementptr i64, ptr %d, i64 %len1
  store i64 7, ptr %slot
  %lenn   = add i64 %len1, 1
  store i64 %lenn, ptr %lenp

  ; ---------- len(v)
  %h3   = load ptr, ptr %v
  %lp3  = getelementptr %miko.vec_header, ptr %h3, i32 0, i32 0
  %dp3  = getelementptr %miko.vec_header, ptr %h3, i32 0, i32 2
  %len3 = load i64, ptr %lp3
  %dat3 = load ptr, ptr %dp3
  call void @miko_print_i64(i64 %len3)

  ; ---------- get v[0]
  %lo = icmp sge i64 0, 0
  %hi = icmp slt i64 0, %len3
  %ok = and i1 %lo, %hi
  br i1 %ok, label %get.ok, label %get.fail
get.fail:
  call void @miko_runtime_fail(ptr null, ptr @.bo, ptr null)
  unreachable
get.ok:
  %gs  = getelementptr i64, ptr %dat3, i64 0
  %gv  = load i64, ptr %gs
  call void @miko_print_i64(i64 %gv)

  ; ---------- pop(v)
  %ne = icmp sgt i64 %len3, 0
  br i1 %ne, label %pop.ok, label %pop.fail
pop.fail:
  call void @miko_runtime_fail(ptr null, ptr @.pop, ptr null)
  unreachable
pop.ok:
  %last = sub i64 %len3, 1
  store i64 %last, ptr %lp3
  %ps   = getelementptr i64, ptr %dat3, i64 %last
  %pv   = load i64, ptr %ps
  call void @miko_print_i64(i64 %pv)

  ; ---------- set v[0] = 42, then clear
  %lo6 = icmp sge i64 0, 0
  %hi6 = icmp slt i64 0, %last
  %ok6 = and i1 %lo6, %hi6
  br i1 %ok6, label %set.ok, label %set.fail
set.fail:
  call void @miko_runtime_fail(ptr null, ptr @.bo, ptr null)
  unreachable
set.ok:
  %ss = getelementptr i64, ptr %dat3, i64 0
  store i64 42, ptr %ss
  store i64 0, ptr %lp3
  ret i32 0
}
```

**`clang -c -O0` 实测：exit 0**（唯一 warning 是三方覆盖，与本形状无关）。这条 IR 就是判据的基准文本。

### 3.3 每个操作对应上面哪一段

| 操作 | 段 | 关键指令 |
|---|---|---|
| 构造 `vec_new()` | construction | `call @miko_vec_header_bytes` + `call @miko_vec_new` |
| push（含增长） | push | `icmp slt` / `mul 2` / `select 4` / `call @miko_vec_reserve` / `alloca` 选择 / `add len,1` |
| pop | pop | `icmp sgt len,0` / `sub len,1` / `store` 回 len |
| `len(v)` | len | 一次 `load i64` 从 field 0 |
| get `v[i]` | get | 两次 `icmp` + `and` + `miko_runtime_fail` + `getelementptr` + `load` |
| set `v[i]=x` | set | 同 get 的检查，然后 `store` |
| clear | set 末行 | `store i64 0` 到 field 0（**不释放 buffer**，与 cpp 一致） |
| reserve | push 的 grow 段 | `call @miko_vec_reserve`（策略在 codegen，机制在 runtime） |
| 析构 | **不生成** | 见 §4 |

### 3.4 runtime 的两个函数：用，但需要一个新符号（D2）

**`miko_vec_new(header_bytes)` 的 `header_bytes` 是该函数唯一没有的输入。** 现有 IR 无法知道
`sizeof(void*)`：self 后端不产生 triple 也不产生 datalayout（**T43 仍未做**，`docs/GLOBAL_QUEUE.md`
§四），所以 IR 里没有 `ptrtoint` 可折叠的常数。

**两条路，我选了第二条：**

| 方案 | 做法 | 问题 |
|---|---|---|
| 硬写 24 | `call @miko_vec_new(i64 24)` | **T46 的同一个错误**：`MIKO_HEADER_SIZE` 已被抄成 2294 份字面量 16，而这是"32 位上是活缺陷"。头注释明确写了 `header_bytes` 是参数**就是为了避免这个** |
| **新符号** | `declare i64 @miko_vec_header_bytes()`，runtime 返回 `16 + sizeof(void*)` | 一次调用，正确，且与 `miko_vec_len_off` 之类将来可扩展 |

**我验证过第三条路不可行**（这是本轮的一个负面结果，值得记）：
`ptrtoint ptr getelementptr (ptr, ptr null, i32 1) to i64` 是 IR 层可移植的 `sizeof(ptr)`，
我在 `x86_64` 与 `i686` 两个 target 上编译并读汇编验证过（`out/t89/sizeofp.ll`）：

```
x86_64-pc-windows-msvc :  addq $8, %rax  ; addq $16, %rax      → 24
i686-pc-windows-msvc   :  movl $20, _hb                        → 20  (16 + 4)
```

**它能工作。但它依赖"常数被后端折叠"**，而 `-O0` 下 clang 不折叠成单个立即数（上面 64 位那两行
是两条 `addq`）。这不算错，但它是"把一次计算塞进每个 vec 构造点"，而不是"问 runtime 一次"。
**更重要的是：它把 `sizeof(ptr)` 这个目标属性搬进了 codegen，而 T46 的教训正是目标属性该由 runtime 拥有。**
所以建议 D2 = 新增 `miko_vec_header_bytes()`，五处调用统一。

**这两个函数是否足够？** §3.2 的 IR 只调 `miko_vec_new`、`miko_vec_reserve`、`miko_runtime_fail`，
**没有 `malloc`/`realloc`/`free`/`memcpy`/`phi`**。`miko_vec_reserve` 内部做 `realloc` 并把新
cap/data 写回 header（实测 `runtime/miko_runtime.c:1908-1925`），返回 header —— 所以 **codegen
不需要自己 store 回 data**，这正是它比 cpp 的直调 `realloc` 干净的地方。

**一个必须写下的不对称**：`miko_vec_reserve` 返回 header，但 header 地址**永不改变**
（它只重新赋值 field 1/2，`memcpy` 到 `header+16`）。所以 `%h2` 恒等于 `%h1`；我仍然从返回值
取，因为依赖"它不会变"是一条未写下的契约。

**OOM 的判定**：`miko_vec_reserve` 失败时**返回原 header、不动 cap**（`:1915-1919` 明确写了）。
所以 `icmp sge %cap2, %next` 是一个**成立即成功、失败即 OOM** 的判定 —— 这是 §3.2 里
`push.fail` 的依据，而不是 cpp 的 `icmp ne grown, null`。**两者判的不是同一件事**：cpp 判 realloc
返回值，self 判 runtime 写回的结果。我选后者，因为 `miko_vec_reserve` 的契约是"返回 header"，
不是"返回 data"。

---

## 4. 谁分配、谁拥有 header

| 档 | header 来源 | 谁能看见它 | 读者怎么从 IR 分辨 |
|---|---|---|---|
| **A（本轮）** | `miko_vec_new` → **malloc**，不入 collector | 只有栈/寄存器里的那一个 `ptr` | IR 里有 `call @miko_vec_new`，**没有** `@miko_gc_alloc_object` 和 `@miko_gc_scan_vec` |
| **B（下一轮）** | `miko_gc_alloc_object(header_bytes, @miko_gc_scan_vec)` | collector（有 scan 回调） | 同位置换成那两个 call |
| **C（不做）** | 同上 + per-type callback | 同上 | 每个元素类型一个 callback 符号 |

**为什么 A 档必须用 malloc，不是 collector —— 这不是风格，是有读数的**：
`runtime/miko_runtime.c:1870-1872` 记着实测：

> a header allocated through `miko_gc_alloc_object(bytes, NULL)` and held only by a local is
> collected on every run of a 400000-allocation churn

**⇒ 把 A 档 header 放进 collector，等于给一个今天没有 use-after-free 的档引入一个。**
所以 A 档的 header 是 malloc 的、**永不释放**，代价是 F5（`docs/PERF_FINDINGS.md`），
与 cpp 的 `NativeCompiler.cpp:1455` 完全一致。

**buffer 归属**：始终 malloc/realloc，**两档都一样**。grow 时旧 buffer 被 `realloc` 释放
（cpp 也是），`vec_clear` **不释放 buffer**（只把 length 置 0）。所以不存在"析构"这个操作 ——
**本轮不生成任何释放代码**，IR 里没有 `free`。这是**已知泄漏（F5 / T16b）**，不是疏漏。

---

## 5. GC 正确性：具体在防哪个失败

### 5.1 本轮唯一能触发回收的调用点：**零个**

A 档元素的缓存在 malloc 上，header 也在 malloc 上，**collector 完全不看这两块内存**。
`miko_vec_new` 与 `miko_vec_reserve` 都**不调 `miko_gc_step()`**（实测：`miko_vec_new` 是
`malloc`+`memset`，`miko_vec_reserve` 是 `realloc`+两次 `memcpy`，全函数无 gc 调用）。

**⇒ A 档 vec 的所有操作都不在 safepoint 上。** 这是 A 档与 B 档的**本质区别**，也是为什么
先做 A：**A 档在构造上不可能引入 T84 的新实例。**

### 5.2 但这不等于"没有跨 safepoint 的临时量" —— 有三个，必须逐个说

即使用户代码里 `vec_push` 与一次 `collect` 相邻，穿过 safepoint 的临时量是：

| 临时量 | 是否跨 `miko_vec_push` | 只在寄存器？ | 为什么安全 |
|---|---|---|---|
| **`%v`（vec 头指针所在的 alloca）** | 是（整个函数生命周期） | **否**，它是 `alloca` | malloc 地址不进 collector，扫描看不见也不会回收它 |
| **`%d` / `%dat*`（元素 buffer 指针）** | 是 | **是**（`%d` 是 `load` 结果） | 同上：buffer 是 malloc 的，collector 不拥有它 |
| **`%len1` / `%cap1`（i64）** | 是 | 是 | 不是指针 |

**关键的一句**：**这三个都不是"托管指针"**。`docs/GC_VISIBILITY_CONTRACT.md` §2 的规则管的是
"跨 safepoint 的**引用**"，指的是 collector 分配的对象的引用。A 档 vec 的头和 buffer 都不是
collector 分配的，**因此不在那条义务的射程内**。

**B 档就不是这样了**：B 档 header 是 collector 对象，`%v` 里那个指针**必须**在 safepoint 时
落在扫描看得见的地方，而 §1.2 说寄存器里的看不见。**这是 B 档必须单独验的原因，也是我建议
T89 只做 A 的第二个理由。**

### 5.3 我的测试如何抓它（如果它真的发生）

A 档的正确断言是"**没有** GC 交互"，所以测试要证明的是**否定命题**，而否定命题不能靠"跑通了"
证明。三条，都是结构断言：

1. **IR 断言**：A 档 vec 程序的 IR 里 `@miko_gc_alloc_object`、`@miko_gc_scan_vec` 出现 **0 次**。
   负对照：把同一程序的元素类型换成 `string`，该字段必须**出现**（B 档）—— 这条对照能红。
2. **行为断言**：A 档 vec 在 40 万次分配churn 之后读回元素值不变。
   负对照：**这是负对照最弱的一条**，因为 A 档不 churn 也对。所以加下面第三条。
3. **注入断言**：用 `MIKO_GC_NO_FREE=0`（默认）+ 一段显式把 live set 打满的 churn，断言
   `gc_stat("collections") > 0` **且** vec 内容不变。**这证明"确实回收过"，而不是"没回收所以没事"。**

**第 3 条是本方案的纪律底线**：`docs/T84_VEC_GC_USE_AFTER_FREE.md` §5.2 明确记着
"不许用 `MIKO_GC_NO_FREE` 让它通过 —— 不回收就没有 use-after-free，那是绕过不是修复"。
所以 A 档的 GC 用例**必须断言回收真的发生了**。

### 5.4 一处必须现在登记的跨后端不一致：**枚举宽度**

实测（`out/t89/enum_w.miko`）：

```
self : define i64 @program__f(i64 %c)     %c.a = alloca i64     store i64 %c
cpp  : define i64 @f(i32 %c)              %c1 = alloca i32       store i32 %c
```

**同一个枚举参数，self 是 i64，cpp 是 i32。** 这意味着 `vec<Color>` 的 stride 在两个后端是 8 vs 4。
本轮若把枚举算进 A 档，**必须选一个宽度并写成判据**。我建议：**沿用 self 现状（i64）**，因为
`rewrite_enum_types`（`:1630`）已经把枚举在 tree 层改写成 `Type i64` —— 改宽度是另一个任务，
而且它会动所有枚举的 ABI。

**这一条是 T86b 的同类：不是"vec 的缺陷"，是 vec 把一个既有的宽度不一致照出来了。** 我把它
列进 §6 的"能红的判据"里，**不列进本轮的修复范围**。

### 5.5 一个我不确定、需要 Lead 知道的风险

`%d`（buffer 指针）只在寄存器里，而 `miko_vec_reserve` **可能**触发 `realloc` 移动 buffer。
`realloc` 是 libc，不是 collector，**不调 safepoint**，所以 §5.1 成立。但**如果将来**
`miko_vec_reserve` 加上"分配前先 `miko_gc_step()`"（为 T12A 的吞吐做的常见改法），
`%d` 与 `%v` 就会跨 safepoint，而 `%d` 在寄存器里。

**⇒ 本轮要在 `miko_vec_reserve` 的注释里写一句**：*"this function must not call any GC safepoint;
a vec header in A tier is malloc'd and held only in a register, so collecting here can neither see
it nor needs to — adding a safepoint would silently change that."*
这是**给未来的自己写的护栏**，与 T84 契约同一性质。

---

## 6. 判据，每条配负对照

### 6.1 主判据：A 档 vec 在三引擎上输出一致

**正向（必须过）**：`tests/diff/250_vec_i64_basic.miko`

```miko
fn main() {
    let v: vec<i64> = vec_new();
    vec_push(v, 10);
    vec_push(v, 20);
    print(len(v));      // 2
    print(v[1]);        // 20
    v[0] = 30;
    print(v[0]);        // 30
    print(vec_pop(v));  // 20
    print(len(v));      // 1
    vec_clear(v);
    print(len(v));      // 0
}
```
`.expected` = interp 实测输出（`out/t89/probe_api.miko` 已验证形状）。

**负对照（必须红）**：把 `vec_push(v, 20)` 注释掉，则 `v[1]` 越界 → 该程序必须以
`vec index out of bounds` 失败。**这条证明索引检查真的在跑，而不是恰好读到**。

**结构断言（IR，不只 stdout）**：
```
must match    : call ptr @miko_vec_new
must match    : call ptr @miko_vec_reserve
must match    : getelementptr i64, ptr
must match    : call void @miko_runtime_fail
must NOT match: @miko_gc_alloc_object
must NOT match: @miko_gc_scan_vec
must NOT match: @malloc  /  @realloc          ← self 的 IR 不许出现 libc
```
**最后一条是"self 后端不依赖 C"这个性质的守门人**（`runtime/miko_runtime.c:1848-1850` 明确把它
写成值得保留的性质）。负对照：把这条断言的期望改成 `must match: @malloc`，它在 cpp 上**必须命中**
（cpp 的 IR 实测有 `%vec.new.header = call ptr @malloc(i64 24)`），在 self 上**必须不命中**。
**这一对是"断言确实在测东西"的证明。**

### 6.2 缺 `len()` 会让主判据失效（D3）

**实测（`out/t89/probe_bare_len.miko`）**：`len(v)` 在 self 上现在是这样失败的：

```
codegen_ll: `len` applied to a value of type 'i64', which this backend cannot lower
codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)
```

**注意 `type 'i64'`**：无注解的 `let v = vec_new()` 让 `vec_new()` 落到
`rand_i64` 那条 i64 兜底（`parse_named_call` 的 `ret_ty = "i64"` 默认值），**元素类型从这一刻起就丢了**。
所以 `len(v)` 支持必须包含两半：
- `lower_builtin_call` 的 `len` 分支要认 vec（现在是 `first.ty != "ptr"` 就 `exit(1)`）；
- `parse_primary` 的标识符分支要把 vec 的类型标签带出来（现在 `st_find_sym` 里存的就是 `vec`，
  `ir_type_for` 会炸）。

**D3 = 接通 `len(v)`。** 如果 D3 不做，主判据只能用 `v[0]` 之类，**测不到长度**，而 `collections.miko`
的 18 个函数全部依赖 `len`。

### 6.3 反向约束

| 约束 | 现状（本轮实测） | 本轮后必须 |
|---|---|---|
| `10_array_bounds` | pass（`.error` 用例） | **仍 pass**。我改 `emit_runtime_check` 的邻居代码，不许碰数组 GEP 路径 |
| `vec_index_error`（`examples/`） | pass（`.error`） | **仍 pass**。它用的正是 `vec<i32>` 越界 —— **T89 上线后它从"self 拒绝"变成"self 编过再运行时失败"，走的是另一条路，必须显式复验** |
| `t56_*` 11 条 | 全 pass | **仍 pass**。本轮不碰 `parse_unary`/`emit_binop`/`int_arith_32bit` |
| `difftest` 基线 | **129 pass / 2 known / 0 fail / 131** | **0 fail 不变**；新增 250–252 后是 **134 用例 / 132 pass / 2 known**，且 `44`/`45` 仍 reject |
| `self-stdlib-gate` | 4/4（io/math=environment，string/collections=tier-b-vec） | **4/4 不变** —— A 档不放行 `vec<string>`，这两个模块**必须**仍报 tier-b-vec |

**`self-stdlib-gate` 那条要特别说**：如果 T89 之后 `string`/`collections` 从 `tier-b-vec` 变成
`success` 或 `self-codegen`，**说明我误把 B 档放行了**，gate 会红 —— 这是一条**免费的反向判据**，
我应该主动使用它。

### 6.4 32 位宽度：IR 层断言（本节是 Lead 要求的那一条）

**要求**：vec 的**索引与长度**算术不许静默加宽到 i64 之后再回到 i32。

**先说清"应该是什么"**：`vec` 的 length/capacity 在 header 里**是 i64**（runtime 定的，`memcpy` 8 字节），
所以 `len` 返回 i64、`push` 的 `add i64 len, 1` 是**正确的 i64**，不是缺陷。**这一层必须 i64。**

**缺陷会出在索引上**：`v[i]` 其中 `i: i32`。cpp 实测（`out/t89/idx_i32.ll`）：

```
%0 = sext i32 %i36 to i64
%vec.index.lower = icmp sge i64 %0, 0
%vec.index.upper = icmp slt i64 %0, %vec.len
%vec.elem = getelementptr inbounds i64, ptr %vec.data, i64 %0
```

**cpp 做的是 `sext i32 → i64`，一次，显式，且有符号。** 这是对的。

**self 上必须复现同一形态，且判据是三条 IR 断言：**

```
A1  must match    : sext i32 %<idx> to i64      ← 有符号扩展，不是 zext
A2  must NOT match: zext i32 %<idx> to i64      ← 无符号扩展会把 -1 变成 4294967295
A3  must NOT match: trunc i64 .* to i32         ← 长度/索引不许被截回 32 位
```

**A2 是这一族的真正判据，不是 A1。** 理由：`zext` 与 `sext` 对非负索引给出**相同的 GEP**，
stdout 上一模一样；只有负索引才分得开。而负索引走 `icmp sge %i, 0` 那一支就失败了，
**所以连越界检查都会通过** —— 这正是"两种实现给同样输出"的形状（纪律 §4.9）。

**负对照（必须能红）**：写一个 `let i: i32 = 0 - 1; print(v[i]);`
- 正确实现（`sext`）：`icmp sge i64 -1, 0` = false → `runtime_fail("vec index out of bounds")`。
- 错误实现（`zext`）：`icmp sge i64 4294967295, 0` = **true**，然后 `icmp slt 4294967295, len` = false
  → 也失败。**两条都失败，A2 却分得开。** 所以 **A2 是唯一可信的判据**，stdout 不是。
- 更强的一条负对照：`i: i32 = 0 - 1` 且 `len(v)` 巨大到 `4294967295 < len` —— 造不出来。
  **所以 A2 必须留在 IR 层，且我把这条限制写在这里，而不是假装 stdout 能测。**

**这条宽度判据要用 `-O0` 取 IR**：`--opt` 默认 0（`docs/GLOBAL_QUEUE.md` §六），但 `miko-link.bat`
默认 `-O2`。**两种档位下 `sext` 都可能被折叠**（`%0` 是常数时），所以断言用的是
**"索引来自一个 i32 变量"** 的 fixture，不是常量索引 —— 常量索引在 §3.2 的 IR 里是
`getelementptr i64, ptr %dat, i64 0`，**没有 sext，也不该有**。两条 fixture 分开写。

### 6.5 `i32` 元素本身的宽度

`vec<i32>` 的 `cap.bytes` 必须是 `mul i64 %n, 4`（cpp 实测），`store i32`/`load i32`（实测）。
```
must match    : mul i64 %next, 4
must NOT match: mul i64 %next, 8        ← 若 i32 元素按 8 字节分配，就是 T55 的聚合形态重演
must match    : store i32
```
**负对照**：把 elem_size 故意写成 8，这条必须红，且 `250` 的 stdout **仍然通过**
（因为只 push 一两个元素时，stride 8 的 buffer 只是浪费，不报错）—— **这正是"stdout 通过但
实现错了"的现成例子，也是为什么这一条必须是结构断言。**

---

## 7. T93：我的 vec codegen 会不会增加 DWARF 计数

### 7.1 直接回答：**不会，零条。**

**机制**：T93 的 warning 只在被调用函数**在同一个模块里有定义**时出现（inlinable）。而 vec 的
每一个调用点都指向 `miko_*` —— 那些是 `declare`，**没有定义**。实测（`out/t89/93vec.ll`）：

```
shape A: 被调是 declare-only（@miko_vec_new）  → inlinable-warnings = 0
shape B: 被调在本模块有定义（@local_def）      → 这是控制组
```

我另外单独验证了三种组合（`out/t89/p_*.ll`，每种 `clang -c -O2 -g`）：

| 被调 | 被调有 !dbg | warning |
|---|---|---|
| declare-only | — | **0** |
| 本模块定义 | 无 | **0** |
| 本模块定义 | 有 | **1** |

**⇒ 触发条件是被调函数"可内联"（本模块有 body）且调用点缺 `!dbg`。**

**但这有个前提我必须说清**：`out/t89/p_C_def_dbg.ll` 单独跑是 0，而 `out/t89/t93/p3.ll`
（同样的形状，但 `main` 是第三个函数、前面还有一个 `define`）给出 1。**差别不在形状，在
`!DISubprogram` 的引用关系** —— 我不把这条机制写成定论，只写"vec 的调用点是 declare-only，
这一格我实测为 0，并且我的 codegen 不产生任何本模块定义的被调函数"。

### 7.2 我的 codegen 保持计数不增长的三条具体做法

1. **不生成辅助函数。** 所有 vec 逻辑内联在调用点（`emitVecNew`/`emitVecPush` 之类是**编译器里的
   miko 函数**，不是**生成的 IR 里的函数**）。**若我把 vec 逻辑做成 IR 里的 `@program__vec_push`
   辅助函数，每一个调用点都会变成"本模块定义的被调函数"，直接给 T93 加 N 条。** 这条写进 §9。
2. **每次 `call` 都走 `st_emit`**，它在函数体内，且 `dwarf_finish` 会给函数体内每条指令加 `!dbg`
   （`dwarf_takes_dbg` 对 `%t = call ...` 返回 true）。所以 vec 的调用点**拿得到 `!dbg`**。
3. **不新增 `declare` 之外的东西。** `miko_vec_header_bytes` 进 `ir_runtime_decls`，是 `declare`。

### 7.3 brief 里那条读数，我复现不到 14，而且成因与 brief 不同

**brief 说**：`--self` 的 4.6 MB IR 产生 **14** 条 `inlinable function call ...` 警告。

**我实测**（`out/t89/selfx/miko.ll`，4,618,035 字节，`dist/miko.exe --self` 148 秒）：

```
$ clang -c -O0 -g -o miko.o out/t89/selfx/miko.ll
   inlinable-call warnings: 12
   ignoring-invalid-debug-info: 1
   -O0/-O1/-O2/-O3 × 带-g/不带-g：全部 12
```

**是 12，不是 14。** 这个差异不重要（可能是不同的 clang 版本或不同的构建），**重要的是成因**：

**brief 归因于 `%t117 = call ptr @token__append_token(...)`，即"某个特定的调用漏了 !dbg"。**
**实测成因不是"某个调用"，而是"某些函数体内一条 `!dbg` 都没有"：**

我把 383 个 `define` 逐个切出来统计（脚本见 `out/t89` 的统计段）：

```
total functions: 383
define 带 !dbg : 383                       ← 全部
函数体内 !dbg = 0 : 54
其中还含至少一个调用 : 34
预测会 warning 的：函数体内 0 条 !dbg 且 >=1 个"本模块定义的被调" → 10 个
实际 warning 的 12 条，落在 10 个函数里：
  token__append_char_token  type__is_alnum  type__infer_expr_type
  lexer__is_digit_or_separator  lexer__is_alnum  parser__parse_type_until
  codegen_ll__st_push_block  codegen_ll__mangle_name
  main_ll__tc_is_word_char  main_ll__compile_self
```

**两个函数的 warning 数是 2（`type__is_alnum`、`lexer__is_alnum`），8 个是 1 条，合计 12。**

**⇒ 这 10 个函数的共同点不是"某条 call 漏了 dbg"，是整个函数体**一条都没有**。**
而 `dwarf_finish` 的逻辑是：`pending_line > 0` 才加 `!dbg`（`:4459`），`pending_line` 由
`;@miko <line>` marker 设置（`:4446`），marker 由 `header_open` 门控（`:4550`）。

**所以真正的根因是：这些函数体里**没有任何** `;@miko` marker。** 也就是 `ast.line_pos(raw_line)`
在这些语句上返回 0（`:4557-4562` 的 `if src > 0`）。**"整个函数体没有一条 marker"是一个比
"某条 call 漏了 dbg"更强、也更容易修的断言** —— 修 T93 时应该断言"每个带 !dbg 的 define，
其函数体至少有一条 !dbg"，而不是逐条 call 补。

**这一条我写在这里，因为 T93 是我的下一个任务，而 brief 的归因会导致错误的修法**
（逐条 call 打补丁，12 条打完下次变 30 条）。**这是本方案对 brief 的一处更正，证据是上面的
383/12/10 三个数和 `out/t89/selfx/miko.ll`。**

**另外**：`tools/dwarfcheck.ps1`（`:158-176`）**已经写了完全相同的断言**
（"call without !dbg inside a function that has one"），而它绿 —— 原因是它的 fixture
（`linecheck.miko`，`add` + `main`，函数体首句是 `let`）**恰好不触发**。
**dwarfcheck 绿而 T93 活着，与 T78 的"门禁绿着，缺陷活着"是同一形状。** 这一条建议并入 T93。

---

## 8. 分阶段实现，每阶段可发布

**每阶段结束时 `difftest` 必须仍是 0 fail，`bootstrap` 必须回到定点。**

| 阶段 | 内容 | 判据 | 发布状态 |
|---|---|---|---|
| **S0** | 只加 `runtime/miko_runtime.h` + `.c` 的 `miko_vec_header_bytes()`，与 `miko_vec_reserve` 的"不许调 safepoint"注释 | `tools/runtime-resource-test.ps1` 仍绿；新函数有一个 C 侧测试 | **可发布**：无行为改变（新符号无人调用） |
| **S1** | `compiler/main_ll.miko` 的 `tc_vec_tier` + 两处闸门按档放行（**D1**） | `self-stdlib-gate` 仍 **4/4**（string/collections 必须仍 tier-b-vec）；`tests/diff/44`、`45` 仍 reject | **可发布**：A 档现在"不被拒绝"，但 codegen 还没有 → 会在 codegen 处报错。**这一阶段的树是"更早地失败"，不是"能编"** |
| **S2** | `codegen_ll.miko`：`ir_type_for` 认 `vec<T>`（返回 `ptr`）；`vec_new`/`vec_push`/`vec_pop`/`vec_set`/`vec_clear`/`vec_reserve` 进 `is_builtin_name` + `lower_builtin_call`；`len(v)`（**D3**） | `tests/diff/250` 三引擎 pass；§6.1 的 7 条 IR 断言 | **可发布**：第一个真正能跑的 A 档 vec |
| **S3** | 索引/宽度判据 `251`（i32 索引）与 `252`（i32 元素 stride） | §6.4 的 A1/A2/A3 + §6.5 的三条 | **可发布** |
| **S4** | 定点 + 全量回归 | `difftest` 134 用例 / 132 pass / 2 known / **0 fail**；`bootstrap -Generations 3` 新定点，gen1==gen2==gen3 | **可发布** |

**S1 的停点特别重要**：它是唯一一个"树能用但功能没通"的阶段。停在这里是安全的（更早的失败），
但**必须写进提交信息**，否则下一个人会以为 vec 支持了。

**S2 是唯一有真实风险的一阶段**（它一次接六个 builtin + 一个类型），所以 S2 内部再分两步：
先 `vec_new` + `vec_push` + `len`（够跑 `250` 的一半），再 `pop`/`set`/`clear`/`reserve`。
**每一步都要求 `difftest` 全绿再往下。**

---

## 9. 我不会做什么，以及为什么

1. **不做 B 档（`vec<string>`）。** 理由不是工作量，是**风险可分性**：B 档把 header 放进 collector，
   就进入 T84 的射程；而 T84 现在的状态是"红着、机制已明、不能修"。**在 A 档证明 codegen 路径
   正确之前做 B，会让一条红同时可能是 GC 的、也可能是 vec 的。** 纪律 68。
2. **不碰 `miko_gc_scan_vec`。** 它是 B 档的通用回调，`P0_STD_003_SELF_VEC_PLAN.md` §3.5 已明令。
   A 档根本不调它。
3. **不生成 IR 里的 vec 辅助函数。** 见 §7.2 第 1 条：那会给 T93 加 N 条，且把一次内联变成一次调用。
4. **不引入 `phi`。** §3.1 的实测证明我第一版就写错了；用 alloca 是本后端已有的手法（`parse_and`）。
5. **不硬写 header 大小 24。** T46 的教训（2294 份字面量 16，32 位上是活缺陷）。用 `miko_vec_header_bytes()`。
6. **不释放 buffer、不生成析构。** `vec_clear` 只置 length 0，grow 靠 `realloc`。F5 / T16b 是
   独立任务，本轮把泄漏**记录**而不**扩大**（A 档 header 也泄漏，与 cpp 一致）。
7. **不修枚举宽度（§5.4）。** vec 只是把它照出来了；改宽度会动所有枚举 ABI。**登记，不动。**
8. **不修 `f32`（§1.6）。** `is_float_ty` 不认 f32 是 T86b；把 f32 算进 A 档等于把 T86b 搬进 vec。
9. **不修 `vec<[T; N]>`（§1.4）。** cpp 那条 `cannot convert '[i32; 2]' to '[i64; 2]'` 先要修，
   否则三引擎没有参照物。
10. **不动 T93。** 它是下一个任务。本方案的义务只是"不加计数"，§7.1 已答。
11. **不为了"编过"而放宽诊断。** `tc_vec_refusal` 的文本一字不改；`self-stdlib-gate` 的 4/4 是护栏。

---

## 10. 证据清单（`out/t89/`，git-ignored，可重跑）

| 文件 | 用途 |
|---|---|
| `tierA.ll` | **§3.2 的全文 IR**，`clang -c -O0` exit 0 |
| `selfx/miko.ll` (4,618,035 B) | `--self` 的整编译器 IR；§7.3 的 12 条 warning 与 383/54/34/10 统计 |
| `probe_i64.miko`, `m_*.miko` | self 的元素矩阵拒绝文本（11 种元素，§1.2/§1.5） |
| `x_*.miko`, `el_*.ll` | cpp/interp 的元素矩阵 + 实际 stride（§1.2） |
| `ref_param2.miko`, `ref_field.miko` | **§2 的第三条拒绝通路**（参数/字段，无 vec_new） |
| `probe_bare_len.miko` | `len(v)` 现在报 `type 'i64'`（§6.2） |
| `idx_i32.ll`, `neg_idx.ll` | cpp 的 `sext i32 → i64` 与负索引（§6.4） |
| `enum_w.miko`, `enum_w.ll`, `enum_w_cpp.ll` | **枚举宽度 self=i64 vs cpp=i32**（§5.4） |
| `93vec.ll`, `p_*.ll`, `t93/p3.ll`, `t93_small.miko` | §7 的 T93 三种组合 |
| `sizeofp.ll`, `sq_x86_64.s`, `sq_i686.s` | `ptrtoint` sizeof 在两个 target 上的实测（§3.4） |
| `gate_dist.txt` | `self-stdlib-gate` 4/4（§6.3） |

**复现**（本 worktree）：
```
dist\miko.exe --self out\t89\selfx\miko           # 148 s, 4.6 MB
clang -c -O0 -o out\t89\tierA.obj out\t89\tierA.ll
pwsh -NoProfile -File tools/self-stdlib-gate.ps1 -RepoRoot <abs> -Compiler <abs>\dist\miko.exe
pwsh -NoProfile -File tools/difftest.ps1 -RepoRoot <abs>
```

**注意**：本 worktree 的 `tools/self-stdlib-gate.ps1` **默认会挑 `build-vs-llvm\Release\miko.exe`**
（脚本 `:44-50` 的候选表），那是 **C++ 编译器**，于是它 exit 78 报 `env-not-ready: ... is not it`。
**必须显式传 `-Compiler ...\dist\miko.exe`。** 这与 T81 是同一族（"候选表选错编译器"），
但方向相反：T81 是静默报 0/16，这里是**正确地拒绝**。**不修**（不在我的域），**只记录**。
