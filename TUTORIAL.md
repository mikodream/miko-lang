# miko 语言教程

本文是一份面向 miko 使用者的入门教程，内容按当前编译器实现编写。它覆盖快速开始、第一个程序、编译运行、命令行选项、基本语法、数据类型、函数、控制流、运算符、注释、调试输出和当前限制。

## 1. 快速开始

miko 是一门轻量级静态语言，语法接近 C / Java，并支持局部变量类型推断。当前编译器可以：

- 读取 `.miko` 源码文件
- 词法分析：`--debug-tokens`
- 语法树输出：`--debug-ast`
- 类型分析输出：`--debug-types`
- 解释执行：`--run`
- 在启用 LLVM 后编译生成 Windows `.exe`：`--compile -o output.exe`

### 1.1 构建解释执行版本

默认构建不启用 LLVM，适合调试语言前端和解释执行：

```powershell
cmake -S . -B build
cmake --build build
```

验证：

```powershell
.\build\miko.exe --version
```

如果输出类似下面内容，说明构建成功：

```text
miko 0.1.0 (LLVM disabled)
```

### 1.2 构建 LLVM 原生编译版本

Windows 下当前 LLVM 包是 MSVC 工具链构建的，所以启用 LLVM 时请使用 Visual Studio 生成器：

```powershell
cmake -S . -B build-vs `
  -G "Visual Studio 18 2026" `
  -A x64 `
  -DMIKO_ENABLE_LLVM=ON `
  -DLLVM_DIR="C:\Users\Administrator\env\llvm\lib\cmake\llvm"

cmake --build build-vs --config Release
```

验证：

```powershell
.\build-vs\Release\miko.exe --version
```

预期输出包含：

```text
LLVM enabled
```

## 2. 第一个程序

创建文件 `hello.miko`：

```miko
fn main() {
    let a = 10;
    let b = 20;
    print(a + b);
}
```

这个程序做了三件事：

- 定义入口函数 `main`
- 用 `let` 声明两个局部变量
- 调用内置函数 `print` 输出表达式结果

解释执行：

```powershell
.\build\miko.exe hello.miko --run
```

或使用 LLVM 版本：

```powershell
.\build-vs\Release\miko.exe hello.miko --run
```

输出：

```text
30
```

## 3. 编译成可执行文件

启用 LLVM 构建后，可以把 `.miko` 文件编译成 `.exe`：

```powershell
.\build-vs\Release\miko.exe hello.miko --compile -o hello.exe
.\hello.exe
```

输出：

```text
30
```

也可以直接编译项目自带示例：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile -o hello.exe
.\hello.exe
```

当前原生编译已经支持：

- `main` 入口函数
- 局部变量
- `const` 常量
- 函数定义和调用
- `if / else`
- `while`
- `for`
- `break / continue`
- `return`
- 固定长度数组、下标读取和元素赋值
- 整数、浮点数、布尔值、字符、字符串字面量
- `print`、`len`、`input`
- 字符串打印、字符串长度、字符串比较、`string + string` 拼接

## 4. 编译器命令行选项

基本格式：

```text
miko <input.miko> [options]
```

### 4.1 通用选项

```text
--help              打印帮助
--version           打印版本
--run               用解释器运行程序
--debug-tokens      输出词法 token
--debug-ast         输出 AST
--debug-types       输出类型分析结果
```

示例：

```powershell
.\build\miko.exe examples\hello.miko --debug-tokens
.\build\miko.exe examples\hello.miko --debug-ast
.\build\miko.exe examples\hello.miko --debug-types
.\build\miko.exe examples\hello.miko --run
```

### 4.2 LLVM 编译选项

这些选项需要 `MIKO_ENABLE_LLVM=ON`：

```text
--compile           编译成本地可执行文件
-o <path>           输出文件路径
--target <triple>   指定目标 triple
--opt <0|1|2|3>     优化级别
--emit-ir           输出 LLVM IR 文件
--emit-obj          输出目标文件
--emit-asm          输出汇编文件
--keep-ir           保留中间 LLVM IR 文件
--clang <path>      指定 clang 路径，默认使用 PATH 中的 clang
```

编译示例：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile -o hello.exe
```

输出 LLVM IR：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile --emit-ir -o hello.ll
```

输出目标文件：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile --emit-obj -o hello.obj
```

输出汇编：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile --emit-asm -o hello.s
```

保留中间 IR：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile --keep-ir -o hello.exe
```

指定 clang：

```powershell
.\build-vs\Release\miko.exe examples\hello.miko --compile --clang "C:\Program Files\LLVM\bin\clang.exe" -o hello.exe
```

## 5. 程序结构

miko 程序由一个或多个函数组成：

```miko
fn add(a: i32, b: i32): i32 {
    return a + b;
}

fn main() {
    let result = add(10, 20);
    print(result);
}
```

当前程序入口必须是：

```miko
fn main() {
    // ...
}
```

原生编译时，`main` 当前不能带参数。`main` 可以省略返回类型；编译器会把它作为可执行文件入口处理。

## 6. 注释

支持单行注释：

```miko
// 这是一行注释
fn main() {
    print(123); // 行尾注释
}
```

支持多行注释：

```miko
/*
   这是多行注释
*/
fn main() {
    print("hello");
}
```

## 7. 变量

使用 `let` 声明局部变量。

### 7.1 自动类型推断

```miko
fn main() {
    let a = 10;
    let b = 3.14;
    let ok = true;
    let name = "miko";
}
```

编译器会推断：

```text
a: i32
b: f64
ok: bool
name: string
```

可以用下面命令查看：

```powershell
.\build\miko.exe examples\hello.miko --debug-types
```

#### 整数字面量：装得进 `i32` 就是 `i32`

上面 `let a = 10;` 推断为 `i32`，这条规则对**所有裸整数字面量**成立：

```miko
let a = 0;             // i32
let b = 2147483647;    // i32 —— 恰好装得进
let c = 2147483648;    // i64 —— 装不进 i32，所以用 i64
let d = 5000000000;    // i64
```

**装得进 `i32` 就用 `i32`，装不进才用 `i64`。** 不是"一律 i64"。

#### 陷阱：`let sum = 0;` 是 `i32`，累加会回绕

```miko
fn main() {
    let sum = 0;
    let i = 0;
    while i < 10 { sum = sum + 1000000000; i = i + 1; }
    print(to_string_i64(sum));      // 1410065408
}
```

`sum` 是 `i32`。十次十亿早就越过 `2147483647`，而 `i32` 运算越界会**按 32 位回绕**
（这是 miko 的既定语义，不是错误），于是结果是 `1410065408` 而不是 `10000000000`。

**没有任何诊断会提醒你。** 这段代码看起来完全正常。

**修法：把累加器的类型写出来。**

```miko
fn main() {
    let sum: i64 = 0;
    let i = 0;
    while i < 10 { sum = sum + 1000000000; i = i + 1; }
    print(to_string_i64(sum));      // 10000000000
}
```

两段只差 `: i64`，输出相差 2^32。

**什么时候该写注解：**

- 累加器、求和、计数到很大的量；
- 任何可能超过 21 亿（`2147483647`）的中间值；
- 你做乘法并且两个操作数都不小时 —— `100000 * 100000` 就是 10^10，已经越界回绕成
  `1410065408`（实测），这类误差会一路传下去。

**什么时候不用：** 循环里数到几百、几千的计数器，加注解没有坏处，但不加也不会出问题。

#### 为什么不干脆把默认改宽

评审过。改成 `i64` 默认会让所有 `let x = <小整数>` 变宽，而**当时没有任何用例覆盖
"不写类型的整数是什么类型"**——改了之后没有任何用例会红或会绿，后果不可观测。一个
不可观测的改动无法验证，所以不能交付。完整记录见 `docs/T77_PLAN_DEFAULT_LITERAL_TYPE.md`。

**反过来：表达式不受这条规则影响**

```miko
let x = 2147483647 + 1;    // i32 + i32 → i32，回绕成 -2147483648，不报错
```

`2147483647 + 1` 不是一个字面量，它是一次**运算**。运算按操作数的宽度求值并回绕；
只有**裸字面量**才会被拿去和目标的类型值域比对。判据是**看有没有运算符**。

### 7.2 显式类型

```miko
fn main() {
    let count: i64 = 100;
    let ratio: f32 = 0.5;
    let message: string = "hello";
}
```

如果初始化表达式可以隐式转换到声明类型，语义分析会通过；否则会报类型错误。

### 7.3 赋值

变量默认可重新赋值：

```miko
fn main() {
    let i = 0;
    i = i + 1;
    print(i);
}
```

赋值语句必须以分号结尾。

### 7.4 常量

使用 `const` 声明不可重新赋值的局部常量：

```miko
fn main() {
    const answer = 42;
    print(answer);
}
```

`const` 必须带初始化表达式。对 `const` 变量或 `const` 数组元素赋值会在语义分析阶段报错。

## 8. 数据类型

当前 miko 支持这些基础类型：

```text
i32      32 位整数，也是整数字面量默认类型
i64      64 位整数
f32      32 位浮点数
f64      64 位浮点数，也是浮点字面量默认类型
bool     布尔值
string   字符串
void     无返回值
```

### 8.1 整数

```miko
let a = 10;
let b: i64 = 100000;
```

当前整数字面量按十进制解析。

### 8.2 浮点数

```miko
let pi = 3.14;
let half: f32 = 0.5;
```

当前浮点字面量需要小数点后有数字，例如 `1.0`。

### 8.3 布尔值

```miko
let ok = true;
let failed = false;
```

布尔值可以参与逻辑运算：

```miko
let result = ok && failed == false;
```

也支持一元逻辑非：

```miko
let result = !failed;
```

### 8.4 字符串

```miko
let text = "hello";
print(text);
```

**字符串是字节序列。** `string` 底下就是一段 UTF-8 字节，不是"字符的数组"。
运行时的 `miko_char_at` 注释把这件事说死了：

```text
// Strings in this language are UTF-8 byte sequences, so a byte
// is what char_at means.
```

所以长度和位置的单位都是**字节**：

```miko
fn main() {
    print(len("中"));
    print(len("中文"));
    print(len("a中"));
    print(len(to_string_char(char_at("中文", 0))));
}
```

输出依次是 `3`、`6`、`4`、`1`。

前三个数说的是同一件事：`"中文"` 是两个汉字、**六个**字节，`"中"` 一个汉字、三个字节。
最后一行值得停一下：`char_at` 取出的是**一个字节**，转成字符串后长度是 `1` ——
它拿到的是 `"中"` 的第一个字节，不是 `"中"` 这个字符。

`char` 因此是**字节**类型：取值 0..255 的无符号字节，不是 Unicode 码点。
这条是既定设计边界，`docs/TYPE_RULES.md` 有原文（"`string` 是 UTF-8 字节序列，
`char` 是一个字节，`len` 与 `char_at` 均按字节计"）。

字符串支持常见转义：

```miko
let line = "hello\nworld";
let quote = "say \"hi\"";
let path = "C:\\tmp";
```

字符串支持 `string + string` 拼接，解释器和 LLVM 原生编译都支持：

```miko
fn main() {
    let name = "miko";
    print("hello " + name);
}
```

字符串还支持长度和比较：

```miko
fn main() {
    let text = "hello";
    print(len(text));
    print(text == "hello");
    print(text < "world");
}
```

当前语义分析要求字符串拼接两边都是 `string`。例如 `"age=" + 18` 暂不支持。

按字节处理有一个后果，写代码时要知道：**位置可能落在多字节字符的中间**。
`substring("中文", 0, 1)` 取出的是 `1` 个字节，`substring("中文", 0, 3)` 才是完整的 `"中"`（`3` 个字节）。
前者不是合法的 UTF-8 序列，拿去做文本会坏。要按"字"处理，得自己保证位置落在字符边界上。

越界时各函数的行为不一样（`char_at` 报错、`substring` 截断），见 §14.2。

### 8.5 数组

miko 当前支持固定长度数组。可以用数组字面量推断类型：

```miko
fn main() {
    let nums = [10, 20, 30];
    print(nums[0]);
    print(len(nums));
}
```

也可以显式声明数组类型，语法是 `[元素类型; 长度]`：

```miko
fn main() {
    let nums: [i32; 4] = [10, 20, 30, 40];
    nums[1] = 99;
    print(nums[1]);
}
```

解释器和原生编译都会检查数组下标越界，越界访问是运行期错误而不是未定义行为：

```text
error: array index out of bounds
```

原生编译出来的是 `runtime error: array index out of bounds`，进程以非零状态退出。两个引擎措辞不同，行为相同：
越界不会静默返回垃圾数据。

### 8.6 结构体

miko 支持 `struct` 声明、结构体字面量、字段访问，以及把结构体作为函数参数或返回值：

```miko
struct Point {
    x: i32;
    y: i32;
}

fn sum(point: Point): i32 {
    return point.x + point.y;
}

fn main() {
    let point: Point = Point { x: 10, y: 20 };
    print(point.x);
    print(point.y);
    print(sum(point));
}
```

结构体字面量必须初始化所有字段，字段名写错、字段缺失、字段类型不兼容都会在语义分析阶段报错。当前还不支持字段赋值，例如 `point.x = 1;`。

## 9. 隐式类型转换

miko 当前允许一些宽松的隐式转换：

```text
bool -> i32
i32  -> i64
i32  -> f32
i32  -> f64
i64  -> f64
f32  -> f64
number -> bool
```

示例：

```miko
fn main() {
    let a: i64 = 10;
    let b: f64 = 20;
    let ok: bool = 1;
    print(a);
    print(b);
    print(ok);
}
```

不建议依赖过多隐式转换。写公共函数参数时，推荐显式标注类型。

## 10. 运算符

### 10.1 算术运算

```text
+   加法，也可用于 string + string 拼接
-   减法
*   乘法
/   除法
%   取模
```

示例：

```miko
fn main() {
    let a = 10;
    let b = 3;
    print(a + b);
    print(a - b);
    print(a * b);
    print(a / b);
    print(a % b);
}
```

### 10.2 比较运算

```text
==   等于
!=   不等于
<    小于
<=   小于等于
>    大于
>=   大于等于
```

示例：

```miko
fn main() {
    let age = 18;
    print(age >= 18);
}
```

### 10.3 逻辑运算

```text
&&   逻辑与
||   逻辑或
```

示例：

```miko
fn main() {
    let age = 20;
    let active = true;
    if age >= 18 && active {
        print("ok");
    }
}
```

### 10.4 运算符优先级

从低到高：

```text
|| 
&&
== !=
< <= > >=
+ -
* / %
函数调用和括号表达式
```

可以用括号改变优先级：

```miko
let value = (1 + 2) * 3;
```

## 11. 条件语句

`if` 支持无括号条件：

```miko
fn main() {
    let score = 80;
    if score >= 60 {
        print("pass");
    } else {
        print("fail");
    }
}
```

也支持带括号：

```miko
fn main() {
    let score = 80;
    if (score >= 60) {
        print("pass");
    }
}
```

当前 `else if` 没有单独语法，可以用嵌套 `if`：

```miko
fn main() {
    let score = 75;
    if score >= 90 {
        print("A");
    } else {
        if score >= 60 {
            print("pass");
        } else {
            print("fail");
        }
    }
}
```

## 12. 循环

当前支持 `while`：

```miko
fn main() {
    let i = 0;
    while i < 5 {
        print(i);
        i = i + 1;
    }
}
```

也支持带括号条件：

```miko
while (i < 5) {
    print(i);
    i = i + 1;
}
```

`break` 可以退出循环，`continue` 可以跳过当前迭代：

```miko
fn main() {
    let i = 0;
    while i < 5 {
        i = i + 1;
        if i == 3 {
            continue;
        }
        if i == 5 {
            break;
        }
        print(i);
    }
}
```

也支持 C 风格 `for`：

```miko
fn main() {
    for let i = 0; i < 3; i = i + 1 {
        print(i);
    }
}
```

## 13. 函数

函数使用 `fn` 定义。

### 13.1 无返回值函数

```miko
fn sayHello() {
    print("hello");
}

fn main() {
    sayHello();
}
```

省略返回类型表示 `void`。

### 13.2 有返回值函数

```miko
fn add(a: i32, b: i32): i32 {
    return a + b;
}

fn main() {
    let result = add(10, 20);
    print(result);
}
```

返回类型也可以使用箭头写法：

```miko
fn add(a: i32, b: i32) -> i32 {
    return a + b;
}
```

### 13.3 参数

函数参数必须写类型：

```miko
fn max(a: i32, b: i32): i32 {
    if a > b {
        return a;
    }
    return b;
}
```

当前不支持默认参数、可变参数、函数重载。

## 14. 内置函数

内置函数（builtin）不需要 `import`，直接可用。当前共 **43 个**，按用途分九组。
本节讲怎么用；完整签名、以及每个内置在三个引擎上的实现位置，见 `docs/BUILTIN_SPEC_INVENTORY.md`。

### 14.1 控制台

| 函数 | 签名 | 说明 |
|---|---|---|
| `print(value)` | `(any-value) -> void` | 输出一行 |
| `eprint(s)` | `(string) -> void` | 输出到标准错误，**也带换行** |
| `input()` | `() -> string` | 读一行（单次最多 4096 字节） |

`print` 接受一个参数，`i64`、`f64`、`bool`、`string` 都可以直接打印：

```miko
fn main() {
    print(123);
    print(3.14);
    print(true);
    print("hello");
}
```

`input` 从标准输入读取一行并返回字符串：

```miko
fn main() {
    print("name?");
    let name = input();
    print("hello " + name);
}
```

### 14.2 字符串与字节

| 函数 | 签名 | 说明 |
|---|---|---|
| `len(s)` | `(string\|array\|vec) -> i64` | 字符串返回**字节**数 |
| `char_at(s, i)` | `(string, i64) -> char` | 第 `i` 个**字节**（0..255） |
| `substring(s, start, len)` | `(string, i64, i64) -> string` | 从**字节**位置 `start` 起取 `len` 字节 |
| `str_index_of(s, sub)` | `(string, string) -> i64` | 返回**字节**偏移，找不到返回 `-1` |
| `str_contains(s, sub)` | `(string, string) -> bool` | 是否包含子串 |
| `append_str(a, b)` | `(string, string) -> string` | 等价于 `a + b` |

本节只列签名与越界行为。单位为什么落在字节上、按字节切会有什么后果，见 §8.4。

**越界时各函数的行为不一样**（如实并列，不是笔误，我们没有依据说它是有意设计）：

| 调用 | 行为 |
|---|---|
| `char_at("abc", 5)` | **报错并退出非零**。解释器的措辞是 `error: char_at index out of range`，原生编译更详细：`char_at index out of range: index=5 length=3 text=[abc]` |
| `substring("abc", 1, 99)` | **截断为 `bc`，退出码 0**，不报错 |

**这一条属于"已识别、未裁定"**：两个同族函数一个拒绝、一个截断，是否为有意设计尚无定论。

```miko
fn main() {
    print(len("miko"));
    print(len([1, 2, 3]));
    print(char_at("abc", 1));
    print(substring("abcdef", 1, 3));
    print(str_index_of("abc", "bc"));
    print(str_index_of("abc", "z"));
}
```

输出依次是 `4`、`3`、`b`、`bcd`、`1`、`-1`。

### 14.3 类型转换

| 函数 | 签名 | 说明 |
|---|---|---|
| `to_string_i64(v)` | `(i64) -> string` | |
| `to_string_f64(v)` | `(f64) -> string` | |
| `to_string_bool(v)` | `(bool) -> string` | |
| `to_string_char(c)` | `(char) -> string` | 单个字节转成长度 1 的字符串 |
| `str_to_i64(s)` | `(string) -> i64` | **输入非法会终止进程**，见下 |
| `str_to_f64(s)` | `(string) -> f64` | 同上 |
| `f64_to_i64(v)` | `(f64) -> i64` | 向零截断：`3.7` → `3`，`-3.7` → `-3` |

**`str_to_i64` / `str_to_f64` 没有"失败返回值"**：语言还没有 `Result` 或异常，所以解析失败会直接报错并终止进程，
调用之后的语句不会执行：

```text
$ 程序里写 print(str_to_i64("notanumber"));
before
error: invalid integer 'notanumber'
```

前面的 `before` 打出来了，后面的语句没有执行，进程退出码非零。要处理不可信输入，先用 `str_index_of`
之类的手段自己校验字符，或者接受"输入坏了程序就停"。

### 14.4 vec

`vec` 是动态数组，类型写作 `vec<i64>`、`vec<string>`。

| 函数 | 签名 | 说明 |
|---|---|---|
| `vec_new()` | `() -> vec<T>` | 空 vec |
| `vec_push(v, x)` | `(vec<T>, T) -> void` | 追加 |
| `vec_pop(v)` | `(vec<T>) -> T` | 弹出末尾 |
| `vec_set(v, i, x)` | `(vec<T>, i64, T) -> void` | 按下标写 |
| `vec_clear(v)` | `(vec<T>) -> void` | 清空 |
| `vec_reserve(v, n)` | `(vec<T>, i64) -> void` | 预留容量 |

**`vec_new()` 自己看不出元素类型，必须显式标注变量类型**，否则报 `cannot infer type for variable`：

```miko
fn main() {
    let v: vec<i64> = vec_new();
    vec_push(v, 1);
    vec_push(v, 2);
    print(len(v));
    print(v[0]);
    print(vec_pop(v));
}
```

输出 `2`、`1`、`2`。下标读 `v[i]` 与数组同样的越界检查规则（§8.5）。

`vec<T>` 在自举编译器上不可用，这是**已声明的能力边界**而不是缺陷，选引擎前先看 `docs/STDLIB_API.md`。

### 14.5 数学与随机

| 函数 | 签名 | 说明 |
|---|---|---|
| `sqrt_f64(v)` | `(f64) -> f64` | 平方根 |
| `floor_f64(v)` | `(f64) -> f64` | 向下取整 |
| `ceil_f64(v)` | `(f64) -> f64` | 向上取整 |
| `round_f64(v)` | `(f64) -> f64` | 四舍五入（`3.5` → `4`） |
| `seed_i64(n)` | `(i64) -> void` | 设定随机种子 |
| `rand_i64()` | `() -> i64` | 取一个随机 `i64` |

同一个种子给出同一串随机数，可用来复现：

```miko
fn main() {
    seed_i64(12345);
    print(rand_i64());
    seed_i64(12345);
    print(rand_i64());
}
```

两行输出相同。

### 14.6 文件与句柄

| 函数 | 签名 | 说明 |
|---|---|---|
| `read_file(path)` | `(string) -> string` | 一次读整个文件 |
| `write_file(path, data)` | `(string, string) -> void` | 一次写整个文件 |
| `file_exists(path)` | `(string) -> bool` | 文件是否存在 |
| `file_open(path, mode)` | `(string, string) -> i64` | 打开文件，返回句柄 |
| `file_read(handle)` | `(i64) -> string` | 读一段 |
| `file_write(handle, s)` | `(i64, string) -> bool` | 写一段 |
| `file_close(handle)` | `(i64) -> bool` | 关闭 |
| `file_is_open(handle)` | `(i64) -> bool` | 是否仍打开 |
| `file_destroy(handle)` | `(i64) -> void` | 释放句柄 |

`file_open` 返回的句柄是个 `i64`，后面五个函数都用它。读写整份文件用 `read_file` / `write_file` 最省事；
需要流式读写时用句柄这组。

### 14.7 进程与时间

| 函数 | 签名 | 说明 |
|---|---|---|
| `arg_count()` | `() -> i64` | 命令行参数个数 |
| `arg_at(i)` | `(i64) -> string` | 第 `i` 个参数 |
| `run_command(cmd)` | `(string) -> i64` | 执行命令，返回退出码 |
| `exit(code)` | `(i64) -> void` | 以 `code` 结束进程 |
| `clock_ms()` | `() -> i64` | 墙上时钟，毫秒 |
| `mono_ms()` | `() -> i64` | 单调时钟，毫秒；测耗时用这个 |

测耗时用 `mono_ms()` 而不是 `clock_ms()`：前者单调递增，不会被系统时间调整影响。

### 14.8 三条约定

1. **字符串按字节处理。** 单位是字节而不是字符，见 §8.4。
2. **拒绝会拒绝，但措辞不保证一致。** 同一段非法调用，解释器和原生编译可能给出不同的错误文本（例如
   `substring` 传负长度：解释器说 `substring start/length must be non-negative`，原生说 `substring range out of bounds`），
   两者都会以非零状态退出。**不要把错误文本当契约去匹配**，要判断就用退出码。
3. **引擎差异看 `docs/STDLIB_API.md`**，那是唯一声明处。本节不重复那张矩阵。

## 15. 模块和标准库

miko 的模块有两个来源：标准库（`stdlib/`）和你自己的包（`packages/`），都用 `import` 引入。

### 15.1 标准库有什么

标准库当前是 4 个模块，共 **57 个导出函数**：

| 模块 | 导出函数数 | 内容 |
|---|---|---|
| `core.collections` | 16 | 字符串键、整数键两种映射表 |
| `core.io` | 3 | 读一行、打印一行、错误输出一行 |
| `core.math` | 16 | 取极值、绝对值、夹取、gcd/lcm、幂、奇偶 |
| `core.string` | 22 | 前后缀判断、查找、trim、大小写、替换、分割与拼接、padding |

逐个列出来，省得你猜有没有：

```text
core.collections  map_new int_map_new map_len int_map_len map_has int_map_has
                  map_get int_map_get map_get_or int_map_get_or
                  map_set int_map_set map_remove int_map_remove
                  map_keys int_map_keys
core.io           read_line print_line eprint_line
core.math         max_i32 min_i32 abs_i32 clamp_i32  max_i64 min_i64 abs_i64 clamp_i64
                  abs_f64 max_f64 min_f64  gcd_i64 lcm_i64 pow_i64 is_even_i64 is_odd_i64
core.string       starts_with ends_with contains index_of  is_space_char is_digit_char is_alpha_char
                  trim_start trim_end trim  upper lower replace  split join repeat reverse
                  pad_start pad_end  string_len string_eq string_concat
```

`core.collections` 是一对一套的：`map_*` 操作字符串映射表（键和值都是 `string`），
`int_map_*` 操作整数映射表（键 `string`、值 `i64`）。

这两个映射表类型**不导出**，所以不要写 `let m: StringMap`。用 `map_new()` / `int_map_new()` 建表，
让返回类型自己推断出来：

```miko
import core.collections as c;

fn main() {
    let m = c.map_new();
    c.map_set(m, "k", "v");
    print(c.map_len(m));
    print(c.map_get(m, "k"));
}
```

输出 `1` 和 `v`。

**引擎差异（已声明）**：`core.collections` 内部依赖 `vec<string>`，而 `vec<T>` 在自举编译器上没有运行时支持
（`docs/STDLIB_API.md` 的 P0-STD-003，路线 c）。所以导入它在 self 上会**明确报错并退出非零**：

```text
codegen_ll: vec<T> is not supported by the LLVM IR backend (no runtime support yet)
```

它会停，不会给你错数据。`core.string` 里的 `split` / `join` 同样依赖 `vec<string>`，边界相同。

### 15.2 import 的写法

模块名形式，命名空间默认取路径最后一段：

```miko
import core.math;

fn main() {
    print(math.max_i32(10, 3));
}
```

显式指定别名：

```miko
import core.math as m;

fn main() {
    print(m.clamp_i32(42, 0, 9));
}
```

字符串路径形式，路径相对于**导入者所在的目录**：

```text
import "../some_file.miko" as local;
```

这种形式必须写 `as`，因为没有点分路径可以推出命名空间。

**引擎差异**：字符串路径形式在自举编译器（self）上目前**会失败**，报 `cannot find module`；
解释器和 C++ 原生编译可用。这是实现还没跟上，不是语法不允许 —— 缺陷登记为 T19
（见 `docs/T11_PLAN.md` §4.1），修好后本节改为三引擎一致。

### 15.3 导出与私有

模块文件里的函数默认私有，只有 `pub fn` 会导出给其他文件：

```miko
fn helper(value: i32): i32 {
    return value + 1;
}

pub fn exported(value: i32): i32 {
    return helper(value);
}
```

（上面是一个**模块文件**的内容，不是能独立运行的程序。）

从外面调用没有导出的函数会被拒，错误点明是导出问题而不是拼写问题：

```text
error: module alias 'pkg' does not export function 'adjust'
```

`packages/acme/src/math.miko` 就是这个形状：私有的 `adjust`、导出的 `triple`。

### 15.4 包的查找顺序

包放在 `packages/` 下。它是**标准库根的兄弟目录**，不是相对当前工作目录。`import acme.math as pkg;` 依次查找：

```text
<标准库根>/packages/acme/src/math.miko
<标准库根>/packages/acme/math.miko
```

如果只写 `import acme;`，则查找 `packages/acme/src/main.miko` 或 `packages/acme/main.miko`。
编译器会把命名空间调用重写为内部唯一符号，所以不同模块里的私有函数名可以重复。

`<标准库根>` 是怎么找到的：从**导入者所在目录向上**逐级找名为 `stdlib` 的目录，而且该目录必须**同时**包含
`core/collections.miko` 和 `core/string.miko` 才算数。找不到就报错，**不会退化到"当前工作目录下的 stdlib"**。

所以：**不要把你自己的目录命名为 `stdlib`。** 它不会因为同名就被当成标准库；
缺那两个文件时它会被跳过，你会看到"目录明明在，导入却不生效"。

包里的函数这样用：

```miko
import acme.math as pkg;

fn main() {
    print(pkg.triple(7));
}
```

输出 `24`。

### 15.5 引擎差异看哪里

三个引擎（解释器、C++ 原生编译、自举编译器）支持的范围不同，**唯一声明处是 `docs/STDLIB_API.md`**。
本节只标注了 `import` 与 `vec<string>` 依赖这两处；其余差异（例如同一段代码在哪个引擎上不可用）
以那张表为准，本节不重复。

## 16. 作用域

函数体和 `{}` 块会形成作用域：

```miko
fn main() {
    let x = 10;
    if x > 0 {
        let y = 20;
        print(y);
    }
    print(x);
}
```

`y` 只在 `if` 的块中有效。离开块后不能再使用。

当前语义分析会检查：

- 变量是否已声明
- 同一作用域内是否重复声明
- 函数是否存在
- 函数参数个数是否匹配
- 返回值类型是否兼容
- 赋值类型是否兼容

## 17. 调试编译过程

### 17.1 查看 token

```powershell
.\build\miko.exe examples\hello.miko --debug-tokens
```

可以看到源码被词法分析成的 token。

### 17.2 查看 AST

```powershell
.\build\miko.exe examples\hello.miko --debug-ast
```

示例输出大致类似：

```text
Program
  FunctionDecl main
    BlockStmt
      LetStmt a
        IntegerExpr 10
      LetStmt b
        IntegerExpr 20
      ExprStmt
        CallExpr print
          BinaryExpr +
            VariableExpr a
            VariableExpr b
```

### 17.3 查看类型分析

```powershell
.\build\miko.exe examples\functions.miko --debug-types
```

可以看到每个函数、参数、变量和表达式推断出的类型。

## 18. 完整示例

### 18.1 函数示例

```miko
fn add(a: i32, b: i32): i32 {
    return a + b;
}

fn main() {
    let result = add(10, 20);
    print(result);
}
```

运行：

```powershell
.\build\miko.exe examples\functions.miko --run
```

输出：

```text
30
```

### 18.2 控制流示例

```miko
fn main() {
    let i = 0;
    while i < 5 {
        if i == 3 {
            print("three");
        } else {
            print(i);
        }
        i = i + 1;
    }
}
```

输出：

```text
0
1
2
three
4
```

### 18.3 类型转换示例

```miko
fn main() {
    let a: i64 = 10;
    let b: f64 = a + 2;
    let ok: bool = b;
    print(a);
    print(b);
    print(ok);
}
```

## 19. 当前已识别但未完整实现的语法

词法分析器识别 `extern`，但当前解析器、语义分析和代码生成还没有实现它：

```text
extern
```

连 `extern fn f();` 这样的声明都会报 `expected declaration`。因此现在不要在实际程序中使用 `extern`。

`import`、`pub`、`as`、`struct` 和 `enum` 都已经可用。枚举的写法：

```miko
enum Color { Red, Green, Blue }

fn name_of(c: Color): string {
    if c == Color::Red { return "red"; }
    if c == Color::Green { return "green"; }
    return "blue";
}

fn main() {
    print(name_of(Color::Red));
    print(name_of(Color::Blue));
}
```

成员用 `Color::Red` 引用，枚举可作参数类型与 `==` 比较，未知成员在编译期被拒。上面这段在解释器、
C++ 原生编译和自举编译器上输出都是 `red` / `blue`。

`else if` 也是可用的普通写法，`if` / `else if` / `else` 可以串联。

当前也还没有实现：

- 函数重载（同名的第二个 `fn` 报 `function 'f' is already declared`）
- 泛型（`vec<T>` 是内置类型，不支持用户自定义的泛型参数）
- 类
- 闭包
- 异常

## 20. 当前原生编译限制

`--compile` 当前通过 LLVM 生成 IR，然后调用 clang 链接成可执行文件。

已经验证可编译：

- `examples/hello.miko`
- `examples/functions.miko`
- `examples/control.miko`
- `examples/arrays.miko`
- `examples/array_assign.miko`
- `examples/strings_runtime.miko`
- `examples/input.miko`
- `examples/structs.miko`

当前原生编译限制：

- 需要 LLVM 构建版本：`MIKO_ENABLE_LLVM=ON`
- Windows 下需要 MSVC 生成器构建 miko 编译器
- 需要系统中能找到 clang，或用 `--clang <path>` 指定
- 字符串拼接当前支持 `string + string`，暂不支持字符串和数字自动拼接
- `input()` 单次最多读取 4096 字节
- `--emit-ir / --emit-obj / --emit-asm` 已支持真实输出，三个选项一次只能选一个

## 21. 推荐编码风格

推荐：

```miko
fn add(a: i32, b: i32): i32 {
    return a + b;
}

fn main() {
    let result = add(10, 20);
    if result > 10 {
        print(result);
    }
}
```

风格建议：

- 函数名和变量名使用小写驼峰或小写加下划线
- 每条语句以 `;` 结尾
- `if` 和 `while` 条件可以不写括号
- 公共函数参数和返回值显式标注类型
- 局部变量优先使用类型推断
- 用 `--debug-types` 检查推断是否符合预期

## 22. 常见问题

### 22.1 no compilation stage selected

原因：没有指定执行阶段。

错误示例：

```powershell
.\build\miko.exe hello.miko
```

正确写法：

```powershell
.\build\miko.exe hello.miko --run
```

或：

```powershell
.\build-vs\Release\miko.exe hello.miko --compile -o hello.exe
```

### 22.2 --compile requires LLVM support

原因：当前 `miko.exe` 没有启用 LLVM。

解决：按第 1.2 节重新构建 LLVM 版本。

### 22.3 Windows 下 LLVM 链接失败

原因通常是工具链不兼容。例如用 MinGW 去链接 MSVC 构建的 LLVM。

解决：使用 Visual Studio 生成器：

```powershell
cmake -S . -B build-vs `
  -G "Visual Studio 18 2026" `
  -A x64 `
  -DMIKO_ENABLE_LLVM=ON `
  -DLLVM_DIR="C:\Users\Administrator\env\llvm\lib\cmake\llvm"
```

### 22.4 生成 exe 时找不到 clang

解决方案一：确保 clang 在 `PATH` 中。

解决方案二：显式传入 clang 路径：

```powershell
.\build-vs\Release\miko.exe hello.miko --compile --clang "C:\Program Files\LLVM\bin\clang.exe" -o hello.exe
```

## 23. 学习路线

建议按这个顺序学习和使用 miko：

1. 写 `fn main()` 和 `print`
2. 学会 `let` 和类型推断
3. 学会 `i32 / i64 / f32 / f64 / bool / string`
4. 学会算术、比较和逻辑运算
5. 学会 `if / else`
6. 学会 `while`
7. 学会定义函数和返回值
8. 使用 `--debug-ast` 看语法树
9. 使用 `--debug-types` 看类型推断
10. 使用 LLVM 版本 `--compile -o` 生成 exe

完成这些内容后，你就能写出当前 miko 支持范围内的完整小程序。

## 24. 今天保证什么、不保证什么

前面各章讲怎么用，这一章讲**边界**：哪些是承诺，哪些是当前状态，哪些是会修的缺陷。

这里只写**今天**的事实。一份文档里混着"现在怎样"和"以后会怎样"，读者无法分辨哪句是现在 ——
那正是最难发现的一类失真。

### 24.1 三个引擎

同一份源码可以走三条路：解释器（`--run`）、C++ 前端的 LLVM 后端（`--compile`）、自举编译器的 LLVM 后端。
**三者不保证同样可用。** 哪个引擎支持什么，唯一声明处是 `docs/STDLIB_API.md` 的矩阵，
本文不复写它 —— 两份真相比没有真相更坏，因为读者不知道哪份对。

### 24.2 今天可以依赖的事

- **被收进测试的用例上，三个引擎输出一致**；不一致判失败。已知例外全部登记在 `tools/known-defects.psd1`
  并被单独计数，不算进"通过"。所以"通过"的意思是**没有已知分歧、且已知分歧有账可查**，不是"永远一致"。
- **静态错误带位置**：`error:` 之后跟 `文件:行:列`，再跟指向出错处的插入符。
- **自举编译器相邻两代收敛于固定点**：同一份 compiler 源码连续两次自举，产出逐字节相同的 IR。
  台账在 `tools/fixedpoint-ledger.json`。

### 24.3 能力边界（不是缺陷）

有些"不支持"是**决定**，不是欠账：

- `vec<T>` 在自举后端不可用 —— `docs/STDLIB_API.md` 的 P0-STD-003，路线 c：等有运行时支持再说。
- `gc_stat` 在解释器上拒绝回答 —— 解释器的字符串是 `std::string` + RAII，**没有"未回收的垃圾"这个概念**，
  给它编一组数字只会测出别的东西。

两者的共同点：**写在文档里、有理由、可以被用例证伪**。用户可以据此选引擎，而不是撞上去才发现。

### 24.4 已知缺陷（会修）

和上一类分开：这些有 owner、有清除任务，修好后对应用例转绿。在册清单以 `tools/known-defects.psd1` 为准，
成熟度与清除进度见 `docs/MATURITY.md`。

**为什么"转绿"要单独说**：台账里的用例一旦开始通过，门禁会报 `STALE-LEDGER` 并计入失败。
"它自己好了"必须被人看见并销账，不能悄悄变成"一直在通过"。
**缺陷修好和覆盖面变宽，在数字上长得一模一样** —— 台账存在的理由就是这个。

当前在册的几项（本节**只登记、不解释行为**，行为以台账和对应方案文档为准）：

- `reverse` 对多字节 UTF-8 的字节语义，方案见 `docs/REVERSE_UTF8_PLAN.md`；
- 字符串路径形式的 `import` 在自举编译器上失败；
- 同一个文件里导入两个模块时，自举编译器会丢掉后一个模块的函数体。

### 24.5 宁可拒绝不可静默错

判据只有一条：**同一个错误，拒绝比静默给出错误数据好。**
拒绝会被看见（退出码、错误文本），静默错误会流进下游，在离原因很远的地方发作。

最危险的一族是"失败了却宣布成功"：退出码 0、输出看着正常，而产物是坏的。
门禁专门盯这一类 —— `tools/known-defects.psd1` 的 `STALE-LEDGER`，以及 difftest 把
"编译期拒绝""运行时失败""产物非法"分成不同判定，都是为了不让它混进"通过"。

**本节不点名任何未修项的具体能力**：点名会把缺陷写成语言特性，那正是这一节要避免的事。

### 24.6 字符串是字节

见 §8.4。本节不复述 —— 一个事实只留一处权威。

### 24.7 包与工程组织

包的目录结构、`import` 的三种写法、查找顺序，见 §15.4。本节不复述。

### 24.8 这份文档怎么才算对

- 每条断言都应该能指向一个**可执行**的用例；
- 没有用例的断言是注释，不是保证；
- **文档和代码冲突时，以用例为准**，并开票改文档 —— 不是改用例去迁就文档。

这一条不是口号。这一轮修掉的几处失真（说枚举不可用、说没有越界检查、只列 3 个内置），
**每一条都被仓库里已有的用例反驳**。文档的可信度不来自写得完整，来自它里面的代码被执行过。
