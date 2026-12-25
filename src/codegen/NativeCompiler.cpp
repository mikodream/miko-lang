#include "miko/codegen/NativeCompiler.h"

#if MIKO_ENABLE_LLVM

#include "miko/Builtins.h"
#include "miko/StringLiterals.h"
#include "miko/NumericLiterals.h"
#include "miko/sema/Type.h"

#include <llvm/Config/llvm-config.h>
#include <llvm/IR/BasicBlock.h>
#include <llvm/IR/Constants.h>
#include <llvm/IR/DataLayout.h>
#include <llvm/IR/DerivedTypes.h>
#include <llvm/IR/Function.h>
#include <llvm/IR/GlobalVariable.h>
#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/Type.h>
#include <llvm/IR/Verifier.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Alignment.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/TargetParser/Host.h>
#include <llvm/TargetParser/Triple.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/Bitcode/BitcodeWriter.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Passes/OptimizationLevel.h>

#include <filesystem>
#include <limits>
#include <memory>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <unordered_map>
#include <utility>
#include <vector>

namespace miko {

namespace {

struct ValueInfo {
    llvm::Value* value = nullptr;
    Type type = Type::unknown();
    bool isAddress = false;
};

struct VariableInfo {
    // T105: was AllocaInst*. A global's storage is a constant GEP into the
    // compiler's global array, not an alloca; everything that reads this field
    // (CreateLoad/CreateStore/arrayElementPointer/copyAggregateValue) takes a
    // llvm::Value* already.
    llvm::Value* alloca = nullptr;
    Type type = Type::unknown();
    bool isConst = false;
};

struct FunctionInfo {
    llvm::Function* function = nullptr;
    Type returnType = Type::voidType();
    std::vector<Type> parameterTypes;
    bool isEntryMain = false;
};

struct LoopTargets {
    llvm::BasicBlock* continueTarget = nullptr;
    llvm::BasicBlock* breakTarget = nullptr;
};

struct StructInfo {
    llvm::StructType* type = nullptr;
    std::vector<Parameter> fields;
    std::unordered_map<std::string, std::size_t> fieldIndices;
};

struct EnumInfo {
    std::vector<std::string> members;
    std::unordered_map<std::string, std::size_t> memberIndices;
};

std::string unquoteString(const std::string& value) {
    return decodeStringLiteral(value);
}

// Integer literal decoding lives in miko/NumericLiterals.h so the interpreter
// and this backend cannot disagree about what a literal means.
bool integerLiteralFitsI32(long long value) {
    return value >= -2147483648LL && value <= 2147483647LL;
}

// A signed literal is two nodes, not one. `-2147483648` is a unary minus applied
// to the literal 2147483648, and typing the inner node alone asks only whether the
// MAGNITUDE fits an i32. For INT32_MIN's magnitude the answer is no, so the value
// became i64 and an i32 could not be initialised with its own minimum - the type
// minimum was not writable at all.
//
// T55 S1: when a minus is applied directly to an integer literal, the sign
// participates in typing and the value to test is the negated one.
//
// What this deliberately does NOT do is widen what an i32 accepts. The unadorned
// literal 2147483648 still does not fit an i32, which is what keeps
// `let x: i32 = 2147483648;` a rejection. The two directions are a pair: if both
// started fitting, the boundary would have moved instead of being found.
//
// Returns false when the expression is not a minus over a literal, so every other
// unary expression keeps its existing path through emitUnary and inferExprType.
bool negatedIntegerLiteralValue(const UnaryExpr& expression, long long& negated) {
    if (expression.op() != "-") {
        return false;
    }
    const auto* integer = dynamic_cast<const IntegerExpr*>(&expression.operand());
    if (integer == nullptr) {
        return false;
    }
    const long long magnitude = parseIntegerLiteral(integer->value());
    // parseIntegerLiteral throws rather than truncating above INT64_MAX, so the
    // magnitude is always representable here; the guard is for the one value whose
    // negation is not, and it falls back to the pre-S1 path rather than wrapping.
    if (magnitude == std::numeric_limits<long long>::min()) {
        return false;
    }
    negated = -magnitude;
    return true;
}

char unquoteChar(const std::string& value) {
    return decodeCharLiteral(value);
}

// Module::setTargetTriple accepts a StringRef in older LLVM releases and a
// llvm::Triple in LLVM 20 and later. A Triple converts to std::string but not to
// StringRef without a second user-defined conversion, which C++ refuses, so there
// is no single call that compiles against both. Overload resolution decides:
// the first form is chosen when setTargetTriple can take the string directly, and
// the second wraps it in a Triple otherwise. SFINAE keeps this honest without a
// version constant that would have to be updated for every LLVM release.
template <typename ModuleT, typename StringT>
auto setModuleTripleImpl(ModuleT& module, const StringT& triple, int)
    -> decltype(module.setTargetTriple(triple), void()) {
    module.setTargetTriple(triple);
}

template <typename ModuleT, typename StringT>
void setModuleTripleImpl(ModuleT& module, const StringT& triple, long) {
    module.setTargetTriple(llvm::Triple(triple));
}

template <typename ModuleT, typename StringT>
void setModuleTriple(ModuleT& module, const StringT& triple, int) {
    setModuleTripleImpl(module, triple, 0);
}

template <typename TargetT>
auto createTargetMachineImpl(TargetT* target, const llvm::Triple& triple,
                             const llvm::TargetOptions& options, int)
    -> decltype(target->createTargetMachine(triple, std::string(), std::string(), options, std::nullopt)) {
    return target->createTargetMachine(triple, std::string(), std::string(), options, std::nullopt);
}

template <typename TargetT>
auto createTargetMachineImpl(TargetT* target, const llvm::Triple& triple,
                             const llvm::TargetOptions& options, long)
    -> decltype(target->createTargetMachine(triple.getTriple(), std::string(), std::string(), options, std::nullopt)) {
    return target->createTargetMachine(triple.getTriple(), std::string(), std::string(), options, std::nullopt);
}

template <typename TargetT>
llvm::TargetMachine* createTargetMachine(TargetT* target, const llvm::Triple& triple,
                                         const llvm::TargetOptions& options) {
    return createTargetMachineImpl(target, triple, options, 0);
}

// Sets the module's DataLayout by asking LLVM for the target's own layout.
//
// The module used to carry a triple and no layout, which is not a neutral omission. Every place
// this backend asks "how big is this type" - the five aggregate copies, the alignment on every
// store, the struct field offsets - reads through Module::getDataLayout(), and with nothing set
// that is an empty layout in which i64 is four-byte aligned. The visible consequence was that a
// returned struct declared { i1, i64 } was copied with a byte count of 12 instead of 16, so the
// i64 arrived with its upper half left as whatever zeroinitializer had put there and 4294967298
// read back as 2. The same empty layout is why the emitted IR carried `store i64 %v, ptr %v1,
// align 4`: the alignment and the copy length are one defect reported twice.
//
// The layout is taken from a TargetMachine rather than written out as a string. A literal would be
// a second, hand-maintained copy of a contract LLVM already owns, and it would be wrong for every
// target it was not copied from - which is the shape of the failure being fixed here, one level up.
//
// A triple whose target is not registered throws instead of falling back to no layout. There is no
// honest fallback: continuing would emit IR whose idea of the target's layout disagrees with the
// clang that compiles it, and the disagreement is silent - it shows up as a value with a zeroed
// half, not as an error. Only the host target is registered (InitializeNativeTarget above), so the
// ordinary path, where the triple is the host's, is unaffected.
llvm::DataLayout targetDataLayout(const std::string& triple) {
    const llvm::Triple parsed(triple);
    std::string error;
    const llvm::Target* target = llvm::TargetRegistry::lookupTarget(parsed.getTriple(), error);
    if (target == nullptr) {
        throw std::runtime_error("no registered target for triple '" + triple + "': " + error
                                 + " (the IR would be emitted with a layout that disagrees with the target, which miscompiles aggregate copies silently)");
    }
    llvm::TargetOptions targetOptions;
    std::unique_ptr<llvm::TargetMachine> machine(
        createTargetMachine(target, parsed, targetOptions));
    if (machine == nullptr) {
        throw std::runtime_error("target '" + triple + "' failed to create a TargetMachine, so its data layout is unknown");
    }
    return machine->createDataLayout();
}

class LlvmNativeCompiler {
public:
    explicit LlvmNativeCompiler(const NativeCompileOptions& options)
        : options_(options),
          context_(),
          module_(std::make_unique<llvm::Module>(moduleName(), context_)),
          builder_(context_) {
        const std::string triple = options_.targetTriple.empty() ? llvm::sys::getDefaultTargetTriple() : options_.targetTriple;
        // Module::setTargetTriple changed shape between LLVM releases: older ones
        // take a StringRef, LLVM 20 and later take a llvm::Triple. A Triple
        // converts to std::string but not to StringRef without a second
        // user-defined conversion, which C++ refuses, so no single spelling works
        // for both. Rather than hard-code a version boundary that has to be kept
        // honest, ask the compiler which overload exists.
        setModuleTriple(*module_, triple, 0);
        module_->setDataLayout(targetDataLayout(triple));
    }

    NativeCompileResult compile(const Program& program) {
        result_.success = false;

        try {
            declareStructs(program);
            declareEnums(program);
            declareGlobals(program);
            // T95: compiler/miko_runtime.miko defines the three migrated
            // runtime symbols in the program itself. Declare program functions
            // first so declareRuntime can reuse those declarations instead of
            // creating `miko_char_at.1` and leaving the real call sites dead.
            declareFunctions(program);
            declareRuntime();
            defineFunctions(program);
            defineGlobalsInit(program);
            verifyModule();
            optimizeModule();
            writeIr();

            if (options_.emitIr) {
                result_.success = true;
                return result_;
            }

            if (options_.emitObj || options_.emitAsm) {
                if (!emitNativeArtifact()) {
                    return result_;
                }
                cleanupIntermediateIr();
                result_.success = true;
                return result_;
            }

            if (!linkExecutable()) {
                return result_;
            }

            cleanupIntermediateIr();
            result_.success = true;
        } catch (const std::exception& error) {
            report(error.what());
        }

        return result_;
    }

private:
    std::string moduleName() const {
        if (!options_.inputPath.empty()) {
            return std::filesystem::path(options_.inputPath).filename().string();
        }
        return "miko_module";
    }

    llvm::Type* llvmType(Type type) {
        if (type.isVec()) {
            return llvm::PointerType::get(context_, 0);
        }
        if (type.isArray()) {
            return llvm::ArrayType::get(llvmType(type.elementType()), type.arrayLength());
        }
        if (type.kind() == TypeKind::Struct) {
            const auto found = structs_.find(type.structName());
            if (found == structs_.end()) {
                throw std::runtime_error("unknown struct type '" + type.structName() + "' in native codegen");
            }
            return found->second.type;
        }

        switch (type.kind()) {
        case TypeKind::Void:
            return llvm::Type::getVoidTy(context_);
        case TypeKind::Byte:
            return llvm::Type::getInt8Ty(context_);
        case TypeKind::Char:
            return llvm::Type::getInt32Ty(context_);
        case TypeKind::I32:
            return llvm::Type::getInt32Ty(context_);
        case TypeKind::I64:
            return llvm::Type::getInt64Ty(context_);
        case TypeKind::F32:
            return llvm::Type::getFloatTy(context_);
        case TypeKind::F64:
            return llvm::Type::getDoubleTy(context_);
        case TypeKind::Bool:
            return llvm::Type::getInt1Ty(context_);
        case TypeKind::String:
            return llvm::PointerType::get(context_, 0);
        case TypeKind::Ptr:
            // A raw address lowers to the same LLVM type a string does, and that
            // coincidence is exactly why the two must not be interconvertible: the
            // IR cannot tell them apart, so only the type checker can. See
            // canImplicitlyConvert, which refuses both directions.
            return llvm::PointerType::get(context_, 0);
        case TypeKind::Enum:
            return llvm::Type::getInt32Ty(context_);
        case TypeKind::Vec:
            return llvm::PointerType::get(context_, 0);
        case TypeKind::Struct:
            break;
        case TypeKind::Unknown:
            break;
        }

        throw std::runtime_error("cannot lower unknown type to LLVM");
    }

    llvm::Constant* defaultValue(Type type) {
        if (type.isVoid()) {
            return nullptr;
        }
        if (type.isVec()) {
            return llvm::ConstantPointerNull::get(llvm::PointerType::get(context_, 0));
        }
        if (type.isArray()) {
            return llvm::ConstantAggregateZero::get(llvmType(type));
        }
        if (type.kind() == TypeKind::Struct) {
            return llvm::ConstantAggregateZero::get(llvmType(type));
        }
        if (type.kind() == TypeKind::Bool) {
            return llvm::ConstantInt::getFalse(context_);
        }
        if (type.kind() == TypeKind::Byte || type.kind() == TypeKind::Char) {
            return llvm::ConstantInt::get(llvmType(type), 0, false);
        }
        if (type.isInteger()) {
            return llvm::ConstantInt::get(llvmType(type), 0, true);
        }
        if (type.isFloat()) {
            return llvm::ConstantFP::get(llvmType(type), 0.0);
        }
        if (type.kind() == TypeKind::String) {
            return createManagedString("");
        }
        // A raw pointer zeroes to LLVM null, NOT to the empty managed string. The
        // string branch above exists because a null pointer is not a miko string -
        // miko_str_len would read the eight bytes before it - so a `ptr` must not
        // take that branch. Null is both the correct zero and the only value for
        // which `let p: ptr; let q: ptr; p == q` is true without touching memory.
        if (type.kind() == TypeKind::Ptr) {
            return llvm::ConstantPointerNull::get(llvm::PointerType::get(context_, 0));
        }
        throw std::runtime_error("cannot create default value for type '" + type.name() + "'");
    }

    void declareRuntime() {
        auto* int32Type = llvm::Type::getInt32Ty(context_);
        auto* int64Type = llvm::Type::getInt64Ty(context_);
        auto* ptrType = llvm::PointerType::get(context_, 0);
        // T95: the migrated functions arrive as ordinary program functions.
        // Reuse their declarations; only create one when no program function
        // supplied it (e.g. a direct API caller that did not load the runtime
        // source). A second Function::Create would silently rename to `.1`.
        auto getOrDeclare = [&](const std::string& name, llvm::FunctionType* type) -> llvm::Function* {
            if (llvm::Function* existing = module_->getFunction(name)) {
                if (existing->getFunctionType() != type) {
                    throw std::runtime_error("runtime symbol '" + name + "' has a conflicting signature");
                }
                return existing;
            }
            return llvm::Function::Create(type, llvm::Function::ExternalLinkage, name, module_.get());
        };
        auto* printfType = llvm::FunctionType::get(int32Type, {ptrType}, true);
        printf_ = llvm::Function::Create(printfType, llvm::Function::ExternalLinkage, "printf", module_.get());

        // String services all live in the runtime now. They used to be inlined
        // here with raw malloc, but a miko string carries its length in a header
        // written by the runtime allocator (see MikoStringHeader in
        // runtime/miko_runtime.c); a string built any other way has no header,
        // so len() would read whatever sat in front of the bytes.
        auto* strlenType = llvm::FunctionType::get(int64Type, {ptrType}, false);
        strLen_ = llvm::Function::Create(strlenType, llvm::Function::ExternalLinkage, "miko_str_len", module_.get());

        auto* strConcatType = llvm::FunctionType::get(ptrType, {ptrType, ptrType}, false);
        strConcat_ = llvm::Function::Create(strConcatType, llvm::Function::ExternalLinkage, "miko_str_concat", module_.get());

        auto* strAppendType = llvm::FunctionType::get(ptrType, {ptrType, ptrType}, false);
        strAppend_ = llvm::Function::Create(strAppendType, llvm::Function::ExternalLinkage, "miko_str_append", module_.get());

        auto* charAtType = llvm::FunctionType::get(int32Type, {ptrType, int64Type}, false);
        charAt_ = getOrDeclare("miko_char_at", charAtType);

        auto* substringType = llvm::FunctionType::get(ptrType, {ptrType, int64Type, int64Type}, false);
        substring_ = llvm::Function::Create(substringType, llvm::Function::ExternalLinkage, "miko_substring", module_.get());

        auto* toStringI64Type = llvm::FunctionType::get(ptrType, {int64Type}, false);
        toStringI64_ = getOrDeclare("miko_to_string_i64", toStringI64Type);
        auto* strToI64Type = llvm::FunctionType::get(int64Type, {ptrType}, false);
        strToI64_ = getOrDeclare("miko_str_to_i64", strToI64Type);

        // The code unit is an i32, matching the runtime's `int` parameter and the
        // self-hosted backend's `call ptr @miko_to_string_char(i32 ...)`. Char is an
        // i32 everywhere else in this backend (llvmType maps TypeKind::Char to
        // getInt32Ty), so no truncation belongs on the way in.
        auto* toStringCharType = llvm::FunctionType::get(ptrType, {int32Type}, false);
        toStringChar_ = getOrDeclare("miko_to_string_char", toStringCharType);

        // A code point is i64 end to end. The runtime owns the three refusals,
        // leaving this backend with no private, quieter version of them.
        //
        // T95d: getOrDeclare, not Create. compiler/miko_runtime.miko defines this
        // symbol now, and an unconditional Create renamed the second copy to
        // `miko_to_string_code_point.1` - the same link failure miko_str_cmp had.
        auto* toStringCodePointType = llvm::FunctionType::get(ptrType, {int64Type}, false);
        toStringCodePoint_ = getOrDeclare("miko_to_string_code_point", toStringCodePointType);

        auto* toStringF64Type = llvm::FunctionType::get(ptrType, {llvm::Type::getDoubleTy(context_)}, false);
        toStringF64_ = llvm::Function::Create(toStringF64Type, llvm::Function::ExternalLinkage, "miko_to_string_f64", module_.get());

        // miko_read_file is defined in compiler/miko_runtime.miko and uses
        // the length-aware handle API for paths.
        auto* readFileType = llvm::FunctionType::get(ptrType, {ptrType}, false);
        readFile_ = getOrDeclare("miko_read_file", readFileType);

        // write_file goes through the runtime for the same reason read_file does,
        // and for one more: the runtime creates missing parent directories, while
        // the inlined fopen/fwrite this replaces did not. That difference was
        // invisible until the compiler was run from a directory with no out/, which
        // is exactly what a release package is - `miko --self` there failed with
        // "failed to open file for writing" instead of writing the file.
        auto* writeFileType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_), {ptrType, ptrType}, false);
        writeFile_ = getOrDeclare("miko_write_file", writeFileType);

        auto* fileOpenType = llvm::FunctionType::get(int64Type, {ptrType, ptrType}, false);
        fileOpen_ = llvm::Function::Create(fileOpenType, llvm::Function::ExternalLinkage, "miko_file_open_handle", module_.get());
        auto* fileReadType = llvm::FunctionType::get(ptrType, {int64Type}, false);
        fileRead_ = llvm::Function::Create(fileReadType, llvm::Function::ExternalLinkage, "miko_file_read_handle", module_.get());
        auto* fileWriteType = llvm::FunctionType::get(int32Type, {int64Type, ptrType}, false);
        fileWrite_ = llvm::Function::Create(fileWriteType, llvm::Function::ExternalLinkage, "miko_file_write_handle", module_.get());
        auto* fileCloseType = llvm::FunctionType::get(int32Type, {int64Type}, false);
        fileClose_ = llvm::Function::Create(fileCloseType, llvm::Function::ExternalLinkage, "miko_file_close_handle", module_.get());
        fileIsOpen_ = llvm::Function::Create(fileCloseType, llvm::Function::ExternalLinkage, "miko_file_is_open_handle", module_.get());
        auto* fileDestroyType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_), {int64Type}, false);
        fileDestroy_ = llvm::Function::Create(fileDestroyType, llvm::Function::ExternalLinkage, "miko_file_destroy_handle", module_.get());
        auto* fileExistsType = llvm::FunctionType::get(int32Type, {ptrType}, false);
        fileExists_ = getOrDeclare("miko_file_exists", fileExistsType);

        auto* argAtType = llvm::FunctionType::get(ptrType, {int64Type}, false);
        argAt_ = llvm::Function::Create(argAtType, llvm::Function::ExternalLinkage, "miko_arg_at", module_.get());

        auto* strcmpType = llvm::FunctionType::get(int32Type, {ptrType, ptrType}, false);
        // miko_str_cmp, not strcmp: a string may hold NUL bytes now that its
        // length is stored explicitly, and strcmp would stop at the first one.
        //
        // T95c: this is getOrDeclare, not Function::Create. compiler/miko_runtime.miko
        // now defines miko_str_cmp, so an unconditional Create produced a second
        // function that LLVM renamed to `miko_str_cmp.1` - and the link then failed
        // with `undefined symbol: miko_str_cmp.1`, referenced 1288 times. The
        // declaration looked harmless in the source and was fatal at link time.
        strcmp_ = getOrDeclare("miko_str_cmp", strcmpType);

        // `run_command` shells out through the runtime (miko_run_command), so a
        // compiled miko program can drive a toolchain the same way the
        // interpreter does, and the shell dependency stays in one place.
        auto* runCommandType = llvm::FunctionType::get(int32Type, {ptrType}, false);
        runCommand_ = llvm::Function::Create(runCommandType, llvm::Function::ExternalLinkage, "miko_run_command", module_.get());

        auto* mallocType = llvm::FunctionType::get(ptrType, {int64Type}, false);
        malloc_ = llvm::Function::Create(mallocType, llvm::Function::ExternalLinkage, "malloc", module_.get());

        auto* reallocType = llvm::FunctionType::get(ptrType, {ptrType, int64Type}, false);
        realloc_ = llvm::Function::Create(reallocType, llvm::Function::ExternalLinkage, "realloc", module_.get());

        auto* memcpyType = llvm::FunctionType::get(ptrType, {ptrType, ptrType, int64Type}, false);
        memcpy_ = llvm::Function::Create(memcpyType, llvm::Function::ExternalLinkage, "memcpy", module_.get());

        // stderr output, stdin, and fatal diagnostics all go through the C
        // runtime, so the emitted IR names no platform-specific symbols.
        auto* eprintStrType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_), {ptrType}, false);
        eprintStr_ = llvm::Function::Create(eprintStrType, llvm::Function::ExternalLinkage, "miko_eprint_str", module_.get());

        auto* inputType = llvm::FunctionType::get(ptrType, {}, false);
        input_ = llvm::Function::Create(inputType, llvm::Function::ExternalLinkage, "miko_input", module_.get());

        auto* runtimeErrorType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_), {ptrType}, false);
        runtimeError_ = llvm::Function::Create(runtimeErrorType, llvm::Function::ExternalLinkage, "miko_runtime_error", module_.get());

        auto* fopenType = llvm::FunctionType::get(ptrType, {ptrType, ptrType}, false);
        fopen_ = llvm::Function::Create(fopenType, llvm::Function::ExternalLinkage, "fopen", module_.get());

        auto* fgetcType = llvm::FunctionType::get(int32Type, {ptrType}, false);
        fgetc_ = llvm::Function::Create(fgetcType, llvm::Function::ExternalLinkage, "fgetc", module_.get());

        auto* fwriteType = llvm::FunctionType::get(int64Type, {ptrType, int64Type, int64Type, ptrType}, false);
        fwrite_ = llvm::Function::Create(fwriteType, llvm::Function::ExternalLinkage, "fwrite", module_.get());

        auto* fcloseType = llvm::FunctionType::get(int32Type, {ptrType}, false);
        fclose_ = llvm::Function::Create(fcloseType, llvm::Function::ExternalLinkage, "fclose", module_.get());

        auto* exitType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_), {int32Type}, false);
        exit_ = llvm::Function::Create(exitType, llvm::Function::ExternalLinkage, "exit", module_.get());
        exit_->setDoesNotReturn();

        auto* snprintfType = llvm::FunctionType::get(int32Type, {ptrType, llvm::Type::getInt64Ty(context_), ptrType}, true);
        snprintf_ = llvm::Function::Create(snprintfType, llvm::Function::ExternalLinkage, "snprintf", module_.get());

        auto* fprintfType = llvm::FunctionType::get(int32Type, {ptrType, ptrType}, true);
        fprintf_ = llvm::Function::Create(fprintfType, llvm::Function::ExternalLinkage, "fprintf", module_.get());


        auto* strtodType = llvm::FunctionType::get(llvm::Type::getDoubleTy(context_), {ptrType, llvm::PointerType::get(context_, 0)}, false);
        strtod_ = llvm::Function::Create(strtodType, llvm::Function::ExternalLinkage, "strtod", module_.get());

        // Length-aware search in the runtime, not strstr: a string may hold NUL
        // bytes, and strstr stops at the first one in either argument.
        auto* strIndexOfType = llvm::FunctionType::get(int64Type, {ptrType, ptrType}, false);
        strIndexOf_ = getOrDeclare("miko_str_index_of", strIndexOfType);

        auto* strContainsType = llvm::FunctionType::get(int32Type, {ptrType, ptrType}, false);
        strContains_ = getOrDeclare("miko_str_contains", strContainsType);

        auto* clockMsType = llvm::FunctionType::get(int64Type, {}, false);
        clockMs_ = llvm::Function::Create(clockMsType, llvm::Function::ExternalLinkage, "miko_clock_ms", module_.get());
        monoMs_ = llvm::Function::Create(clockMsType, llvm::Function::ExternalLinkage, "miko_mono_ms", module_.get());

        auto* gcStatType = llvm::FunctionType::get(int64Type, {ptrType}, false);
        gcStat_ = llvm::Function::Create(gcStatType, llvm::Function::ExternalLinkage, "miko_gc_stat", module_.get());

        auto* gcRegisterRootRangeType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_), {ptrType, int64Type}, false);
        gcRegisterRootRange_ = llvm::Function::Create(gcRegisterRootRangeType, llvm::Function::ExternalLinkage,
                                                       "miko_gc_register_root_range", module_.get());

        /* Allocating a GC-managed object: (bytes, scan) -> payload. A vec whose elements can
         * hold managed pointers is allocated through this instead of malloc, so the collector
         * knows the object exists and can follow it from the stack. */
        auto* scanFnType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_),
                                                   {ptrType, ptrType}, false);
        auto* scanFnPtrType = llvm::PointerType::get(context_, 0);
        auto* gcAllocObjectType = llvm::FunctionType::get(ptrType, {int64Type, scanFnPtrType}, false);
        gcAllocObject_ = llvm::Function::Create(gcAllocObjectType, llvm::Function::ExternalLinkage,
                                                "miko_gc_alloc_object", module_.get());

        /* The one scan callback a vec of managed pointers needs. It reads the vec header's
         * length and data fields and marks each element, so the layout knowledge lives in the
         * runtime next to the code that writes that layout, and it is testable from C. */
        vecScan_ = llvm::Function::Create(scanFnType, llvm::Function::ExternalLinkage,
                                          "miko_gc_scan_vec", module_.get());

        rngState_ = new llvm::GlobalVariable(
            *module_,
            int64Type,
            false,
            llvm::GlobalValue::InternalLinkage,
            llvm::ConstantInt::get(int64Type, 0x9E3779B97F4A7C15LL, true),
            "__miko_rng_state");

        programArgc_ = new llvm::GlobalVariable(
            *module_,
            int32Type,
            false,
            llvm::GlobalValue::InternalLinkage,
            llvm::ConstantInt::get(int32Type, 0, true),
            "__miko_argc");
        programArgv_ = new llvm::GlobalVariable(
            *module_,
            ptrType,
            false,
            llvm::GlobalValue::InternalLinkage,
            llvm::ConstantPointerNull::get(ptrType),
            "__miko_argv");
    }

    Type resolveType(Type type) const {
        if (type.kind() == TypeKind::Struct && structs_.find(type.structName()) == structs_.end()
            && enums_.find(type.structName()) != enums_.end()) {
            return Type::enumOf(type.structName());
        }
        if (type.isArray()) {
            return Type::arrayOf(resolveType(type.elementType()), type.arrayLength());
        }
        if (type.isVec()) {
            return Type::vecOf(resolveType(type.elementType()));
        }
        return type;
    }

    Type typeFromName(const std::string& name) const {
        return resolveType(Type::fromName(name));
    }

    Type functionReturnType(const FunctionDecl& function) const {
        return function.returnType().empty() ? Type::voidType() : typeFromName(function.returnType());
    }

    Type parameterType(const Parameter& parameter) const {
        return typeFromName(parameter.type());
    }

    void declareStructs(const Program& program) {
        for (const auto& structPtr : program.structs()) {
            const StructDecl& structure = *structPtr;
            if (structs_.find(structure.name()) != structs_.end()) {
                throw std::runtime_error("struct '" + structure.name() + "' is already declared");
            }

            StructInfo info;
            info.type = llvm::StructType::create(context_, "miko." + structure.name());
            info.fields = structure.fields();
            for (std::size_t i = 0; i < info.fields.size(); ++i) {
                info.fieldIndices[info.fields[i].name()] = i;
            }
            structs_.emplace(structure.name(), std::move(info));
        }

        for (const auto& structPtr : program.structs()) {
            const StructDecl& structure = *structPtr;
            StructInfo& info = structs_.at(structure.name());
            std::vector<llvm::Type*> fields;
            fields.reserve(structure.fields().size());
            for (const Parameter& field : structure.fields()) {
                fields.push_back(llvmType(typeFromName(field.type())));
            }
            info.type->setBody(fields, false);
        }
    }

    void declareEnums(const Program& program) {
        for (const auto& enumPtr : program.enums()) {
            const EnumDecl& enumeration = *enumPtr;
            if (enums_.find(enumeration.name()) != enums_.end()) {
                throw std::runtime_error("enum '" + enumeration.name() + "' is already declared");
            }

            EnumInfo info;
            info.members = enumeration.members();
            for (std::size_t i = 0; i < info.members.size(); ++i) {
                info.memberIndices[info.members[i]] = i;
            }
            enums_.emplace(enumeration.name(), std::move(info));
        }
    }

    // T105: one LLVM global array for every top-level `let` in the merged program.
    // One slot per declaration, 8 bytes each (i64 array). The array's address and
    // byte size are handed to miko_gc_register_root_range at the top of main.
    void declareGlobals(const Program& program) {
        if (program.globals().empty()) {
            return;
        }
        globalsCount_ = program.globals().size();
        auto* int64Type = llvm::Type::getInt64Ty(context_);
        auto* arrType = llvm::ArrayType::get(int64Type, globalsCount_);
        globalsArray_ = new llvm::GlobalVariable(*module_, arrType, false,
            llvm::GlobalValue::InternalLinkage,
            llvm::ConstantAggregateZero::get(arrType), "miko.globals");
        globalsArray_->setAlignment(llvm::Align(8));
        for (std::size_t i = 0; i < globalsCount_; ++i) {
            const GlobalDecl& global = *program.globals()[i];
            Type type = typeFromName(global.explicitType());
            llvm::Constant* zero = llvm::ConstantInt::get(int64Type, 0);
            llvm::Constant* idx = llvm::ConstantInt::get(int64Type, static_cast<unsigned long long>(i));
            llvm::Value* slot = llvm::ConstantExpr::getInBoundsGetElementPtr(
                arrType, globalsArray_, llvm::ArrayRef<llvm::Constant*>{zero, idx});
            globals_.emplace(global.name(), VariableInfo{slot, type, false});
        }
        auto* initType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_), {}, false);
        globalsInit_ = llvm::Function::Create(initType, llvm::GlobalValue::InternalLinkage,
                                              "miko.globals.init", module_.get());
    }

    // T105: the generated one-shot initializer, called at the top of main after the
    // root range is registered. Initializers are literal constants only (Sema
    // enforces that), so this is a straight store per global in declaration order.
    void defineGlobalsInit(const Program& program) {
        if (globalsInit_ == nullptr) {
            return;
        }
        llvm::BasicBlock* entry = llvm::BasicBlock::Create(context_, "entry", globalsInit_);
        builder_.SetInsertPoint(entry);
        for (const auto& global : program.globals()) {
            Type type = typeFromName(global->explicitType());
            ValueInfo value = emitExpr(*global->initializer());
            value = convertValue(value, type);
            builder_.CreateStore(value.value, globals_.at(global->name()).alloca);
        }
        builder_.CreateRetVoid();
    }

    void declareFunctions(const Program& program) {
        for (const auto& functionPtr : program.functions()) {
            const FunctionDecl& function = *functionPtr;
            if (isBuiltinFunctionName(function.name())) {
                throw std::runtime_error("built-in function '" + function.name() + "' cannot be redefined");
            }

            Type sourceReturnType = functionReturnType(function);
            Type loweredReturnType = sourceReturnType;
            const bool isEntryMain = isEntryFunctionName(function.name());

            if (isEntryMain) {
                if (!function.parameters().empty()) {
                    throw std::runtime_error("native executable entry function 'main' cannot have parameters yet");
                }
                loweredReturnType = Type(TypeKind::I32);
            }

            std::vector<llvm::Type*> llvmParameters;
            std::vector<Type> parameterTypes;
            if (isEntryMain) {
                llvmParameters.push_back(llvm::Type::getInt32Ty(context_));
                llvmParameters.push_back(llvm::PointerType::get(context_, 0));
            }
            for (const Parameter& parameter : function.parameters()) {
                Type type = parameterType(parameter);
                parameterTypes.push_back(type);
                llvmParameters.push_back(llvmType(type));
            }

            auto* functionType = llvm::FunctionType::get(llvmType(loweredReturnType), llvmParameters, false);
            const std::string llvmFunctionName = canonicalEntryFunctionName(function.name());
            // An extern declaration may name a symbol this module already declares for
            // its own runtime - `malloc` is declared in declareRuntime, and
            // `miko_str_len` and friends likewise. Creating a second function with the
            // same name does not fail: LLVM renames it to `malloc.1`, so the emitted
            // module has two declarations and the CALL binds to the renamed one, which
            // nothing links against. Reusing the existing declaration keeps the call
            // pointing at the real symbol.
            llvm::Function* llvmFunction = module_->getFunction(function.name());
            if (llvmFunction == nullptr || !function.isExtern()) {
                llvmFunction = llvm::Function::Create(functionType, llvm::Function::ExternalLinkage, llvmFunctionName, module_.get());
            }

            std::size_t index = 0;
            for (auto& argument : llvmFunction->args()) {
                if (isEntryMain) {
                    argument.setName(index++ == 0 ? "argc" : "argv");
                } else {
                    argument.setName(function.parameters()[index++].name());
                }
            }

            functions_.emplace(function.name(), FunctionInfo{llvmFunction, sourceReturnType, std::move(parameterTypes), isEntryMain});
        }
    }

    void defineFunctions(const Program& program) {
        for (const auto& functionPtr : program.functions()) {
            // An extern declaration has no body, so there is nothing to define. It was
            // already created as a declaration by declareFunctions above, under its own
            // bare name, and external linkage - so calling it resolves to the symbol
            // the C runtime exports (`malloc`, not a module-prefixed name).
            //
            // Skipping here is correct precisely BECAUSE the declaration already
            // exists. Skipping it without declaring it first would have been the bug
            // this comment's predecessor guarded: before that guard, this loop emitted
            // `define ... @malloc() { ret }` - an empty definition of a libc function,
            // which linked, ran, and returned the empty body's value with no diagnostic
            // anywhere. That is T100's and T110's shape: accept, produce a wrong
            // artifact, say nothing.
            if (functionPtr->isExtern()) {
                continue;
            }
            defineFunction(*functionPtr);
        }
    }

    void defineFunction(const FunctionDecl& function) {
        const auto found = functions_.find(function.name());
        if (found == functions_.end()) {
            throw std::runtime_error("internal error: function was not declared: " + function.name());
        }

        currentFunction_ = &found->second;
        scopes_.clear();

        llvm::Function* llvmFunction = currentFunction_->function;
        auto* entry = llvm::BasicBlock::Create(context_, "entry", llvmFunction);
        builder_.SetInsertPoint(entry);
        pushScope();

        if (currentFunction_->isEntryMain) {
            auto argument = llvmFunction->args().begin();
            builder_.CreateStore(&*argument, programArgc_);
            ++argument;
            builder_.CreateStore(&*argument, programArgv_);
            // Hand argc/argv to the runtime as well: arg_at is a runtime call
            // now, because an argv entry has no length header and the runtime
            // has to copy it into a managed string. The self-hosted backend
            // emits the same call.
            auto* int32Type = llvm::Type::getInt32Ty(context_);
            auto* ptrType = llvm::PointerType::get(context_, 0);
            auto* setArgsType = llvm::FunctionType::get(llvm::Type::getVoidTy(context_), {int32Type, ptrType}, false);
            llvm::Function* setArgs = llvm::Function::Create(
                setArgsType, llvm::Function::ExternalLinkage, "miko_set_args", module_.get());
            builder_.CreateCall(setArgs, {builder_.CreateLoad(int32Type, programArgc_, "argc.for.runtime"),
                                          builder_.CreateLoad(ptrType, programArgv_, "argv.for.runtime")});
            // T105: register the globals array as a GC root range, then run the
            // compiler-generated literal initializer, before any user statement.
            if (globalsArray_ != nullptr) {
                builder_.CreateCall(gcRegisterRootRange_,
                    {globalsArray_, llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_),
                                                           static_cast<unsigned long long>(globalsCount_ * 8))});
                builder_.CreateCall(globalsInit_);
            }
        } else {
            std::size_t index = 0;
            for (auto& argument : llvmFunction->args()) {
                Type type = currentFunction_->parameterTypes[index];
                llvm::AllocaInst* alloca = createEntryAlloca(llvmFunction, argument.getName().str(), type);
                builder_.CreateStore(&argument, alloca);
                declareVariable(argument.getName().str(), alloca, type);
                ++index;
            }
        }

        emitBlock(function.body(), false);

        if (!builder_.GetInsertBlock()->getTerminator()) {
            emitDefaultReturn();
        }

        popScope();
        currentFunction_ = nullptr;
    }

    llvm::AllocaInst* createEntryAlloca(llvm::Function* function, const std::string& name, Type type) {
        llvm::IRBuilder<> temporaryBuilder(&function->getEntryBlock(), function->getEntryBlock().begin());
        return temporaryBuilder.CreateAlloca(llvmType(type), nullptr, name);
    }

    void emitDefaultReturn() {
        if (!currentFunction_) {
            throw std::runtime_error("internal error: no current function");
        }

        if (currentFunction_->isEntryMain) {
            builder_.CreateRet(llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0, true));
            return;
        }

        if (currentFunction_->returnType.isVoid()) {
            builder_.CreateRetVoid();
            return;
        }

        builder_.CreateRet(defaultValue(currentFunction_->returnType));
    }

    void emitBlock(const BlockStmt& block, bool createScope = true) {
        if (createScope) {
            pushScope();
        }

        for (const auto& statement : block.statements()) {
            if (builder_.GetInsertBlock()->getTerminator()) {
                break;
            }
            emitStmt(*statement);
        }

        if (createScope) {
            popScope();
        }
    }

    void emitStmt(const Stmt& statement) {
        if (const auto* let = dynamic_cast<const LetStmt*>(&statement)) {
            Type type = let->explicitType().empty()
                ? (let->initializer() ? inferExprType(*let->initializer()) : Type::voidType())
                : typeFromName(let->explicitType());

            if (type.isVoid()) {
                throw std::runtime_error("variable '" + let->name() + "' cannot have type void");
            }

            llvm::AllocaInst* alloca = createEntryAlloca(builder_.GetInsertBlock()->getParent(), let->name(), type);
            ValueInfo contextualVec;
            if (let->initializer() && !emitContextualVecNew(*let->initializer(), type, contextualVec)) {
                ValueInfo value = emitExpr(*let->initializer());
                if (type.isArray() || type.kind() == TypeKind::Struct) {
                    copyAggregateValue(value, alloca, type);
                } else {
                    value = convertValue(value, type);
                    builder_.CreateStore(value.value, alloca);
                }
            } else if (let->initializer()) {
                builder_.CreateStore(contextualVec.value, alloca);
            } else if (type.isVec()) {
                builder_.CreateStore(emitVecNew(type), alloca);
            } else {
                builder_.CreateStore(defaultValue(type), alloca);
            }
            declareVariable(let->name(), alloca, type, let->isConst());
            return;
        }

        if (const auto* assign = dynamic_cast<const AssignStmt*>(&statement)) {
            VariableInfo variable = lookupVariable(assign->name());
            if (variable.isConst) {
                throw std::runtime_error("cannot assign to const variable '" + assign->name() + "'");
            }
            /* The fourth context that supplies a vec type: the declared type of the variable
             * being assigned to. `v = vec_new();` is the same kind of statement as a `let` with
             * an annotation - the element type comes from the target, not from the call - and a
             * vec is assignable, so this path is reachable. */
            ValueInfo contextualVec;
            if (emitContextualVecNew(assign->value(), variable.type, contextualVec)) {
                builder_.CreateStore(contextualVec.value, variable.alloca);
                return;
            }
            ValueInfo value = emitExpr(assign->value());
            if (variable.type.isArray() || variable.type.kind() == TypeKind::Struct) {
                copyAggregateValue(value, variable.alloca, variable.type);
            } else {
                value = convertValue(value, variable.type);
                builder_.CreateStore(value.value, variable.alloca);
            }
            return;
        }

        if (const auto* exprStmt = dynamic_cast<const ExprStmt*>(&statement)) {
            (void)emitExpr(exprStmt->expression());
            return;
        }

        if (const auto* returnStmt = dynamic_cast<const ReturnStmt*>(&statement)) {
            emitReturn(*returnStmt);
            return;
        }

        if (const auto* block = dynamic_cast<const BlockStmt*>(&statement)) {
            emitBlock(*block);
            return;
        }

        if (const auto* ifStmt = dynamic_cast<const IfStmt*>(&statement)) {
            emitIf(*ifStmt);
            return;
        }

        if (const auto* whileStmt = dynamic_cast<const WhileStmt*>(&statement)) {
            emitWhile(*whileStmt);
            return;
        }

        if (const auto* assign = dynamic_cast<const IndexAssignStmt*>(&statement)) {
            VariableInfo variable = lookupVariable(assign->name());
            if (variable.isConst) {
                throw std::runtime_error("cannot assign to const array variable '" + assign->name() + "'");
            }
            if (variable.type.isVec()) {
                llvm::Value* header = builder_.CreateLoad(llvmType(variable.type), variable.alloca, "vec.header");
                llvm::Value* index = convertValue(emitExpr(assign->index()), Type(TypeKind::I64)).value;
                llvm::Value* length = vecFieldLoad(header, 0, "vec.len");
                llvm::Value* data = vecFieldLoad(header, 2, "vec.data");
                emitRuntimeCheck(vecIndexOk(index, length), "vec index out of bounds");
                llvm::Value* elementPtr = builder_.CreateInBoundsGEP(llvmType(variable.type.elementType()), data, index, "vec.elem");
                ValueInfo value = convertValue(emitExpr(assign->value()), variable.type.elementType());
                builder_.CreateStore(value.value, elementPtr);
                return;
            }
            if (!variable.type.isArray()) {
                throw std::runtime_error("cannot index-assign non-array variable '" + assign->name() + "'");
            }

            ValueInfo index = convertValue(emitExpr(assign->index()), Type(TypeKind::I64));
            emitArrayBoundsCheck(index.value, variable.type);
            llvm::Value* elementPtr = arrayElementPointer(variable.alloca, variable.type, index.value);
            /* An aggregate element has to be copied, not stored.
             *
             * `w[0] = Wide { a: 11, b: 22 }` used to fall through to
             * `convertValue(value, elementType)` followed by `CreateStore`. For a
             * struct, convertValue returns its argument unchanged when the types
             * match, and emitStructLiteral's result is an ADDRESS (`isAddress`),
             * not a value. So the store wrote the POINTER into the element slot of
             * a `[2 x %miko.Wide]` array, and reading `w[0].a` afterwards loaded the
             * low half of that pointer. Measured before this branch existed:
             *
             *   struct Wide { a: i64, b: i64 }
             *   let w: [Wide; 2]; w[0] = Wide{a:11,b:22}; w[1] = Wide{a:33,b:44};
             *   print(w[0].a); print(w[1].a);
             *
             *   interp 11 / 33        self 11 / 33        cpp 388401987208 / 388401987224
             *
             * The two cpp numbers differ by 16, which is sizeof(%miko.Wide) - the
             * gap between two stack slots, left exposed as data. The IR said it
             * plainly: `store ptr %struct.literal, ptr %array.index, align 8`,
             * a pointer stored where a two-field aggregate belongs.
             *
             * The statement-level AssignStmt path below already had this branch;
             * IndexAssignStmt did not, which is why `p = Point {...}` worked and
             * `w[0] = Wide {...}` did not. Same fix, same helper.
             */
            const Type& elementType = variable.type.elementType();
            if (elementType.isArray() || elementType.kind() == TypeKind::Struct) {
                ValueInfo elementValue = emitExpr(assign->value());
                copyAggregateValue(elementValue, elementPtr, elementType);
                return;
            }
            ValueInfo value = convertValue(emitExpr(assign->value()), elementType);
            builder_.CreateStore(value.value, elementPtr);
            return;
        }

        if (const auto* forStmt = dynamic_cast<const ForStmt*>(&statement)) {
            emitFor(*forStmt);
            return;
        }

        if (dynamic_cast<const BreakStmt*>(&statement)) {
            if (loopTargets_.empty()) {
                throw std::runtime_error("break can only be used inside a loop");
            }
            builder_.CreateBr(loopTargets_.back().breakTarget);
            return;
        }

        if (dynamic_cast<const ContinueStmt*>(&statement)) {
            if (loopTargets_.empty()) {
                throw std::runtime_error("continue can only be used inside a loop");
            }
            builder_.CreateBr(loopTargets_.back().continueTarget);
            return;
        }

        throw std::runtime_error("unknown statement node in LLVM codegen");
    }

    void emitReturn(const ReturnStmt& statement) {
        if (!currentFunction_) {
            throw std::runtime_error("internal error: return outside function");
        }

        if (currentFunction_->isEntryMain) {
            if (statement.value()) {
                builder_.CreateRet(convertValue(emitExpr(*statement.value()), Type(TypeKind::I32)).value);
            } else {
                builder_.CreateRet(llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0, true));
            }
            return;
        }

        if (currentFunction_->returnType.isVoid()) {
            builder_.CreateRetVoid();
            return;
        }

        if (!statement.value()) {
            throw std::runtime_error("non-void function must return a value");
        }

        ValueInfo contextualVec;
        if (emitContextualVecNew(*statement.value(), currentFunction_->returnType, contextualVec)) {
            /* convertValue for uniformity with the ordinary path below: today it is the
             * identity for a vec, but going through it means a future vec conversion cannot
             * be skipped just because the value came from vec_new(). */
            builder_.CreateRet(convertValue(contextualVec, currentFunction_->returnType).value);
            return;
        }

        ValueInfo value = emitExpr(*statement.value());
        // T123: `return 0` from a function returning ptr is the null pointer, and it is
        // the only way to report a failed allocation. Handled here rather than inside
        // convertValue because convertValue takes a ValueInfo, not the AST, and cannot
        // tell a literal 0 from any other i32 that happens to be zero - the whole point
        // of the rule is that only the literal is accepted.
        if (currentFunction_->returnType.kind() == TypeKind::Ptr) {
            const auto* integer = dynamic_cast<const IntegerExpr*>(statement.value());
            if (integer != nullptr && integer->value() == "0") {
                builder_.CreateRet(llvm::ConstantPointerNull::get(llvm::PointerType::get(context_, 0)));
                return;
            }
        }
        if (currentFunction_->returnType.isArray() || currentFunction_->returnType.kind() == TypeKind::Struct) {
            if (value.type != currentFunction_->returnType) {
                throw std::runtime_error("cannot return '" + value.type.name() + "' from function returning '" + currentFunction_->returnType.name() + "'");
            }
            value = materializeAggregate(value);
            builder_.CreateRet(builder_.CreateLoad(llvmType(value.type), value.value, "aggregate.ret.load"));
            return;
        }

        builder_.CreateRet(convertValue(value, currentFunction_->returnType).value);
    }

    void emitIf(const IfStmt& statement) {
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        llvm::Value* condition = convertToBool(emitExpr(statement.condition())).value;

        auto* thenBlock = llvm::BasicBlock::Create(context_, "if.then", function);
        auto* elseBlock = llvm::BasicBlock::Create(context_, "if.else");
        auto* mergeBlock = llvm::BasicBlock::Create(context_, "if.end");

        builder_.CreateCondBr(condition, thenBlock, elseBlock);

        builder_.SetInsertPoint(thenBlock);
        emitBlock(statement.thenBlock());
        if (!builder_.GetInsertBlock()->getTerminator()) {
            builder_.CreateBr(mergeBlock);
        }

        function->insert(function->end(), elseBlock);
        builder_.SetInsertPoint(elseBlock);
        if (const BlockStmt* elseBody = statement.elseBlock()) {
            emitBlock(*elseBody);
        }
        if (!builder_.GetInsertBlock()->getTerminator()) {
            builder_.CreateBr(mergeBlock);
        }

        function->insert(function->end(), mergeBlock);
        builder_.SetInsertPoint(mergeBlock);
    }

    void emitWhile(const WhileStmt& statement) {
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        auto* conditionBlock = llvm::BasicBlock::Create(context_, "while.cond", function);
        auto* bodyBlock = llvm::BasicBlock::Create(context_, "while.body");
        auto* endBlock = llvm::BasicBlock::Create(context_, "while.end");

        builder_.CreateBr(conditionBlock);

        builder_.SetInsertPoint(conditionBlock);
        llvm::Value* condition = convertToBool(emitExpr(statement.condition())).value;
        builder_.CreateCondBr(condition, bodyBlock, endBlock);

        function->insert(function->end(), bodyBlock);
        builder_.SetInsertPoint(bodyBlock);
        loopTargets_.push_back(LoopTargets{conditionBlock, endBlock});
        emitBlock(statement.body());
        loopTargets_.pop_back();
        if (!builder_.GetInsertBlock()->getTerminator()) {
            builder_.CreateBr(conditionBlock);
        }

        function->insert(function->end(), endBlock);
        builder_.SetInsertPoint(endBlock);
    }

    void emitFor(const ForStmt& statement) {
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        pushScope();

        if (const Stmt* initializer = statement.initializer()) {
            emitStmt(*initializer);
        }

        auto* conditionBlock = llvm::BasicBlock::Create(context_, "for.cond", function);
        auto* bodyBlock = llvm::BasicBlock::Create(context_, "for.body");
        auto* incrementBlock = llvm::BasicBlock::Create(context_, "for.inc");
        auto* endBlock = llvm::BasicBlock::Create(context_, "for.end");

        builder_.CreateBr(conditionBlock);

        builder_.SetInsertPoint(conditionBlock);
        if (const Expr* conditionExpr = statement.condition()) {
            llvm::Value* condition = convertToBool(emitExpr(*conditionExpr)).value;
            builder_.CreateCondBr(condition, bodyBlock, endBlock);
        } else {
            builder_.CreateBr(bodyBlock);
        }

        function->insert(function->end(), bodyBlock);
        builder_.SetInsertPoint(bodyBlock);
        loopTargets_.push_back(LoopTargets{incrementBlock, endBlock});
        emitBlock(statement.body());
        loopTargets_.pop_back();
        if (!builder_.GetInsertBlock()->getTerminator()) {
            builder_.CreateBr(incrementBlock);
        }

        function->insert(function->end(), incrementBlock);
        builder_.SetInsertPoint(incrementBlock);
        if (const Stmt* increment = statement.increment()) {
            emitStmt(*increment);
        }
        if (!builder_.GetInsertBlock()->getTerminator()) {
            builder_.CreateBr(conditionBlock);
        }

        function->insert(function->end(), endBlock);
        builder_.SetInsertPoint(endBlock);
        popScope();
    }

    ValueInfo emitExpr(const Expr& expression) {
        if (const auto* integer = dynamic_cast<const IntegerExpr*>(&expression)) {
            const long long value = parseIntegerLiteral(integer->value());
            if (integerLiteralFitsI32(value)) {
                return {llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), value, true), Type(TypeKind::I32)};
            }
            return {llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), value, true), Type(TypeKind::I64)};
        }

        if (const auto* floating = dynamic_cast<const FloatExpr*>(&expression)) {
            return {llvm::ConstantFP::get(llvm::Type::getDoubleTy(context_), parseFloatLiteral(floating->value())), Type(TypeKind::F64)};
        }

        if (const auto* string = dynamic_cast<const StringExpr*>(&expression)) {
            return {createManagedString(unquoteString(string->value())), Type(TypeKind::String)};
        }

        if (const auto* character = dynamic_cast<const CharExpr*>(&expression)) {
            return {llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), static_cast<unsigned char>(unquoteChar(character->value())), false), Type(TypeKind::Char)};
        }

        if (const auto* boolean = dynamic_cast<const BoolExpr*>(&expression)) {
            return {llvm::ConstantInt::get(llvm::Type::getInt1Ty(context_), boolean->value()), Type(TypeKind::Bool)};
        }

        if (const auto* unary = dynamic_cast<const UnaryExpr*>(&expression)) {
            return emitUnary(*unary);
        }

        if (const auto* variable = dynamic_cast<const VariableExpr*>(&expression)) {
            const std::size_t separator = variable->name().find("::");
            if (separator != std::string::npos) {
                return emitEnumMember(variable->name());
            }
            VariableInfo info = lookupVariable(variable->name());
            if (info.type.isArray() || info.type.kind() == TypeKind::Struct) {
                return {info.alloca, info.type, true};
            }
            return {builder_.CreateLoad(llvmType(info.type), info.alloca, variable->name()), info.type};
        }

        if (const auto* binary = dynamic_cast<const BinaryExpr*>(&expression)) {
            return emitBinary(*binary);
        }

        if (const auto* array = dynamic_cast<const ArrayExpr*>(&expression)) {
            return emitArray(*array);
        }

        if (const auto* index = dynamic_cast<const IndexExpr*>(&expression)) {
            return emitIndex(*index);
        }

        if (const auto* field = dynamic_cast<const FieldAccessExpr*>(&expression)) {
            return emitFieldAccess(*field);
        }

        if (const auto* literal = dynamic_cast<const StructLiteralExpr*>(&expression)) {
            return emitStructLiteral(*literal);
        }

        if (const auto* call = dynamic_cast<const CallExpr*>(&expression)) {
            return emitCall(*call);
        }

        throw std::runtime_error("unknown expression node in LLVM codegen");
    }

    ValueInfo emitArray(const ArrayExpr& expression) {
        Type type = inferExprType(expression);
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        llvm::AllocaInst* alloca = createEntryAlloca(function, "array.literal", type);

        llvm::Value* zero = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0, true);
        for (std::size_t i = 0; i < expression.elements().size(); ++i) {
            llvm::Value* elementIndex = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), static_cast<long long>(i), true);
            llvm::Value* elementPtr = builder_.CreateInBoundsGEP(llvmType(type), alloca, {zero, elementIndex}, "array.elem");
            /* Same defect as IndexAssignStmt, one element at a time.
             *
             * `[Wide{a:11,b:22}, Wide{a:33,b:44}]` stored the ADDRESS of each
             * element's literal into the array slot, because convertValue passes a
             * same-typed struct straight through and a struct value here is an
             * address. Measured: `let w: [Wide; 3] = [Wide{11,22}, ...]` then
             * `w[0].a` printed 756020738056 on cpp and 11 on the other two engines.
             *
             * This is the same bug as the one in the assignment path and it has to
             * be fixed in the same change: a program can build an array by literal
             * or by element assignment, and leaving one of the two would make the
             * next reader wonder why the fix "did not work". */
            const Type& elementType = type.elementType();
            if (elementType.isArray() || elementType.kind() == TypeKind::Struct) {
                copyAggregateValue(emitExpr(*expression.elements()[i]), elementPtr, elementType);
                continue;
            }
            ValueInfo value = convertValue(emitExpr(*expression.elements()[i]), elementType);
            builder_.CreateStore(value.value, elementPtr);
        }

        return {alloca, type, true};
    }

    // Aggregate values flow through the compiler as addresses; a struct or
    // array rvalue (e.g. a function call result) is materialized into a
    // temporary alloca first.
    //
    // T124: when the aggregate can hold a managed pointer, the store must be
    // volatile. The conservative stack scanner finds roots by walking stack
    // words, so a bare SSA value is invisible to it. Without volatile, SROA
    // promotes this alloca away - measured on 299: after optimisation `%h` no
    // longer existed at all and the vec header pointer lived only in a register,
    // so the collector freed the strings the vec still pointed at and the
    // program read 0x9F (MIKO_GC_POISON_BYTE) back out of them.
    //
    // This is only correct because `aggregate.rvalue` exists for the lifetime of
    // the value that uses it; keeping it addressable costs a stack slot and one
    // store/load, which is the price of a root the scanner can see.
    ValueInfo materializeAggregate(ValueInfo source) {
        if (source.isAddress) {
            return source;
        }
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        llvm::AllocaInst* slot = createEntryAlloca(function, "aggregate.rvalue", source.type);
        llvm::StoreInst* stored = builder_.CreateStore(source.value, slot);
        if (typeHoldsManagedPointer(source.type)) {
            stored->setVolatile(true);
        }
        return {slot, source.type, true};
    }

    // Does this type contain a pointer the collector manages? A string is one
    // managed pointer; a vec is a pointer to a collector-allocated header; a
    // struct or array is as managed as its fields are.
    //
    // Recursion is bounded by the type checker - a struct cannot contain itself -
    // but guard anyway so a malformed type cannot hang codegen.
    bool typeHoldsManagedPointer(const Type& type, int depth = 0) {
        if (depth > 8) {
            return true;
        }
        if (type.kind() == TypeKind::String || type.kind() == TypeKind::Vec) {
            return true;
        }
        if (type.isArray()) {
            return typeHoldsManagedPointer(type.elementType(), depth + 1);
        }
        if (type.kind() == TypeKind::Struct) {
            const auto found = structs_.find(type.structName());
            if (found == structs_.end()) {
                return true;
            }
            for (const Parameter& field : found->second.fields) {
                if (typeHoldsManagedPointer(typeFromName(field.type()), depth + 1)) {
                    return true;
                }
            }
            return false;
        }
        return false;
    }

    void copyAggregateValue(ValueInfo source, llvm::Value* destination, Type destinationType) {
        if (source.type.kind() == TypeKind::Struct || destinationType.kind() == TypeKind::Struct) {
            if (source.type != destinationType) {
                throw std::runtime_error("cannot copy '" + source.type.name() + "' to '" + destinationType.name() + "'");
            }
            source = materializeAggregate(source);
            builder_.CreateMemCpy(destination, llvm::MaybeAlign(), source.value, llvm::MaybeAlign(), module_->getDataLayout().getTypeAllocSize(llvmType(destinationType)));
            return;
        }

        if (!source.type.isArray() || !destinationType.isArray()) {
            throw std::runtime_error("array copy requires array values");
        }
        if (source.type.arrayLength() != destinationType.arrayLength()) {
            throw std::runtime_error("cannot copy array of type '" + source.type.name() + "' to '" + destinationType.name() + "'");
        }

        if (source.type == destinationType) {
            source = materializeAggregate(source);
            builder_.CreateMemCpy(destination, llvm::MaybeAlign(), source.value, llvm::MaybeAlign(), module_->getDataLayout().getTypeAllocSize(llvmType(destinationType)));
            return;
        }

        for (std::size_t i = 0; i < destinationType.arrayLength(); ++i) {
            llvm::Value* elementIndex = llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), static_cast<long long>(i), true);
            llvm::Value* sourcePtr = arrayElementPointer(source.value, source.type, elementIndex);
            llvm::Value* destinationPtr = arrayElementPointer(destination, destinationType, elementIndex);
            ValueInfo element{builder_.CreateLoad(llvmType(source.type.elementType()), sourcePtr, "array.copy.load"), source.type.elementType()};
            builder_.CreateStore(convertValue(element, destinationType.elementType()).value, destinationPtr);
        }
    }

    ValueInfo emitStructLiteral(const StructLiteralExpr& expression) {
        Type type = Type::structOf(expression.typeName());
        const StructInfo& info = lookupStructInfo(expression.typeName());
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        llvm::AllocaInst* alloca = createEntryAlloca(function, "struct.literal", type);
        builder_.CreateStore(defaultValue(type), alloca);

        for (const auto& field : expression.fields()) {
            const auto found = info.fieldIndices.find(field.first);
            if (found == info.fieldIndices.end()) {
                throw std::runtime_error("struct '" + expression.typeName() + "' has no field '" + field.first + "'");
            }
            Type fieldType = typeFromName(info.fields[found->second].type());
            llvm::Value* ptr = structFieldPointer(alloca, type, found->second);
            ValueInfo contextualVec;
            ValueInfo value = emitContextualVecNew(*field.second, fieldType, contextualVec)
                ? contextualVec
                : convertValue(emitExpr(*field.second), fieldType);
            if (fieldType.isArray() || fieldType.kind() == TypeKind::Struct) {
                copyAggregateValue(value, ptr, fieldType);
            } else {
                builder_.CreateStore(value.value, ptr);
            }
        }

        return {alloca, type, true};
    }

    // T117e / T117f: the single decision point for an index or field access whose
    // TARGET has already been evaluated. The spine walk below calls one of these per
    // level; neither keeps a second copy of the vec/array split, the bounds checks or
    // the aggregate-vs-load rule.
    //
    // The per-level operand (the index expression) is evaluated HERE, inside the op,
    // rather than being collected up front. That is deliberate: the recursive code
    // evaluated target then index at each level, innermost level first, and the order
    // of side effects in an index expression is observable. Collecting every index
    // first and folding afterwards would be the same value and a different program.
    ValueInfo emitIndexOp(const IndexExpr& expression, ValueInfo target) {
        if (target.type.isVec()) {
            Type elementType = target.type.elementType();
            llvm::Value* index = convertValue(emitExpr(expression.index()), Type(TypeKind::I64)).value;
            llvm::Value* length = vecFieldLoad(target.value, 0, "vec.len");
            llvm::Value* data = vecFieldLoad(target.value, 2, "vec.data");
            emitRuntimeCheck(vecIndexOk(index, length), "vec index out of bounds");
            llvm::Value* elementPtr = builder_.CreateInBoundsGEP(llvmType(elementType), data, index, "vec.elem");
            if (elementType.kind() == TypeKind::Struct || elementType.isArray()) {
                return {elementPtr, elementType, true};
            }
            return {builder_.CreateLoad(llvmType(elementType), elementPtr, "vec.load"), elementType};
        }
        if (!target.type.isArray() || !target.isAddress) {
            throw std::runtime_error("cannot index non-array value");
        }

        ValueInfo index = convertValue(emitExpr(expression.index()), Type(TypeKind::I64));
        emitArrayBoundsCheck(index.value, target.type);
        llvm::Value* elementPtr = arrayElementPointer(target.value, target.type, index.value);
        Type elementType = target.type.elementType();
        if (elementType.kind() == TypeKind::Struct || elementType.isArray()) {
            return {elementPtr, elementType, true};
        }
        return {builder_.CreateLoad(llvmType(elementType), elementPtr, "array.load"), elementType};
    }

    ValueInfo emitFieldOp(const FieldAccessExpr& expression, ValueInfo target) {
        if (target.type.kind() != TypeKind::Struct || !target.isAddress) {
            throw std::runtime_error("cannot access field on non-struct value");
        }

        const StructInfo& info = lookupStructInfo(target.type.structName());
        const auto found = info.fieldIndices.find(expression.field());
        if (found == info.fieldIndices.end()) {
            throw std::runtime_error("struct '" + target.type.name() + "' has no field '" + expression.field() + "'");
        }

        Type fieldType = typeFromName(info.fields[found->second].type());
        llvm::Value* ptr = structFieldPointer(target.value, target.type, found->second);
        if (fieldType.isArray() || fieldType.kind() == TypeKind::Struct) {
            return {ptr, fieldType, true};
        }
        return {builder_.CreateLoad(llvmType(fieldType), ptr, "struct.field.load"), fieldType};
    }

    // T117e / T117f: walk an index/field chain instead of recursing through it.
    //
    // emitExpr -> emitIndex -> emitExpr(target) cost one frame pair per level, so 84
    // levels of `a[i][i]…` or `s.f.f…` killed the process with STATUS_STACK_OVERFLOW
    // (exit -1073741571) and no diagnostic, in both --compile and --run.
    //
    // Both node kinds continue through `target`, and a chain can cross them
    // (`c.a[0][0]…`), so ONE walk handles both: flattening a single kind leaves the
    // other as a recursive frame per level, which is why the mixed shape died at 81
    // while both pure spines died at 83. The level tag selects the helper.
    //
    // Evaluation order is preserved exactly: the innermost target is emitted once,
    // then each level from the inside out emits its own index operand and applies.
    ValueInfo emitAccessChain(const Expr& expression) {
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

        ValueInfo accumulator = emitExpr(*cursor);
        for (std::size_t index = spine.size(); index-- > 0;) {
            const AccessLevel& level = spine[index];
            accumulator = (level.index != nullptr) ? emitIndexOp(*level.index, accumulator)
                                                   : emitFieldOp(*level.field, accumulator);
        }
        return accumulator;
    }

    ValueInfo emitFieldAccess(const FieldAccessExpr& expression) {
        return emitAccessChain(expression);
    }

    llvm::Value* structFieldPointer(llvm::Value* structAddress, Type structType, std::size_t fieldIndex) {
        llvm::Value* zero = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0, true);
        llvm::Value* index = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), static_cast<long long>(fieldIndex), true);
        return builder_.CreateInBoundsGEP(llvmType(structType), structAddress, {zero, index}, "struct.field");
    }

    const StructInfo& lookupStructInfo(const std::string& name) const {
        const auto found = structs_.find(name);
        if (found == structs_.end()) {
            throw std::runtime_error("unknown struct type '" + name + "'");
        }
        return found->second;
    }

    ValueInfo emitIndex(const IndexExpr& expression) {
        // T117e: same spine walk as emitFieldAccess - see emitAccessChain. Kept as a
        // named entry point because emitExpr's dispatch and IndexAssignStmt both
        // reach it by name, but it holds no decision of its own.
        return emitAccessChain(expression);
    }

    // Bounds-check a dynamic index into a fixed-length array.
    //
    // Fixed arrays used to be indexed with no check at all, through an
    // `inbounds` GEP: out-of-range access was not even defined behaviour, so
    // `a[99]` on a [3]i32 could return 0, garbage, or be optimised away.
    void emitArrayBoundsCheck(llvm::Value* index, const Type& arrayType) {
        llvm::Value* length = llvm::ConstantInt::get(
            llvm::Type::getInt64Ty(context_),
            static_cast<long long>(arrayType.arrayLength()),
            true);
        emitRuntimeCheck(vecIndexOk(index, length), "array index out of bounds");
    }

    llvm::Value* arrayElementPointer(llvm::Value* arrayAddress, Type arrayType, llvm::Value* index) {
        llvm::Value* zero = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0, true);
        return builder_.CreateGEP(llvmType(arrayType), arrayAddress, {zero, index}, "array.index");
    }

    llvm::StructType* vecHeaderType() {
        if (!vecHeaderType_) {
            vecHeaderType_ = llvm::StructType::create(context_, "miko.vec_header");
            vecHeaderType_->setBody({llvm::Type::getInt64Ty(context_), llvm::Type::getInt64Ty(context_),
                                     llvm::PointerType::get(context_, 0)}, false);
        }
        return vecHeaderType_;
    }

    llvm::Value* vecFieldPointer(llvm::Value* header, unsigned fieldIndex) {
        llvm::Value* zero = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0, true);
        llvm::Value* index = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), fieldIndex, true);
        return builder_.CreateInBoundsGEP(vecHeaderType(), header, {zero, index}, "vec.field");
    }

    llvm::Value* vecFieldLoad(llvm::Value* header, unsigned fieldIndex, const std::string& name) {
        llvm::Type* field = nullptr;
        if (fieldIndex == 2) {
            field = llvm::PointerType::get(context_, 0);
        } else {
            field = llvm::Type::getInt64Ty(context_);
        }
        return builder_.CreateLoad(field, vecFieldPointer(header, fieldIndex), name);
    }

    void vecFieldStore(llvm::Value* header, unsigned fieldIndex, llvm::Value* value) {
        builder_.CreateStore(value, vecFieldPointer(header, fieldIndex));
    }

    llvm::Value* vecIndexOk(llvm::Value* index, llvm::Value* length) {
        auto* int64Type = llvm::Type::getInt64Ty(context_);
        llvm::Value* zero = llvm::ConstantInt::get(int64Type, 0, true);
        llvm::Value* lowerOk = builder_.CreateICmpSGE(index, zero, "vec.index.lower");
        llvm::Value* upperOk = builder_.CreateICmpSLT(index, length, "vec.index.upper");
        return builder_.CreateAnd(lowerOk, upperOk, "vec.index.ok");
    }

    uint64_t vecElementSize(Type vecType) {
        return module_->getDataLayout().getTypeAllocSize(llvmType(vecType.elementType()));
    }

    /* A bare vec_new() carries no element type of its own - Sema returns Unknown for it on
     * purpose, because the type is knowable only from where the result is used. So the call
     * site that knows the target type allocates the header here, and emitCall refuses a
     * vec_new() that arrives without one.
     *
     * There are exactly three contexts that supply a vec type, and all three go through here:
     *   let v: vec<T> = vec_new();      the annotation
     *   S { items: vec_new() }           the field's declared type
     *   return vec_new();                the function's return type
     * The struct-literal one is not hypothetical: stdlib/core/collections.miko builds
     * StringMap and IntMap exactly that way, so missing it would have stopped the standard
     * library's map types from compiling while fixing a bug in their storage.
     *
     * Returns false when this is not a contextual vec_new(), so the caller falls through to
     * the ordinary path. */
    bool emitContextualVecNew(const Expr& initializer, const Type& targetType, ValueInfo& out) {
        if (!targetType.isVec()) return false;
        const auto* call = dynamic_cast<const CallExpr*>(&initializer);
        if (call == nullptr) return false;
        if (canonicalBuiltinName(call->callee()) != "vec_new") return false;
        if (!call->arguments().empty()) return false;   /* let emitCall report the arity error */
        out = ValueInfo{emitVecNew(targetType), targetType};
        return true;
    }


    /* Does a value of this type contain a pointer to something the collector manages?
     *
     * This decides whether a vec of that type needs a scan callback. Getting it wrong in the
     * "no" direction silently reintroduces the use-after-free that 43_vec_string_across_gc
     * pins, so the default for anything unrecognised is "yes" rather than "no".
     *
     * The element count matters: Type::arrayOf keeps the element's kind and only sets
     * arrayLength, so [string; 4] has TypeKind::String. Classifying by kind alone would treat
     * those four pointers as one.
     */
    bool typeNeedsScan(const Type& type) {
        /* Arrays first, and before the kind switch, because an array carries the element's
         * kind: [string; 4] reports TypeKind::String with arrayLength 4. Switching on kind
         * alone would return "needs scan" and then hand the vec to a callback that walks one
         * pointer per element - it would mark the first of every four strings and leave the
         * other three to be freed. That is the same use-after-free, made quieter.
         *
         * A pointer-free array needs nothing; a pointer-bearing array needs a callback that
         * knows the stride, which is per-type work and not wired. */
        if (type.isArray()) {
            if (typeNeedsScan(type.elementType())) {
                unsupportedVecElement(type);
            }
            return false;
        }
        switch (type.kind()) {
        case TypeKind::String:
            return true;
        case TypeKind::Struct:
        case TypeKind::Vec:
            /* A struct can carry strings and a vec can carry anything. Both are legal to
             * declare today but neither is wired: a nested vec's header is itself malloc'd,
             * and a struct's fields are laid out by codegen, so marking them needs a scan
             * callback per layout. Refusing them here is deliberate - the alternative is to
             * emit code that looks supported and corrupts the heap. No test, example or
             * stdlib source uses either today, so nothing that works stops working. */
            unsupportedVecElement(type);
            return true;
        default:
            return false;
        }
    }

    void unsupportedVecElement(const Type& type) {
        throw std::runtime_error("vec<" + type.name() + "> is not GC-safe yet: an element that "
                                 "holds managed pointers needs a per-type scan callback, and "
                                 "only string elements and pointer-free elements are wired up "
                                 "so far. Use a pointer-free element type, or keep the values "
                                 "outside the vec.");
    }

    llvm::Value* emitVecNew(Type vecType) {
        auto* int64Type = llvm::Type::getInt64Ty(context_);
        const uint64_t headerSize = 16 + module_->getDataLayout().getPointerSize();
        llvm::Value* header = nullptr;
        if (typeNeedsScan(vecType.elementType())) {
            /* A vec whose elements are managed pointers is allocated by the collector, not by
             * malloc. That is the whole fix: the stack scan can only follow what the collector
             * knows about, and a malloc'd header is invisible, so the elements it pointed at
             * were freed while the program still held them. The callback walks the elements.
             *
             * Only the header becomes a GC object; the element buffer stays malloc'd and is
             * still grown with realloc. That keeps this change to one call site and avoids the
             * realloc/GC incompatibility entirely - realloc would move a payload the collector
             * holds a block header for. The buffer already leaked on growth before this
             * change, and still does; reclaiming it is a separate piece of work that needs the
             * element count available to the callback. */
            header = builder_.CreateCall(gcAllocObject_,
                {llvm::ConstantInt::get(int64Type, static_cast<long long>(headerSize), true),
                 vecScan_},
                "vec.new.header");
        } else {
            header = builder_.CreateCall(malloc_, {llvm::ConstantInt::get(int64Type, static_cast<long long>(headerSize), true)}, "vec.new.header");
        }
        vecFieldStore(header, 0, llvm::ConstantInt::get(int64Type, 0, true));
        vecFieldStore(header, 1, llvm::ConstantInt::get(int64Type, 0, true));
        vecFieldStore(header, 2, llvm::ConstantPointerNull::get(llvm::PointerType::get(context_, 0)));
        return header;
    }

    void emitVecPush(llvm::Value* header, Type vecType, ValueInfo element) {
        auto* int64Type = llvm::Type::getInt64Ty(context_);
        auto* ptrType = llvm::PointerType::get(context_, 0);
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        auto* growBlock = llvm::BasicBlock::Create(context_, "vec.grow", function);
        auto* appendBlock = llvm::BasicBlock::Create(context_, "vec.append");
        auto* doneBlock = llvm::BasicBlock::Create(context_, "vec.done");
        llvm::BasicBlock* conditionBlock = builder_.GetInsertBlock();

        ValueInfo elementValue = convertValue(element, vecType.elementType());
        llvm::Value* length = vecFieldLoad(header, 0, "vec.push.len");
        llvm::Value* capacity = vecFieldLoad(header, 1, "vec.push.cap");
        llvm::Value* data = vecFieldLoad(header, 2, "vec.push.data");

        builder_.CreateCondBr(builder_.CreateICmpSLT(length, capacity, "vec.has.cap"), appendBlock, growBlock);

        builder_.SetInsertPoint(growBlock);
        llvm::Value* doubled = builder_.CreateMul(capacity, llvm::ConstantInt::get(int64Type, 2, true), "vec.cap.x2");
        llvm::Value* zeroCap = builder_.CreateICmpEQ(capacity, llvm::ConstantInt::get(int64Type, 0, true), "vec.cap.zero");
        llvm::Value* nextCapacity = builder_.CreateSelect(zeroCap, llvm::ConstantInt::get(int64Type, 4, true), doubled, "vec.cap.next");
        llvm::Value* byteCapacity = builder_.CreateMul(nextCapacity, llvm::ConstantInt::get(int64Type, static_cast<long long>(vecElementSize(vecType)), true), "vec.cap.bytes");
        llvm::Value* grownData = builder_.CreateCall(realloc_, {data, byteCapacity}, "vec.data.grown");
        emitRuntimeCheck(builder_.CreateICmpNE(grownData, llvm::ConstantPointerNull::get(ptrType), "vec.grow.ok"), "failed to grow vec");
        vecFieldStore(header, 1, nextCapacity);
        vecFieldStore(header, 2, grownData);
        llvm::BasicBlock* grownFrom = builder_.GetInsertBlock();
        builder_.CreateBr(appendBlock);

        function->insert(function->end(), appendBlock);
        builder_.SetInsertPoint(appendBlock);
        llvm::Value* effectiveData = builder_.CreatePHI(ptrType, 2, "vec.data.phi");
        static_cast<llvm::PHINode*>(effectiveData)->addIncoming(data, conditionBlock);
        static_cast<llvm::PHINode*>(effectiveData)->addIncoming(grownData, grownFrom);
        llvm::Value* elementPtr = builder_.CreateInBoundsGEP(llvmType(vecType.elementType()), effectiveData, length, "vec.push.slot");
        Type elementType = vecType.elementType();
        if (elementType.kind() == TypeKind::Struct || elementType.isArray()) {
            ValueInfo source = materializeAggregate(elementValue);
            builder_.CreateMemCpy(elementPtr, llvm::MaybeAlign(), source.value, llvm::MaybeAlign(), module_->getDataLayout().getTypeAllocSize(llvmType(elementType)));
        } else {
            builder_.CreateStore(elementValue.value, elementPtr);
        }
        vecFieldStore(header, 0, builder_.CreateAdd(length, llvm::ConstantInt::get(int64Type, 1, true), "vec.len.next"));
        builder_.CreateBr(doneBlock);

        function->insert(function->end(), doneBlock);
        builder_.SetInsertPoint(doneBlock);
    }

    ValueInfo emitVecPop(llvm::Value* header, Type vecType) {
        auto* int64Type = llvm::Type::getInt64Ty(context_);
        llvm::Value* length = vecFieldLoad(header, 0, "vec.pop.len");
        llvm::Value* data = vecFieldLoad(header, 2, "vec.pop.data");
        emitRuntimeCheck(builder_.CreateICmpSGT(length, llvm::ConstantInt::get(int64Type, 0, true), "vec.pop.nonempty"), "vec_pop from empty vec");
        llvm::Value* lastIndex = builder_.CreateSub(length, llvm::ConstantInt::get(int64Type, 1, true), "vec.pop.last");
        llvm::Value* elementPtr = builder_.CreateInBoundsGEP(llvmType(vecType.elementType()), data, lastIndex, "vec.pop.slot");
        Type elementType = vecType.elementType();
        vecFieldStore(header, 0, lastIndex);
        if (elementType.kind() == TypeKind::Struct || elementType.isArray()) {
            llvm::Function* function = builder_.GetInsertBlock()->getParent();
            llvm::AllocaInst* slot = createEntryAlloca(function, "vec.pop.struct", elementType);
            builder_.CreateMemCpy(slot, llvm::MaybeAlign(), elementPtr, llvm::MaybeAlign(), module_->getDataLayout().getTypeAllocSize(llvmType(elementType)));
            return {slot, elementType, true};
        }
        return {builder_.CreateLoad(llvmType(elementType), elementPtr, "vec.pop.value"), elementType};
    }

    void emitVecSet(llvm::Value* header, Type vecType, llvm::Value* index, ValueInfo value) {
        llvm::Value* length = vecFieldLoad(header, 0, "vec.set.len");
        llvm::Value* data = vecFieldLoad(header, 2, "vec.set.data");
        emitRuntimeCheck(vecIndexOk(index, length), "vec index out of bounds");
        llvm::Value* elementPtr = builder_.CreateInBoundsGEP(llvmType(vecType.elementType()), data, index, "vec.set.slot");
        Type elementType = vecType.elementType();
        ValueInfo elementValue = convertValue(value, elementType);
        if (elementType.kind() == TypeKind::Struct || elementType.isArray()) {
            ValueInfo source = materializeAggregate(elementValue);
            builder_.CreateMemCpy(elementPtr, llvm::MaybeAlign(), source.value, llvm::MaybeAlign(), module_->getDataLayout().getTypeAllocSize(llvmType(elementType)));
        } else {
            builder_.CreateStore(elementValue.value, elementPtr);
        }
    }

    void emitVecReserve(llvm::Value* header, Type vecType, llvm::Value* requested) {
        auto* int64Type = llvm::Type::getInt64Ty(context_);
        auto* ptrType = llvm::PointerType::get(context_, 0);
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        auto* growBlock = llvm::BasicBlock::Create(context_, "vec.reserve.grow", function);
        auto* doneBlock = llvm::BasicBlock::Create(context_, "vec.reserve.done");

        llvm::Value* capacity = vecFieldLoad(header, 1, "vec.reserve.cap");
        llvm::Value* data = vecFieldLoad(header, 2, "vec.reserve.data");
        builder_.CreateCondBr(builder_.CreateICmpSGT(requested, capacity, "vec.reserve.needed"), growBlock, doneBlock);

        builder_.SetInsertPoint(growBlock);
        llvm::Value* byteCapacity = builder_.CreateMul(requested, llvm::ConstantInt::get(int64Type, static_cast<long long>(vecElementSize(vecType)), true), "vec.reserve.bytes");
        llvm::Value* grownData = builder_.CreateCall(realloc_, {data, byteCapacity}, "vec.reserve.grown");
        emitRuntimeCheck(builder_.CreateICmpNE(grownData, llvm::ConstantPointerNull::get(ptrType), "vec.reserve.ok"), "failed to reserve vec capacity");
        vecFieldStore(header, 1, requested);
        vecFieldStore(header, 2, grownData);
        builder_.CreateBr(doneBlock);

        function->insert(function->end(), doneBlock);
        builder_.SetInsertPoint(doneBlock);
    }

    void emitSeed(llvm::Value* seed) {
        builder_.CreateStore(seed, rngState_);
    }

    ValueInfo emitRand() {
        auto* int64Type = llvm::Type::getInt64Ty(context_);
        // SplitMix64, identical to the interpreter implementation: the state
        // advances by the golden ratio constant on every call.
        llvm::Value* state = builder_.CreateLoad(int64Type, rngState_, "rand.state");
        llvm::Value* advanced = builder_.CreateAdd(state, llvm::ConstantInt::get(int64Type, 0x9E3779B97F4A7C15LL, true), "rand.state.next");
        builder_.CreateStore(advanced, rngState_);

        llvm::Value* z1 = builder_.CreateXor(advanced, builder_.CreateLShr(advanced, llvm::ConstantInt::get(int64Type, 30, true), "rand.shr30"), "rand.z1");
        llvm::Value* z2 = builder_.CreateMul(z1, llvm::ConstantInt::get(int64Type, 0xBF58476D1CE4E5B9LL, true), "rand.z2");
        llvm::Value* z3 = builder_.CreateXor(z2, builder_.CreateLShr(z2, llvm::ConstantInt::get(int64Type, 27, true), "rand.shr27"), "rand.z3");
        llvm::Value* z4 = builder_.CreateMul(z3, llvm::ConstantInt::get(int64Type, 0x94D049BB13511EF9LL, true), "rand.z4");
        llvm::Value* result = builder_.CreateXor(z4, builder_.CreateLShr(z4, llvm::ConstantInt::get(int64Type, 31, true), "rand.shr31"), "rand.result");
        return {result, Type(TypeKind::I64)};
    }

    ValueInfo emitEnumMember(const std::string& qualifiedName) {
        const std::size_t separator = qualifiedName.find("::");
        const std::string enumName = qualifiedName.substr(0, separator);
        const std::string memberName = qualifiedName.substr(separator + 2);
        const auto found = enums_.find(enumName);
        if (found == enums_.end()) {
            throw std::runtime_error("unknown enum '" + enumName + "'");
        }
        const auto member = found->second.memberIndices.find(memberName);
        if (member == found->second.memberIndices.end()) {
            throw std::runtime_error("enum '" + enumName + "' has no member '" + memberName + "'");
        }
        return {llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), static_cast<long long>(member->second), true), Type::enumOf(enumName)};
    }

    // T117d: the single decision point for a unary operator whose operand has
    // ALREADY been evaluated. The spine walk in emitUnary and the type guess in
    // inferExprType both call one of these two helpers; neither keeps a second
    // copy of the T55 sign-on-literal rule, the float path or the bool rule.
    ValueInfo emitUnaryOp(const UnaryExpr& expression, ValueInfo operand) {
        // T55 S1: emit a signed literal as ONE constant at the width the signed
        // value needs. The old path built the positive magnitude first and negated
        // it afterwards, which is exactly how the type and the value came apart:
        // the operand node typed as i64, so the negation happened in i64, and a
        // declaration of type i32 had an i64 expression to narrow.
        long long negated = 0;
        if (negatedIntegerLiteralValue(expression, negated)) {
            if (integerLiteralFitsI32(negated)) {
                return {llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), negated, true), Type(TypeKind::I32)};
            }
            return {llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), negated, true), Type(TypeKind::I64)};
        }

        if (expression.op() == "!") {
            ValueInfo value = convertToBool(operand);
            return {builder_.CreateNot(value.value), Type(TypeKind::Bool)};
        }
        if (expression.op() == "-") {
            if (!operand.type.isNumeric()) {
                throw std::runtime_error("unary '-' requires a numeric operand");
            }
            if (operand.type.isFloat()) {
                return {builder_.CreateFNeg(operand.value), operand.type};
            }
            return {builder_.CreateNeg(operand.value), operand.type};
        }
        throw std::runtime_error("unsupported unary operator in native codegen: " + expression.op());
    }

    ValueInfo emitUnary(const UnaryExpr& expression) {
        // T117d: flatten a left-deep run of unary operators with an explicit
        // stack. emitExpr -> emitUnary -> emitExpr(operand) used to cost one
        // frame pair per '!'; 81 terms killed the process with
        // STATUS_STACK_OVERFLOW (exit -1073741571) and no diagnostic. As in
        // T117b, the rule is: collect the spine, evaluate the innermost operand
        // once, then apply each level's own operator from the inside out.
        std::vector<const UnaryExpr*> spine;
        const Expr* cursor = &expression;
        while (const auto* inner = dynamic_cast<const UnaryExpr*>(cursor)) {
            spine.push_back(inner);
            cursor = &inner->operand();
        }

        ValueInfo accumulator = emitExpr(*cursor);
        for (std::size_t index = spine.size(); index-- > 0;) {
            accumulator = emitUnaryOp(*spine[index], accumulator);
        }
        return accumulator;
    }

    ValueInfo emitBinary(const BinaryExpr& expression) {
        const std::string& op = expression.op();

        // `&&` and `||` must not evaluate the right operand when the left one
        // already decides the result. Evaluating both eagerly made the guard
        // pattern `i < n && char_at(text, i) != ' '` read past the end of the
        // string and abort, and made `x != 0 && 10 / x > 1` divide by zero.
        if (op == "&&" || op == "||") {
            const bool isAnd = (op == "&&");
            llvm::Function* function = builder_.GetInsertBlock()->getParent();

            // T117: flatten a left-deep run of the SAME short-circuit operator into a
            // linear chain of blocks.
            //
            // `((a || b) || c)` used to cost one emitExpr frame per term, so a 700-term
            // chain exhausted the 1 MB stack and cpp died with STATUS_STACK_OVERFLOW
            // (exit -1073741571) and no diagnostic. This is the shape a generated table
            // takes - stdlib measured 677 letter ranges - so it is the case that matters.
            //
            // Only a run of the SAME operator is flattened. A different operator starts
            // a sub-term that is emitted by the ordinary recursive path, and its depth is
            // then the number of alternating operators, which is small in real code.
            std::vector<const BinaryExpr*> spine;
            const Expr* cursor = &expression;
            while (const auto* inner = dynamic_cast<const BinaryExpr*>(cursor)) {
                if (inner->op() != op) {
                    break;
                }
                spine.push_back(inner);
                cursor = &inner->left();
            }

            // Operand order is evaluation order: the innermost left first, then each
            // level's right operand walking back out. For ((a||b)||c) that is a, b, c.
            std::vector<const Expr*> operands;
            operands.push_back(cursor);
            for (std::size_t k = spine.size(); k-- > 0;) {
                operands.push_back(&spine[k]->right());
            }

            auto* merge = llvm::BasicBlock::Create(context_, isAnd ? "and.end" : "or.end");
            std::vector<llvm::Value*> incoming;
            std::vector<llvm::BasicBlock*> incomingBlocks;

            for (std::size_t i = 0; i < operands.size(); ++i) {
                llvm::Value* cond = convertToBool(emitExpr(*operands[i])).value;
                llvm::BasicBlock* here = builder_.GetInsertBlock();
                if (here->getTerminator()) {
                    // The operand cannot fall through: the whole expression is decided
                    // on this path and there is no merge to reach.
                    return {cond, Type(TypeKind::Bool)};
                }
                incoming.push_back(llvm::ConstantInt::get(llvm::Type::getInt1Ty(context_), isAnd ? 0 : 1));
                incomingBlocks.push_back(here);
                if (i + 1 == operands.size()) {
                    // The last operand's own value is the result when nothing decided
                    // earlier, so it replaces the placeholder pushed just above.
                    incoming.back() = cond;
                    builder_.CreateBr(merge);
                    break;
                }
                auto* next = llvm::BasicBlock::Create(context_, isAnd ? "and.next" : "or.next");
                // && : false decides, so jump to the merge on false. || : true decides.
                if (isAnd) {
                    builder_.CreateCondBr(cond, next, merge);
                } else {
                    builder_.CreateCondBr(cond, merge, next);
                }
                function->insert(function->end(), next);
                builder_.SetInsertPoint(next);
            }

            function->insert(function->end(), merge);
            builder_.SetInsertPoint(merge);
            auto* result = builder_.CreatePHI(llvm::Type::getInt1Ty(context_), static_cast<unsigned>(incoming.size()),
                                              isAnd ? "and.result" : "or.result");
            for (std::size_t i = 0; i < incoming.size(); ++i) {
                result->addIncoming(incoming[i], incomingBlocks[i]);
            }
            return {result, Type(TypeKind::Bool)};
        }

        // T117b: flatten a left-deep run of arithmetic operators with an explicit
        // evaluation stack. The && / || path above cannot be reused: a short-circuit
        // operand only decides "continue or stop", while every arithmetic level must
        // evaluate BOTH operands, emit one instruction, and hand the result outward.
        // Without this, emitExpr -> emitBinary -> emitExpr(left) costs one frame pair
        // per term and 700 terms killed the process with STATUS_STACK_OVERFLOW
        // (exit -1073741571) and no diagnostic.
        //
        // The boundary is the operator CLASS, not a single spelling: only + - * / %
        // join the spine. A left child whose node is not binary, or whose operator is
        // not in that set (e.g. `==`, `<`, `&&`), stops the run and is emitted by the
        // ordinary recursive path. Right operands are ALWAYS emitted through emitExpr,
        // so in `a + b * c` the `b * c` subtree is a right operand of `+` and keeps its
        // own precedence: it is never swallowed by the outer run.
        //
        // `-` and `/` are not associative. Folding from the innermost spine entry
        // outward, each time with that entry's own operator, preserves the exact AST
        // order: ((a - b) - c) stays (a - b) - c. An n-ary instruction would be wrong.
        if (isFlattenableArithmeticOp(op)) {
            std::vector<const BinaryExpr*> spine;
            const Expr* cursor = &expression;
            while (const auto* inner = dynamic_cast<const BinaryExpr*>(cursor)) {
                if (!isFlattenableArithmeticOp(inner->op())) {
                    break;
                }
                spine.push_back(inner);
                cursor = &inner->left();
            }

            // Evaluation order is identical to the recursive path: the innermost
            // left operand first, then each level's right operand walking back out.
            ValueInfo accumulator = emitExpr(*cursor);
            for (std::size_t k = spine.size(); k-- > 0;) {
                ValueInfo right = emitExpr(spine[k]->right());
                accumulator = emitBinaryOp(spine[k]->op(), accumulator, right);
            }
            return accumulator;
        }

        ValueInfo left = emitExpr(expression.left());
        ValueInfo right = emitExpr(expression.right());
        return emitBinaryOp(op, left, right, &expression);
    }

    static bool isFlattenableArithmeticOp(const std::string& op) {
        return op == "+" || op == "-" || op == "*" || op == "/" || op == "%";
    }

    // The one decision point for a binary operation whose operands have ALREADY been
    // evaluated. Both the recursive path and the flattened arithmetic path call it, so
    // commonType, the string and ptr special cases, the numeric conversions, and the
    // division checks cannot drift between the two. This helper takes values, not an
    // AST node: synthesising a node for the iterative path would duplicate the AST
    // that the flattening exists to avoid walking.
    ValueInfo emitBinaryOp(const std::string& op, ValueInfo left, ValueInfo right, const BinaryExpr* node = nullptr) {
        if (op == "+" && left.type.kind() == TypeKind::String && right.type.kind() == TypeKind::String) {
            return emitStringConcat(left.value, right.value);
        }

        if ((op == "==" || op == "!=" || op == "<" || op == "<=" || op == ">" || op == ">=")
            && left.type.kind() == TypeKind::String && right.type.kind() == TypeKind::String) {
            return emitStringCompare(op, left.value, right.value);
        }

        // Two raw addresses compare as addresses: icmp on the pointers themselves.
        //
        // This sits ABOVE commonType rather than inside it, mirroring how string is
        // handled earlier in this function, for the same reason: commonType is a numeric-promotion
        // function, and a pointer comparison is not a numeric operation. Routing `ptr`
        // through commonType made it fall into that function's non-numeric rejection
        // (`!left.isNumeric()` -> Unknown), after which this builder's isUnknown guard
        // threw "operator '==' cannot be lowered for 'ptr' and 'ptr'".
        //
        // Keeping commonType ignorant of `ptr` also keeps it honest: the one job it has
        // is choosing a wider numeric type, and there is no widening between two
        // addresses. Only == and != are offered here, matching the type checker, which
        // refuses `<` and friends on ptr because two addresses have no defined order in
        // C. That refusal lives in the front ends, so this branch never sees them.
        if ((op == "==" || op == "!=")
            && left.type.kind() == TypeKind::Ptr && right.type.kind() == TypeKind::Ptr) {
            if (op == "==") return {builder_.CreateICmpEQ(left.value, right.value), Type(TypeKind::Bool)};
            return {builder_.CreateICmpNE(left.value, right.value), Type(TypeKind::Bool)};
        }

        // T123: a declared ptr's arithmetic and its null test, mirroring the self
        // backend's branches in codegen_ll.miko. Byte-granular GEP and nothing else;
        // `p - q` is the one place a ptrtoint is emitted, and it is emitted twice to
        // produce a distance the caller cannot otherwise compute.
        //
        // The null test keys on the AST, not on the value: `binary.right()` has to BE an
        // IntegerExpr holding "0". Sema already refused every other integer against a
        // ptr, so reaching here with a non-literal means sema and this function have
        // drifted apart - which is why the check is repeated rather than assumed.
        auto isZeroLiteral = [](const Expr* e) -> bool {
            const auto* integer = dynamic_cast<const IntegerExpr*>(e);
            return integer != nullptr && integer->value() == "0";
        };
        llvm::Value* nullPointer = llvm::ConstantPointerNull::get(llvm::PointerType::get(context_, 0));
        if (op == "==" || op == "!=") {
            if (left.type.kind() == TypeKind::Ptr && node != nullptr && isZeroLiteral(&node->right())) {
                return {op == "==" ? builder_.CreateICmpEQ(left.value, nullPointer) : builder_.CreateICmpNE(left.value, nullPointer),
                        Type(TypeKind::Bool)};
            }
            if (right.type.kind() == TypeKind::Ptr && node != nullptr && isZeroLiteral(&node->left())) {
                return {op == "==" ? builder_.CreateICmpEQ(right.value, nullPointer) : builder_.CreateICmpNE(right.value, nullPointer),
                        Type(TypeKind::Bool)};
            }
        }
        if (op == "+" && left.type.kind() == TypeKind::Ptr) {
            return {builder_.CreateGEP(llvm::Type::getInt8Ty(context_), left.value, right.value, "ptr.add"), Type(TypeKind::Ptr)};
        }
        if (op == "+" && right.type.kind() == TypeKind::Ptr) {
            return {builder_.CreateGEP(llvm::Type::getInt8Ty(context_), right.value, left.value, "ptr.add"), Type(TypeKind::Ptr)};
        }
        if (op == "-" && left.type.kind() == TypeKind::Ptr && right.type.kind() != TypeKind::Ptr) {
            llvm::Value* back = builder_.CreateNeg(right.value, "ptr.back");
            return {builder_.CreateGEP(llvm::Type::getInt8Ty(context_), left.value, back, "ptr.sub"), Type(TypeKind::Ptr)};
        }
        if (op == "-" && left.type.kind() == TypeKind::Ptr && right.type.kind() == TypeKind::Ptr) {
            llvm::Value* a = builder_.CreatePtrToInt(left.value, llvm::Type::getInt64Ty(context_), "ptr.a");
            llvm::Value* b = builder_.CreatePtrToInt(right.value, llvm::Type::getInt64Ty(context_), "ptr.b");
            return {builder_.CreateSub(a, b, "ptr.dist"), Type(TypeKind::I64)};
        }

        Type type = commonType(left.type, right.type);
        if (type.isUnknown()
            && (op == "==" || op == "!=")
            && left.type == right.type
            && left.type.isEnum()) {
            type = left.type;
        }
        if (type.isUnknown()) {
            throw std::runtime_error("operator '" + op + "' cannot be lowered for '" + left.type.name() + "' and '" + right.type.name() + "'");
        }

        left = convertValue(left, type);
        right = convertValue(right, type);

        // T104: bitwise operators and shifts. Sema accepted only i32/i64 operands,
        // and the common (wider) integer type has already been applied above.
        if (op == "&" || op == "|" || op == "^" || op == "<<" || op == ">>") {
            if (op == "&") return {builder_.CreateAnd(left.value, right.value), type};
            if (op == "|") return {builder_.CreateOr(left.value, right.value), type};
            if (op == "^") return {builder_.CreateXor(left.value, right.value), type};

            // The shift count is masked to the width's low bits: i32 & 31, i64 & 63.
            // LLVM's shl/ashr is poison when count >= width; masking makes the
            // operation total and matches the interpreter and the self backend.
            // `>>` is arithmetic (sign-filling) right shift.
            const uint64_t width = type.kind() == TypeKind::I32 ? 32u : 64u;
            llvm::Value* mask = llvm::ConstantInt::get(llvmType(type), width - 1);
            llvm::Value* count = builder_.CreateAnd(right.value, mask, "shift.count");
            if (op == "<<") return {builder_.CreateShl(left.value, count), type};
            return {builder_.CreateAShr(left.value, count), type};
        }

        if (op == "+" || op == "-" || op == "*" || op == "/" || op == "%") {
            if (type.isFloat()) {
                if (op == "+") return {builder_.CreateFAdd(left.value, right.value), type};
                if (op == "-") return {builder_.CreateFSub(left.value, right.value), type};
                if (op == "*") return {builder_.CreateFMul(left.value, right.value), type};
                if (op == "/") return {builder_.CreateFDiv(left.value, right.value), type};
                if (op == "%") return {builder_.CreateFRem(left.value, right.value), type};
            }

            if (op == "+") return {builder_.CreateAdd(left.value, right.value), type};
            if (op == "-") return {builder_.CreateSub(left.value, right.value), type};
            if (op == "*") return {builder_.CreateMul(left.value, right.value), type};
            if (op == "/" || op == "%") {
                // Integer division by zero is undefined behaviour; without this
                // check a compiled program died with STATUS_INTEGER_DIVIDE_BY_ZERO
                // and no message at all.
                llvm::Value* zero = llvm::ConstantInt::get(llvmType(type), 0, true);
                emitRuntimeCheck(
                    builder_.CreateICmpNE(right.value, zero, "divisor.nonzero"),
                    op == "/" ? "division by zero" : "remainder by zero");

                // INT_MIN / -1 is undefined too, and unlike division by zero it has no message:
                // the quotient is not representable, so LLVM does not define a result. Measured on
                // this toolchain, the same expression kills the process with 0xC0000095 at -O0 and
                // is folded into a silent 0 at -O2 - a crash and a wrong answer, neither of them
                // INT_MIN. So the pair has to be answered without executing the division.
                //
                // A select will not do it. The sdiv instruction still executes and its undefinedness
                // is not a value a select can mask, so this branches with real blocks and the
                // division only appears on the path where it is defined. The remainder answers 0
                // for the same pair, and INT_MIN is what two's-complement division returns when the
                // result is allowed to wrap, which is the behaviour the interpreter and the
                // self-hosted backend both produce.
                llvm::Type* integerType = llvmType(type);
                auto* integer = llvm::cast<llvm::IntegerType>(integerType);
                llvm::Value* intMin = llvm::ConstantInt::get(
                    integerType, llvm::APInt::getSignedMinValue(integer->getBitWidth()));
                llvm::Value* minusOne = llvm::ConstantInt::get(integerType, -1, true);
                llvm::Value* isMin = builder_.CreateICmpEQ(left.value, intMin, "div.left.min");
                llvm::Value* isNegOne = builder_.CreateICmpEQ(right.value, minusOne, "div.right.negone");
                llvm::Value* overflow = builder_.CreateAnd(isMin, isNegOne, "div.overflow");

                llvm::Function* function = builder_.GetInsertBlock()->getParent();
                auto* specialBlock = llvm::BasicBlock::Create(context_, "div.overflow.special", function);
                auto* normalBlock = llvm::BasicBlock::Create(context_, "div.normal", function);
                auto* mergeBlock = llvm::BasicBlock::Create(context_, "div.result", function);
                builder_.CreateCondBr(overflow, specialBlock, normalBlock);

                builder_.SetInsertPoint(specialBlock);
                llvm::Value* special = (op == "/")
                    ? intMin
                    : llvm::ConstantInt::get(integerType, 0, true);
                builder_.CreateBr(mergeBlock);

                builder_.SetInsertPoint(normalBlock);
                llvm::Value* normal = (op == "/")
                    ? builder_.CreateSDiv(left.value, right.value)
                    : builder_.CreateSRem(left.value, right.value);
                builder_.CreateBr(mergeBlock);

                builder_.SetInsertPoint(mergeBlock);
                llvm::PHINode* result = builder_.CreatePHI(integerType, 2, "div.value");
                result->addIncoming(special, specialBlock);
                result->addIncoming(normal, normalBlock);
                return {result, type};
            }
        }

        if (op == "==" || op == "!=" || op == "<" || op == "<=" || op == ">" || op == ">=") {
            if (type.isFloat()) {
                if (op == "==") return {builder_.CreateFCmpOEQ(left.value, right.value), Type(TypeKind::Bool)};
                if (op == "!=") return {builder_.CreateFCmpONE(left.value, right.value), Type(TypeKind::Bool)};
                if (op == "<") return {builder_.CreateFCmpOLT(left.value, right.value), Type(TypeKind::Bool)};
                if (op == "<=") return {builder_.CreateFCmpOLE(left.value, right.value), Type(TypeKind::Bool)};
                if (op == ">") return {builder_.CreateFCmpOGT(left.value, right.value), Type(TypeKind::Bool)};
                if (op == ">=") return {builder_.CreateFCmpOGE(left.value, right.value), Type(TypeKind::Bool)};
            }

            if (op == "==") return {builder_.CreateICmpEQ(left.value, right.value), Type(TypeKind::Bool)};
            if (op == "!=") return {builder_.CreateICmpNE(left.value, right.value), Type(TypeKind::Bool)};
            if (op == "<") return {builder_.CreateICmpSLT(left.value, right.value), Type(TypeKind::Bool)};
            if (op == "<=") return {builder_.CreateICmpSLE(left.value, right.value), Type(TypeKind::Bool)};
            if (op == ">") return {builder_.CreateICmpSGT(left.value, right.value), Type(TypeKind::Bool)};
            if (op == ">=") return {builder_.CreateICmpSGE(left.value, right.value), Type(TypeKind::Bool)};
        }

        throw std::runtime_error("unsupported binary operator in native codegen: " + op);
    }

    // A miko string constant, laid out exactly like the runtime allocator lays
    // out a dynamic one: a length word, a capacity word, then the text, then a
    // NUL. Capacity equals length here, which is what tells miko_str_append it
    // must copy instead of writing into read-only memory. The value returned
    // points at the text, so the C ABI still sees a `char*`.
    // llvm::CreateGlobalStringPtr cannot be used for this: it emits the bytes
    // with no header, and then len() would read whatever preceded the literal.
    llvm::Constant* createManagedString(const std::string& text) {
        std::vector<uint8_t> bytes;
        uint64_t length = static_cast<uint64_t>(text.size());
        // length, then capacity - both equal for a literal.
        for (int word = 0; word < 2; ++word) {
            for (int shift = 0; shift < 8; ++shift) {
                bytes.push_back(static_cast<uint8_t>((length >> (8 * shift)) & 0xFF));
            }
        }
        bytes.insert(bytes.end(), text.begin(), text.end());
        bytes.push_back(0);

        auto* data = llvm::ConstantDataArray::get(context_, bytes);
        auto* global = new llvm::GlobalVariable(
            *module_, data->getType(), true, llvm::GlobalValue::PrivateLinkage, data, ".str.managed");
        global->setAlignment(llvm::Align(8));

        auto* int64Type = llvm::Type::getInt64Ty(context_);
        auto* zero = llvm::ConstantInt::get(int64Type, 0);
        auto* headerSize = llvm::ConstantInt::get(int64Type, 16);
        // A constant expression, not an instruction: defaultValue() needs a
        // Constant for zero-initialising a string, and a constant folds just as
        // well inside a function body.
        return llvm::ConstantExpr::getInBoundsGetElementPtr(
            data->getType(), global, llvm::ArrayRef<llvm::Constant*>{zero, headerSize});
    }

    ValueInfo emitStringConcat(llvm::Value* left, llvm::Value* right) {
        return {builder_.CreateCall(strConcat_, {left, right}, "string.concat"), Type(TypeKind::String)};
    }

    // append_str(dst, piece) - build a string in a loop without the quadratic
    // copy that `dst = dst + piece` costs. See miko_str_append in the runtime for
    // the ownership rule: the caller must not keep another reference to dst.
    ValueInfo emitStringAppend(llvm::Value* dst, llvm::Value* piece) {
        return {builder_.CreateCall(strAppend_, {dst, piece}, "string.append"), Type(TypeKind::String)};
    }

    ValueInfo emitStringCompare(const std::string& op, llvm::Value* left, llvm::Value* right) {
        llvm::Value* compared = builder_.CreateCall(strcmp_, {left, right}, "string.cmp");
        llvm::Value* zero = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0, true);

        if (op == "==") return {builder_.CreateICmpEQ(compared, zero), Type(TypeKind::Bool)};
        if (op == "!=") return {builder_.CreateICmpNE(compared, zero), Type(TypeKind::Bool)};
        if (op == "<") return {builder_.CreateICmpSLT(compared, zero), Type(TypeKind::Bool)};
        if (op == "<=") return {builder_.CreateICmpSLE(compared, zero), Type(TypeKind::Bool)};
        if (op == ">") return {builder_.CreateICmpSGT(compared, zero), Type(TypeKind::Bool)};
        if (op == ">=") return {builder_.CreateICmpSGE(compared, zero), Type(TypeKind::Bool)};

        throw std::runtime_error("unsupported string comparison operator: " + op);
    }

    ValueInfo emitCall(const CallExpr& expression) {
        const std::string builtinName = canonicalBuiltinName(expression.callee());

        if (builtinName == "print") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("print expects exactly one argument");
            }

            ValueInfo argument = emitExpr(*expression.arguments().front());
            emitPrint(argument);
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "len") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("len expects exactly one argument");
            }

            ValueInfo argument = emitExpr(*expression.arguments().front());
            if (argument.type.kind() == TypeKind::String) {
                return {builder_.CreateCall(strLen_, {argument.value}, "string.len"), Type(TypeKind::I64)};
            }
            if (argument.type.isVec()) {
                return {vecFieldLoad(argument.value, 0, "vec.len"), Type(TypeKind::I64)};
            }
            if (argument.type.isArray()) {
                return {llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), static_cast<long long>(argument.type.arrayLength()), true), Type(TypeKind::I64)};
            }
            throw std::runtime_error("len expects a string, array, or vec");
        }

        if (builtinName == "gc_stat") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("gc_stat expects exactly one argument");
            }

            ValueInfo argument = emitExpr(*expression.arguments().front());
            if (argument.type.kind() != TypeKind::String) {
                throw std::runtime_error("gc_stat expects a counter name");
            }
            return {builder_.CreateCall(gcStat_, {argument.value}, "gc.stat"), Type(TypeKind::I64)};
        }

        // T123 raw memory. Byte-granular GEP, never a typed one: the collector computes
        // offsets from sizeof-style constants it owns, and a typed GEP would silently
        // scale them. Not inbounds either - a collector legitimately walks one past the
        // end of a block to find the next header, and `inbounds` would make that
        // undefined behaviour the optimiser is free to exploit.
        if (builtinName == "ptr_offset" || builtinName == "ptr_load_i64" || builtinName == "ptr_store_i64"
            || builtinName == "ptr_load_ptr" || builtinName == "ptr_store_ptr"
            || builtinName == "ptr_load_i32" || builtinName == "ptr_store_i32"
            || builtinName == "ptr_load_u8" || builtinName == "ptr_store_u8") {
            const bool isStore = builtinName == "ptr_store_i64" || builtinName == "ptr_store_ptr"
                              || builtinName == "ptr_store_i32" || builtinName == "ptr_store_u8";
            const std::size_t expected = isStore ? 3 : 2;
            if (expression.arguments().size() != expected) {
                throw std::runtime_error(builtinName + " expects " + std::to_string(expected) + " arguments");
            }
            ValueInfo base = emitExpr(*expression.arguments()[0]);
            if (base.type.kind() != TypeKind::Ptr) {
                throw std::runtime_error(builtinName + " expects a declared ptr as its first argument, got '" + base.type.name() + "'");
            }
            ValueInfo offset = convertValue(emitExpr(*expression.arguments()[1]), Type(TypeKind::I64));
            llvm::Value* address = builder_.CreateGEP(llvm::Type::getInt8Ty(context_), base.value, offset.value, "ptr.addr");
            if (builtinName == "ptr_offset") {
                return {address, Type(TypeKind::Ptr)};
            }
            if (builtinName == "ptr_load_i64") {
                return {builder_.CreateLoad(llvm::Type::getInt64Ty(context_), address, "ptr.load"), Type(TypeKind::I64)};
            }
            /* The narrow forms. MikoGcBlock's `marked` and `cls` are four bytes each at 24 and
             * 28, and a bitmap granule is one byte: the eight-byte form overwrites the field
             * next door, and that is what zeroed `cls` on every marked block. */
            if (builtinName == "ptr_load_i32") {
                llvm::Value* narrow = builder_.CreateLoad(llvm::Type::getInt32Ty(context_), address, "ptr.load.32");
                return {builder_.CreateSExt(narrow, llvm::Type::getInt64Ty(context_), "ptr.load.sx"), Type(TypeKind::I64)};
            }
            if (builtinName == "ptr_load_u8") {
                llvm::Value* narrow = builder_.CreateLoad(llvm::Type::getInt8Ty(context_), address, "ptr.load.8");
                return {builder_.CreateZExt(narrow, llvm::Type::getInt64Ty(context_), "ptr.load.zx"), Type(TypeKind::I64)};
            }
            if (builtinName == "ptr_store_i32") {
                ValueInfo stored = convertValue(emitExpr(*expression.arguments()[2]), Type(TypeKind::I64));
                builder_.CreateStore(builder_.CreateTrunc(stored.value, llvm::Type::getInt32Ty(context_), "ptr.store.32"), address);
                return {llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), 0), Type::voidType()};
            }
            if (builtinName == "ptr_store_u8") {
                ValueInfo stored = convertValue(emitExpr(*expression.arguments()[2]), Type(TypeKind::I64));
                builder_.CreateStore(builder_.CreateTrunc(stored.value, llvm::Type::getInt8Ty(context_), "ptr.store.8"), address);
                return {llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), 0), Type::voidType()};
            }
            if (builtinName == "ptr_load_ptr") {
                return {builder_.CreateLoad(llvm::PointerType::get(context_, 0), address, "ptr.load.ptr"), Type(TypeKind::Ptr)};
            }
            if (builtinName == "ptr_store_ptr") {
                // The literal 0 is the null pointer. A page's bitmaps start as NULL and
                // the allocation-failure path puts them back, so the collector has to be
                // able to write null into a pointer field - and Miko has no `null`
                // keyword. Only the literal is accepted; any other integer would be a
                // ptr -> i64 conversion in disguise.
                const auto* integer = dynamic_cast<const IntegerExpr*>(expression.arguments()[2].get());
                const bool storesNull = integer != nullptr && integer->value() == "0";
                if (storesNull) {
                    builder_.CreateStore(llvm::ConstantPointerNull::get(llvm::PointerType::get(context_, 0)), address);
                    return {llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), 0), Type::voidType()};
                }
                ValueInfo pointer = emitExpr(*expression.arguments()[2]);
                if (pointer.type.kind() != TypeKind::Ptr) {
                    throw std::runtime_error("ptr_store_ptr expects a declared ptr or the literal 0 as its third argument, got '" + pointer.type.name() + "'");
                }
                builder_.CreateStore(pointer.value, address);
                return {llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), 0), Type::voidType()};
            }
            ValueInfo stored = convertValue(emitExpr(*expression.arguments()[2]), Type(TypeKind::I64));
            builder_.CreateStore(stored.value, address);
            return {llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), 0), Type::voidType()};
        }

        if (builtinName == "input") {
            if (!expression.arguments().empty()) {
                throw std::runtime_error("input expects no arguments");
            }
            return emitInput();
        }

        if (builtinName == "arg_count") {
            if (!expression.arguments().empty()) {
                throw std::runtime_error("arg_count expects no arguments");
            }
            return emitArgCount();
        }

        if (builtinName == "arg_at") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("arg_at expects exactly one argument");
            }
            return emitArgAt(convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I64)).value);
        }

        if (builtinName == "char_at") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("char_at expects exactly two arguments");
            }
            ValueInfo text = emitExpr(*expression.arguments()[0]);
            if (text.type.kind() != TypeKind::String) {
                throw std::runtime_error("char_at expects first argument to be string");
            }
            llvm::Value* index = convertValue(emitExpr(*expression.arguments()[1]), Type(TypeKind::I64)).value;
            return emitCharAt(text.value, index);
        }

        if (builtinName == "substring") {
            if (expression.arguments().size() != 3) {
                throw std::runtime_error("substring expects exactly three arguments");
            }
            ValueInfo text = emitExpr(*expression.arguments()[0]);
            if (text.type.kind() != TypeKind::String) {
                throw std::runtime_error("substring expects first argument to be string");
            }
            llvm::Value* start = convertValue(emitExpr(*expression.arguments()[1]), Type(TypeKind::I64)).value;
            llvm::Value* length = convertValue(emitExpr(*expression.arguments()[2]), Type(TypeKind::I64)).value;
            return emitSubstring(text.value, start, length);
        }

        if (builtinName == "read_file") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("read_file expects exactly one argument");
            }
            ValueInfo path = emitExpr(*expression.arguments()[0]);
            if (path.type.kind() != TypeKind::String) {
                throw std::runtime_error("read_file expects a string path");
            }
            return emitReadFile(path.value);
        }

        if (builtinName == "run_command") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("run_command expects exactly one argument");
            }
            ValueInfo command = emitExpr(*expression.arguments()[0]);
            if (command.type.kind() != TypeKind::String) {
                throw std::runtime_error("run_command expects a string command");
            }
            // Routed through the runtime like the self-hosted backend does, so
            // shelling out is one replaceable entry point (miko_run_command)
            // instead of a direct system() call baked into every program's IR.
            llvm::CallInst* status = builder_.CreateCall(runCommand_, {command.value}, "run_command.status");
            return {builder_.CreateSExt(status, builder_.getInt64Ty(), "run_command.wide"), Type(TypeKind::I64)};
        }

        if (builtinName == "write_file") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("write_file expects exactly two arguments");
            }
            ValueInfo path = emitExpr(*expression.arguments()[0]);
            ValueInfo content = emitExpr(*expression.arguments()[1]);
            if (path.type.kind() != TypeKind::String || content.type.kind() != TypeKind::String) {
                throw std::runtime_error("write_file expects string path and content");
            }
            emitWriteFile(path.value, content.value);
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "file_open") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("file_open expects exactly two arguments");
            }
            ValueInfo path = emitExpr(*expression.arguments()[0]);
            ValueInfo mode = emitExpr(*expression.arguments()[1]);
            if (path.type.kind() != TypeKind::String || mode.type.kind() != TypeKind::String) {
                throw std::runtime_error("file_open expects string path and mode");
            }
            return {builder_.CreateCall(fileOpen_, {path.value, mode.value}, "file_open.handle"), Type(TypeKind::I64)};
        }

        if (builtinName == "file_read") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("file_read expects exactly one argument");
            }
            ValueInfo handle = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I64));
            return {builder_.CreateCall(fileRead_, {handle.value}, "file_read.text"), Type(TypeKind::String)};
        }

        if (builtinName == "file_write") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("file_write expects exactly two arguments");
            }
            ValueInfo handle = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I64));
            ValueInfo content = emitExpr(*expression.arguments()[1]);
            if (content.type.kind() != TypeKind::String) {
                throw std::runtime_error("file_write expects string content");
            }
            llvm::Value* result = builder_.CreateCall(fileWrite_, {handle.value, content.value}, "file_write.result");
            llvm::Value* success = builder_.CreateICmpNE(result, llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0), "file_write.ok");
            return {success, Type(TypeKind::Bool)};
        }

        if (builtinName == "file_is_open") {
            ValueInfo handle = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I64));
            llvm::Value* result = builder_.CreateCall(fileIsOpen_, {handle.value}, "file_is_open.result");
            return {builder_.CreateICmpNE(result, llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0)), Type(TypeKind::Bool)};
        }
        if (builtinName == "file_destroy") {
            ValueInfo handle = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I64));
            builder_.CreateCall(fileDestroy_, {handle.value});
            return {nullptr, Type::voidType()};
        }
        if (builtinName == "file_close") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("file_close expects exactly one argument");
            }
            ValueInfo handle = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I64));
            llvm::Value* result = builder_.CreateCall(fileClose_, {handle.value}, "file_close.result");
            llvm::Value* success = builder_.CreateICmpNE(result, llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0), "file_close.ok");
            return {success, Type(TypeKind::Bool)};
        }

        if (builtinName == "seed_i64") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("seed_i64 expects exactly one argument");
            }
            ValueInfo arg = emitExpr(*expression.arguments()[0]);
            emitSeed(convertValue(arg, Type(TypeKind::I64)).value);
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "rand_i64") {
            if (!expression.arguments().empty()) {
                throw std::runtime_error("rand_i64 expects no arguments");
            }
            return emitRand();
        }

        if (builtinName == "vec_new") {
            if (!expression.arguments().empty()) {
                throw std::runtime_error("vec_new expects no arguments");
            }
            /* Codegen reaches here only when vec_new() was not the initializer of an annotated
             * `let v: vec<T>`, and then the element type is not available - so there is no way
             * to tell whether the header needs a scan callback. Creating one anyway would mean
             * guessing, and the guess that compiles is the one where a vec of strings gets a
             * header the collector cannot see, which frees its elements while the program holds
             * them. Refusing is the only answer that cannot corrupt the heap. */
            throw std::runtime_error("vec_new() must be written as 'let v: vec<T> = vec_new();' "
                                     "so the element type is known; codegen cannot allocate the "
                                     "vec header without it");
        }

        if (builtinName == "vec_push") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("vec_push expects exactly two arguments");
            }
            ValueInfo target = emitExpr(*expression.arguments()[0]);
            if (!target.type.isVec()) {
                throw std::runtime_error("vec_push expects a vec, got '" + target.type.name() + "'");
            }
            ValueInfo element = emitExpr(*expression.arguments()[1]);
            emitVecPush(target.value, target.type, element);
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "vec_pop") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("vec_pop expects exactly one argument");
            }
            ValueInfo target = emitExpr(*expression.arguments()[0]);
            if (!target.type.isVec()) {
                throw std::runtime_error("vec_pop expects a vec, got '" + target.type.name() + "'");
            }
            return emitVecPop(target.value, target.type);
        }

        if (builtinName == "vec_set") {
            if (expression.arguments().size() != 3) {
                throw std::runtime_error("vec_set expects exactly three arguments");
            }
            ValueInfo target = emitExpr(*expression.arguments()[0]);
            if (!target.type.isVec()) {
                throw std::runtime_error("vec_set expects a vec, got '" + target.type.name() + "'");
            }
            llvm::Value* index = convertValue(emitExpr(*expression.arguments()[1]), Type(TypeKind::I64)).value;
            ValueInfo value = emitExpr(*expression.arguments()[2]);
            emitVecSet(target.value, target.type, index, value);
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "vec_clear") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("vec_clear expects exactly one argument");
            }
            ValueInfo target = emitExpr(*expression.arguments()[0]);
            if (!target.type.isVec()) {
                throw std::runtime_error("vec_clear expects a vec, got '" + target.type.name() + "'");
            }
            vecFieldStore(target.value, 0, llvm::ConstantInt::get(llvm::Type::getInt64Ty(context_), 0, true));
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "vec_reserve") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("vec_reserve expects exactly two arguments");
            }
            ValueInfo target = emitExpr(*expression.arguments()[0]);
            if (!target.type.isVec()) {
                throw std::runtime_error("vec_reserve expects a vec, got '" + target.type.name() + "'");
            }
            llvm::Value* capacity = convertValue(emitExpr(*expression.arguments()[1]), Type(TypeKind::I64)).value;
            emitVecReserve(target.value, target.type, capacity);
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "to_string_i64") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("to_string_i64 expects exactly one argument");
            }
            llvm::Value* value = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I64)).value;
            return {builder_.CreateCall(toStringI64_, {value}, "to_string_i64.text"), Type(TypeKind::String)};
        }

        if (builtinName == "to_string_f64") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("to_string_f64 expects exactly one argument");
            }
            llvm::Value* value = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::F64)).value;
            return {builder_.CreateCall(toStringF64_, {value}, "to_string_f64.text"), Type(TypeKind::String)};
        }

        if (builtinName == "to_string_bool") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("to_string_bool expects exactly one argument");
            }
            llvm::Value* value = convertToBool(emitExpr(*expression.arguments()[0])).value;
            llvm::Value* trueText = createManagedString("true");
            llvm::Value* falseText = createManagedString("false");
            return {builder_.CreateSelect(value, trueText, falseText, "bool.str"), Type(TypeKind::String)};
        }

        if (builtinName == "to_string_char") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("to_string_char expects exactly one argument");
            }
            // Routed through the runtime, which allocates a managed string: a
            // header carrying the byte length, followed by the bytes. The previous
            // inline `malloc(2)` produced a bare NUL-terminated buffer with no
            // header, so every header reader took whatever preceded it in memory --
            // len(to_string_char(65)) returned garbage, and `s + to_string_char(c)`
            // asked the allocator for a string the size of that garbage. It printed
            // correctly because printf("%s") never looks at the header, which is why
            // only len, ==, +, substring and char_at exposed it.
            //
            // T95d: an i64 argument is truncated here, at this call site, and nowhere
            // else. The self backend already does it (coerce_value in
            // codegen_ll.miko: `trunc i64 %v to i32`), so the two engines disagreed:
            // `to_string_char(v)` with v: i64 compiled under self and threw
            // "cannot convert 'i64' to 'i32'" under cpp. Doing it inside convert()
            // instead would have made `let b: i32 = a;` legal, which
            // tools/type-matrix.ps1 case 17_i64_to_i32_narrowing requires both
            // frontends to REJECT. The value domain is still checked by
            // miko_to_string_char, which refuses anything outside 0..255.
            ValueInfo argument = emitExpr(*expression.arguments()[0]);
            llvm::Value* code = nullptr;
            if (argument.type.kind() == TypeKind::I64) {
                code = builder_.CreateTrunc(argument.value, llvm::Type::getInt32Ty(context_), "to_string_char.code");
            } else {
                code = convertValue(argument, Type(TypeKind::I32)).value;
            }
            return {builder_.CreateCall(toStringChar_, {code}, "to_string_char.text"), Type(TypeKind::String)};
        }

        if (builtinName == "to_string_code_point") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("to_string_code_point expects exactly one argument");
            }
            // No truncation: 20013 is a code point, not a byte. Char still goes
            // through the i64 conversion so `to_string_code_point(c)` works.
            llvm::Value* value = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I64)).value;
            return {builder_.CreateCall(toStringCodePoint_, {value}, "to_string_code_point.text"), Type(TypeKind::String)};
        }

        if (builtinName == "str_to_i64") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("str_to_i64 expects exactly one argument");
            }
            ValueInfo text = emitExpr(*expression.arguments()[0]);
            if (text.type.kind() != TypeKind::String) {
                throw std::runtime_error("str_to_i64 expects a string");
            }
            return {builder_.CreateCall(strToI64_, {text.value}, "str_to_i64.value"), Type(TypeKind::I64)};
        }

        if (builtinName == "str_to_f64") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("str_to_f64 expects exactly one argument");
            }
            ValueInfo text = emitExpr(*expression.arguments()[0]);
            if (text.type.kind() != TypeKind::String) {
                throw std::runtime_error("str_to_f64 expects a string");
            }
            auto* ptrType = llvm::PointerType::get(context_, 0);
            llvm::Function* function = builder_.GetInsertBlock()->getParent();
            llvm::AllocaInst* endSlot = createEntryAlloca(function, "str_to_f64.end", Type(TypeKind::String));
            llvm::Value* value = builder_.CreateCall(strtod_, {text.value, endSlot}, "str_to_f64.value");
            llvm::Value* end = builder_.CreateLoad(ptrType, endSlot, "str_to_f64.end.value");
            llvm::Value* advanced = builder_.CreateICmpNE(end, text.value, "str_to_f64.advanced");
            llvm::Value* terminatorByte = builder_.CreateLoad(llvm::Type::getInt8Ty(context_), end, "str_to_f64.term");
            llvm::Value* atEnd = builder_.CreateICmpEQ(terminatorByte, llvm::ConstantInt::get(llvm::Type::getInt8Ty(context_), 0, true), "str_to_f64.atend");
            emitRuntimeCheck(builder_.CreateAnd(advanced, atEnd, "str_to_f64.ok"), "invalid number");
            return {value, Type(TypeKind::F64)};
        }

        if (builtinName == "append_str") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("append_str expects exactly two arguments");
            }
            ValueInfo target = emitExpr(*expression.arguments()[0]);
            ValueInfo piece = emitExpr(*expression.arguments()[1]);
            if (target.type.kind() != TypeKind::String || piece.type.kind() != TypeKind::String) {
                throw std::runtime_error("append_str expects string arguments");
            }
            return emitStringAppend(target.value, piece.value);
        }

        if (builtinName == "str_index_of") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("str_index_of expects exactly two arguments");
            }
            ValueInfo text = emitExpr(*expression.arguments()[0]);
            ValueInfo needle = emitExpr(*expression.arguments()[1]);
            if (text.type.kind() != TypeKind::String || needle.type.kind() != TypeKind::String) {
                throw std::runtime_error("str_index_of expects string arguments");
            }
            return {builder_.CreateCall(strIndexOf_, {text.value, needle.value}, "str_index_of.result"), Type(TypeKind::I64)};
        }

        if (builtinName == "str_contains") {
            if (expression.arguments().size() != 2) {
                throw std::runtime_error("str_contains expects exactly two arguments");
            }
            ValueInfo text = emitExpr(*expression.arguments()[0]);
            ValueInfo needle = emitExpr(*expression.arguments()[1]);
            if (text.type.kind() != TypeKind::String || needle.type.kind() != TypeKind::String) {
                throw std::runtime_error("str_contains expects string arguments");
            }
            // The runtime returns a C int; miko's bool is i1, so narrow it here
            // rather than handing an i32 to every boolean context (select needs
            // an i1 condition).
            llvm::Value* raw = builder_.CreateCall(strContains_, {text.value, needle.value}, "str_contains.raw");
            llvm::Value* isSet = builder_.CreateICmpNE(
                raw, llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0), "str_contains.result");
            return {isSet, Type(TypeKind::Bool)};
        }

        if (builtinName == "sqrt_f64" || builtinName == "floor_f64" || builtinName == "ceil_f64" || builtinName == "round_f64") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error(builtinName + " expects exactly one argument");
            }
            llvm::Value* value = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::F64)).value;
            llvm::Intrinsic::ID id = builtinName == "sqrt_f64" ? llvm::Intrinsic::sqrt
                : builtinName == "floor_f64" ? llvm::Intrinsic::floor
                : builtinName == "ceil_f64" ? llvm::Intrinsic::ceil
                : llvm::Intrinsic::round;
            return {builder_.CreateUnaryIntrinsic(id, value), Type(TypeKind::F64)};
        }

        if (builtinName == "f64_to_i64") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("f64_to_i64 expects exactly one argument");
            }
            llvm::Value* value = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::F64)).value;
            return {builder_.CreateFPToSI(value, llvm::Type::getInt64Ty(context_), "f64_to_i64"), Type(TypeKind::I64)};
        }

        if (builtinName == "exit") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("exit expects exactly one argument");
            }
            llvm::Value* code = convertValue(emitExpr(*expression.arguments()[0]), Type(TypeKind::I32)).value;
            builder_.CreateCall(exit_, {code});
            builder_.CreateUnreachable();
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "eprint") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("eprint expects exactly one argument");
            }
            ValueInfo text = emitExpr(*expression.arguments()[0]);
            if (text.type.kind() != TypeKind::String) {
                throw std::runtime_error("eprint expects a string");
            }
            // Routed through the runtime rather than emitting fprintf against
            // __acrt_iob_func(2): that symbol only exists in the MSVC CRT, so
            // writing stderr directly in the IR pinned every generated program
            // to Windows.
            builder_.CreateCall(eprintStr_, {text.value});
            return {nullptr, Type::voidType()};
        }

        if (builtinName == "clock_ms") {
            if (!expression.arguments().empty()) {
                throw std::runtime_error("clock_ms expects no arguments");
            }
            // Wall-clock milliseconds come from the runtime, which picks
            // GetSystemTimeAsFileTime on Windows and clock_gettime elsewhere.
            llvm::Value* epochMs = builder_.CreateCall(clockMs_, {}, "clock.ms");
            return {epochMs, Type(TypeKind::I64)};
        }

        if (builtinName == "mono_ms") {
            if (!expression.arguments().empty()) {
                throw std::runtime_error("mono_ms expects no arguments");
            }
            // Monotonic milliseconds: QueryPerformanceCounter on Windows,
            // clock_gettime(CLOCK_MONOTONIC) elsewhere - both inside the runtime.
            llvm::Value* mono = builder_.CreateCall(monoMs_, {}, "mono.ms");
            return {mono, Type(TypeKind::I64)};
        }

        if (builtinName == "file_exists") {
            if (expression.arguments().size() != 1) {
                throw std::runtime_error("file_exists expects exactly one argument");
            }
            ValueInfo path = emitExpr(*expression.arguments()[0]);
            if (path.type.kind() != TypeKind::String) {
                throw std::runtime_error("file_exists expects a string path");
            }
            // The Miko runtime implementation uses length-aware handles and
            // closes/destroys them on both paths. Calling fopen here would accept
            // the C-string prefix of a path containing embedded NUL.
            llvm::Value* exists = builder_.CreateCall(fileExists_, {path.value}, "file_exists.status");
            return {builder_.CreateICmpNE(exists, llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0), "file_exists.result"),
                    Type(TypeKind::Bool)};
        }

        const auto found = functions_.find(expression.callee());
        if (found == functions_.end()) {
            throw std::runtime_error("unknown function '" + expression.callee() + "'");
        }

        const FunctionInfo& function = found->second;
        std::vector<llvm::Value*> arguments;
        for (std::size_t i = 0; i < expression.arguments().size(); ++i) {
            ValueInfo argument = emitExpr(*expression.arguments()[i]);
            if (i < function.parameterTypes.size()) {
                Type parameterType = function.parameterTypes[i];
                if (parameterType.isArray() || parameterType.kind() == TypeKind::Struct) {
                    if (argument.type != parameterType) {
                        throw std::runtime_error("cannot pass '" + argument.type.name() + "' to parameter of type '" + parameterType.name() + "'");
                    }
                    argument = materializeAggregate(argument);
                    argument = {builder_.CreateLoad(llvmType(argument.type), argument.value, "aggregate.arg.load"), argument.type};
                } else {
                    argument = convertValue(argument, parameterType);
                }
            }
            arguments.push_back(argument.value);
        }

        llvm::Value* call = builder_.CreateCall(function.function, arguments);
        return {call, function.returnType};
    }

    ValueInfo emitInput() {
        // The runtime owns reading stdin; doing it in the IR meant naming
        // __acrt_iob_func(0), which is MSVC-only.
        llvm::Value* text = builder_.CreateCall(input_, {}, "input.text");
        return {text, Type(TypeKind::String)};
    }

    void emitRuntimeAbort(const std::string& message) {
        // Diagnostics belong on stderr: printing them to stdout mixed a fatal
        // error into the program's own output, so a caller capturing stdout
        // could not tell a partial result from a complete one. The runtime
        // function keeps the platform symbol (MSVC's __acrt_iob_func) out of
        // the generated IR.
        auto* text = cstring(message);
        builder_.CreateCall(runtimeError_, {text});
        builder_.CreateUnreachable();
    }

    void emitRuntimeCheck(llvm::Value* condition, const std::string& message) {
        llvm::Function* function = builder_.GetInsertBlock()->getParent();
        auto* okBlock = llvm::BasicBlock::Create(context_, "runtime.ok", function);
        auto* failBlock = llvm::BasicBlock::Create(context_, "runtime.fail", function);
        builder_.CreateCondBr(condition, okBlock, failBlock);

        builder_.SetInsertPoint(failBlock);
        emitRuntimeAbort(message);

        builder_.SetInsertPoint(okBlock);
    }

    ValueInfo emitArgCount() {
        llvm::Value* argc = builder_.CreateLoad(llvm::Type::getInt32Ty(context_), programArgc_, "argc");
        llvm::Value* count32 = builder_.CreateSub(argc, llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 1, true), "program.argc");
        llvm::Value* zero = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context_), 0, true);
        llvm::Value* nonNegative = builder_.CreateICmpSGE(count32, zero, "program.argc.nonnegative");
        llvm::Value* clamped = builder_.CreateSelect(nonNegative, count32, zero, "program.argc.clamped");
        return {builder_.CreateSExt(clamped, llvm::Type::getInt64Ty(context_), "program.argc.i64"), Type(TypeKind::I64)};
    }

    ValueInfo emitArgAt(llvm::Value* index) {
        // Routed through the runtime: argv entries are bare OS strings with no
        // length header, and the runtime copies them into a managed string.
        // Emitting the argv load inline here handed back a headerless pointer,
        // so len(arg_at(0)) read whatever preceded the argument in memory.
        return {builder_.CreateCall(argAt_, {index}, "arg_at.text"), Type(TypeKind::String)};
    }

    ValueInfo emitCharAt(llvm::Value* text, llvm::Value* index) {
        // The runtime performs the bounds check against the header length and
        // reports through miko_runtime_error, so the diagnostic is identical to
        // the self-hosted backend's.
        return {builder_.CreateCall(charAt_, {text, index}, "char_at.char"), Type(TypeKind::Char)};
    }

    ValueInfo emitSubstring(llvm::Value* text, llvm::Value* start, llvm::Value* length) {
        return {builder_.CreateCall(substring_, {text, start, length}, "substring.text"), Type(TypeKind::String)};
    }

    ValueInfo emitReadFile(llvm::Value* path) {
        // The policy is defined by compiler/miko_runtime.miko; this symbol
        // declaration is reused by getOrDeclare above. The host handle adapter
        // preserves explicit path length and returns the managed contents.
        return {builder_.CreateCall(readFile_, {path}, "read_file.text"), Type(TypeKind::String)};
    }


    // LLVM 23 removed IRBuilder::CreateGlobalStringPtr; CreateGlobalString is the
    // replacement and returns the same thing under opaque pointers (a pointer to
    // the byte array is the pointer). miko does not set the address space, and every
    // call site wants exactly "a pointer to this literal". Verified against LLVM 22
    // (where the old name still exists) and LLVM 23 (where it does not).
    llvm::Value* cstring(const llvm::StringRef text) {
#if LLVM_VERSION_MAJOR >= 23
        // CreateGlobalString returns GlobalVariable*, which is already the pointer
        // the call sites want under opaque pointers; GlobalVariable derives from
        // Value, so no cast is needed.
        return builder_.CreateGlobalString(text, ".miko.str", 0, module_.get());
#else
        return builder_.CreateGlobalStringPtr(text);
#endif
    }
    void emitWriteFile(llvm::Value* path, llvm::Value* content) {
        // miko_write_file takes the length from the string header, so binary
        // content survives - the fopen/fwrite sequence this replaces measured with
        // miko_str_len as well, but it duplicated the runtime's logic and drifted
        // from it on parent directories.
        builder_.CreateCall(writeFile_, {path, content});
    }

    void emitPrint(ValueInfo argument) {
        if (argument.type.kind() == TypeKind::String) {
            auto* format = cstring("%s\n");
            builder_.CreateCall(printf_, {format, argument.value});
            return;
        }

        if (argument.type.kind() == TypeKind::Bool) {
            auto* trueText = cstring("true");
            auto* falseText = cstring("false");
            auto* text = builder_.CreateSelect(argument.value, trueText, falseText);
            auto* format = cstring("%s\n");
            builder_.CreateCall(printf_, {format, text});
            return;
        }

        if (argument.type.kind() == TypeKind::I32) {
            auto* format = cstring("%d\n");
            builder_.CreateCall(printf_, {format, argument.value});
            return;
        }

        if (argument.type.kind() == TypeKind::Byte) {
            auto* format = cstring("%u\n");
            ValueInfo promoted = convertValue(argument, Type(TypeKind::I32));
            builder_.CreateCall(printf_, {format, promoted.value});
            return;
        }

        if (argument.type.kind() == TypeKind::Char) {
            auto* format = cstring("%c\n");
            builder_.CreateCall(printf_, {format, argument.value});
            return;
        }

        if (argument.type.kind() == TypeKind::I64) {
            auto* format = cstring("%lld\n");
            builder_.CreateCall(printf_, {format, argument.value});
            return;
        }

        if (argument.type.kind() == TypeKind::F32) {
            auto* format = cstring("%g\n");
            ValueInfo promoted = convertValue(argument, Type(TypeKind::F64));
            builder_.CreateCall(printf_, {format, promoted.value});
            return;
        }

        if (argument.type.kind() == TypeKind::F64) {
            auto* format = cstring("%g\n");
            builder_.CreateCall(printf_, {format, argument.value});
            return;
        }

        throw std::runtime_error("print does not support type '" + argument.type.name() + "' in native codegen");
    }

    // T117d: the type-side twin of emitUnaryOp. `let v = - - - … x;` has no
    // declared type, so emitStmt calls inferExprType before emitExpr ever sees
    // the spine; a recursive walk here would be the next stack overflow after
    // emitUnary is fixed. Same T55 sign rule, one place.
    Type inferUnaryType(const UnaryExpr& unary, Type operand) {
        if (unary.op() == "!") {
            return Type(TypeKind::Bool);
        }
        if (unary.op() == "-") {
            // T55 S1: the sign participates. `-2147483648` is typed by the
            // negated value, so it is an i32 - while `2147483648` on its own
            // still is not, and still gets refused where an i32 is required.
            long long negated = 0;
            if (negatedIntegerLiteralValue(unary, negated)) {
                return integerLiteralFitsI32(negated) ? Type(TypeKind::I32) : Type(TypeKind::I64);
            }
            return operand;
        }
        return Type::unknown();
    }

    Type inferExprType(const Expr& expression) {
        if (const auto* integer = dynamic_cast<const IntegerExpr*>(&expression)) {
            return integerLiteralFitsI32(parseIntegerLiteral(integer->value())) ? Type(TypeKind::I32) : Type(TypeKind::I64);
        }
        if (dynamic_cast<const FloatExpr*>(&expression)) return Type(TypeKind::F64);
        if (dynamic_cast<const StringExpr*>(&expression)) return Type(TypeKind::String);
        if (dynamic_cast<const CharExpr*>(&expression)) return Type(TypeKind::Char);
        if (dynamic_cast<const BoolExpr*>(&expression)) return Type(TypeKind::Bool);

        if (const auto* variable = dynamic_cast<const VariableExpr*>(&expression)) {
            const std::size_t separator = variable->name().find("::");
            if (separator != std::string::npos) {
                return Type::enumOf(variable->name().substr(0, separator));
            }
            return lookupVariable(variable->name()).type;
        }

        if (const auto* binary = dynamic_cast<const BinaryExpr*>(&expression)) {
            const std::string& op = binary->op();
            if (op == "&&" || op == "||" || op == "==" || op == "!=" || op == "<" || op == "<=" || op == ">" || op == ">=") {
                return Type(TypeKind::Bool);
            }
            Type left = inferExprType(binary->left());
            Type right = inferExprType(binary->right());
            if (op == "+" && left.kind() == TypeKind::String && right.kind() == TypeKind::String) {
                return Type(TypeKind::String);
            }
            return commonType(left, right);
        }

        if (const auto* unary = dynamic_cast<const UnaryExpr*>(&expression)) {
            std::vector<const UnaryExpr*> spine;
            const Expr* cursor = &expression;
            while (const auto* inner = dynamic_cast<const UnaryExpr*>(cursor)) {
                spine.push_back(inner);
                cursor = &inner->operand();
            }
            Type type = inferExprType(*cursor);
            for (std::size_t index = spine.size(); index-- > 0;) {
                type = inferUnaryType(*spine[index], type);
            }
            return type;
        }

        if (const auto* array = dynamic_cast<const ArrayExpr*>(&expression)) {
            // T117f: same explicit-stack fold as Sema::inferExpr's array branch. A
            // nested literal is one ArrayExpr node per level, so the recursive form
            // cost a frame per level; `c.a[0][0]...` needs one to initialise `a`.
            struct ArrayLevel {
                const ArrayExpr* array;
                std::size_t next;
                Type accumulated;
            };
            std::vector<ArrayLevel> levels;
            levels.push_back({array, 0, Type::unknown()});

            for (;;) {
                ArrayLevel& level = levels.back();
                if (level.next >= level.array->elements().size()) {
                    if (level.array->elements().empty()) {
                        throw std::runtime_error("cannot infer type for empty array literal");
                    }
                    Type result = Type::arrayOf(level.accumulated, level.array->elements().size());
                    levels.pop_back();
                    if (levels.empty()) {
                        return result;
                    }
                    ArrayLevel& parent = levels.back();
                    if (parent.next == 0) {
                        parent.accumulated = result;
                    } else {
                        Type common = commonType(parent.accumulated, result);
                        if (common.isUnknown()) {
                            if (!canImplicitlyConvert(result, parent.accumulated)) {
                                throw std::runtime_error("array literal has incompatible element types");
                            }
                        } else {
                            parent.accumulated = common;
                        }
                    }
                    parent.next++;
                    continue;
                }

                const Expr* element = level.array->elements()[level.next].get();
                if (const auto* nested = dynamic_cast<const ArrayExpr*>(element)) {
                    levels.push_back({nested, 0, Type::unknown()});
                    continue;
                }
                Type result = inferExprType(*element);
                if (level.next == 0) {
                    level.accumulated = result;
                } else {
                    Type common = commonType(level.accumulated, result);
                    if (common.isUnknown()) {
                        if (!canImplicitlyConvert(result, level.accumulated)) {
                            throw std::runtime_error("array literal has incompatible element types");
                        }
                    } else {
                        level.accumulated = common;
                    }
                }
                level.next++;
            }
        }

        // T117e / T117f: the type-side twin of emitAccessChain. `let v = a[i][i]…;`
        // has no declared type, so emitStmt asks inferExprType before emitExpr ever
        // sees the chain; a recursive walk here would be the next stack overflow once
        // the emit side is fixed. Same walk, same cross-kind tag, same innermost-first
        // order. Field levels need only the target type; index levels do not need the
        // index's type at all, because only the element type survives.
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

            Type target = inferExprType(*cursor);
            for (std::size_t index = spine.size(); index-- > 0;) {
                const AccessLevel& level = spine[index];
                if (level.index != nullptr) {
                    if (!target.isArray() && !target.isVec()) {
                        throw std::runtime_error("cannot index non-array value");
                    }
                    target = target.elementType();
                } else {
                    if (target.kind() != TypeKind::Struct) {
                        throw std::runtime_error("cannot access field on non-struct value");
                    }
                    const StructInfo& info = lookupStructInfo(target.structName());
                    const auto found = info.fieldIndices.find(level.field->field());
                    if (found == info.fieldIndices.end()) {
                        throw std::runtime_error("struct '" + target.name() + "' has no field '" + level.field->field() + "'");
                    }
                    target = Type::fromName(info.fields[found->second].type());
                }
            }
            return target;
        }

        if (const auto* literal = dynamic_cast<const StructLiteralExpr*>(&expression)) {
            return Type::structOf(literal->typeName());
        }

        if (const auto* call = dynamic_cast<const CallExpr*>(&expression)) {
            const std::string builtinName = canonicalBuiltinName(call->callee());
            if (builtinName == "print") {
                return Type::voidType();
            }
            if (builtinName == "len") {
                return Type(TypeKind::I64);
            }
            if (builtinName == "gc_stat") {
                return Type(TypeKind::I64);
            }
            if (builtinName == "input") {
                return Type(TypeKind::String);
            }
            if (builtinName == "arg_count") {
                return Type(TypeKind::I64);
            }
            if (builtinName == "arg_at") {
                return Type(TypeKind::String);
            }
            if (builtinName == "char_at") {
                return Type(TypeKind::Char);
            }
            if (builtinName == "substring") {
                return Type(TypeKind::String);
            }
            if (builtinName == "read_file") {
                return Type(TypeKind::String);
            }
            if (builtinName == "write_file") {
                return Type::voidType();
            }
            if (builtinName == "file_open") {
                return Type(TypeKind::I64);
            }
            if (builtinName == "file_read") {
                return Type(TypeKind::String);
            }
            if (builtinName == "file_write" || builtinName == "file_close" || builtinName == "file_is_open") {
                return Type(TypeKind::Bool);
            }
            if (builtinName == "file_destroy") {
                return Type::voidType();
            }
            if (builtinName == "seed_i64") {
                return Type::voidType();
            }
            if (builtinName == "rand_i64") {
                return Type(TypeKind::I64);
            }
            if (builtinName == "vec_new") {
                return Type::unknown();
            }
            if (builtinName == "vec_push" || builtinName == "vec_clear" || builtinName == "vec_reserve") {
                if (!call->arguments().empty()) {
                    inferExprType(*call->arguments()[0]);
                }
                return Type::voidType();
            }
            if (builtinName == "vec_pop") {
                if (call->arguments().size() == 1) {
                    Type target = inferExprType(*call->arguments()[0]);
                    if (target.isVec()) {
                        return target.elementType();
                    }
                }
                return Type::unknown();
            }
            if (builtinName == "vec_set") {
                for (const auto& argument : call->arguments()) {
                    inferExprType(*argument);
                }
                return Type::voidType();
            }
            if (builtinName == "to_string_i64" || builtinName == "to_string_f64" || builtinName == "to_string_bool"
                || builtinName == "to_string_char" || builtinName == "to_string_code_point") {
                for (const auto& argument : call->arguments()) {
                    inferExprType(*argument);
                }
                return Type(TypeKind::String);
            }
            if (builtinName == "append_str") {
                for (const auto& argument : call->arguments()) {
                    inferExprType(*argument);
                }
                return Type(TypeKind::String);
            }
            if (builtinName == "str_to_i64" || builtinName == "str_index_of" || builtinName == "f64_to_i64") {
                for (const auto& argument : call->arguments()) {
                    inferExprType(*argument);
                }
                return Type(TypeKind::I64);
            }
            if (builtinName == "str_to_f64" || builtinName == "sqrt_f64" || builtinName == "floor_f64"
                || builtinName == "ceil_f64" || builtinName == "round_f64") {
                for (const auto& argument : call->arguments()) {
                    inferExprType(*argument);
                }
                return Type(TypeKind::F64);
            }
            if (builtinName == "str_contains" || builtinName == "file_exists") {
                for (const auto& argument : call->arguments()) {
                    inferExprType(*argument);
                }
                return Type(TypeKind::Bool);
            }
            if (builtinName == "clock_ms" || builtinName == "mono_ms") {
                return Type(TypeKind::I64);
            }
            // T123 raw memory. This is the TYPE-INFERENCE chain, not the emission chain;
            // both need an entry or the call is reported as `unknown function` before
            // emission is ever reached. Measured: with only the emission branch added,
            // cpp said "unknown function 'ptr_offset'" while self compiled the same
            // source - two engines, two answers, one source.
            if (builtinName == "ptr_offset" || builtinName == "ptr_load_i64" || builtinName == "ptr_store_i64"
                || builtinName == "ptr_load_ptr" || builtinName == "ptr_store_ptr"
                || builtinName == "ptr_load_i32" || builtinName == "ptr_store_i32"
                || builtinName == "ptr_load_u8" || builtinName == "ptr_store_u8") {
                for (const auto& argument : call->arguments()) {
                    inferExprType(*argument);
                }
                if (builtinName == "ptr_offset" || builtinName == "ptr_load_ptr") {
                    return Type(TypeKind::Ptr);
                }
                if (builtinName == "ptr_load_i64" || builtinName == "ptr_load_i32" || builtinName == "ptr_load_u8") {
                    return Type(TypeKind::I64);
                }
                return Type::voidType();
            }
            if (builtinName == "exit" || builtinName == "eprint") {
                for (const auto& argument : call->arguments()) {
                    inferExprType(*argument);
                }
                return Type::voidType();
            }
            const auto found = functions_.find(call->callee());
            if (found == functions_.end()) {
                throw std::runtime_error("unknown function '" + call->callee() + "'");
            }
            return found->second.returnType;
        }

        throw std::runtime_error("cannot infer expression type for native codegen");
    }

    ValueInfo convertToBool(ValueInfo value) {
        if (value.type.kind() == TypeKind::Bool) {
            return value;
        }
        if (value.type.isInteger()) {
            return {builder_.CreateICmpNE(value.value, llvm::ConstantInt::get(llvmType(value.type), 0, true)), Type(TypeKind::Bool)};
        }
        if (value.type.isFloat()) {
            return {builder_.CreateFCmpONE(value.value, llvm::ConstantFP::get(llvmType(value.type), 0.0)), Type(TypeKind::Bool)};
        }
        throw std::runtime_error("cannot convert '" + value.type.name() + "' to bool");
    }

    ValueInfo convertValue(ValueInfo value, Type target) {
        if (value.type == target) {
            return value;
        }

        // An unknown source type means inference was deferred (e.g.
        // `vec_new()`); Sema already validated the surrounding annotation.
        if (value.type.isUnknown()) {
            return {value.value, target};
        }

        if (value.type.kind() == TypeKind::Struct || target.kind() == TypeKind::Struct) {
            if (value.type == target) {
                return value;
            }
            throw std::runtime_error("cannot convert '" + value.type.name() + "' to '" + target.name() + "' in native codegen");
        }

        if (value.type.isArray() || target.isArray()) {
            throw std::runtime_error("cannot convert '" + value.type.name() + "' to '" + target.name() + "' in native codegen");
        }

        if (value.type.kind() == TypeKind::Bool && target.kind() == TypeKind::I32) {
            return {builder_.CreateZExt(value.value, llvmType(target)), target};
        }

        if (value.type.kind() == TypeKind::Bool && (target.kind() == TypeKind::Byte || target.kind() == TypeKind::Char)) {
            return {builder_.CreateZExt(value.value, llvmType(target)), target};
        }

        if (value.type.kind() == TypeKind::Byte && target.kind() == TypeKind::Char) {
            return {builder_.CreateZExt(value.value, llvmType(target)), target};
        }

        if (value.type.kind() == TypeKind::Char && target.kind() == TypeKind::Byte) {
            return {builder_.CreateTrunc(value.value, llvmType(target)), target};
        }

        if ((value.type.kind() == TypeKind::Byte || value.type.kind() == TypeKind::Char) && target.kind() == TypeKind::I32) {
            return {builder_.CreateZExt(value.value, llvmType(target)), target};
        }

        if ((value.type.kind() == TypeKind::Byte || value.type.kind() == TypeKind::Char) && target.kind() == TypeKind::I64) {
            return {builder_.CreateZExt(value.value, llvmType(target)), target};
        }

        if ((value.type.kind() == TypeKind::Byte || value.type.kind() == TypeKind::Char) && (target.kind() == TypeKind::F32 || target.kind() == TypeKind::F64)) {
            return {builder_.CreateUIToFP(value.value, llvmType(target)), target};
        }

        if (value.type.kind() == TypeKind::I32 && target.kind() == TypeKind::I64) {
            return {builder_.CreateSExt(value.value, llvmType(target)), target};
        }

        if (value.type.kind() == TypeKind::I32 && (target.kind() == TypeKind::F32 || target.kind() == TypeKind::F64)) {
            return {builder_.CreateSIToFP(value.value, llvmType(target)), target};
        }

        if (value.type.kind() == TypeKind::I64 && target.kind() == TypeKind::F64) {
            return {builder_.CreateSIToFP(value.value, llvmType(target)), target};
        }

        if (value.type.kind() == TypeKind::F32 && target.kind() == TypeKind::F64) {
            return {builder_.CreateFPExt(value.value, llvmType(target)), target};
        }

        if (value.type.isNumeric() && target.kind() == TypeKind::Bool) {
            return convertToBool(value);
        }

        throw std::runtime_error("cannot convert '" + value.type.name() + "' to '" + target.name() + "' in native codegen");
    }

    void pushScope() {
        scopes_.emplace_back();
    }

    void popScope() {
        scopes_.pop_back();
    }

    void declareVariable(const std::string& name, llvm::AllocaInst* alloca, Type type, bool isConst = false) {
        scopes_.back()[name] = VariableInfo{alloca, type, isConst};
    }

    VariableInfo lookupVariable(const std::string& name) const {
        for (auto scope = scopes_.rbegin(); scope != scopes_.rend(); ++scope) {
            const auto found = scope->find(name);
            if (found != scope->end()) {
                return found->second;
            }
        }
        // T105: a top-level let is visible from every function body (outermost scope).
        const auto global = globals_.find(name);
        if (global != globals_.end()) {
            return global->second;
        }
        throw std::runtime_error("undefined variable '" + name + "'");
    }

    void verifyModule() {
        std::string message;
        llvm::raw_string_ostream out(message);
        if (llvm::verifyModule(*module_, &out)) {
            throw std::runtime_error("LLVM module verification failed:\n" + out.str());
        }
    }

    void optimizeModule() {
        if (options_.optLevel <= 0) {
            return;
        }

        llvm::LoopAnalysisManager loopAnalyses;
        llvm::FunctionAnalysisManager functionAnalyses;
        llvm::CGSCCAnalysisManager cgsccAnalyses;
        llvm::ModuleAnalysisManager moduleAnalyses;
        llvm::PassBuilder passBuilder;

        passBuilder.registerModuleAnalyses(moduleAnalyses);
        passBuilder.registerCGSCCAnalyses(cgsccAnalyses);
        passBuilder.registerFunctionAnalyses(functionAnalyses);
        passBuilder.registerLoopAnalyses(loopAnalyses);
        passBuilder.crossRegisterProxies(loopAnalyses, functionAnalyses, cgsccAnalyses, moduleAnalyses);

        llvm::OptimizationLevel level = llvm::OptimizationLevel::O2;
        if (options_.optLevel == 1) {
            level = llvm::OptimizationLevel::O1;
        } else if (options_.optLevel >= 3) {
            level = llvm::OptimizationLevel::O3;
        }

        llvm::ModulePassManager modulePasses = passBuilder.buildPerModuleDefaultPipeline(level);
        modulePasses.run(*module_, moduleAnalyses);
    }

    std::filesystem::path irPath() const {
        if (options_.emitIr) {
            return std::filesystem::path(options_.outputPath);
        }

        if (options_.keepIr) {
            std::filesystem::path path = options_.outputPath;
            if (options_.emitObj || options_.emitAsm) {
                return path.replace_extension(".ll");
            }
            return path.replace_extension(".ll");
        }

        std::filesystem::path temp = std::filesystem::temp_directory_path();
        std::string base = std::filesystem::path(options_.outputPath).filename().replace_extension(".ll").string();
        return temp / base;
    }

    void writeIr() {
        const std::filesystem::path path = irPath();
        result_.irPath = path.string();

        std::error_code error;
        llvm::raw_fd_ostream out(path.string(), error, llvm::sys::fs::OF_Text);
        if (error) {
            throw std::runtime_error("failed to write LLVM IR '" + path.string() + "': " + error.message());
        }

        module_->print(out, nullptr);
    }

    bool runClang(const std::vector<std::string>& argumentsStorage, const std::string& failureContext) {
        llvm::ErrorOr<std::string> clang = llvm::sys::findProgramByName(options_.clangPath);
        if (!clang) {
            report("failed to find clang executable '" + options_.clangPath + "': " + clang.getError().message());
            return false;
        }

        std::vector<llvm::StringRef> arguments;
        arguments.reserve(argumentsStorage.size());
        for (const std::string& argument : argumentsStorage) {
            arguments.push_back(argument);
        }

        std::string errorMessage;
        bool executionFailed = false;
        const int exitCode = llvm::sys::ExecuteAndWait(
            *clang,
            arguments,
            std::nullopt,
            {},
            0,
            0,
            &errorMessage,
            &executionFailed);
        if (exitCode != 0) {
            std::ostringstream message;
            if (executionFailed) {
                message << "failed to execute clang";
            } else {
                message << "clang failed while " << failureContext << ", exit code " << exitCode;
            }
            if (!errorMessage.empty()) {
                message << ": " << errorMessage;
            }
            report(message.str());
            return false;
        }

        return true;
    }

    bool emitNativeArtifact() {
        llvm::ErrorOr<std::string> clang = llvm::sys::findProgramByName(options_.clangPath);
        if (!clang) {
            report("failed to find clang executable '" + options_.clangPath + "': " + clang.getError().message());
            return false;
        }

        std::vector<std::string> argumentsStorage;
        argumentsStorage.push_back(*clang);
        if (!options_.targetTriple.empty()) {
            argumentsStorage.push_back("--target=" + options_.targetTriple);
        }
        if (options_.optLevel > 0) {
            argumentsStorage.push_back("-O" + std::to_string(options_.optLevel));
        }
        argumentsStorage.push_back("-Wno-override-module");
        if (options_.emitObj) {
            argumentsStorage.push_back("-c");
        } else {
            argumentsStorage.push_back("-S");
        }
        argumentsStorage.push_back(result_.irPath);
        argumentsStorage.push_back("-o");
        argumentsStorage.push_back(options_.outputPath);

        if (options_.emitObj) {
            result_.objPath = options_.outputPath;
            return runClang(argumentsStorage, "emitting object file");
        }

        result_.asmPath = options_.outputPath;
        return runClang(argumentsStorage, "emitting assembly");
    }

    bool linkExecutable() {
        llvm::ErrorOr<std::string> clang = llvm::sys::findProgramByName(options_.clangPath);
        if (!clang) {
            report("failed to find clang executable '" + options_.clangPath + "': " + clang.getError().message());
            return false;
        }

        std::vector<std::string> argumentsStorage;
        argumentsStorage.push_back(*clang);
        if (!options_.targetTriple.empty()) {
            argumentsStorage.push_back("--target=" + options_.targetTriple);
        }
        if (options_.optLevel > 0) {
            argumentsStorage.push_back("-O" + std::to_string(options_.optLevel));
        }
        argumentsStorage.push_back("-Wno-override-module");
        // The runtime has to be on the link line. Generated code calls
        // miko_run_command, miko_set_args, miko_write_file and the string helpers,
        // and none of them exist in libc: without this the link fails with
        // "undefined symbol: miko_set_args" for any program that uses them. The
        // self-hosted compiler has always passed it (compiler/main_ll.miko); this
        // path did not, so stage 0's --compile could not link a program the
        // self-hosted one built happily.
        argumentsStorage.push_back(result_.irPath);
        argumentsStorage.push_back("runtime/miko_runtime.c");
        argumentsStorage.push_back("-o");
        argumentsStorage.push_back(options_.outputPath);

        // -lm only where libm is a separate library. On Windows the math functions
        // live in the CRT and clang passes the flag through to lld-link, which then
        // fails with "could not open 'm.lib'". The self-hosted compiler sidesteps
        // this by calling dist/miko-link.bat, which builds its own command line;
        // stage 0 invokes clang directly, so it has to know the difference.
        const std::string hostTriple = llvm::sys::getDefaultTargetTriple();
        if (hostTriple.find("windows") == std::string::npos &&
            hostTriple.find("msvc") == std::string::npos) {
            argumentsStorage.push_back("-lm");
        }

        return runClang(argumentsStorage, "linking native executable");
    }

    void cleanupIntermediateIr() {
        if (options_.keepIr || result_.irPath.empty()) {
            return;
        }

        std::error_code ignored;
        std::filesystem::remove(result_.irPath, ignored);
        result_.irPath.clear();
    }

    void report(const std::string& message) {
        result_.errors.push_back(message);
    }

    NativeCompileOptions options_;
    NativeCompileResult result_;
    llvm::LLVMContext context_;
    std::unique_ptr<llvm::Module> module_;
    llvm::IRBuilder<> builder_;
    llvm::Function* printf_ = nullptr;
    llvm::Function* strLen_ = nullptr;
    llvm::Function* strConcat_ = nullptr;
    llvm::Function* strAppend_ = nullptr;
    llvm::Function* charAt_ = nullptr;
    llvm::Function* substring_ = nullptr;
    llvm::Function* toStringI64_ = nullptr;
    llvm::Function* toStringChar_ = nullptr;
    llvm::Function* toStringCodePoint_ = nullptr;
    llvm::Function* toStringF64_ = nullptr;
    llvm::Function* readFile_ = nullptr;
    llvm::Function* writeFile_ = nullptr;
    llvm::Function* fileOpen_ = nullptr;
    llvm::Function* fileRead_ = nullptr;
    llvm::Function* fileWrite_ = nullptr;
    llvm::Function* fileClose_ = nullptr;
    llvm::Function* fileIsOpen_ = nullptr;
    llvm::Function* fileDestroy_ = nullptr;
    llvm::Function* fileExists_ = nullptr;
    llvm::Function* argAt_ = nullptr;
    llvm::Function* strcmp_ = nullptr;
    llvm::Function* runCommand_ = nullptr;
    llvm::Function* malloc_ = nullptr;
    llvm::Function* realloc_ = nullptr;
    llvm::Function* memcpy_ = nullptr;
    llvm::Function* eprintStr_ = nullptr;
    llvm::Function* input_ = nullptr;
    llvm::Function* runtimeError_ = nullptr;
    llvm::Function* fopen_ = nullptr;
    llvm::Function* fgetc_ = nullptr;
    llvm::Function* fwrite_ = nullptr;
    llvm::Function* fclose_ = nullptr;
    llvm::Function* exit_ = nullptr;
    llvm::Function* snprintf_ = nullptr;
    llvm::Function* fprintf_ = nullptr;
    llvm::Function* strToI64_ = nullptr;
    llvm::Function* strtod_ = nullptr;
    llvm::Function* strIndexOf_ = nullptr;
    llvm::Function* strContains_ = nullptr;
    llvm::Function* clockMs_ = nullptr;
    llvm::Function* monoMs_ = nullptr;
    /* gc_stat: the collector's counters. Takes the counter name as a string and returns
     * the value, so one declaration serves every key and a typo is refused inside the
     * runtime instead of silently binding to nothing. */
    llvm::Function* gcStat_ = nullptr;
    llvm::Function* gcRegisterRootRange_ = nullptr; /* T105: root-range registration, called at top of main */
    /* T105: one [N x i64] global array holds every top-level let slot; one range. */
    llvm::GlobalVariable* globalsArray_ = nullptr;
    llvm::Function* globalsInit_ = nullptr;
    std::size_t globalsCount_ = 0;
    std::unordered_map<std::string, VariableInfo> globals_;
    /* miko_gc_alloc_object(bytes, scan) and the scan callback that follows a vec's elements.
     * A vec of managed pointers is allocated through these so the collector can see it; see
     * emitVecNew. Without them a vec's strings were reachable only from a malloc'd buffer the
     * collector never looks at, and were freed while the program still held them. */
    llvm::Function* gcAllocObject_ = nullptr;
    llvm::Function* vecScan_ = nullptr;
    llvm::GlobalVariable* programArgc_ = nullptr;
    llvm::GlobalVariable* programArgv_ = nullptr;
    llvm::GlobalVariable* rngState_ = nullptr;
    std::unordered_map<std::string, FunctionInfo> functions_;
    std::unordered_map<std::string, StructInfo> structs_;
    std::unordered_map<std::string, EnumInfo> enums_;
    llvm::StructType* vecHeaderType_ = nullptr;
    std::vector<std::unordered_map<std::string, VariableInfo>> scopes_;
    std::vector<LoopTargets> loopTargets_;
    FunctionInfo* currentFunction_ = nullptr;
};

} // namespace

NativeCompileResult compileNativeExecutable(const Program& program, const NativeCompileOptions& options) {
    llvm::InitializeNativeTarget();
    llvm::InitializeNativeTargetAsmPrinter();
    llvm::InitializeNativeTargetAsmParser();

    LlvmNativeCompiler compiler(options);
    return compiler.compile(program);
}

} // namespace miko

#endif // MIKO_ENABLE_LLVM
