# miko 错误模型与作用域清理契约

状态：设计契约，作为后续 `Result`、`Option`、`defer` 和标准库错误 API 的验收依据。

## 设计目标

miko 把错误分为可恢复错误、不可恢复错误和程序员错误。运行时、标准库、线程、分配器和外部函数必须使用统一的错误表示，避免通过零值、空指针和混合文本异常猜测失败原因。

## 错误分类

| 分类 | 含义 | 默认处理 | 示例 |
| --- | --- | --- | --- |
| 可恢复错误 | 调用方可以改变输入、重试或选择备用路径 | 返回 `Result::Err` | 文件不存在、网络超时、线程创建暂时失败 |
| 不可恢复错误 | 当前程序状态无法继续保持正确性 | 生成运行时失败并终止当前执行 | 栈损坏、GC 元数据损坏、内部 IR 违反约束 |
| 程序员错误 | 调用违反语言或 API 前置条件 | debug 构建提供位置和堆栈，release 构建按契约终止 | 数组越界、解锁非持有锁、重复消费一次性值 |
| 资源不存在 | 请求的路径、句柄、进程或连接不存在 | `Result::Err`，错误码为 `not_found` | 打开不存在的文件、读取已销毁句柄 |
| 权限失败 | 操作被操作系统或运行环境拒绝 | `Result::Err`，错误码为 `permission_denied` | 无权限打开文件、绑定受限端口 |
| 线程创建失败 | 系统无法创建新线程 | `Result::Err`，错误码为 `thread_create_failed` | 线程资源耗尽、系统限制 |
| 内存分配失败 | 分配器无法提供请求的内存 | `Result::Err` 或不可恢复运行时失败，取决于 API 契约 | `vec` 扩容、字符串复制、用户对象创建 |
| 外部函数失败 | C ABI、动态库或系统调用返回失败 | 转换为带来源和原始码的 `Result::Err` | C 函数返回错误码、动态库符号缺失 |

运行时错误包含稳定类别、平台错误码、可读消息和 source position。平台原始消息作为诊断字段保存，程序逻辑匹配稳定类别和错误码。

## `Result<T, E>`

`Result<T, E>` 表示操作成功或失败。

```miko
fn read_config(path: string) -> Result<string, IoError> {
    let handle = file_open(path, "rb")?;
    defer file_destroy(handle);
    return Ok(file_read(handle));
}
```

第一版契约要求：

- `Ok(value)` 携带成功值。
- `Err(error)` 携带错误值。
- `?` 只允许出现在返回 `Result` 的函数中。
- `?` 遇到 `Err` 时，先运行当前作用域和函数内所有已登记的 defer，再把错误返回给调用方。
- 错误类型必须能从被调用函数的错误类型转换为当前函数的错误类型，否则在语义分析阶段拒绝。
- 成功值和错误值都必须有静态类型。

## `Option<T>`

`Option<T>` 表示值存在或缺失，不携带失败原因。

```miko
fn find_name(id: i64) -> Option<string> {
    if id == 0 {
        return None;
    }
    return Some("miko");
}
```

第一版契约要求：

- `Some(value)` 表示值存在。
- `None` 表示值缺失。
- `Option<T>` 用于正常业务中的缺失状态。
- 权限、IO、线程和分配失败使用 `Result`，不使用 `None` 隐藏错误。
- `Option<T>` 不自动转换为 `Result<T, E>`。

## 错误传播语法

`?` 只传播错误，不捕获错误。

```miko
fn load(path: string) -> Result<string, IoError> {
    let handle = file_open(path, "rb")?;
    defer file_destroy(handle);
    let text = file_read(handle)?;
    return Ok(text);
}
```

显式匹配用于恢复和转换：

```miko
match load(path) {
    Ok(text) => print(text),
    Err(error) => print(error.message()),
}
```

第一版实现可以先支持 `if result.is_err()`、`result.unwrap_or(...)` 和显式错误返回，再加入 `?` 与 `match` 语法。语义契约保持一致。

## 错误信息格式

诊断输出采用以下结构：

```text
error[E_PERMISSION_DENIED]: cannot open 'config.toml'
 --> src/main.miko:12:18
  |
12 |     let file = file_open(path, "rb")?;
  |                  ^^^^^^^^^^^^^^^^^^^ permission denied
  = os error: 13
  = operation: file_open
  = path: config.toml
```

要求：

- `E_*` 是稳定错误码。
- `file:line:column` 是 source position。
- caret 覆盖触发错误的表达式。
- 平台诊断放入附加字段，不参与程序逻辑匹配。
- stdout 保持程序输出，诊断写入 stderr。
- 编译失败和运行时失败都使用同一基本格式。

## 堆栈信息

运行时错误携带结构化堆栈帧：

- 函数名。
- 模块名。
- 源文件。
- 行、列。
- 指令或调用位置。
- 可用时携带 DWARF 地址。

debug 构建默认打印完整堆栈。release 构建打印错误类别、消息和最小调用链，并允许通过运行时选项启用完整堆栈。堆栈收集失败不能覆盖原始错误。

## 跨线程错误传递

线程入口函数返回 `Result<(), E>` 时，线程句柄保存最终结果。`join` 返回：

```miko
Result<T, ThreadError>
```

线程函数产生的 `E` 通过线程结果容器传递给 join 调用方。线程 panic、未捕获的不可恢复错误和 runtime 崩溃分别映射为 `ThreadError::panicked`、`ThreadError::failed` 和进程级失败。

线程错误不能直接访问另一个线程的栈对象。跨线程传递的错误必须拥有自己的消息、位置和错误字段，或使用引用计数的不可变对象。

## C ABI 错误映射

C ABI 不直接返回 miko 泛型对象。每个 ABI 函数使用以下约定之一：

1. 返回值为 `int`，`0` 成功，非零为稳定 runtime 错误码，并通过线程局部 `miko_last_error()` 读取详情。
2. 返回句柄或指针，失败返回 `0` 或 `NULL`，调用 `miko_last_error_code()` 获取稳定错误码。
3. 需要返回数据和错误时使用显式 out 参数，函数返回错误码。

约定：

```c
int miko_last_error_code(void);
const char* miko_last_error_message(void);
void miko_clear_error(void);
```

C ABI 适配层负责把错误码转换为 `Result`。miko 代码不依赖平台 errno、Win32 错误值或 POSIX pthread 原始返回值。

## `defer` 作用域清理

语法：

```miko
defer file_close(handle);
defer file_destroy(handle);
```

语义：

- defer 在当前词法作用域登记。
- 作用域正常离开时执行。
- `return` 离开作用域时执行。
- `break` 和 `continue` 离开作用域时执行。
- `?` 传播错误时执行。
- 运行时错误展开当前调用链时执行已经登记的 defer。
- 同一作用域按后进先出执行，嵌套作用域先执行内层。
- defer 表达式在登记时捕获变量绑定，执行时读取其值。实现必须在规范冻结前固定这一点，并由测试覆盖。
- defer 表达式只能是无返回值或返回值被明确丢弃的调用表达式。
- defer 不允许注册新的控制流跳转。

推荐的文件模式：

```miko
let handle = file_open(path, "rb")?;
defer file_destroy(handle);
let text = file_read(handle)?;
```

## 清理策略

| 场景 | 清理动作 |
| --- | --- |
| 正常返回 | 从内层到外层执行所有 defer，然后返回值 |
| 运行时错误 | 先执行当前作用域已登记的 defer，再传播或终止 |
| 提前 `return` | 执行离开的每一层作用域的 defer |
| `break` / `continue` | 执行被离开的循环体作用域 defer |
| `?` 传播 | 等同于提前返回错误，执行 defer |
| 线程 join 失败 | 执行调用方当前作用域 defer，线程句柄仍由显式 destroy 或安全拥有者清理 |
| 多次清理 | 资源 API 必须幂等，重复 close 返回可匹配的状态，重复 destroy 由所有权规则禁止或安全忽略 |
| 清理函数失败 | 记录 cleanup error。原始错误优先保留，多个清理错误聚合到诊断上下文 |

`file_close` 和 `file_destroy` 继续分离。`file_close` 关闭底层资源并保留可查询句柄状态，`file_destroy` 释放句柄。对于拥有资源的高层类型，最终会由作用域清理自动调用 destroy。

## 实施顺序

1. 固化 runtime 错误码、线程局部错误详情和 C ABI 映射。
2. 增加 `Error`、`Result<T,E>`、`Option<T>` 的内置表示和构造器。
3. 增加显式匹配和 `is_ok`、`is_err`、`unwrap_or` 等最小操作。
4. 增加 `defer` AST 和解释器语义。
5. 让 C++ LLVM 后端和自举 LLVM 后端按相同作用域栈降低 defer。
6. 增加 `?` 错误传播。
7. 增加线程结果和跨线程错误传递。
8. 用正常返回、错误、return、break、continue、join 失败和清理失败矩阵覆盖三套引擎。

## 当前 GC 线程协议

runtime 已提供第一版线程协作协议：

```c
int miko_gc_thread_register(void);
void miko_gc_thread_unregister(void);
void miko_gc_safepoint(void);
```

已注册线程在 collector 请求停止后必须周期性调用 `miko_gc_safepoint`。collector 等待所有其他已注册线程进入 safepoint，扫描每个线程登记的栈范围，再恢复线程。未注册线程不属于 GC 托管线程，不能安全持有或访问托管对象。

当前协议已经覆盖线程栈注册、注销、协作式停止和多线程栈扫描。对象头携带可选 `MikoGcScanFn` 扫描描述，`miko_gc_mark` 会递归遍历托管字段并以 marked 位截断循环引用。寄存器保存、线程自动注册、并发分配器和移动式 GC 仍属于后续阶段。

在三套执行引擎对同一矩阵全部通过前，不把 `Result`、`Option` 或 `defer` 标记为稳定语言特性。
