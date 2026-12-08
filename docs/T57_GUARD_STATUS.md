# T57 守护状态 —— 含托管指针的 `[T; N]` 是否会进堆，当前无法被任何检查区分

> 编号重编：本文原为 T56，2026-12-08 因与 T56（字面量宽度族）编号冲突改为 T57。
> 内容与结论未作任何修改，正文一字未动。

状态：**现状记录**（不是缺陷报告，也不是安全证明）
作者：miko-runtime
日期：2026-11-30
前置读数：全部本轮实测，命令与原始输出见 §6

---

## 1. 现状

**T56 想要的断言是**：含托管指针的 `[T; N]` 不许出现在堆上；若被拒绝，必须是因为**指针**。

**实测结论：这条断言在当前代码上无法被有意义地表达** —— 不是因为写不出来，是因为**两个引擎都在比"指针安全性"更早、更宽的地方就拒绝了，于是任何"array-in-vec 被拒"的检查都会通过，而通过的原因与指针无关。**

### 1.1 五条路径的两引擎实测（原样）

```
g1  vec<[Owned; 2]>                            Owned{bool,string}，指针数组作 vec 元素
g2  struct Row { cells: [i64; 3] }             数组作结构体字段（栈上）
g3  vec<Row>，Row { cells: [Owned; 2] }        含指针数组的结构体进 vec
g4  vec<Row>，Row { cells: [i64; 3] }          无指针数组的结构体进 vec      ← 对照
```

| 路径 | self（自举 LLVM） | cpp（C++ LLVM） |
|---|---|---|
| **g1** `vec<[Owned; 2]>` | 拒：`vec<T> is not available in the self-hosted backend (P0-STD-003, a documented capability boundary)` | 拒：`vec<Owned> is not GC-safe yet: an element that holds managed pointers needs a per-type scan callback, and only string elements and pointer-free elements are wired up so far.` |
| **g2** 数组作结构体字段 | **成功**（编译、运行，`r.cells[0]` / `r.cells[2]` 正确） | 拒：`cannot convert '[i32; 3]' to '[i64; 3]' in native codegen` |
| **g3** `vec<Row{…Owned…}>` | 拒：`vec<T> is not available …(P0-STD-003)` | 拒：`vec<Row> is not GC-safe yet … holds managed pointers` |
| **g4** `vec<Row{[i64;3]}>` | 拒：`vec<T> is not available …(P0-STD-003)` | 拒：`vec<Row> is not GC-safe yet … holds managed pointers` |

### 1.2 g4 是这份文档的关键一行

`g4` 的 `Row` 只含 `[i64; 3]`，**没有任何托管指针**，而它被 cpp 以"holds managed pointers"为理由拒绝。

**⇒ 在同一引擎上，"拒绝含指针的结构体"与"拒绝所有结构体元素"这两种行为给出同一个结果、同一句诊断。**
**⇒ 一条"含指针的必须被拒"的检查，在 g1 与 g4 上都通过，因此它没有在检查它声称检查的东西。**

**没有 g4 这个对照，这个结论得不出来** —— 只看 g1/g3 会以为拒绝是精准的。这条对照是本轮为了区分原因而专门造的，它比被它检出的问题更值得留下。

---

## 2. 为什么无法区分

```
self : 拒绝一切 vec<T>（P0-STD-003 是成文的能力边界）
       ⇒ 任何 array-in-vec 的形状都被拒，与元素含不含指针无关
cpp  : 拒绝一切 struct 元素
       ⇒ 指针无关的结构体也被拒，且诊断把它描述成"持有托管指针"
```

**两个引擎的拒绝都发生在"元素类型是否含托管指针"这个判断之前**，所以：
- 断言"含指针的要被拒" ⇒ 绿，但绿在别的原因上；
- 断言"不含指针的要被接受" ⇒ **红**（g4 就是红的），而这正是能暴露问题的那一条。

**⇒ 今天不是"安全结论成立"，而是"安全结论被一个更宽的限制顺带保住了，而那个限制没被测过。"**

---

## 3. 什么时候会变

**这个"无法区分"的窗口只在"两个引擎都过度拒绝"的此刻成立。** 它会在以下任一条件达成时关闭：

```
触发条件 A：vec<T> 在 self 上被支持（P0-STD-003 解除）
触发条件 B：struct 元素在 cpp 上被支持（当前行为是"拒绝一切 struct 元素"）
```

**任一条件达成的那一刻，"含指针的 [T;N] 在堆上"会从"被更宽的限制挡住"变成"真的缺失保护"：**

```
那一刻 vec<Row{ cells: [Owned; 2] }> 会被接受
⇒ 该数组落在 vec 的堆后备存储里
⇒ 收集器不扫描那部分内存
⇒ 元素里的 string 指针不可达
⇒ 悬垂，且要等某次收集才发作
```

**这条路径今天走不通，不是因为谁检查了它，而是因为更早的门关着。**

---

## 4. 变的那一刻必须做什么

**在触发条件 A 或 B 达成的同一批次里**，必须加上"含托管指针的 `[T; N]` 在堆上要拒绝"的真检查，**并且该检查必须成对登记**：

```
必须拒   vec<Row{ cells: [Owned; 2] }>        含指针数组的结构体进堆
必须过   vec<Row{ cells: [i64; 3] }>          无指针数组的结构体进堆      ← g4
```

**只登记"必须拒"的那一半，就是这份文档 §1.2 记录的失败模式本身。**

**⇒ T56 的真检查要能成立，前提是 g4 先能被接受。** 在那之前，任何"含指针的要被拒"的断言都只是在重复那句更宽的限制。

---

## 5. 这份文档是什么，不是什么

**它不是一个已知缺陷。** 今天没有任何程序因它得到错误答案 —— 通往堆的那几条路都还关着。

**它也不是一条已验证的安全。** 没有人检查过"含指针的 `[T;N]` 会不会进堆"，也没有检查能回答这个问题。

**它是一个尚未建立的安全结论，而它当前的成立依赖一个未测试的限制。**

**写下来的理由**：`let a: [Cell{bool,string}; 2];` 在 self 上**能编、能跑、并且扛住了 38 次收集**（数组元素是唯一引用、30000 次分配的情况下 `len(a[0].name)=50`、`len(a[1].name)=60` 仍然正确）。这个"安全"是真的，**但它的成立条件是"数组只能是栈上 alloca"** —— 而那个条件**没有任何东西在守住**，只是目前没有别的写法。

**所以这份文档的用途不是让人放心，是让人在打开那个条件之前先读它。**

**并且它记录的是一个会消失的窗口**：一旦 `vec<T>` 或 struct 元素被支持，"无法区分"这件事就再也无法复现，那时没人会记得曾经有过这个判断。**§4 那对必须成对登记的判据，就是留给那个时刻的。**

---

## 6. 本文件的原始读数与命令

```
# g1
vec<[Owned; 2]>                        self: error: vec<T> is not available … (P0-STD-003)
                                       cpp : error: vec<Owned> is not GC-safe yet: an element that
                                             holds managed pointers needs a per-type scan callback …

# g2
struct Row { cells: [i64; 3] }         self: 编译并运行，r.cells[0]=1，r.cells[2]=3
                                       cpp : error: cannot convert '[i32; 3]' to '[i64; 3]'
                                             in native codegen

# g3
struct Owned { flag: bool; name: string; }
struct Row { cells: [Owned; 2]; }
vec<Row>                               self: error: vec<T> is not available … (P0-STD-003)
                                       cpp : error: vec<Row> is not GC-safe yet: … holds managed pointers

# g4
struct Row { cells: [i64; 3]; }
vec<Row>                               self: error: vec<T> is not available … (P0-STD-003)
                                       cpp : error: vec<Row> is not GC-safe yet: … holds managed pointers
                                             ↑ Row 只含 [i64; 3]，没有任何托管指针

# 栈数组含指针的 GC 压力（T47b 被测的前提）
struct Cell { flag: bool; name: string; }
fn make(n: i64): string { …拼 n 个 'z'… }
a[0] = Cell { flag: true,  name: make(50) };    // 数组元素是唯一引用
a[1] = Cell { flag: false, name: make(60) };
while (i < 30000) { s = make(100); i = i + 1; }
print(len(a[0].name)); print(len(a[1].name));
   self: 50 / 60
         [gc] collections=38 alloc_bytes=322509375 blocks=34907
   interp: 50 / 60 / 100
```

---

## 7. 相关但独立的事项（不在 T56 范围内，列在此处以免被当成 T56 的一部分）

```
T57  cpp 的诊断把"我不知道怎么处理"说成了"你的类型有问题"：
       g4 —— 纯 i64 结构体被描述为 "holds managed pointers"
       g1 —— 源码是 vec<[Owned; 2]>，诊断报 vec<Owned>，数组那一层被拆掉
     判据必须成对：纯数值结构体与含指针结构体的诊断必须不同（否则修完也无法证明在区分原因）

T53  cpp 的类型推导不向声明收敛：内层字面量推出 [i32; 3]，与声明的 [i64; 3] 不匹配

g2   struct Row { cells: [i64; 3] } 在 self 上能编能跑，且无任何用例覆盖
     —— T47a 修好之后顺带变得可用的形状。顺带出现的能力最容易永远无覆盖。
```
