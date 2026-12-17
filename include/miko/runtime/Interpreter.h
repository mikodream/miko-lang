#pragma once

#include "miko/ast/Ast.h"
#include "miko/runtime/Value.h"

#include <fstream>
#include <iosfwd>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace miko {

class Interpreter {
public:
    explicit Interpreter(std::ostream& out, std::vector<std::string> programArgs = {});

    bool run(const Program& program);
    const std::vector<std::string>& errors() const;

private:
    struct VariableInfo {
        Value value;
        bool isConst = false;
    };

    struct ReturnSignal {
        Value value;
    };
    struct BreakSignal {
    };
    struct ContinueSignal {
    };

    void registerFunctions(const Program& program);
    Value callFunction(const std::string& name, const std::vector<Value>& arguments);
    void executeBlock(const BlockStmt& block, bool createScope = true);
    void executeStmt(const Stmt& statement);
    Value evalExpr(const Expr& expression);

    /* The zero of a declared type, for `let x: T;`.
     *
     * Returns void for a type it cannot build, which keeps the old behaviour for a
     * spelling this interpreter does not know. Structs are zeroed field by field
     * from structs_, so a declared struct has the same shape a literal would. */
    Value zeroValueForType(const std::string& typeName) const;

    void pushScope();
    void popScope();
    void declareVariable(const std::string& name, Value value, bool isConst = false);
    bool assignVariable(const std::string& name, Value value);
    bool assignArrayElement(const std::string& name, long long index, Value value);
    Value lookupVariable(const std::string& name) const;
    void report(const std::string& message);

    // `resultType` is the name Sema recorded for this expression's result ("i32"),
    // or empty when it recorded nothing. It is used only to decide the width at
    // which an integer result is wrapped - the interpreter does not infer types.
    static Value applyBinary(const std::string& op, const Value& left, const Value& right,
                             const std::string& resultType);
    // T117d: the unary decision, taking an ALREADY evaluated operand. The
    // operand spine is walked by evalExpr, so this is the only operator rule.
    static Value applyUnary(const UnaryExpr& unary, const Value& operand);
    // T117e / T117f: the index and field decisions, taking an ALREADY evaluated
    // target. The target spine of `a[i][i]...` and `s.f.f...` is walked by evalExpr;
    // applyIndex evaluates the index operand itself, so the side-effect order of a
    // chain is unchanged.
    Value applyIndex(const IndexExpr& index, const Value& target);
    static Value applyField(const FieldAccessExpr& field, const Value& target);
    static std::string unquoteString(const std::string& value);
    static char unquoteChar(const std::string& value);

    std::ostream& out_;
    std::vector<std::string> programArgs_;
    std::unordered_map<std::string, const FunctionDecl*> functions_;
    std::unordered_map<std::string, std::unordered_map<std::string, long long>> enums_;
    /* Field name -> declared type, per struct, in declaration order.
     *
     * Only `let x: T;` needs this: a struct declaration with no initialiser has to
     * be built field by field from the declared types, and the interpreter has no
     * other record of them. Insertion order is kept because it costs nothing and
     * makes a dump legible; nothing here depends on it, since struct fields are
     * compared through asStructFields, which is unordered. */
    std::unordered_map<std::string, std::vector<std::pair<std::string, std::string>>> structs_;
    std::vector<std::unordered_map<std::string, VariableInfo>> scopes_;
    /* T105: top-level `let` storage. It is not in scopes_ because scopes_ belongs
     * to the call stack; every function body sees these (lookupVariable falls
     * through to this map after the lexical scopes). */
    std::unordered_map<std::string, VariableInfo> globals_;
    std::vector<std::string> errors_;
    long long rngSeed_;

    /* File handles are opaque tokens: (generation << 16) | slot index, the same
     * layout runtime/miko_runtime.c uses.
     *
     * The layout is a contract between the engines, not an implementation detail.
     * Using a destroyed handle produces a diagnostic that quotes the token, and that
     * text has to be the same whichever engine ran the program, so both must mint
     * bit-identical tokens: scan from index 0 for the first free slot, start the
     * generation at 1, and advance it once per destroy.
     *
     * Why a generation is needed at all: a raw handle cannot be validated. The native
     * runtime used to hand back the pointer, and open/destroy/open returned the same
     * value for a different file (measured: 1993902950560 twice), so a stale handle
     * was byte-identical to a live one. Erasing a map entry, which is what this class
     * used to do, has the same blind spot from the other side: "destroyed" and "never
     * allocated" both collapsed into a failed lookup, so a destroyed handle could only
     * be answered with a silent "" or false - never with the truth. */
    static constexpr unsigned kFileIndexBits = 16;
    static constexpr unsigned kFileGenBits = 48;
    static constexpr unsigned kFileMaxOpen = 4096;
    static constexpr unsigned long long kFileMaxGen = (1ULL << kFileGenBits) - 1ULL;

    struct FileSlot {
        std::unique_ptr<std::fstream> file;  // null once destroyed or never used
        unsigned long long gen = 0;          // 0 = never allocated
    };

    std::vector<FileSlot> fileSlots_;

    static long long makeFileToken(unsigned index, unsigned long long gen);
    /* Returns the slot for a live handle, or kFileNoSlot when the handle is the null
     * handle 0 (which every file builtin answers with its silent sentinel, as it
     * always has). A destroyed or impossible handle throws the shared diagnostic. */
    unsigned resolveFileHandle(long long handle, const char* op);
    unsigned allocateFileSlot(std::unique_ptr<std::fstream> file);
    void retireFileHandle(long long handle, const char* op);

    /* The slot count doubles as the "no handle" answer: a real index is always below
     * kFileMaxOpen, so this value can never be mistaken for one. */
    static constexpr unsigned kFileNoSlot = kFileMaxOpen;
};

} // namespace miko
