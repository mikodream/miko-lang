#pragma once

#include "miko/ast/Ast.h"
#include "miko/sema/Type.h"

#include <ostream>
#include <string>
#include <unordered_map>
#include <vector>

namespace miko {

struct SymbolInfo {
    std::string name;
    Type type;
    bool isConst = false;
};

struct FunctionSignature {
    std::string name;
    std::vector<Type> parameters;
    Type returnType;
};

struct StructInfo {
    std::string name;
    std::vector<Parameter> fields;
    std::unordered_map<std::string, std::size_t> fieldIndices;
};

struct EnumInfo {
    std::string name;
    std::vector<std::string> members;
    std::unordered_map<std::string, std::size_t> memberIndices;
};

class Sema {
public:
    bool analyze(const Program& program);
    const std::vector<std::string>& errors() const;
    void dumpTypes(std::ostream& out) const;

private:
    void analyzeFunction(const FunctionDecl& function);
    void registerStruct(const StructDecl& structure);
    void registerEnum(const EnumDecl& enumeration);
    void registerFunction(const FunctionDecl& function);
    const StructInfo* lookupStruct(const std::string& name) const;
    const EnumInfo* lookupEnum(const std::string& name) const;
    Type resolveType(Type type) const;
    void analyzeBlock(const BlockStmt& block);
    void analyzeStmt(const Stmt& statement);
    Type inferExpr(const Expr& expression);

    // T117. The type a binary operator produces from its two operand types, plus the
    // diagnostics that belong to that decision.
    //
    // Split out of inferExpr so the left spine of a chain can be folded iteratively
    // (see the comment at the call site). It is a member rather than a free function
    // because it reports through this Sema's diagnostic sink, and it must stay the
    // ONLY place that decides a binary result so the iterative and recursive paths
    // cannot drift apart.
    Type inferBinaryResult(const BinaryExpr& binary, Type left, Type right);

    // T117d. The unary counterpart: the type a unary operator produces from an
    // ALREADY inferred operand type, with the diagnostics and T55 annotation
    // that belong to that decision. One helper, one place for the rules; the
    // operand spine is walked by inferExpr's loop, not by nested calls.
    Type inferUnaryResult(const UnaryExpr& unary, Type operand);

    // T117e / T117f. The access counterparts of the two helpers above: the type an
    // index or a field access produces from an ALREADY inferred target type, with
    // the diagnostics that belong to that decision.
    //
    // The target spine of `a[i][i]…` and `s.f.f…` is folded by a loop in inferExpr.
    // These are the only places the rules live, so the loop and the old recursive
    // walk cannot drift. They take the already-inferred operand types rather than
    // recursing, which is what removes the stack frame per level.
    Type inferIndexResult(const IndexExpr& index, Type target, Type indexType);
    Type inferFieldResult(const FieldAccessExpr& field, Type target);

    // T55 S2. An integer literal carries a value, and a value has a range; the
    // type checker is the only place that can say so before codegen runs.
    //
    // tryIntegerLiteralValue reads a literal - including a minus applied directly
    // to one, which is two AST nodes - and reports the signed value.
    static bool tryIntegerLiteralValue(const Expr& expression, long long& value);

    // Reports "literal does not fit the target type" with the value, the type and
    // the legal range, and returns true when it did. Returning true lets the caller
    // suppress its generic conversion message so the user sees one diagnostic, not
    // two: the specific one, and then a vaguer restatement of it.
    bool reportIfLiteralOutOfRange(const Expr& expression, Type target);

    void pushScope();
    void popScope();
    bool declareSymbol(const std::string& name, Type type, bool isConst = false);
    const SymbolInfo* lookupSymbol(const std::string& name) const;
    void report(const std::string& message);
    void report(const AstNode& node, const std::string& message);
    void record(const std::string& message);

    std::vector<std::unordered_map<std::string, SymbolInfo>> scopes_;
    std::unordered_map<std::string, StructInfo> structs_;
    std::unordered_map<std::string, EnumInfo> enums_;
    std::unordered_map<std::string, FunctionSignature> functions_;
    Type currentReturnType_ = Type::voidType();
    bool entryFunctionSeen_ = false;
    int loopDepth_ = 0;
    std::vector<std::string> errors_;
    std::vector<std::string> typeLog_;
};

} // namespace miko
