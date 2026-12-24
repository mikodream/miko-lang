#pragma once

#include <array>
#include <cstddef>
#include <string>
#include <string_view>

namespace miko {

enum class BuiltinValueCategory {
    Any,
    I64,
    F64,
    Bool,
    Char,
    String,
    Array,
    Vec,
    /* T123: a declared `ptr`. Distinct from String even though both reach LLVM as `ptr`,
     * because the raw-memory builtins below refuse a String and accept only this. */
    Ptr,
    Void
};

enum class BuiltinCategory {
    Console,
    Collection,
    String,
    FileIo,
    Process,
    Random,
    Conversion,
    Math,
    Time,
    /* Reading the collector's own accounting. It is not Pure: two calls with the same
     * arguments can return different numbers, because the program kept allocating. It is
     * not Process either: nothing outside the program changes the answer. */
    Gc,
    /* T123: raw memory at a byte offset. Nothing here allocates or looks at a header. */
    Memory
};

enum class BuiltinCapability {
    Pure,
    ConsoleIo,
    FileIo,
    Process,
    Random,
    Time,
    Collection,
    Gc,
    Memory
};

enum class BuiltinLowering {
    InterpreterAndNative,
    NativeTypedRuntime,
    NativeAggregate,
    NativeIntrinsic,
    NativeHostOperation
};

struct BuiltinSpec {
    std::string_view name;
    std::size_t arity;
    std::string_view parameterCategories;
    BuiltinValueCategory returnCategory;
    BuiltinCategory category;
    BuiltinCapability capability;
    BuiltinLowering lowering;
    std::string_view behaviorContract;
};

// This is the complete source-level stage0 builtin set. Keep implementation
// helpers, the `main` entry point, LLVM intrinsics, and C ABI symbols out of
// this table. Their names are implementation details rather than Miko calls.
inline constexpr std::array<BuiltinSpec, 54> kBuiltinSpecs = {{
    {"print", 1, "any-value", BuiltinValueCategory::Void, BuiltinCategory::Console, BuiltinCapability::ConsoleIo, BuiltinLowering::NativeTypedRuntime, "printable-value rules are backend-specific"},
    {"len", 1, "string|array|vec", BuiltinValueCategory::I64, BuiltinCategory::Collection, BuiltinCapability::Collection, BuiltinLowering::NativeAggregate, "length is byte-based for strings"},
    {"input", 0, "", BuiltinValueCategory::String, BuiltinCategory::Console, BuiltinCapability::ConsoleIo, BuiltinLowering::NativeHostOperation, "reads one line from standard input"},
    {"arg_count", 0, "", BuiltinValueCategory::I64, BuiltinCategory::Process, BuiltinCapability::Process, BuiltinLowering::NativeHostOperation, "program argument view is backend-owned"},
    {"arg_at", 1, "i64", BuiltinValueCategory::String, BuiltinCategory::Process, BuiltinCapability::Process, BuiltinLowering::NativeHostOperation, "out-of-range argument is a runtime error"},
    {"char_at", 2, "string,i64", BuiltinValueCategory::Char, BuiltinCategory::String, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "index is byte-based and out of range is an error"},
    {"substring", 3, "string,i64,i64", BuiltinValueCategory::String, BuiltinCategory::String, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "negative start/length errors; native length clamp is preserved"},
    {"read_file", 1, "string", BuiltinValueCategory::String, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeHostOperation, "open/read failure is a runtime error"},
    {"run_command", 1, "string", BuiltinValueCategory::I64, BuiltinCategory::Process, BuiltinCapability::Process, BuiltinLowering::NativeHostOperation, "host command status is platform-defined"},
    {"write_file", 2, "string,string", BuiltinValueCategory::Void, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeHostOperation, "open/write failure is a runtime error"},
    {"file_open", 2, "string,string", BuiltinValueCategory::I64, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeTypedRuntime, "zero denotes an open failure"},
    {"file_read", 1, "i64", BuiltinValueCategory::String, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeTypedRuntime, "invalid handle behavior differs by backend and remains descriptive"},
    {"file_write", 2, "i64,string", BuiltinValueCategory::Bool, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeTypedRuntime, "returns false for an invalid handle"},
    {"file_close", 1, "i64", BuiltinValueCategory::Bool, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeTypedRuntime, "close result and invalid handle behavior are backend-owned"},
    {"file_is_open", 1, "i64", BuiltinValueCategory::Bool, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeTypedRuntime, "invalid handle returns false"},
    {"file_destroy", 1, "i64", BuiltinValueCategory::Void, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeTypedRuntime, "destroy releases the handle; lifecycle is backend-owned"},
    {"seed_i64", 1, "i64", BuiltinValueCategory::Void, BuiltinCategory::Random, BuiltinCapability::Random, BuiltinLowering::NativeTypedRuntime, "seed state is per backend run"},
    {"rand_i64", 0, "", BuiltinValueCategory::I64, BuiltinCategory::Random, BuiltinCapability::Random, BuiltinLowering::NativeTypedRuntime, "sequence is backend-defined but deterministic after seeding"},
    {"vec_new", 0, "", BuiltinValueCategory::Vec, BuiltinCategory::Collection, BuiltinCapability::Collection, BuiltinLowering::NativeAggregate, "element type is inferred by the caller"},
    {"vec_push", 2, "vec<T>,T", BuiltinValueCategory::Void, BuiltinCategory::Collection, BuiltinCapability::Collection, BuiltinLowering::NativeAggregate, "element type compatibility is statically checked where available"},
    {"vec_pop", 1, "vec<T>", BuiltinValueCategory::Any, BuiltinCategory::Collection, BuiltinCapability::Collection, BuiltinLowering::NativeAggregate, "empty-vector behavior is a runtime error"},
    {"vec_set", 3, "vec<T>,i64,T", BuiltinValueCategory::Void, BuiltinCategory::Collection, BuiltinCapability::Collection, BuiltinLowering::NativeAggregate, "index and element checks are backend-owned"},
    {"vec_clear", 1, "vec<T>", BuiltinValueCategory::Void, BuiltinCategory::Collection, BuiltinCapability::Collection, BuiltinLowering::NativeAggregate, "clears elements while preserving vector identity"},
    {"vec_reserve", 2, "vec<T>,i64", BuiltinValueCategory::Void, BuiltinCategory::Collection, BuiltinCapability::Collection, BuiltinLowering::NativeAggregate, "negative capacity is a runtime error"},
    /* T123 raw memory: what a collector written in Miko needs. A collector reads and
     * writes fields at byte offsets of blocks it owns, which is the one thing a managed
     * language has no operator for. Deliberately named builtins and no general
     * `ptr + i64` operator: `ptr + ptr` already means string concatenation, and
     * overloading `+` would make which of the two a reader gets depend on a type tag
     * they cannot see. Offsets are byte-granular (getelementptr i8); the first argument
     * must be a declared `ptr`, never a string. */
    {"ptr_offset", 2, "ptr,i64", BuiltinValueCategory::Ptr, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "byte-granular; a string is not a ptr"},
    {"ptr_load_i64", 2, "ptr,i64", BuiltinValueCategory::I64, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "reads eight bytes at a byte offset; alignment is the caller's"},
    {"ptr_store_i64", 3, "ptr,i64,i64", BuiltinValueCategory::Void, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "writes eight bytes at a byte offset; alignment is the caller's"},
    /* Pointer-typed fields, for the collector's own linked list. A ptr -> i64 conversion
     * would cover this in one builtin, but T88 keeps that conversion refused in both
     * directions and the refusal is load-bearing: an address a program can turn into an
     * integer is an address it can compute with. */
    {"ptr_load_ptr", 2, "ptr,i64", BuiltinValueCategory::Ptr, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "reads a pointer-sized field at a byte offset"},
    {"ptr_store_ptr", 3, "ptr,i64,ptr", BuiltinValueCategory::Void, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "writes a pointer-sized field at a byte offset"},
    /* Width-matched field access. MikoGcBlock has `int marked` at offset 24 and `int cls` at
     * 28, and a slab page's bitmap is one byte per eight granules. Writing any of those with
     * the eight-byte form lands on the neighbouring field: measured, marking a block zeroed
     * its `cls`, and the release path then handed slab memory back to the allocator. */
    {"ptr_load_i32", 2, "ptr,i64", BuiltinValueCategory::I64, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "reads four bytes at a byte offset, sign-extended"},
    {"ptr_store_i32", 3, "ptr,i64,i64", BuiltinValueCategory::Void, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "writes four bytes at a byte offset"},
    {"ptr_load_u8", 2, "ptr,i64", BuiltinValueCategory::I64, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "reads one byte at a byte offset, zero-extended"},
    {"ptr_store_u8", 3, "ptr,i64,i64", BuiltinValueCategory::Void, BuiltinCategory::Memory, BuiltinCapability::Memory, BuiltinLowering::NativeIntrinsic, "writes one byte at a byte offset"},
    {"to_string_i64", 1, "i64", BuiltinValueCategory::String, BuiltinCategory::Conversion, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "decimal representation"},
    {"to_string_f64", 1, "f64", BuiltinValueCategory::String, BuiltinCategory::Conversion, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "backend formatting precision is preserved"},
    {"to_string_bool", 1, "bool", BuiltinValueCategory::String, BuiltinCategory::Conversion, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "returns true or false"},
    {"to_string_char", 1, "char", BuiltinValueCategory::String, BuiltinCategory::Conversion, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "converts one byte to a string"},
    {"to_string_code_point", 1, "i64", BuiltinValueCategory::String, BuiltinCategory::Conversion, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "encodes one Unicode code point as UTF-8; negative, surrogate and above-maximum values are refused separately"},
    {"str_to_i64", 1, "string", BuiltinValueCategory::I64, BuiltinCategory::Conversion, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "invalid complete integer text is a runtime error"},
    {"str_to_f64", 1, "string", BuiltinValueCategory::F64, BuiltinCategory::Conversion, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "invalid complete number text is a runtime error"},
    {"str_index_of", 2, "string,string", BuiltinValueCategory::I64, BuiltinCategory::String, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "returns -1 when absent"},
    {"str_contains", 2, "string,string", BuiltinValueCategory::Bool, BuiltinCategory::String, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "equivalent to index-of result >= 0"},
    {"append_str", 2, "string,string", BuiltinValueCategory::String, BuiltinCategory::String, BuiltinCapability::Pure, BuiltinLowering::NativeTypedRuntime, "returns concatenated string"},
    {"sqrt_f64", 1, "f64", BuiltinValueCategory::F64, BuiltinCategory::Math, BuiltinCapability::Pure, BuiltinLowering::NativeIntrinsic, "IEEE/platform math behavior"},
    {"floor_f64", 1, "f64", BuiltinValueCategory::F64, BuiltinCategory::Math, BuiltinCapability::Pure, BuiltinLowering::NativeIntrinsic, "IEEE/platform math behavior"},
    {"ceil_f64", 1, "f64", BuiltinValueCategory::F64, BuiltinCategory::Math, BuiltinCapability::Pure, BuiltinLowering::NativeIntrinsic, "IEEE/platform math behavior"},
    {"round_f64", 1, "f64", BuiltinValueCategory::F64, BuiltinCategory::Math, BuiltinCapability::Pure, BuiltinLowering::NativeIntrinsic, "IEEE/platform math behavior"},
    {"f64_to_i64", 1, "f64", BuiltinValueCategory::I64, BuiltinCategory::Conversion, BuiltinCapability::Pure, BuiltinLowering::NativeIntrinsic, "conversion follows current backend semantics"},
    {"exit", 1, "i64", BuiltinValueCategory::Void, BuiltinCategory::Process, BuiltinCapability::Process, BuiltinLowering::NativeHostOperation, "terminates the host process"},
    {"eprint", 1, "string", BuiltinValueCategory::Void, BuiltinCategory::Console, BuiltinCapability::ConsoleIo, BuiltinLowering::NativeTypedRuntime, "writes to standard error"},
    {"file_exists", 1, "string", BuiltinValueCategory::Bool, BuiltinCategory::FileIo, BuiltinCapability::FileIo, BuiltinLowering::NativeHostOperation, "checks host filesystem visibility"},
    {"clock_ms", 0, "", BuiltinValueCategory::I64, BuiltinCategory::Time, BuiltinCapability::Time, BuiltinLowering::NativeHostOperation, "wall-clock epoch milliseconds"},
    {"mono_ms", 0, "", BuiltinValueCategory::I64, BuiltinCategory::Time, BuiltinCapability::Time, BuiltinLowering::NativeHostOperation, "monotonic milliseconds"},
    {"gc_stat", 1, "string", BuiltinValueCategory::I64, BuiltinCategory::Gc, BuiltinCapability::Gc, BuiltinLowering::NativeTypedRuntime, "the native collector's own counters; an unknown counter name is an error, not a zero; the interpreter has no collector and refuses instead of reporting a value about a different quantity"}
}};

static_assert(kBuiltinSpecs.size() == 54, "stage0 builtin inventory must contain exactly 54 entries");

inline const BuiltinSpec* builtinSpec(std::string_view name) {
    for (const BuiltinSpec& spec : kBuiltinSpecs) {
        if (spec.name == name) {
            return &spec;
        }
    }
    return nullptr;
}

inline const std::array<BuiltinSpec, 54>& builtinSpecs() {
    return kBuiltinSpecs;
}

inline bool isEntryFunctionName(std::string_view name) {
    return name == "main";
}

inline std::string canonicalEntryFunctionName(std::string_view name) {
    return isEntryFunctionName(name) ? "main" : std::string(name);
}

inline bool isBuiltinFunctionName(std::string_view name) {
    return builtinSpec(name) != nullptr;
}

inline std::string canonicalBuiltinName(std::string_view name) {
    return isBuiltinFunctionName(name) ? std::string(name) : std::string(name);
}

} // namespace miko
