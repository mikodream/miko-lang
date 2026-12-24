#include "miko/runtime/Interpreter.h"

#include "miko/Builtins.h"
#include "miko/StringLiterals.h"
#include "miko/NumericLiterals.h"

#include <filesystem>
#include <cmath>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <iomanip>
#include <limits>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <unordered_map>

namespace miko {

namespace {

// Trims the spaces a declared type name can carry, so `[ i64 ; 3 ]` and `[i64; 3]`
// read the same. Kept local: it exists for type spellings only, and the interpreter
// has no business owning a general-purpose string trim.
std::string trimTypeName(const std::string& text) {
    std::size_t begin = 0;
    std::size_t end = text.size();
    while (begin < end && (text[begin] == ' ' || text[begin] == '\t')) {
        ++begin;
    }
    while (end > begin && (text[end - 1] == ' ' || text[end - 1] == '\t')) {
        --end;
    }
    return text.substr(begin, end - begin);
}

} // namespace

Interpreter::Interpreter(std::ostream& out, std::vector<std::string> programArgs)
    : out_(out), programArgs_(std::move(programArgs)), rngSeed_(0x9E3779B97F4A7C15LL) {
}

bool Interpreter::run(const Program& program) {
    errors_.clear();
    functions_.clear();
    scopes_.clear();
    enums_.clear();
    structs_.clear();
    fileSlots_.clear();
    fileSlots_.resize(kFileMaxOpen);

    for (const auto& enumeration : program.enums()) {
        std::unordered_map<std::string, long long> members;
        for (std::size_t i = 0; i < enumeration->members().size(); ++i) {
            members.emplace(enumeration->members()[i], static_cast<long long>(i));
        }
        enums_.emplace(enumeration->name(), std::move(members));
    }

    // Struct field lists, for zeros of declared struct types. See zeroValueForType.
    structs_.clear();
    for (const auto& structure : program.structs()) {
        std::vector<std::pair<std::string, std::string>> fields;
        fields.reserve(structure->fields().size());
        for (const auto& field : structure->fields()) {
            fields.emplace_back(field.name(), field.type());
        }
        structs_.emplace(structure->name(), std::move(fields));
    }

    registerFunctions(program);
    if (!errors_.empty()) {
        return false;
    }

    // T105: evaluate the top-level let initializers (literal constants) before the
    // entry function runs. The interpreter has no collector; this is just a map.
    globals_.clear();
    for (const auto& global : program.globals()) {
        Value value = global->initializer() != nullptr
            ? evalExpr(*global->initializer())
            : zeroValueForType(global->explicitType());
        globals_[global->name()] = VariableInfo{std::move(value), false};
    }

    std::string entryName;
    for (const auto& function : functions_) {
        if (isEntryFunctionName(function.first)) {
            entryName = function.first;
            break;
        }
    }

    if (entryName.empty()) {
        report("entry function 'main' was not found");
        return false;
    }

    try {
        callFunction(entryName, {});
    } catch (const std::runtime_error& error) {
        report(error.what());
    }

    return errors_.empty();
}

const std::vector<std::string>& Interpreter::errors() const {
    return errors_;
}

void Interpreter::registerFunctions(const Program& program) {
    for (const auto& function : program.functions()) {
        if (functions_.find(function->name()) != functions_.end()) {
            report("function '" + function->name() + "' is already declared");
            continue;
        }
        functions_.emplace(function->name(), function.get());
    }
}

Value Interpreter::callFunction(const std::string& name, const std::vector<Value>& arguments) {
    const std::string builtinName = canonicalBuiltinName(name);

    if (builtinName == "print") {
        if (arguments.size() != 1) {
            throw std::runtime_error("print expects exactly one argument");
        }
        out_ << arguments.front().toString() << '\n';
        return Value::voidValue();
    }

    if (builtinName == "len") {
        if (arguments.size() != 1) {
            throw std::runtime_error("len expects exactly one argument");
        }
        if (arguments.front().kind() == ValueKind::String) {
            return Value::integer(static_cast<long long>(arguments.front().asString().size()));
        }
        if (arguments.front().kind() == ValueKind::Array) {
            return Value::integer(static_cast<long long>(arguments.front().asArray().size()));
        }
        if (arguments.front().kind() == ValueKind::Vec) {
            return Value::integer(static_cast<long long>(arguments.front().asVec().size()));
        }
        throw std::runtime_error("len expects a string, array, or vec");
    }

    /* The interpreter has no garbage collector: its strings are std::string with RAII
     * lifetimes, so there is no such thing here as garbage that has not been collected.
     * Refusing is the honest answer. Returning 0 or -1 would be worse than refusing,
     * because a number is swallowed by arithmetic - and a plausible-looking live_bytes
     * from the interpreter would invite a comparison against the native collector's
     * live_bytes, two different measurements sharing one name. */
    if (builtinName == "gc_stat") {
        if (arguments.size() != 1) {
            throw std::runtime_error("gc_stat expects exactly one argument");
        }
        throw std::runtime_error("gc_stat: the interpreter has no garbage collector");
    }

    if (builtinName == "input") {
        if (!arguments.empty()) {
            throw std::runtime_error("input expects no arguments");
        }
        std::string line;
        std::getline(std::cin, line);
        return Value::string(std::move(line));
    }

    if (builtinName == "arg_count") {
        if (!arguments.empty()) {
            throw std::runtime_error("arg_count expects no arguments");
        }
        return Value::integer(static_cast<long long>(programArgs_.size()));
    }

    if (builtinName == "arg_at") {
        if (arguments.size() != 1) {
            throw std::runtime_error("arg_at expects exactly one argument");
        }
        const long long index = arguments[0].asInteger();
        if (index < 0 || static_cast<std::size_t>(index) >= programArgs_.size()) {
            throw std::runtime_error("arg_at index out of range");
        }
        return Value::string(programArgs_[static_cast<std::size_t>(index)]);
    }

    if (builtinName == "char_at") {
        if (arguments.size() != 2) {
            throw std::runtime_error("char_at expects exactly two arguments");
        }
        const std::string& text = arguments[0].asString();
        const long long index = arguments[1].asInteger();
        if (index < 0 || static_cast<std::size_t>(index) >= text.size()) {
            throw std::runtime_error("char_at index out of range");
        }
        // A byte in 0..255, matching the compiled runtime. Storing the raw
        // `char` would sign-extend on targets where char is signed, turning
        // UTF-8 continuation bytes negative and breaking byte arithmetic.
        return Value::character(static_cast<unsigned char>(text[static_cast<std::size_t>(index)]));
    }

    if (builtinName == "substring") {
        if (arguments.size() != 3) {
            throw std::runtime_error("substring expects exactly three arguments");
        }
        const std::string& text = arguments[0].asString();
        const long long start = arguments[1].asInteger();
        const long long length = arguments[2].asInteger();
        if (start < 0 || length < 0) {
            throw std::runtime_error("substring start/length must be non-negative");
        }
        const std::size_t begin = static_cast<std::size_t>(start);
        const std::size_t count = static_cast<std::size_t>(length);
        if (begin > text.size()) {
            throw std::runtime_error("substring start out of range");
        }
        return Value::string(text.substr(begin, count));
    }

    if (builtinName == "read_file") {
        if (arguments.size() != 1) {
            throw std::runtime_error("read_file expects exactly one argument");
        }
        const std::string& path = arguments[0].asString();
        if (path.find('\0') != std::string::npos) {
            throw std::runtime_error("failed to open file '" + path + "'");
        }
        std::ifstream file(path, std::ios::binary);
        if (!file) {
            throw std::runtime_error("failed to open file '" + path + "'");
        }
        std::ostringstream buffer;
        buffer << file.rdbuf();
        return Value::string(buffer.str());
    }

    if (builtinName == "run_command") {
        // Runs a shell command and yields its exit status. This is what lets a
        // miko program drive a toolchain - the self-hosted compiler uses it to
        // assemble and link the IR it emits, so `miko prog.miko out\p` produces
        // an executable rather than stopping at intermediate files.
        //
        // stdio is inherited, so the child's diagnostics reach the terminal
        // instead of being swallowed by the parent.
        if (arguments.size() != 1) {
            throw std::runtime_error("run_command expects exactly one argument");
        }
        const std::string command = arguments[0].asString();
        const int status = std::system(command.c_str());
        return Value::integer(static_cast<long long>(status));
    }

    if (builtinName == "write_file") {
        if (arguments.size() != 2) {
            throw std::runtime_error("write_file expects exactly two arguments");
        }
        const std::filesystem::path outputPath(arguments[0].asString());
        if (outputPath.has_parent_path()) {
            std::filesystem::create_directories(outputPath.parent_path());
        }
        std::ofstream file(outputPath, std::ios::binary);
        if (!file) {
            throw std::runtime_error("failed to open file '" + arguments[0].asString() + "' for writing");
        }
        file << arguments[1].asString();
        if (!file) {
            throw std::runtime_error("failed to write file '" + arguments[0].asString() + "'");
        }
        return Value::voidValue();
    }

    if (builtinName == "file_open") {
        if (arguments.size() != 2) {
            throw std::runtime_error("file_open expects exactly two arguments");
        }
        const std::string mode = arguments[1].asString();
        std::ios::openmode flags = std::ios::binary;
        if (mode.find('r') != std::string::npos) { flags |= std::ios::in; }
        if (mode.find('w') != std::string::npos) { flags |= std::ios::out | std::ios::trunc; }
        if (mode.find('a') != std::string::npos) { flags |= std::ios::out | std::ios::app; }
        if (mode.find('+') != std::string::npos) { flags |= std::ios::in | std::ios::out; }
        auto file = std::make_unique<std::fstream>(arguments[0].asString(), flags);
        if (!*file) {
            return Value::integer(0);
        }
        const unsigned index = allocateFileSlot(std::move(file));
        if (index == kFileNoSlot) {
            /* Every slot is taken, or every spare slot has burned through its
             * generation. A null handle is the answer a failed open already gives, so
             * the caller cannot tell this from "the OS refused" - both mean no file. */
            return Value::integer(0);
        }
        return Value::integer(makeFileToken(index, fileSlots_[index].gen));
    }

    if (builtinName == "file_read") {
        if (arguments.size() != 1) {
            throw std::runtime_error("file_read expects exactly one argument");
        }
        const unsigned index = resolveFileHandle(arguments[0].asInteger(), "file_read");
        if (index == kFileNoSlot) {
            return Value::string("");
        }
        std::ostringstream buffer;
        buffer << fileSlots_[index].file->rdbuf();
        return Value::string(buffer.str());
    }

    if (builtinName == "file_write") {
        if (arguments.size() != 2) {
            throw std::runtime_error("file_write expects exactly two arguments");
        }
        const unsigned index = resolveFileHandle(arguments[0].asInteger(), "file_write");
        if (index == kFileNoSlot) {
            return Value::boolean(false);
        }
        std::fstream& stream = *fileSlots_[index].file;
        stream << arguments[1].asString();
        return Value::boolean(static_cast<bool>(stream));
    }

    if (builtinName == "file_close") {
        if (arguments.size() != 1) {
            throw std::runtime_error("file_close expects exactly one argument");
        }
        const unsigned index = resolveFileHandle(arguments[0].asInteger(), "file_close");
        if (index == kFileNoSlot) {
            return Value::boolean(false);
        }
        /* Closing keeps the handle valid: is_open goes false, and a second close
         * reports false rather than failing. */
        std::fstream& stream = *fileSlots_[index].file;
        stream.close();
        return Value::boolean(!stream.is_open());
    }

    if (builtinName == "file_is_open") {
        if (arguments.size() != 1) {
            throw std::runtime_error("file_is_open expects exactly one argument");
        }
        const unsigned index = resolveFileHandle(arguments[0].asInteger(), "file_is_open");
        if (index == kFileNoSlot) {
            return Value::boolean(false);
        }
        return Value::boolean(fileSlots_[index].file->is_open());
    }

    if (builtinName == "file_destroy") {
        if (arguments.size() != 1) {
            throw std::runtime_error("file_destroy expects exactly one argument");
        }
        retireFileHandle(arguments[0].asInteger(), "file_destroy");
        return Value::voidValue();
    }

    if (builtinName == "seed_i64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("seed_i64 expects exactly one argument");
        }
        rngSeed_ = arguments[0].asInteger();
        return Value::voidValue();
    }

    if (builtinName == "rand_i64") {
        // SplitMix64: high-quality, dependency-free PRNG. The seed advances
        // on every call, so repeated calls within a single run produce a
        // different value (no fixed point).
        //
        // The state word is unsigned on purpose: the mixing shifts have to be
        // logical, matching the LLVM `lshr` that NativeCompiler emits and the
        // runtime's miko_rand_i64. Shifting a signed long long would be an
        // arithmetic shift for negative states, which is why this engine used
        // to disagree with the two compiled backends.
        unsigned long long state = static_cast<unsigned long long>(rngSeed_);
        state += 0x9E3779B97F4A7C15ULL;
        rngSeed_ = static_cast<long long>(state);
        unsigned long long z = state;
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
        z = (z ^ (z >> 27)) * 0x94D049BB13511EF9ULL;
        z = z ^ (z >> 31);
        return Value::integer(static_cast<long long>(z));
    }

    if (builtinName == "vec_new") {
        if (!arguments.empty()) {
            throw std::runtime_error("vec_new expects no arguments");
        }
        return Value::vec();
    }

    if (builtinName == "vec_push") {
        if (arguments.size() != 2) {
            throw std::runtime_error("vec_push expects exactly two arguments");
        }
        // Copy the Value handle (shares storage); mutate through the copy.
        Value target = arguments[0];
        target.asVec().push_back(arguments[1]);
        return Value::voidValue();
    }

    if (builtinName == "vec_pop") {
        if (arguments.size() != 1) {
            throw std::runtime_error("vec_pop expects exactly one argument");
        }
        Value target = arguments[0];
        auto& elements = target.asVec();
        if (elements.empty()) {
            throw std::runtime_error("vec_pop from empty vec");
        }
        Value last = elements.back();
        elements.pop_back();
        return last;
    }

    if (builtinName == "vec_set") {
        if (arguments.size() != 3) {
            throw std::runtime_error("vec_set expects exactly three arguments");
        }
        Value target = arguments[0];
        auto& elements = target.asVec();
        const long long index = arguments[1].asInteger();
        if (index < 0 || static_cast<std::size_t>(index) >= elements.size()) {
            throw std::runtime_error("vec index out of bounds");
        }
        elements[static_cast<std::size_t>(index)] = arguments[2];
        return Value::voidValue();
    }

    if (builtinName == "vec_clear") {
        if (arguments.size() != 1) {
            throw std::runtime_error("vec_clear expects exactly one argument");
        }
        Value target = arguments[0];
        target.asVec().clear();
        return Value::voidValue();
    }

    if (builtinName == "vec_reserve") {
        if (arguments.size() != 2) {
            throw std::runtime_error("vec_reserve expects exactly two arguments");
        }
        const long long capacity = arguments[1].asInteger();
        if (capacity < 0) {
            throw std::runtime_error("vec_reserve capacity must be non-negative");
        }
        Value target = arguments[0];
        target.asVec().reserve(static_cast<std::size_t>(capacity));
        return Value::voidValue();
    }

    if (builtinName == "to_string_i64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("to_string_i64 expects exactly one argument");
        }
        return Value::string(std::to_string(arguments[0].asInteger()));
    }

    if (builtinName == "to_string_f64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("to_string_f64 expects exactly one argument");
        }
        std::ostringstream out;
        out << std::setprecision(12) << arguments[0].asFloat();
        return Value::string(out.str());
    }

    if (builtinName == "to_string_bool") {
        if (arguments.size() != 1) {
            throw std::runtime_error("to_string_bool expects exactly one argument");
        }
        return Value::string(arguments[0].asBool() ? "true" : "false");
    }

    if (builtinName == "to_string_char") {
        if (arguments.size() != 1) {
            throw std::runtime_error("to_string_char expects exactly one argument");
        }
        const long long code = arguments[0].asInteger();
        if (code < 0 || code > 255) {
            throw std::runtime_error("to_string_char code out of range");
        }
        return Value::string(std::string(1, static_cast<char>(code)));
    }

    if (builtinName == "to_string_code_point") {
        if (arguments.size() != 1) {
            throw std::runtime_error("to_string_code_point expects exactly one argument");
        }
        const long long value = arguments[0].asInteger();
        /* The three refusals are separate conditions with separate messages,
         * matching runtime/miko_runtime.c byte for byte. Surrogate is not "out of
         * range": it is inside Unicode but reserved and not encodable in UTF-8.
         * Negative is not a code point at all. 0xFFFF is not a surrogate. */
        if (value < 0) {
            throw std::runtime_error("to_string_code_point: negative code point "
                                     + std::to_string(value) + " is not a code point");
        }
        if (value >= 0xD800 && value <= 0xDFFF) {
            std::ostringstream out;
            out << "to_string_code_point: surrogate code point " << value << " (U+"
                << std::uppercase << std::hex << std::setw(4) << std::setfill('0') << value
                << ") is not encodable as UTF-8";
            throw std::runtime_error(out.str());
        }
        if (value > 0x10FFFF) {
            throw std::runtime_error("to_string_code_point: code point "
                                     + std::to_string(value)
                                     + " is out of range: above the Unicode maximum U+10FFFF (1114111)");
        }
        std::string text;
        if (value <= 0x7F) {
            text.push_back(static_cast<char>(value));
        } else if (value <= 0x7FF) {
            text.push_back(static_cast<char>(0xC0 | (value >> 6)));
            text.push_back(static_cast<char>(0x80 | (value & 0x3F)));
        } else if (value <= 0xFFFF) {
            text.push_back(static_cast<char>(0xE0 | (value >> 12)));
            text.push_back(static_cast<char>(0x80 | ((value >> 6) & 0x3F)));
            text.push_back(static_cast<char>(0x80 | (value & 0x3F)));
        } else {
            text.push_back(static_cast<char>(0xF0 | (value >> 18)));
            text.push_back(static_cast<char>(0x80 | ((value >> 12) & 0x3F)));
            text.push_back(static_cast<char>(0x80 | ((value >> 6) & 0x3F)));
            text.push_back(static_cast<char>(0x80 | (value & 0x3F)));
        }
        return Value::string(text);
    }

    if (builtinName == "str_to_i64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("str_to_i64 expects exactly one argument");
        }
        const std::string& text = arguments[0].asString();
        try {
            std::size_t consumed = 0;
            const long long value = std::stoll(text, &consumed);
            if (consumed != text.size()) {
                throw std::invalid_argument("trailing characters");
            }
            return Value::integer(value);
        } catch (const std::exception&) {
            throw std::runtime_error("invalid integer '" + text + "'");
        }
    }

    if (builtinName == "str_to_f64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("str_to_f64 expects exactly one argument");
        }
        const std::string& text = arguments[0].asString();
        try {
            std::size_t consumed = 0;
            const double value = std::stod(text, &consumed);
            if (consumed != text.size()) {
                throw std::invalid_argument("trailing characters");
            }
            return Value::floating(value);
        } catch (const std::exception&) {
            throw std::runtime_error("invalid number '" + text + "'");
        }
    }

    if (builtinName == "str_index_of") {
        if (arguments.size() != 2) {
            throw std::runtime_error("str_index_of expects exactly two arguments");
        }
        const std::string& text = arguments[0].asString();
        const std::string& needle = arguments[1].asString();
        const std::size_t found = text.find(needle);
        if (found == std::string::npos) {
            return Value::integer(-1);
        }
        return Value::integer(static_cast<long long>(found));
    }

    if (builtinName == "str_contains") {
        if (arguments.size() != 2) {
            throw std::runtime_error("str_contains expects exactly two arguments");
        }
        return Value::boolean(arguments[0].asString().find(arguments[1].asString()) != std::string::npos);
    }

    if (builtinName == "append_str") {
        if (arguments.size() != 2) {
            throw std::runtime_error("append_str expects exactly two arguments");
        }
        // Same observable result as `a + b`. The compiled backends may reuse the
        // left buffer in place, which the interpreter does not need to imitate:
        // that is an allocation strategy, not part of the meaning.
        return Value::string(arguments[0].asString() + arguments[1].asString());
    }

    if (builtinName == "sqrt_f64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("sqrt_f64 expects exactly one argument");
        }
        return Value::floating(std::sqrt(arguments[0].asFloat()));
    }

    if (builtinName == "floor_f64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("floor_f64 expects exactly one argument");
        }
        return Value::floating(std::floor(arguments[0].asFloat()));
    }

    if (builtinName == "ceil_f64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("ceil_f64 expects exactly one argument");
        }
        return Value::floating(std::ceil(arguments[0].asFloat()));
    }

    if (builtinName == "round_f64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("round_f64 expects exactly one argument");
        }
        return Value::floating(std::round(arguments[0].asFloat()));
    }

    if (builtinName == "f64_to_i64") {
        if (arguments.size() != 1) {
            throw std::runtime_error("f64_to_i64 expects exactly one argument");
        }
        return Value::integer(static_cast<long long>(arguments[0].asFloat()));
    }

    if (builtinName == "exit") {
        if (arguments.size() != 1) {
            throw std::runtime_error("exit expects exactly one argument");
        }
        out_.flush();
        std::exit(static_cast<int>(arguments[0].asInteger()));
    }

    if (builtinName == "eprint") {
        if (arguments.size() != 1) {
            throw std::runtime_error("eprint expects exactly one argument");
        }
        std::cerr << arguments[0].toString() << '\n';
        return Value::voidValue();
    }

    if (builtinName == "file_exists") {
        if (arguments.size() != 1) {
            throw std::runtime_error("file_exists expects exactly one argument");
        }
        const std::string& path = arguments[0].asString();
        // Native C ABI paths terminate at NUL; reject that unrepresentable path
        // rather than asking the host about a different prefix path.
        if (path.find('\0') != std::string::npos) {
            return Value::boolean(false);
        }
        std::error_code error;
        const bool exists = std::filesystem::exists(path, error);
        return Value::boolean(exists);
    }

    if (builtinName == "clock_ms") {
        // Milliseconds since the Unix epoch (wall clock, the analog of
        // System.currentTimeMillis()).
        if (!arguments.empty()) {
            throw std::runtime_error("clock_ms expects no arguments");
        }
        const auto now = std::chrono::time_point_cast<std::chrono::milliseconds>(std::chrono::system_clock::now());
        return Value::integer(static_cast<long long>(now.time_since_epoch().count()));
    }

    if (builtinName == "mono_ms") {
        // Monotonic clock in milliseconds; immune to system clock
        // adjustments, so it is the right primitive for measuring elapsed
        // time (e.g. how long a self-compile took).
        if (!arguments.empty()) {
            throw std::runtime_error("mono_ms expects no arguments");
        }
        const auto now = std::chrono::time_point_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now());
        return Value::integer(static_cast<long long>(now.time_since_epoch().count()));
    }

    // T123: the interpreter has no raw memory. It refuses by NAME, not as an unknown
    // function - a tree walker that said "unknown function 'ptr_offset'" would send the
    // reader looking for a typo in a call that is spelled correctly, and this project has
    // already paid for that shape of wrong reason (T88 §2.1: `&x` was refused for the
    // wrong reason on one engine). `gc_stat` refuses the same way for the same cause.
    if (name == "ptr_offset" || name == "ptr_load_i64" || name == "ptr_store_i64"
        || name == "ptr_load_ptr" || name == "ptr_store_ptr"
        || name == "ptr_load_i32" || name == "ptr_store_i32"
        || name == "ptr_load_u8" || name == "ptr_store_u8") {
        throw std::runtime_error(name + " has no interpreter implementation: the interpreter has no raw memory, "
                                 "and reporting a value about a different quantity would be worse than refusing");
    }

    const auto it = functions_.find(name);
    if (it == functions_.end()) {
        throw std::runtime_error("unknown function '" + name + "'");
    }

    const FunctionDecl& function = *it->second;
    if (arguments.size() != function.parameters().size()) {
        throw std::runtime_error("function '" + name + "' called with wrong number of arguments");
    }

    pushScope();
    for (std::size_t i = 0; i < arguments.size(); ++i) {
        declareVariable(function.parameters()[i].name(), arguments[i]);
    }

    try {
        executeBlock(function.body(), false);
    } catch (const ReturnSignal& signal) {
        popScope();
        return signal.value;
    }

    popScope();
    return Value::voidValue();
}

void Interpreter::executeBlock(const BlockStmt& block, bool createScope) {
    if (createScope) {
        pushScope();
    }

    try {
        for (const auto& statement : block.statements()) {
            executeStmt(*statement);
        }
    } catch (...) {
        if (createScope) {
            popScope();
        }
        throw;
    }

    if (createScope) {
        popScope();
    }
}

void Interpreter::executeStmt(const Stmt& statement) {
    if (const auto* let = dynamic_cast<const LetStmt*>(&statement)) {
        if (let->initializer()) {
            Value value = evalExpr(*let->initializer());
            declareVariable(let->name(), value, let->isConst());
        } else {
            // A declaration with no initialiser is zeroed, in the type it declared.
            //
            // This used to declare a valueless `void` for every type except `vec<...>`,
            // so `let w: [i64; 3];` bound a value that was not an array: the first
            // `w[0] = 11` threw "value is not an array" and the program could not run
            // at all. The two compiler backends disagreed with that - and with each
            // other - so the same source produced three behaviours:
            //
            //   interp : runtime error "value is not an array"
            //   cpp    : 11 / 22 / 33      (correct)
            //   self   : 33 / 33 / 33      (all three stores went through one slot)
            //
            // The zero is a decision, not a leftover: see undefined_default_for in
            // compiler/codegen_ll.miko for why "undefined" is not an option that any
            // test could distinguish from zero. `vec` keeps its own empty value
            // because it is a handle with a length, not a buffer of N elements.
            declareVariable(let->name(), zeroValueForType(let->explicitType()), let->isConst());
        }
        return;
    }

    if (const auto* assign = dynamic_cast<const AssignStmt*>(&statement)) {
        if (!assignVariable(assign->name(), evalExpr(assign->value()))) {
            throw std::runtime_error("undefined variable '" + assign->name() + "'");
        }
        return;
    }

    if (const auto* assign = dynamic_cast<const IndexAssignStmt*>(&statement)) {
        if (!assignArrayElement(assign->name(), evalExpr(assign->index()).asInteger(), evalExpr(assign->value()))) {
            throw std::runtime_error("undefined variable '" + assign->name() + "'");
        }
        return;
    }

    if (const auto* exprStmt = dynamic_cast<const ExprStmt*>(&statement)) {
        (void)evalExpr(exprStmt->expression());
        return;
    }

    if (const auto* returnStmt = dynamic_cast<const ReturnStmt*>(&statement)) {
        throw ReturnSignal{returnStmt->value() ? evalExpr(*returnStmt->value()) : Value::voidValue()};
    }

    if (const auto* block = dynamic_cast<const BlockStmt*>(&statement)) {
        executeBlock(*block);
        return;
    }

    if (const auto* ifStmt = dynamic_cast<const IfStmt*>(&statement)) {
        if (evalExpr(ifStmt->condition()).asBool()) {
            executeBlock(ifStmt->thenBlock());
        } else if (const BlockStmt* elseBlock = ifStmt->elseBlock()) {
            executeBlock(*elseBlock);
        }
        return;
    }

    if (const auto* whileStmt = dynamic_cast<const WhileStmt*>(&statement)) {
        while (evalExpr(whileStmt->condition()).asBool()) {
            try {
                executeBlock(whileStmt->body());
            } catch (const ContinueSignal&) {
                continue;
            } catch (const BreakSignal&) {
                break;
            }
        }
        return;
    }

    if (const auto* forStmt = dynamic_cast<const ForStmt*>(&statement)) {
        pushScope();
        try {
            if (const Stmt* initializer = forStmt->initializer()) {
                executeStmt(*initializer);
            }

            while (!forStmt->condition() || evalExpr(*forStmt->condition()).asBool()) {
                try {
                    executeBlock(forStmt->body());
                } catch (const ContinueSignal&) {
                } catch (const BreakSignal&) {
                    break;
                }

                if (const Stmt* increment = forStmt->increment()) {
                    executeStmt(*increment);
                }
            }
        } catch (...) {
            popScope();
            throw;
        }
        popScope();
        return;
    }

    if (dynamic_cast<const BreakStmt*>(&statement)) {
        throw BreakSignal{};
    }

    if (dynamic_cast<const ContinueStmt*>(&statement)) {
        throw ContinueSignal{};
    }

    throw std::runtime_error("unknown statement node");
}

// T117d: the one unary rule, used by the operand-spine loop in evalExpr. Keep
// the T55 i32 wrap here: the width comes from the node Sema annotated, not from
// the interpreter guessing a type.
Value Interpreter::applyUnary(const UnaryExpr& unary, const Value& operand) {
    if (unary.op() == "!") {
        return Value::boolean(!operand.asBool());
    }
    if (unary.op() == "-") {
        if (operand.isFloat()) {
            return Value::floating(-operand.asFloat());
        }
        // T55 S6: `-min` where min is an i32 -2147483648 is 2147483648, which does
        // not fit in i32 and has to wrap back to -2147483648. Case 64's `neg=` line
        // is precisely this, and it is the operation inside abs_i32, so leaving it
        // at 64 bits would hand T52 a value outside its own type's range.
        const long long negated = -operand.asInteger();
        if (unary.resultTypeName() == "i32") {
            return Value::integer(static_cast<long long>(static_cast<std::int32_t>(static_cast<std::uint32_t>(negated))));
        }
        return Value::integer(negated);
    }
    throw std::runtime_error("unsupported unary operator '" + unary.op() + "'");
}

// T117e / T117f: the one index rule and the one field rule, used by the access-spine
// loop in evalExpr. Both take the target ALREADY evaluated; the index operand is
// evaluated inside applyIndex, so the side-effect order of a chain is the same as the
// recursive code's (target, then index, innermost level first).
Value Interpreter::applyIndex(const IndexExpr& index, const Value& target) {
    const long long elementIndex = evalExpr(index.index()).asInteger();
    if (target.kind() == ValueKind::Vec) {
        const auto& elements = target.asVec();
        if (elementIndex < 0 || static_cast<std::size_t>(elementIndex) >= elements.size()) {
            throw std::runtime_error("vec index out of bounds");
        }
        return elements[static_cast<std::size_t>(elementIndex)];
    }
    const auto& elements = target.asArray();
    if (elementIndex < 0 || static_cast<std::size_t>(elementIndex) >= elements.size()) {
        throw std::runtime_error("array index out of bounds");
    }
    return elements[static_cast<std::size_t>(elementIndex)];
}

Value Interpreter::applyField(const FieldAccessExpr& field, const Value& target) {
    const auto& fields = target.asStructFields();
    const auto found = fields.find(field.field());
    if (found == fields.end()) {
        throw std::runtime_error("struct '" + target.structTypeName() + "' has no field '" + field.field() + "'");
    }
    return found->second;
}

Value Interpreter::evalExpr(const Expr& expression) {
    if (const auto* integer = dynamic_cast<const IntegerExpr*>(&expression)) {
        return Value::integer(parseIntegerLiteral(integer->value()));
    }

    if (const auto* floating = dynamic_cast<const FloatExpr*>(&expression)) {
        return Value::floating(parseFloatLiteral(floating->value()));
    }

    if (const auto* string = dynamic_cast<const StringExpr*>(&expression)) {
        return Value::string(unquoteString(string->value()));
    }

    if (const auto* character = dynamic_cast<const CharExpr*>(&expression)) {
        return Value::character(unquoteChar(character->value()));
    }

    if (const auto* boolean = dynamic_cast<const BoolExpr*>(&expression)) {
        return Value::boolean(boolean->value());
    }

    if (const auto* unary = dynamic_cast<const UnaryExpr*>(&expression)) {
        std::vector<const UnaryExpr*> spine;
        const Expr* cursor = &expression;
        while (const auto* inner = dynamic_cast<const UnaryExpr*>(cursor)) {
            spine.push_back(inner);
            cursor = &inner->operand();
        }
        Value accumulator = evalExpr(*cursor);
        for (std::size_t index = spine.size(); index-- > 0;) {
            accumulator = applyUnary(*spine[index], accumulator);
        }
        return accumulator;
    }

    if (const auto* array = dynamic_cast<const ArrayExpr*>(&expression)) {
        std::vector<Value> elements;
        elements.reserve(array->elements().size());
        for (const auto& element : array->elements()) {
            elements.push_back(evalExpr(*element));
        }
        return Value::array(std::move(elements));
    }

    // T117e / T117f: an index or field chain is walked, not recursed.
    //
    // Both kinds continue through `target`, and a chain can cross them
    // (`c.a[0][0]...`), so one walk handles both - a fix for a single kind would
    // leave one recursive frame per level of the other. The innermost target is
    // evaluated once, then each level from the inside out applies its own rule.
    if (dynamic_cast<const IndexExpr*>(&expression) || dynamic_cast<const FieldAccessExpr*>(&expression)) {
        struct AccessLevel {
            const IndexExpr* index;
            const FieldAccessExpr* field;
        };
        std::vector<AccessLevel> spine;
        const Expr* cursor = &expression;
        for (;;) {
            if (const auto* inner = dynamic_cast<const IndexExpr*>(cursor)) {
                spine.push_back({inner, nullptr});
                cursor = &inner->target();
                continue;
            }
            if (const auto* inner = dynamic_cast<const FieldAccessExpr*>(cursor)) {
                spine.push_back({nullptr, inner});
                cursor = &inner->target();
                continue;
            }
            break;
        }

        Value accumulator = evalExpr(*cursor);
        for (std::size_t index = spine.size(); index-- > 0;) {
            const AccessLevel& level = spine[index];
            accumulator = (level.index != nullptr) ? applyIndex(*level.index, accumulator)
                                                   : applyField(*level.field, accumulator);
        }
        return accumulator;
    }

    if (const auto* literal = dynamic_cast<const StructLiteralExpr*>(&expression)) {
        std::unordered_map<std::string, Value> fields;
        for (const auto& field : literal->fields()) {
            fields[field.first] = evalExpr(*field.second);
        }
        return Value::structure(literal->typeName(), std::move(fields));
    }

    if (const auto* variable = dynamic_cast<const VariableExpr*>(&expression)) {
        const std::string& name = variable->name();
        const std::size_t separator = name.find("::");
        if (separator != std::string::npos) {
            const std::string enumName = name.substr(0, separator);
            const std::string memberName = name.substr(separator + 2);
            const auto foundEnum = enums_.find(enumName);
            if (foundEnum == enums_.end()) {
                throw std::runtime_error("unknown enum '" + enumName + "'");
            }
            const auto foundMember = foundEnum->second.find(memberName);
            if (foundMember == foundEnum->second.end()) {
                throw std::runtime_error("enum '" + enumName + "' has no member '" + memberName + "'");
            }
            return Value::integer(foundMember->second);
        }
        return lookupVariable(name);
    }

    if (const auto* binary = dynamic_cast<const BinaryExpr*>(&expression)) {
        if (binary->op() == "&&") {
            Value left = evalExpr(binary->left());
            return Value::boolean(left.asBool() && evalExpr(binary->right()).asBool());
        }
        if (binary->op() == "||") {
            Value left = evalExpr(binary->left());
            return Value::boolean(left.asBool() || evalExpr(binary->right()).asBool());
        }
        return applyBinary(binary->op(), evalExpr(binary->left()), evalExpr(binary->right()),
                           binary->resultTypeName());
    }

    if (const auto* call = dynamic_cast<const CallExpr*>(&expression)) {
        std::vector<Value> arguments;
        arguments.reserve(call->arguments().size());
        for (const auto& argument : call->arguments()) {
            arguments.push_back(evalExpr(*argument));
        }
        return callFunction(call->callee(), arguments);
    }

    throw std::runtime_error("unknown expression node");
}

void Interpreter::pushScope() {
    scopes_.emplace_back();
}

void Interpreter::popScope() {
    scopes_.pop_back();
}

void Interpreter::declareVariable(const std::string& name, Value value, bool isConst) {
    scopes_.back()[name] = VariableInfo{std::move(value), isConst};
}

bool Interpreter::assignVariable(const std::string& name, Value value) {
    for (auto scope = scopes_.rbegin(); scope != scopes_.rend(); ++scope) {
        auto it = scope->find(name);
        if (it != scope->end()) {
            if (it->second.isConst) {
                throw std::runtime_error("cannot assign to const variable '" + name + "'");
            }
            it->second.value = std::move(value);
            return true;
        }
    }
    auto global = globals_.find(name);
    if (global != globals_.end()) {
        global->second.value = std::move(value);
        return true;
    }
    return false;
}

bool Interpreter::assignArrayElement(const std::string& name, long long index, Value value) {
    for (auto scope = scopes_.rbegin(); scope != scopes_.rend(); ++scope) {
        auto it = scope->find(name);
        if (it != scope->end()) {
            if (it->second.isConst) {
                throw std::runtime_error("cannot assign to const array variable '" + name + "'");
            }
            if (it->second.value.kind() == ValueKind::Vec) {
                auto& elements = it->second.value.asVec();
                if (index < 0 || static_cast<std::size_t>(index) >= elements.size()) {
                    throw std::runtime_error("vec index out of bounds");
                }
                elements[static_cast<std::size_t>(index)] = std::move(value);
                return true;
            }
            auto& elements = it->second.value.asArray();
            if (index < 0 || static_cast<std::size_t>(index) >= elements.size()) {
                throw std::runtime_error("array index out of bounds");
            }
            elements[static_cast<std::size_t>(index)] = std::move(value);
            return true;
        }
    }
    return false;
}

// The zero of a declared type, for a `let` that supplies no initialiser.//
// This is the interpreter's half of a three-engine agreement. Before it existed the
// three engines answered `let w: [i64; 3];` three different ways - a runtime error
// here, the right numbers on cpp, and the last element three times on self - because
// each engine invented its own answer for a shape the specification never named.
//
// Every type in the language has exactly one zero:
//   i32 / i64 / byte / char  -> 0
//   f32 / f64                -> 0.0
//   bool                     -> false
//   string                   -> ""
//   [T; N]                   -> N zeros of T
//   struct                   -> every field zeroed
//   vec<T>                   -> empty (length 0), as it already was
//
// Returning `void` for a spelling this function does not recognise keeps the old
// behaviour rather than guessing: a wrong guess here would be a silent value, and an
// unrecognised type name is a front-end problem, not an initialisation policy.
Value Interpreter::zeroValueForType(const std::string& typeName) const {
    if (typeName == "i32" || typeName == "i64" || typeName == "byte") {
        return Value::integer(0);
    }
    if (typeName == "char") {
        return Value::character('\0');
    }
    if (typeName == "f32" || typeName == "f64") {
        return Value::floating(0.0);
    }
    if (typeName == "bool") {
        return Value::boolean(false);
    }
    if (typeName == "string") {
        return Value::string("");
    }
    if (typeName.rfind("vec<", 0) == 0) {
        return Value::vec();
    }

    // `[T; N]`: N zeros of the element type. The count is parsed here rather than
    // taken from a Value because a declared array has no value yet - that is the
    // whole point of the declaration.
    if (!typeName.empty() && typeName.front() == '[' && typeName.back() == ']') {
        const auto semicolon = typeName.rfind(';');
        if (semicolon == std::string::npos) {
            return Value::voidValue();
        }
        const std::string elementName = trimTypeName(typeName.substr(1, semicolon - 1));
        const std::string countText = trimTypeName(typeName.substr(semicolon + 1,
                                                                   typeName.size() - semicolon - 2));
        long long count = 0;
        try {
            std::size_t consumed = 0;
            count = std::stoll(countText, &consumed);
            if (consumed != countText.size()) {
                return Value::voidValue();
            }
        } catch (const std::exception&) {
            return Value::voidValue();
        }
        if (count < 0) {
            return Value::voidValue();
        }
        Value element = zeroValueForType(elementName);
        if (element.isVoid()) {
            return Value::voidValue();
        }
        return Value::array(std::vector<Value>(static_cast<std::size_t>(count), element));
    }

    // A declared struct: zero every field it declares, in its field's type, so a
    // struct with no initialiser has the same shape a literal would have produced.
    const auto structure = structs_.find(typeName);
    if (structure != structs_.end()) {
        std::unordered_map<std::string, Value> fields;
        for (const auto& field : structure->second) {
            fields.emplace(field.first, zeroValueForType(field.second));
        }
        return Value::structure(typeName, std::move(fields));
    }

    return Value::voidValue();
}

Value Interpreter::lookupVariable(const std::string& name) const {
    for (auto scope = scopes_.rbegin(); scope != scopes_.rend(); ++scope) {
        auto it = scope->find(name);
        if (it != scope->end()) {
            return it->second.value;
        }
    }
    const auto global = globals_.find(name);
    if (global != globals_.end()) {
        return global->second.value;
    }
    throw std::runtime_error("undefined variable '" + name + "'");
}

namespace {

/* One diagnostic body for every rejected file handle, formatted to match the native
 * runtime byte for byte: miko_file_handle_fail in runtime/miko_runtime.c builds
 * "<op>: file handle 0x<hex> <reason>" and miko_runtime_fail prefixes "error: ". This
 * driver prefixes the same "error: " (src/main.cpp prints "error: " + message), so
 * throwing the body is enough to produce an identical line. There is no source
 * location on it yet: the native side has no `where` text to pass, and writing one
 * here only would make the two engines disagree. */
void throwFileHandleError(const char* op, long long handle, const char* reason) {
    std::ostringstream message;
    message << op << ": file handle 0x" << std::hex
            << static_cast<unsigned long long>(handle) << ' ' << reason;
    throw std::runtime_error(message.str());
}

}  // namespace

long long Interpreter::makeFileToken(unsigned index, unsigned long long gen) {
    /* Both halves are cast before shifting: a generation past 2^47 sets the i64's sign
     * bit, and the shifts have to stay defined for that case even though reaching it
     * takes 2^47 destroys of one slot. */
    return static_cast<long long>((gen << kFileIndexBits) | static_cast<unsigned long long>(index));
}

unsigned Interpreter::resolveFileHandle(long long handle, const char* op) {
    static_assert(kFileIndexBits + kFileGenBits == 64, "token must fill exactly 64 bits");
    static_assert(kFileMaxOpen < (1ULL << kFileIndexBits),
                  "index field must exceed MAX_OPEN so out-of-range stays reachable");
    if (handle == 0) {
        return kFileNoSlot;
    }
    const unsigned long long raw = static_cast<unsigned long long>(handle);
    const unsigned index = static_cast<unsigned>(raw & ((1ULL << kFileIndexBits) - 1ULL));
    const unsigned long long gen = raw >> kFileIndexBits;
    /* Checked before indexing: a forged or corrupt handle must not walk off the table.
     * Reachable because kFileMaxOpen is smaller than the index field - if the two were
     * equal this branch could never be taken and would be dead code. */
    if (index >= kFileMaxOpen) {
        throwFileHandleError(op, handle, "out of range");
    }
    /* run() sizes the table before any builtin can execute, so this cannot fire today.
     * It is here because the alternative failure mode is indexing an empty vector:
     * "never allocated" is the correct answer for a slot the table does not have, and
     * saying that is better than reading memory that is not there. */
    if (index >= fileSlots_.size()) {
        throwFileHandleError(op, handle, "never allocated");
    }
    const FileSlot& slot = fileSlots_[index];
    if (slot.gen == 0) {
        throwFileHandleError(op, handle, "never allocated");
    }
    if (slot.gen != gen) {
        throwFileHandleError(op, handle, "used after destroy");
    }
    if (!slot.file) {
        /* gen matched but the slot is empty. Unreachable while retireFileHandle is the
         * only writer of gen, since no token is minted for an advanced generation;
         * kept so a future bug here cannot become a null dereference. */
        throwFileHandleError(op, handle, "used after destroy");
    }
    return index;
}

unsigned Interpreter::allocateFileSlot(std::unique_ptr<std::fstream> file) {
    static_assert((kFileMaxOpen & (kFileMaxOpen - 1)) == 0, "kFileMaxOpen must be a power of two");
    /* Bounded by the table's real size, not by the constant: the token that comes back
     * has to be resolvable, and resolveFileHandle only accepts indices below
     * kFileMaxOpen. Sizing the loop from the vector keeps the two in step. */
    const unsigned slots = static_cast<unsigned>(fileSlots_.size());
    for (unsigned i = 0; i < slots; ++i) {
        FileSlot& slot = fileSlots_[i];
        if (slot.file) {
            continue;
        }
        /* A slot whose generation is exhausted is never handed out again: reviving a
         * token that has already been seen is silent and wrong, while refusing to open
         * is visible and recoverable. */
        if (slot.gen >= kFileMaxGen) {
            continue;
        }
        if (slot.gen == 0) {
            slot.gen = 1;
        }
        slot.file = std::move(file);
        return i;
    }
    return kFileNoSlot;
}

void Interpreter::retireFileHandle(long long handle, const char* op) {
    const unsigned index = resolveFileHandle(handle, op);
    if (index == kFileNoSlot) {
        return;  /* destroying the null handle stays a no-op, as it always was */
    }
    FileSlot& slot = fileSlots_[index];
    /* Advance first, then release the stream: the token has to stop matching before the
     * slot can be reused, otherwise a stale handle would resolve to whatever file gets
     * allocated next. */
    if (slot.gen < kFileMaxGen) {
        slot.gen += 1;
    }
    slot.file.reset();
}

void Interpreter::report(const std::string& message) {
    errors_.push_back(message);
}

Value Interpreter::applyBinary(const std::string& op, const Value& left, const Value& right,
                               const std::string& resultType) {
    // T55 S6. An i32 result is wrapped to 32 bits here, using the type Sema already
    // worked out and wrote on the node. Before this the interpreter computed every
    // integer operation on `long long` and returned it whole, so an i32 that
    // overflowed printed a number outside its own type's range and a comparison saw
    // the exact value instead of the wrapped one.
    //
    // The width is read, never inferred: `resultType` comes from the annotation, and
    // an empty string means Sema said nothing, which keeps the old behaviour.
    const bool toI32 = (resultType == "i32");

    // Wrapping is defined for two's complement and is what the two LLVM backends
    // produce, so it is written as an explicit conversion rather than left to
    // whatever the host does on signed overflow. Converting to uint32_t first keeps
    // the operation well-defined for the INT_MIN cases.
    auto wrap = [toI32](long long value) -> long long {
        if (!toI32) {
            return value;
        }
        return static_cast<long long>(static_cast<std::int32_t>(static_cast<std::uint32_t>(value)));
    };

    if (op == "+" && (left.kind() == ValueKind::String || right.kind() == ValueKind::String)) {
        return Value::string(left.toString() + right.toString());
    }

    // T104: bitwise operators and shifts. Sema accepted only i32/i64 operands
    // and wrote the result type onto the node, so `toI32` says which width the
    // result lives in. Shift counts are masked to the width's low bits (i32 & 31,
    // i64 & 63); `>>` is an arithmetic (sign-filling) right shift.
    if (op == "&" || op == "|" || op == "^" || op == "<<" || op == ">>") {
        const long long l = left.asInteger();
        const long long r = right.asInteger();
        if (op == "&") return Value::integer(wrap(l & r));
        if (op == "|") return Value::integer(wrap(l | r));
        if (op == "^") return Value::integer(wrap(l ^ r));

        if (toI32) {
            const std::uint32_t u = static_cast<std::uint32_t>(l);
            const unsigned k = static_cast<unsigned>(static_cast<std::uint32_t>(r) & 31u);
            if (op == "<<") {
                return Value::integer(wrap(static_cast<long long>(u << k)));
            }
            std::uint32_t shifted = u >> k;
            if (l < 0 && k > 0) {
                shifted |= ~std::uint32_t(0) << (32 - k);
            }
            return Value::integer(static_cast<long long>(static_cast<std::int32_t>(shifted)));
        }
        const std::uint64_t u64 = static_cast<std::uint64_t>(l);
        const unsigned k = static_cast<unsigned>(static_cast<std::uint64_t>(r) & 63u);
        if (op == "<<") {
            return Value::integer(static_cast<long long>(u64 << k));
        }
        std::uint64_t shifted = u64 >> k;
        if (l < 0 && k > 0) {
            shifted |= ~std::uint64_t(0) << (64 - k);
        }
        return Value::integer(static_cast<long long>(shifted));
    }

    if (op == "+" || op == "-" || op == "*" || op == "/" || op == "%") {
        if (left.isFloat() || right.isFloat()) {
            const double l = left.asFloat();
            const double r = right.asFloat();
            if (op == "+") return Value::floating(l + r);
            if (op == "-") return Value::floating(l - r);
            if (op == "*") return Value::floating(l * r);
            if (op == "/") return Value::floating(l / r);
            if (op == "%") return Value::floating(std::fmod(l, r));
        }

        const long long l = left.asInteger();
        const long long r = right.asInteger();
        if (op == "+") return Value::integer(wrap(l + r));
        if (op == "-") return Value::integer(wrap(l - r));
        if (op == "*") return Value::integer(wrap(l * r));
        if (op == "/" || op == "%") {
            // Dividing by zero is undefined behaviour in C++, so the process
            // died with a hardware exception (0xC0000094) and the user saw a
            // crash instead of an error message naming the operator. main()
            // turns the exception into "error: <message>" on stderr and exit 1.
            if (r == 0) {
                throw std::runtime_error(op == "/" ? "division by zero" : "remainder by zero");
            }
            // The single pair that overflows a 64-bit division. For an i32 result the
            // same pair is NOT an error: -2147483648 / -1 wraps to -2147483648 and
            // -2147483648 % -1 is 0, which is what the compiled backends produce. So
            // this guard stays scoped to 64 bits - widening it to i32 would report an
            // overflow that the other two engines do not consider one.
            if (!toI32 && l == std::numeric_limits<long long>::min() && r == -1) {
                throw std::runtime_error("integer overflow in " + op);
            }
            if (op == "/") return Value::integer(wrap(l / r));
            return Value::integer(wrap(l % r));
        }
    }

    if (left.kind() == ValueKind::String && right.kind() == ValueKind::String) {
        const int compared = left.asString().compare(right.asString());
        if (op == "==") return Value::boolean(compared == 0);
        if (op == "!=") return Value::boolean(compared != 0);
        if (op == "<") return Value::boolean(compared < 0);
        if (op == "<=") return Value::boolean(compared <= 0);
        if (op == ">") return Value::boolean(compared > 0);
        if (op == ">=") return Value::boolean(compared >= 0);
    }

    // Numeric comparisons compare by value (chars are their code points), so
    // `' ' == 32` holds the same way it does in the native backends.
    if (left.isNumeric() && right.isNumeric()) {
        if (op == "==") return Value::boolean(left.asInteger() == right.asInteger());
        if (op == "!=") return Value::boolean(left.asInteger() != right.asInteger());
        if (op == "<") return Value::boolean(left.asFloat() < right.asFloat());
        if (op == "<=") return Value::boolean(left.asFloat() <= right.asFloat());
        if (op == ">") return Value::boolean(left.asFloat() > right.asFloat());
        if (op == ">=") return Value::boolean(left.asFloat() >= right.asFloat());
    }

    if (op == "==") return Value::boolean(left.toString() == right.toString());
    if (op == "!=") return Value::boolean(left.toString() != right.toString());
    if (op == "<") return Value::boolean(left.asFloat() < right.asFloat());
    if (op == "<=") return Value::boolean(left.asFloat() <= right.asFloat());
    if (op == ">") return Value::boolean(left.asFloat() > right.asFloat());
    if (op == ">=") return Value::boolean(left.asFloat() >= right.asFloat());

    throw std::runtime_error("unsupported binary operator '" + op + "'");
}

std::string Interpreter::unquoteString(const std::string& value) {
    return decodeStringLiteral(value);
}

char Interpreter::unquoteChar(const std::string& value) {
    return decodeCharLiteral(value);
}

} // namespace miko
