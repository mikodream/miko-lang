#include "miko/sema/Sema.h"

#include "miko/Builtins.h"
#include "miko/NumericLiterals.h"

#include <limits>
#include <sstream>
#include <unordered_set>

namespace miko {

namespace {

// Sema writes one thing onto the tree it analyses: an expression's result type, so the
// interpreter can read what the type checker decided instead of inferring it a second
// time. (Two inferences would be two homes for the rules, and T55 is the record of what
// happens when the same rule lives in three places.)
//
// The walk from analyze() down to inferExpr() takes const references, and widening
// those five signatures would touch every call site for no behavioural gain. The cast
// below is narrow and its precondition holds: every caller passes a Program it owns -
// loadProgramWithImports() hands back a unique_ptr<Program> - so no const object is
// modified.
Expr* annotatable(const Expr& expression) {
    return const_cast<Expr*>(&expression);
}

// Record the result type and return it, so a return site reads as one expression.
Type annotateResult(Expr* node, Type type) {
    if (node != nullptr) {
        node->setResultTypeName(type.name());
    }
    return type;
}

// T105: the only top-level let initializer form v1 admits is a literal constant.
bool isLiteralConstant(const Expr& expression) {
    if (dynamic_cast<const IntegerExpr*>(&expression) != nullptr) return true;
    if (dynamic_cast<const FloatExpr*>(&expression) != nullptr) return true;
    if (dynamic_cast<const StringExpr*>(&expression) != nullptr) return true;
    if (dynamic_cast<const CharExpr*>(&expression) != nullptr) return true;
    if (dynamic_cast<const BoolExpr*>(&expression) != nullptr) return true;
    if (const auto* unary = dynamic_cast<const UnaryExpr*>(&expression)) {
        if (dynamic_cast<const IntegerExpr*>(&unary->operand()) != nullptr || dynamic_cast<const FloatExpr*>(&unary->operand()) != nullptr) {
            return true;
        }
    }
    return false;
}

}  // namespace

bool Sema::analyze(const Program& program) {
    errors_.clear();
    typeLog_.clear();
    scopes_.clear();
    structs_.clear();
    enums_.clear();
    functions_.clear();
    entryFunctionSeen_ = false;
    loopDepth_ = 0;

    for (const auto& structure : program.structs()) {
        registerStruct(*structure);
    }

    for (const auto& enumeration : program.enums()) {
        registerEnum(*enumeration);
    }

    for (const auto& function : program.functions()) {
        registerFunction(*function);
    }

    // T105: top-level globals live in the outermost scope (never popped inside a
    // function's own scope), so a bare name in any body resolves to them.
    pushScope();
    for (const auto& global : program.globals()) {
        Type type = resolveType(Type::fromName(global->explicitType()));
        bool allowedType = type.kind() == TypeKind::I64 || type.kind() == TypeKind::I32 || type.kind() == TypeKind::F64
            || type.kind() == TypeKind::Bool || type.kind() == TypeKind::Char || type.kind() == TypeKind::String;
        if (!allowedType) {
            report(*global, "top-level let '" + global->name() + "' has a type that is not a supported global type: '" + global->explicitType() + "'");
        }
        if (global->initializer() == nullptr) {
            report(*global, "top-level let '" + global->name() + "' needs an initializer");
        } else if (!isLiteralConstant(*global->initializer())) {
            report(*global, "top-level let '" + global->name() + "' initializer must be a constant literal");
        } else {
            Type inferred = inferExpr(*global->initializer());
            if (!canImplicitlyConvert(inferred, type)) {
                report(*global, "cannot initialize variable '" + global->name() + "' of type '" + type.name() + "' with '" + inferred.name() + "'");
            }
        }
        if (scopes_.back().find(global->name()) != scopes_.back().end()) {
            report(*global, "symbol '" + global->name() + "' is already declared in this scope");
        } else {
            declareSymbol(global->name(), type, false);
        }
    }

    for (const auto& function : program.functions()) {
        analyzeFunction(*function);
    }

    popScope();

    return errors_.empty();
}

const std::vector<std::string>& Sema::errors() const {
    return errors_;
}

void Sema::dumpTypes(std::ostream& out) const {
    for (const std::string& line : typeLog_) {
        out << line << '\n';
    }
}

void Sema::analyzeFunction(const FunctionDecl& function) {
    currentReturnType_ = function.returnType().empty() ? Type::voidType() : resolveType(Type::fromName(function.returnType()));
    if (currentReturnType_.kind() == TypeKind::Struct && !lookupStruct(currentReturnType_.structName())) {
        report(function, "unknown return type '" + function.returnType() + "' for function '" + function.name() + "'");
    }
    record("function " + function.name() + " -> " + currentReturnType_.name());
    pushScope();

    for (const Parameter& parameter : function.parameters()) {
        Type type = resolveType(Type::fromName(parameter.type()));
        if (type.isUnknown() || (type.kind() == TypeKind::Struct && !lookupStruct(type.structName()))) {
            report(function, "unknown parameter type '" + parameter.type() + "' for '" + parameter.name() + "'");
        }
        declareSymbol(parameter.name(), type);
        record("  param " + parameter.name() + ": " + type.name());
    }

    analyzeBlock(function.body());
    popScope();
}

void Sema::registerStruct(const StructDecl& structure) {
    if (structs_.find(structure.name()) != structs_.end()) {
        report(structure, "struct '" + structure.name() + "' is already declared");
        return;
    }

    if (enums_.find(structure.name()) != enums_.end()) {
        report(structure, "struct '" + structure.name() + "' conflicts with an enum of the same name");
        return;
    }

    StructInfo info;
    info.name = structure.name();
    info.fields = structure.fields();
    for (std::size_t i = 0; i < info.fields.size(); ++i) {
        const Parameter& field = info.fields[i];
        if (info.fieldIndices.find(field.name()) != info.fieldIndices.end()) {
            report(structure, "field '" + field.name() + "' is already declared in struct '" + structure.name() + "'");
            continue;
        }
        Type fieldType = resolveType(Type::fromName(field.type()));
        if (fieldType.isUnknown() || (fieldType.kind() == TypeKind::Struct && fieldType.structName() != structure.name() && !lookupStruct(fieldType.structName()))) {
            report(structure, "unknown field type '" + field.type() + "' for '" + field.name() + "'");
        }
        info.fieldIndices[field.name()] = i;
    }

    structs_.emplace(structure.name(), std::move(info));
    record("struct " + structure.name());
}

void Sema::registerEnum(const EnumDecl& enumeration) {
    if (enums_.find(enumeration.name()) != enums_.end()) {
        report(enumeration, "enum '" + enumeration.name() + "' is already declared");
        return;
    }

    if (structs_.find(enumeration.name()) != structs_.end()) {
        report(enumeration, "enum '" + enumeration.name() + "' conflicts with a struct of the same name");
        return;
    }

    if (enumeration.members().empty()) {
        report(enumeration, "enum '" + enumeration.name() + "' must declare at least one member");
        return;
    }

    EnumInfo info;
    info.name = enumeration.name();
    info.members = enumeration.members();
    for (std::size_t i = 0; i < info.members.size(); ++i) {
        info.memberIndices[info.members[i]] = i;
    }

    enums_.emplace(enumeration.name(), std::move(info));
    record("enum " + enumeration.name());
}

void Sema::registerFunction(const FunctionDecl& function) {
    if (isBuiltinFunctionName(function.name())) {
        report(function, "built-in function '" + function.name() + "' cannot be redefined");
        return;
    }

    if (isEntryFunctionName(function.name())) {
        if (entryFunctionSeen_) {
            report(function, "entry function '" + function.name() + "' conflicts with another entry function");
            return;
        }
        entryFunctionSeen_ = true;
    }

    if (functions_.find(function.name()) != functions_.end()) {
        report(function, "function '" + function.name() + "' is already declared");
        return;
    }

    FunctionSignature signature;
    signature.name = function.name();
    signature.returnType = function.returnType().empty() ? Type::voidType() : resolveType(Type::fromName(function.returnType()));

    if (!function.returnType().empty() && (signature.returnType.isUnknown()
        || (signature.returnType.kind() == TypeKind::Struct && !lookupStruct(signature.returnType.structName())))) {
        report(function, "unknown return type '" + function.returnType() + "' for function '" + function.name() + "'");
    }

    for (const Parameter& parameter : function.parameters()) {
        Type type = resolveType(Type::fromName(parameter.type()));
        if (type.isUnknown() || (type.kind() == TypeKind::Struct && !lookupStruct(type.structName()))) {
            report(function, "unknown parameter type '" + parameter.type() + "' for '" + parameter.name() + "'");
        }
        signature.parameters.push_back(type);
    }

    functions_.emplace(function.name(), std::move(signature));
}

void Sema::analyzeBlock(const BlockStmt& block) {
    pushScope();
    for (const auto& statement : block.statements()) {
        analyzeStmt(*statement);
    }
    popScope();
}

void Sema::analyzeStmt(const Stmt& statement) {
    if (const auto* let = dynamic_cast<const LetStmt*>(&statement)) {
        Type inferred = Type::unknown();
        if (const Expr* initializer = let->initializer()) {
            inferred = inferExpr(*initializer);
        }

        Type declared = let->explicitType().empty() ? inferred : resolveType(Type::fromName(let->explicitType()));
        if (!let->explicitType().empty() && (declared.isUnknown() || (declared.kind() == TypeKind::Struct && !lookupStruct(declared.structName())))) {
            report(*let, "unknown type '" + let->explicitType() + "' for variable '" + let->name() + "'");
        }

        if (let->initializer() && inferred.isArray() && declared.isArray()) {
            if (inferred.arrayLength() != declared.arrayLength()) {
                report(*let, "cannot initialize variable '" + let->name() + "' of type '" + declared.name()
                       + "' with array of type '" + inferred.name() + "'");
            } else if (!canImplicitlyConvert(inferred.elementType(), declared.elementType())) {
                report(*let, "cannot initialize array '" + let->name() + "' with element type '" + inferred.elementType().name()
                       + "', expected '" + declared.elementType().name() + "'");
            }
        } else if (let->initializer() && !canImplicitlyConvert(inferred, declared)) {
            // T55 S2: an out-of-range literal gets the specific diagnostic (value,
            // type, legal range); everything else keeps the generic one. Checked by
            // the TARGET type, not by "is it an i32 literal": `let x: i64 =
            // 5000000000;` is legal and must stay legal, which is why the range
            // being tested is the destination's.
            if (!reportIfLiteralOutOfRange(*let->initializer(), declared)) {
                report(*let, "cannot initialize variable '" + let->name() + "' of type '" + declared.name() + "' with '" + inferred.name() + "'");
            }
        }

        if (declared.isUnknown()) {
            report(*let, "cannot infer type for variable '" + let->name() + "'");
        }

        if (let->isConst() && !let->initializer()) {
            report(*let, "const variable '" + let->name() + "' requires an initializer");
        }

        declareSymbol(let->name(), declared, let->isConst());
        record(std::string("  ") + (let->isConst() ? "const " : "let ") + let->name() + ": " + declared.name());
        return;
    }

    if (const auto* assign = dynamic_cast<const IndexAssignStmt*>(&statement)) {
        const SymbolInfo* targetSymbol = lookupSymbol(assign->name());
        Type target = targetSymbol ? targetSymbol->type : Type::unknown();
        if (target.isUnknown()) {
            report(*assign, "undefined variable '" + assign->name() + "'");
        } else if (!target.isArray() && !target.isVec()) {
            report(*assign, "cannot index-assign non-array variable '" + assign->name() + "' of type '" + target.name() + "'");
        } else if (targetSymbol->isConst) {
            report(*assign, "cannot assign to const array variable '" + assign->name() + "'");
        }

        Type indexType = inferExpr(assign->index());
        if (!indexType.isInteger()) {
            report(assign->index(), "array index must be an integer, got '" + indexType.name() + "'");
        }

        Type value = inferExpr(assign->value());
        if (target.isArray() && !canImplicitlyConvert(value, target.elementType())) {
            report(assign->value(), "cannot assign '" + value.name() + "' to array element of type '" + target.elementType().name() + "'");
        }

        record("  index assign " + assign->name() + ": " + ((target.isArray() || target.isVec()) ? target.elementType().name() : target.name()));
        return;
    }

    if (const auto* assign = dynamic_cast<const AssignStmt*>(&statement)) {
        const SymbolInfo* targetSymbol = lookupSymbol(assign->name());
        Type target = targetSymbol ? targetSymbol->type : Type::unknown();
        if (target.isUnknown()) {
            report(*assign, "undefined variable '" + assign->name() + "'");
        } else if (targetSymbol->isConst) {
            report(*assign, "cannot assign to const variable '" + assign->name() + "'");
        }

        Type value = inferExpr(assign->value());
        if (!canImplicitlyConvert(value, target)) {
            if (!reportIfLiteralOutOfRange(assign->value(), target)) {
                report(assign->value(), "cannot assign '" + value.name() + "' to variable '" + assign->name() + "' of type '" + target.name() + "'");
            }
        }

        record("  assign " + assign->name() + ": " + target.name());
        return;
    }

    if (const auto* exprStmt = dynamic_cast<const ExprStmt*>(&statement)) {
        Type type = inferExpr(exprStmt->expression());
        record("  expr: " + type.name());
        return;
    }

    if (const auto* returnStmt = dynamic_cast<const ReturnStmt*>(&statement)) {
        Type type = returnStmt->value() ? inferExpr(*returnStmt->value()) : Type::voidType();
        // T123: `return 0` from a function returning ptr is the null pointer. A failed
        // allocation reports failure by returning null, and Miko has no `null` keyword,
        // so the literal 0 is the only spelling. Only the literal: any other integer
        // would be an i64 -> ptr conversion, which T88 refuses in both directions.
        bool returnsNull = false;
        if (currentReturnType_.kind() == TypeKind::Ptr && returnStmt->value() != nullptr) {
            const auto* integer = dynamic_cast<const IntegerExpr*>(returnStmt->value());
            returnsNull = integer != nullptr && integer->value() == "0";
        }
        if (!returnsNull && !canImplicitlyConvert(type, currentReturnType_)) {
            // T55 S2: 87 is this path - `return 2147483648;` from a function
            // declared i32. It must be refused here, in the type checker, not by
            // codegen after the type checker has already said the program is fine.
            const bool reportedByRange = returnStmt->value() && reportIfLiteralOutOfRange(*returnStmt->value(), currentReturnType_);
            if (!reportedByRange) {
                report(*returnStmt, "cannot return '" + type.name() + "' from function returning '" + currentReturnType_.name() + "'");
            }
        }
        record("  return: " + type.name());
        return;
    }

    if (const auto* block = dynamic_cast<const BlockStmt*>(&statement)) {
        analyzeBlock(*block);
        return;
    }

    if (const auto* ifStmt = dynamic_cast<const IfStmt*>(&statement)) {
        Type condition = inferExpr(ifStmt->condition());
        if (!canImplicitlyConvert(condition, Type(TypeKind::Bool))) {
            report(ifStmt->condition(), "if condition must be bool-compatible, got '" + condition.name() + "'");
        }
        record("  if condition: " + condition.name());
        analyzeBlock(ifStmt->thenBlock());
        if (const BlockStmt* elseBlock = ifStmt->elseBlock()) {
            analyzeBlock(*elseBlock);
        }
        return;
    }

    if (const auto* whileStmt = dynamic_cast<const WhileStmt*>(&statement)) {
        Type condition = inferExpr(whileStmt->condition());
        if (!canImplicitlyConvert(condition, Type(TypeKind::Bool))) {
            report(whileStmt->condition(), "while condition must be bool-compatible, got '" + condition.name() + "'");
        }
        record("  while condition: " + condition.name());
        ++loopDepth_;
        analyzeBlock(whileStmt->body());
        --loopDepth_;
        return;
    }

    if (const auto* forStmt = dynamic_cast<const ForStmt*>(&statement)) {
        pushScope();
        if (const Stmt* initializer = forStmt->initializer()) {
            analyzeStmt(*initializer);
        }
        if (const Expr* conditionExpr = forStmt->condition()) {
            Type condition = inferExpr(*conditionExpr);
            if (!canImplicitlyConvert(condition, Type(TypeKind::Bool))) {
                report(*conditionExpr, "for condition must be bool-compatible, got '" + condition.name() + "'");
            }
            record("  for condition: " + condition.name());
        }
        if (const Stmt* increment = forStmt->increment()) {
            analyzeStmt(*increment);
        }
        ++loopDepth_;
        analyzeBlock(forStmt->body());
        --loopDepth_;
        popScope();
        return;
    }

    if (dynamic_cast<const BreakStmt*>(&statement)) {
        if (loopDepth_ == 0) {
            report(statement, "break can only be used inside a loop");
        }
        record("  break");
        return;
    }

    if (dynamic_cast<const ContinueStmt*>(&statement)) {
        if (loopDepth_ == 0) {
            report(statement, "continue can only be used inside a loop");
        }
        record("  continue");
        return;
    }

    report(statement, "unknown statement node");
}

bool Sema::tryIntegerLiteralValue(const Expr& expression, long long& value) {
    if (const auto* integer = dynamic_cast<const IntegerExpr*>(&expression)) {
        value = parseIntegerLiteral(integer->value());
        return true;
    }
    // A signed literal is two nodes: unary minus over a positive literal. Reading
    // only the inner node asks whether the MAGNITUDE fits, which is the wrong
    // question for a type minimum - 2147483648 does not fit an i32, but -2147483648
    // is exactly what an i32 ends at.
    if (const auto* unary = dynamic_cast<const UnaryExpr*>(&expression)) {
        if (unary->op() != "-") {
            return false;
        }
        if (const auto* integer = dynamic_cast<const IntegerExpr*>(&unary->operand())) {
            const long long magnitude = parseIntegerLiteral(integer->value());
            if (magnitude == std::numeric_limits<long long>::min()) {
                return false;
            }
            value = -magnitude;
            return true;
        }
    }
    return false;
}

bool Sema::reportIfLiteralOutOfRange(const Expr& expression, Type target) {
    // Only the two integer targets have a range this check can name. Char and byte
    // have their own transfer rules and their own task (T63); widening this check
    // to them here would answer a question T55 was not asked.
    long long low = 0;
    long long high = 0;
    if (target.kind() == TypeKind::I32) {
        low = -2147483648LL;
        high = 2147483647LL;
    } else if (target.kind() == TypeKind::I64) {
        low = std::numeric_limits<long long>::min();
        high = std::numeric_limits<long long>::max();
    } else {
        return false;
    }

    long long value = 0;
    if (!tryIntegerLiteralValue(expression, value)) {
        return false;
    }
    if (value >= low && value <= high) {
        return false;
    }

    // Three things, because a diagnostic that names only two of them cannot be
    // acted on: the value that does not fit, the type it does not fit in, and the
    // range that type does allow. The message must also be a type error rather than
    // a codegen error - being told "cannot convert 'i64' to 'i32' in native
    // codegen" says something went wrong inside the compiler, not that the number
    // is too large.
    report(expression,
           "integer literal " + std::to_string(value) + " does not fit in '" + target.name()
               + "' (legal range " + std::to_string(low) + ".." + std::to_string(high) + ")");
    return true;
}

// T117. The binary-operator decision, unchanged from what inferExpr used to do inline.
//
// Split out so the left spine can be folded by a loop instead of by recursion. Keeping
// the decision in one place is the point: if the iterative path and a recursive path
// each had their own copy of these five branches, one of them would eventually be
// edited and the other not.
Type Sema::inferBinaryResult(const BinaryExpr& binary, Type left, Type right) {
    // T55 S6: every result this branch decides is written onto the node, because the
    // interpreter reads it back to know at which width to compute. Recording it at each
    // return site rather than once at the end keeps the recording and the decision in
    // the same place - a single trailing assignment would have to re-derive which
    // branch ran.
    Expr* node = annotatable(binary);

    const std::string& op = binary.op();
    if (op == "+" && left.kind() == TypeKind::String && right.kind() == TypeKind::String) {
        return annotateResult(node, Type(TypeKind::String));
    }

    // T123: a declared ptr's arithmetic and its null test.
    //
    //   p + n / n + p    p advanced by n bytes          -> ptr
    //   p - n            p moved back by n bytes        -> ptr
    //   p - q            the byte distance between them -> i64
    //   p == 0 / 0 != p  the null test                  -> bool
    //
    // The null test accepts ONLY the literal 0, checked on the AST rather than on the
    // inferred type: `p == n` for a general integer n would be a ptr -> i64 comparison
    // in disguise, which T88 refuses in both directions, and accepting it here would
    // reopen that door one spelling at a time.
    //
    // `<`, `<=`, `>` and `>=` stay refused on ptr. Two addresses have no defined order
    // in C, and a language that gave them one would be endorsing something the C layer
    // leaves undefined - the same reasoning that keeps ptr <-> i64 refused.
    if (op == "+" || op == "-") {
        const bool leftIsPtr = left.kind() == TypeKind::Ptr;
        const bool rightIsPtr = right.kind() == TypeKind::Ptr;
        const bool leftIsInt = left.kind() == TypeKind::I64 || left.kind() == TypeKind::I32;
        const bool rightIsInt = right.kind() == TypeKind::I64 || right.kind() == TypeKind::I32;
        if (leftIsPtr && rightIsInt) {
            return annotateResult(node, Type(TypeKind::Ptr));
        }
        if (op == "+" && rightIsPtr && leftIsInt) {
            return annotateResult(node, Type(TypeKind::Ptr));
        }
        if (op == "-" && leftIsPtr && rightIsPtr) {
            return annotateResult(node, Type(TypeKind::I64));
        }
    }
    if (op == "==" || op == "!=") {
        const bool leftIsPtr = left.kind() == TypeKind::Ptr;
        const bool rightIsPtr = right.kind() == TypeKind::Ptr;
        auto isZeroLiteral = [](const Expr& e) -> bool {
            const auto* integer = dynamic_cast<const IntegerExpr*>(&e);
            return integer != nullptr && integer->value() == "0";
        };
        if ((leftIsPtr && isZeroLiteral(binary.right())) || (rightIsPtr && isZeroLiteral(binary.left()))) {
            return annotateResult(node, Type(TypeKind::Bool));
        }
    }

    if (op == "+" || op == "-" || op == "*" || op == "/" || op == "%") {
        Type result = commonType(left, right);
        if (result.isUnknown()) {
            report(binary, "operator '" + op + "' cannot be applied to '" + left.name() + "' and '" + right.name() + "'");
        }
        return annotateResult(node, result);
    }

    if (op == "==" || op == "!=" || op == "<" || op == "<=" || op == ">" || op == ">=") {
        if (left.kind() == TypeKind::String && right.kind() == TypeKind::String) {
            return annotateResult(node, Type(TypeKind::Bool));
        }

        Type result = commonType(left, right);
        if (result.isUnknown() && left != right) {
            report(binary, "comparison '" + op + "' cannot be applied to '" + left.name() + "' and '" + right.name() + "'");
        }
        return annotateResult(node, Type(TypeKind::Bool));
    }

    // T104: bitwise operators. Operands must be integer types and the result is
    // the common (wider) integer type: both i32 -> i32, any i64 -> i64.
    //
    // The test names I32/I64 directly rather than isInteger(): Type::isInteger()
    // also admits char and byte, and char is a character code, not a bit width.
    // Letting char in would also settle T65 (what char arithmetic's result width
    // is) as a side effect. bool must be refused here too: canImplicitlyConvert
    // lets bool reach i32, so an "is numeric-ish" test would accept `true & true`.
    if (op == "&" || op == "|" || op == "^" || op == "<<" || op == ">>") {
        if (left.isUnknown() || right.isUnknown()) {
            return annotateResult(node, commonType(left, right));
        }
        const bool leftInteger = left.kind() == TypeKind::I32 || left.kind() == TypeKind::I64;
        const bool rightInteger = right.kind() == TypeKind::I32 || right.kind() == TypeKind::I64;
        if (!leftInteger || !rightInteger) {
            report(binary, "operator '" + op + "' cannot be applied to '" + left.name() + "' and '" + right.name() + "'");
            return annotateResult(node, Type::unknown());
        }
        Type result = commonType(left, right);
        if (result.isUnknown()) {
            report(binary, "operator '" + op + "' cannot be applied to '" + left.name() + "' and '" + right.name() + "'");
        }
        return annotateResult(node, result);
    }

    if (op == "&&" || op == "||") {
        if (!canImplicitlyConvert(left, Type(TypeKind::Bool)) || !canImplicitlyConvert(right, Type(TypeKind::Bool))) {
            report(binary, "logical operator '" + op + "' requires bool-compatible operands");
        }
        return annotateResult(node, Type(TypeKind::Bool));
    }

    report(binary, "unknown binary operator '" + op + "'");
    return annotateResult(node, Type::unknown());
}

// T117d. The unary decision, unchanged from what inferExpr used to do inline.
//
// Split out so a chain of unary nodes can be folded by a loop instead of by N
// nested inferExpr calls. Keeping the decision here is the point: one operator
// rule (and one T55 annotation) cannot drift between a spine walk and a
// recursive walk, because there is no second copy.
Type Sema::inferUnaryResult(const UnaryExpr& unary, Type operand) {
    // T55 S6: unary minus needs the same annotation as a binary operator, because
    // the interpreter wraps the result of `-a` at the width of `a`. 64's `neg` line
    // is exactly this: -(-2147483648) has to wrap to -2147483648, and without a
    // recorded type the runtime computed it in 64 bits and printed 2147483648.
    Expr* node = annotatable(unary);
    if (unary.op() == "!") {
        if (!canImplicitlyConvert(operand, Type(TypeKind::Bool))) {
            report(unary, "unary '!' requires a bool-compatible operand, got '" + operand.name() + "'");
        }
        return annotateResult(node, Type(TypeKind::Bool));
    }
    if (unary.op() == "-") {
        if (!operand.isNumeric()) {
            report(unary, "unary '-' requires a numeric operand, got '" + operand.name() + "'");
        }
        // T55 S2: the sign participates in typing, exactly as it now does in the
        // native backend. `-2147483648` must be an i32 even though its
        // magnitude is not; `-2147483649` must stay an i64.
        long long negated = 0;
        if (tryIntegerLiteralValue(unary, negated)) {
            const Type literalType = (negated >= -2147483648LL && negated <= 2147483647LL) ? Type(TypeKind::I32) : Type(TypeKind::I64);
            return annotateResult(node, literalType);
        }
        return annotateResult(node, operand);
    }
    report(unary, "unknown unary operator '" + unary.op() + "'");
    return annotateResult(node, Type::unknown());
}

// T117e / T117f. The index and field decisions, unchanged from what inferExpr used
// to do inline.
//
// Same reason as inferUnaryResult: a chain of these nodes is folded by a loop, so the
// decision has to live somewhere the loop can call. One rule, one place, so a spine
// walk and a recursive walk cannot disagree about what `a[i]` or `s.f` means.
Type Sema::inferIndexResult(const IndexExpr& index, Type target, Type indexType) {
    if (!indexType.isInteger()) {
        report(index.index(), "array index must be an integer, got '" + indexType.name() + "'");
    }

    if (!target.isArray() && !target.isVec()) {
        report(index.target(), "cannot index non-array value of type '" + target.name() + "'");
        return Type::unknown();
    }

    return target.elementType();
}

Type Sema::inferFieldResult(const FieldAccessExpr& field, Type target) {
    if (target.kind() != TypeKind::Struct) {
        report(field.target(), "cannot access field '" + field.field() + "' on non-struct value of type '" + target.name() + "'");
        return Type::unknown();
    }

    const StructInfo* info = lookupStruct(target.structName());
    if (!info) {
        report(field.target(), "unknown struct type '" + target.structName() + "'");
        return Type::unknown();
    }

    const auto found = info->fieldIndices.find(field.field());
    if (found == info->fieldIndices.end()) {
        report(field, "struct '" + target.name() + "' has no field '" + field.field() + "'");
        return Type::unknown();
    }

    return Type::fromName(info->fields[found->second].type());
}

Type Sema::inferExpr(const Expr& expression) {
    if (const auto* integer = dynamic_cast<const IntegerExpr*>(&expression)) {
        // T55 S2: a literal is typed by its VALUE, not by a fixed default.
        //
        // This used to be `return Type(TypeKind::I32)` for every integer literal,
        // which meant 5000000000 was an i32 that could not hold its own value. The
        // type was a guess about the size of the number, made without looking at
        // the number. Now the range decides: i32 when it fits, i64 when it does
        // not, and parseIntegerLiteral has already thrown above i64.
        //
        // The negative half of this rule lives in the UnaryExpr branch below,
        // because `-2147483648` is a minus applied to the literal 2147483648: the
        // magnitude does not fit an i32 while the value does.
        const long long value = parseIntegerLiteral(integer->value());
        return (value >= -2147483648LL && value <= 2147483647LL) ? Type(TypeKind::I32) : Type(TypeKind::I64);
    }

    if (dynamic_cast<const FloatExpr*>(&expression)) {
        return Type(TypeKind::F64);
    }

    if (dynamic_cast<const StringExpr*>(&expression)) {
        return Type(TypeKind::String);
    }

    if (dynamic_cast<const CharExpr*>(&expression)) {
        return Type(TypeKind::Char);
    }

    if (dynamic_cast<const BoolExpr*>(&expression)) {
        return Type(TypeKind::Bool);
    }

    if (const auto* variable = dynamic_cast<const VariableExpr*>(&expression)) {
        const std::string& name = variable->name();
        const std::size_t separator = name.find("::");
        if (separator != std::string::npos) {
            const std::string enumName = name.substr(0, separator);
            const std::string memberName = name.substr(separator + 2);
            const EnumInfo* info = lookupEnum(enumName);
            if (!info) {
                report(*variable, "unknown enum '" + enumName + "'");
                return Type::unknown();
            }
            if (info->memberIndices.find(memberName) == info->memberIndices.end()) {
                report(*variable, "enum '" + enumName + "' has no member '" + memberName + "'");
                return Type::unknown();
            }
            return Type::enumOf(enumName);
        }

        const SymbolInfo* symbol = lookupSymbol(name);
        Type type = symbol ? symbol->type : Type::unknown();
        if (type.isUnknown()) {
            report(*variable, "undefined variable '" + name + "'");
        }
        return type;
    }

    if (const auto* binary = dynamic_cast<const BinaryExpr*>(&expression)) {
        // T117: a left-deep chain is walked, not recursed.
        //
        // The parser produces LEFT-deep trees, so a 500-term `a || b || ...` is 500
        // nested BinaryExpr nodes with the deepest one on the left. The old code did
        // `inferExpr(binary->left())` first, which is one stack frame per term: about
        // 14 KB each (dynamic_cast plus Type copies), so ~74 terms exhausted the 1 MB
        // stack and the process died with STATUS_STACK_OVERFLOW and no diagnostic.
        //
        // This collects the left spine into a vector on the HEAP and then folds back
        // from the innermost node outward. The right subtree at each level is still
        // inferred recursively - that recursion's depth is the SOURCE'S NESTING depth
        // ((a+b)*(c+d) nests 2), not the chain's length, which is a different and far
        // smaller quantity. A 500-term chain has right subtrees 1 deep.
        //
        // The fold direction matters: it must be innermost-first, because each level's
        // left operand type is the previous level's RESULT type.
        std::vector<const BinaryExpr*> spine;
        const Expr* cursor = &expression;
        while (const auto* inner = dynamic_cast<const BinaryExpr*>(cursor)) {
            spine.push_back(inner);
            cursor = &inner->left();
        }
        // cursor is now the innermost non-binary left operand. Right subtrees are
        // inferred as the fold reaches them, so nothing is visited twice.
        Type left = inferExpr(*cursor);
        Type right = Type::unknown();
        for (std::size_t index = spine.size(); index-- > 0;) {
            const BinaryExpr* level = spine[index];
            right = inferExpr(level->right());
            left = inferBinaryResult(*level, left, right);
        }
        return left;
    }

    if (dynamic_cast<const UnaryExpr*>(&expression)) {
        // T117d: a chain of unary nodes is walked, not recursed.
        //
        // The old code called inferExpr(unary->operand()) first, so !!!!!x was one
        // stack frame per '!' (~13 KB each) and 81 terms killed the process with
        // STATUS_STACK_OVERFLOW before codegen or the interpreter ever ran.
        // The operand spine goes on the HEAP; walking back from the innermost
        // node applies inferUnaryResult once per level, innermost first, which is
        // exactly the order the recursive calls returned in.
        std::vector<const UnaryExpr*> spine;
        const Expr* cursor = &expression;
        while (const auto* inner = dynamic_cast<const UnaryExpr*>(cursor)) {
            spine.push_back(inner);
            cursor = &inner->operand();
        }
        Type operand = inferExpr(*cursor);
        for (std::size_t index = spine.size(); index-- > 0;) {
            operand = inferUnaryResult(*spine[index], operand);
        }
        return operand;
    }

    if (const auto* array = dynamic_cast<const ArrayExpr*>(&expression)) {
        // T117f: a nested array literal is walked with an explicit stack.
        //
        // `[[[7]]]` is three ArrayExpr nodes nested through `elements()`, so this
        // branch recursed once per level. It is the bottom that the mixed shape hit
        // after its access spine was flattened: `c.a[0][0]…` needs a nested literal
        // to initialise `a`, and an 85-deep one killed the process with
        // STATUS_STACK_OVERFLOW in --debug-types while every access expression in the
        // program was a single level.
        //
        // The recursion is "infer each element, then combine"; the stack below records
        // (array, next element index, type accumulated so far) per level, so the
        // combining happens in exactly the original order.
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
                // All elements seen: this level's type is the array of what they
                // agreed on. An empty literal has no element type to name.
                Type result = level.array->elements().empty()
                                  ? Type::unknown()
                                  : Type::arrayOf(level.accumulated, level.array->elements().size());
                if (level.array->elements().empty()) {
                    report(*level.array, "cannot infer type for empty array literal");
                }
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
                        const Expr* element = parent.array->elements()[parent.next].get();
                        if (!canImplicitlyConvert(result, parent.accumulated)) {
                            report(*element, "array element " + std::to_string(parent.next + 1) + " has type '" + result.name()
                                   + "', expected compatible with '" + parent.accumulated.name() + "'");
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
            // A non-array element: inferred once, then folded into this level.
            Type result = inferExpr(*element);
            if (level.next == 0) {
                level.accumulated = result;
            } else {
                Type common = commonType(level.accumulated, result);
                if (common.isUnknown()) {
                    if (!canImplicitlyConvert(result, level.accumulated)) {
                        report(*element, "array element " + std::to_string(level.next + 1) + " has type '" + result.name()
                               + "', expected compatible with '" + level.accumulated.name() + "'");
                    }
                } else {
                    level.accumulated = common;
                }
            }
            level.next++;
        }
    }

    // T117e / T117f: an index or field chain is walked, not recursed.
    //
    // Both node kinds carry exactly one child that can continue the chain (`target`),
    // so `a[i][i]…` and `s.f.f…` are the same shape as the unary spine: N nodes, one
    // of which is not the continuation. The old code called inferExpr(index->target())
    // first, so 84 levels exhausted the 1 MB stack and the process died with
    // STATUS_STACK_OVERFLOW (exit -1073741571) and no diagnostic - in --debug-types,
    // which runs neither codegen nor the interpreter.
    //
    // One walk handles BOTH kinds, because a chain can cross them: `c.a[0][0]…` is an
    // IndexExpr whose target is a FieldAccessExpr. Flattening only one kind leaves the
    // other as one recursive frame per level, which is why the mixed shape broke at 81
    // while both pure spines broke at 83. The level tag says which helper applies.
    if (dynamic_cast<const IndexExpr*>(&expression) || dynamic_cast<const FieldAccessExpr*>(&expression)) {
        struct AccessLevel {
            const IndexExpr* index;       // non-null: an index level
            const FieldAccessExpr* field; // non-null: a field level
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

        // cursor is the innermost non-chain target, typed once by the ordinary path.
        Type target = inferExpr(*cursor);
        for (std::size_t index = spine.size(); index-- > 0;) {
            const AccessLevel& level = spine[index];
            if (level.index != nullptr) {
                // The index operand is its own subtree; its depth is the SOURCE'S
                // nesting depth, not the chain's length. Evaluated as the fold reaches
                // this level, i.e. innermost level first, which is the order the
                // recursive calls produced.
                const Type indexType = inferExpr(level.index->index());
                target = inferIndexResult(*level.index, target, indexType);
            } else {
                target = inferFieldResult(*level.field, target);
            }
        }
        return target;
    }

    if (const auto* literal = dynamic_cast<const StructLiteralExpr*>(&expression)) {
        const StructInfo* info = lookupStruct(literal->typeName());
        if (!info) {
            report(*literal, "unknown struct type '" + literal->typeName() + "'");
            for (const auto& field : literal->fields()) {
                inferExpr(*field.second);
            }
            return Type::structOf(literal->typeName());
        }

        std::unordered_set<std::string> seen;
        for (const auto& field : literal->fields()) {
            if (!seen.insert(field.first).second) {
                report(*field.second, "field '" + field.first + "' is initialized more than once");
            }

            const auto found = info->fieldIndices.find(field.first);
            Type valueType = inferExpr(*field.second);
            if (found == info->fieldIndices.end()) {
                report(*field.second, "struct '" + literal->typeName() + "' has no field '" + field.first + "'");
                continue;
            }

            Type expected = Type::fromName(info->fields[found->second].type());
            if (!canImplicitlyConvert(valueType, expected)) {
                report(*field.second, "field '" + field.first + "' expects '" + expected.name() + "', got '" + valueType.name() + "'");
            }
        }

        for (const Parameter& field : info->fields) {
            if (seen.find(field.name()) == seen.end()) {
                report(*literal, "missing field '" + field.name() + "' for struct '" + literal->typeName() + "'");
            }
        }

        return Type::structOf(literal->typeName());
    }

    if (const auto* call = dynamic_cast<const CallExpr*>(&expression)) {
        const std::string builtinName = canonicalBuiltinName(call->callee());

        if (builtinName == "print") {
            if (call->arguments().size() != 1) {
                report(*call, "print expects exactly one argument");
            }
            for (const auto& argument : call->arguments()) {
                Type argumentType = inferExpr(*argument);
                // An address has no defined textual form: printing the number would
                // give a value that changes between runs under ASLR, which reads like
                // data and is not. A new type that can be printed by accident will
                // eventually be printed by accident, so this is a decision, not an
                // omission. The wording matches the self-hosted frontend's so the two
                // engines do not describe one rule two ways.
                if (argumentType.kind() == TypeKind::Ptr) {
                    report(*argument, "cannot print a value of type 'ptr': an address has no defined textual form");
                }
            }
            return Type::voidType();
        }

        if (builtinName == "len") {
            if (call->arguments().size() != 1) {
                report(*call, "len expects exactly one argument");
                return Type(TypeKind::I64);
            }

            Type argumentType = inferExpr(*call->arguments().front());
            if (argumentType.kind() != TypeKind::String && !argumentType.isArray() && !argumentType.isVec()) {
                report(*call->arguments().front(), "len expects a string, array, or vec, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::I64);
        }

        if (builtinName == "input") {
            if (!call->arguments().empty()) {
                report(*call, "input expects no arguments");
            }
            return Type(TypeKind::String);
        }

        if (builtinName == "arg_count") {
            if (!call->arguments().empty()) {
                report(*call, "arg_count expects no arguments");
            }
            return Type(TypeKind::I64);
        }

        if (builtinName == "arg_at") {
            if (call->arguments().size() != 1) {
                report(*call, "arg_at expects exactly one argument");
                return Type(TypeKind::String);
            }
            Type indexType = inferExpr(*call->arguments()[0]);
            if (!indexType.isInteger()) {
                report(*call->arguments()[0], "arg_at expects an integer index, got '" + indexType.name() + "'");
            }
            return Type(TypeKind::String);
        }

        if (builtinName == "char_at") {
            if (call->arguments().size() != 2) {
                report(*call, "char_at expects exactly two arguments");
                return Type(TypeKind::Char);
            }
            Type textType = inferExpr(*call->arguments()[0]);
            Type indexType = inferExpr(*call->arguments()[1]);
            if (textType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "char_at expects first argument to be string, got '" + textType.name() + "'");
            }
            if (!indexType.isInteger()) {
                report(*call->arguments()[1], "char_at expects second argument to be integer, got '" + indexType.name() + "'");
            }
            return Type(TypeKind::Char);
        }

        if (builtinName == "substring") {
            if (call->arguments().size() != 3) {
                report(*call, "substring expects exactly three arguments");
                return Type(TypeKind::String);
            }
            Type textType = inferExpr(*call->arguments()[0]);
            Type startType = inferExpr(*call->arguments()[1]);
            Type lengthType = inferExpr(*call->arguments()[2]);
            if (textType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "substring expects first argument to be string, got '" + textType.name() + "'");
            }
            if (!startType.isInteger()) {
                report(*call->arguments()[1], "substring expects second argument to be integer, got '" + startType.name() + "'");
            }
            if (!lengthType.isInteger()) {
                report(*call->arguments()[2], "substring expects third argument to be integer, got '" + lengthType.name() + "'");
            }
            return Type(TypeKind::String);
        }

        if (builtinName == "read_file") {
            if (call->arguments().size() != 1) {
                report(*call, "read_file expects exactly one argument");
                return Type(TypeKind::String);
            }
            Type pathType = inferExpr(*call->arguments()[0]);
            if (pathType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "read_file expects a string path, got '" + pathType.name() + "'");
            }
            return Type(TypeKind::String);
        }

        if (builtinName == "run_command") {
            if (call->arguments().size() != 1) {
                report(*call, "run_command expects exactly one argument");
                return Type(TypeKind::I64);
            }
            Type commandType = inferExpr(*call->arguments()[0]);
            if (commandType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "run_command expects a string command, got '" + commandType.name() + "'");
            }
            return Type(TypeKind::I64);
        }

        if (builtinName == "write_file") {
            if (call->arguments().size() != 2) {
                report(*call, "write_file expects exactly two arguments");
                return Type::voidType();
            }
            Type pathType = inferExpr(*call->arguments()[0]);
            Type contentType = inferExpr(*call->arguments()[1]);
            if (pathType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "write_file expects first argument to be string, got '" + pathType.name() + "'");
            }
            if (contentType.kind() != TypeKind::String) {
                report(*call->arguments()[1], "write_file expects second argument to be string, got '" + contentType.name() + "'");
            }
            return Type::voidType();
        }

        if (builtinName == "file_open") {
            if (call->arguments().size() != 2) {
                report(*call, "file_open expects exactly two arguments");
                return Type(TypeKind::I64);
            }
            Type pathType = inferExpr(*call->arguments()[0]);
            Type modeType = inferExpr(*call->arguments()[1]);
            if (pathType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "file_open expects a string path, got '" + pathType.name() + "'");
            }
            if (modeType.kind() != TypeKind::String) {
                report(*call->arguments()[1], "file_open expects a string mode, got '" + modeType.name() + "'");
            }
            return Type(TypeKind::I64);
        }

        if (builtinName == "file_read") {
            if (call->arguments().size() != 1) {
                report(*call, "file_read expects exactly one argument");
                return Type(TypeKind::String);
            }
            Type handleType = inferExpr(*call->arguments()[0]);
            if (!handleType.isInteger()) {
                report(*call->arguments()[0], "file_read expects an integer handle, got '" + handleType.name() + "'");
            }
            return Type(TypeKind::String);
        }

        if (builtinName == "file_write") {
            if (call->arguments().size() != 2) {
                report(*call, "file_write expects exactly two arguments");
                return Type(TypeKind::Bool);
            }
            Type handleType = inferExpr(*call->arguments()[0]);
            Type contentType = inferExpr(*call->arguments()[1]);
            if (!handleType.isInteger()) {
                report(*call->arguments()[0], "file_write expects an integer handle, got '" + handleType.name() + "'");
            }
            if (contentType.kind() != TypeKind::String) {
                report(*call->arguments()[1], "file_write expects string content, got '" + contentType.name() + "'");
            }
            return Type(TypeKind::Bool);
        }

        if (builtinName == "file_is_open") {
            if (call->arguments().size() != 1) { report(*call, "file_is_open expects exactly one argument"); return Type(TypeKind::Bool); }
            inferExpr(*call->arguments()[0]);
            return Type(TypeKind::Bool);
        }
        if (builtinName == "file_destroy") {
            if (call->arguments().size() != 1) { report(*call, "file_destroy expects exactly one argument"); return Type::voidType(); }
            inferExpr(*call->arguments()[0]);
            return Type::voidType();
        }
        if (builtinName == "file_close") {
            if (call->arguments().size() != 1) {
                report(*call, "file_close expects exactly one argument");
                return Type(TypeKind::Bool);
            }
            Type handleType = inferExpr(*call->arguments()[0]);
            if (!handleType.isInteger()) {
                report(*call->arguments()[0], "file_close expects an integer handle, got '" + handleType.name() + "'");
            }
            return Type(TypeKind::Bool);
        }

        if (builtinName == "seed_i64") {
            if (call->arguments().size() != 1) {
                report(*call, "seed_i64 expects exactly one argument");
                return Type::voidType();
            }
            Type argType = inferExpr(*call->arguments()[0]);
            if (!argType.isInteger()) {
                report(*call->arguments()[0], "seed_i64 expects an integer, got '" + argType.name() + "'");
            }
            return Type::voidType();
        }

        if (builtinName == "rand_i64") {
            if (!call->arguments().empty()) {
                report(*call, "rand_i64 expects no arguments");
                return Type(TypeKind::I64);
            }
            return Type(TypeKind::I64);
        }

        if (builtinName == "vec_new") {
            if (!call->arguments().empty()) {
                report(*call, "vec_new expects no arguments");
            }
            // Element type is only known from the surrounding annotation;
            // require `let v: vec<T> = vec_new();`.
            return Type::unknown();
        }

        if (builtinName == "vec_push") {
            if (call->arguments().size() != 2) {
                report(*call, "vec_push expects exactly two arguments");
                for (const auto& argument : call->arguments()) {
                    inferExpr(*argument);
                }
                return Type::voidType();
            }
            Type target = inferExpr(*call->arguments()[0]);
            Type value = inferExpr(*call->arguments()[1]);
            if (target.isUnknown()) {
                report(*call->arguments()[0], "vec_push expects a vec with a known element type");
            } else if (!target.isVec()) {
                report(*call->arguments()[0], "vec_push expects a vec, got '" + target.name() + "'");
            } else if (!canImplicitlyConvert(value, target.elementType())) {
                report(*call->arguments()[1], "cannot push '" + value.name() + "' into vec of type '" + target.name() + "'");
            }
            return Type::voidType();
        }

        if (builtinName == "vec_pop") {
            if (call->arguments().size() != 1) {
                report(*call, "vec_pop expects exactly one argument");
                return Type::unknown();
            }
            Type target = inferExpr(*call->arguments()[0]);
            if (target.isUnknown()) {
                report(*call->arguments()[0], "vec_pop expects a vec with a known element type");
                return Type::unknown();
            }
            if (!target.isVec()) {
                report(*call->arguments()[0], "vec_pop expects a vec, got '" + target.name() + "'");
                return Type::unknown();
            }
            return target.elementType();
        }

        if (builtinName == "vec_set") {
            if (call->arguments().size() != 3) {
                report(*call, "vec_set expects exactly three arguments");
                for (const auto& argument : call->arguments()) {
                    inferExpr(*argument);
                }
                return Type::voidType();
            }
            Type target = inferExpr(*call->arguments()[0]);
            Type indexType = inferExpr(*call->arguments()[1]);
            Type value = inferExpr(*call->arguments()[2]);
            if (!indexType.isInteger()) {
                report(*call->arguments()[1], "vec index must be an integer, got '" + indexType.name() + "'");
            }
            if (target.isUnknown()) {
                report(*call->arguments()[0], "vec_set expects a vec with a known element type");
            } else if (!target.isVec()) {
                report(*call->arguments()[0], "vec_set expects a vec, got '" + target.name() + "'");
            } else if (!canImplicitlyConvert(value, target.elementType())) {
                report(*call->arguments()[2], "cannot assign '" + value.name() + "' to vec element of type '" + target.elementType().name() + "'");
            }
            return Type::voidType();
        }

        if (builtinName == "vec_clear" || builtinName == "vec_reserve") {
            if (call->arguments().empty() || call->arguments().size() > 2) {
                report(*call, builtinName + " expects a vec argument" + std::string(builtinName == "vec_reserve" ? " and a capacity" : ""));
                for (const auto& argument : call->arguments()) {
                    inferExpr(*argument);
                }
                return Type::voidType();
            }
            Type target = inferExpr(*call->arguments()[0]);
            if (target.isUnknown()) {
                report(*call->arguments()[0], builtinName + " expects a vec with a known element type");
            } else if (!target.isVec()) {
                report(*call->arguments()[0], builtinName + " expects a vec, got '" + target.name() + "'");
            }
            if (call->arguments().size() == 2) {
                Type capacityType = inferExpr(*call->arguments()[1]);
                if (!capacityType.isInteger()) {
                    report(*call->arguments()[1], builtinName + " expects an integer capacity, got '" + capacityType.name() + "'");
                }
            }
            return Type::voidType();
        }

        if (builtinName == "to_string_i64" || builtinName == "to_string_char"
            || builtinName == "to_string_code_point") {
            if (call->arguments().size() != 1) {
                report(*call, builtinName + " expects exactly one argument");
                return Type(TypeKind::String);
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (!argumentType.isInteger()) {
                report(*call->arguments()[0], builtinName + " expects an integer, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::String);
        }

        if (builtinName == "to_string_f64" || builtinName == "sqrt_f64" || builtinName == "floor_f64"
            || builtinName == "ceil_f64" || builtinName == "round_f64") {
            if (call->arguments().size() != 1) {
                report(*call, builtinName + " expects exactly one argument");
                return Type(TypeKind::F64);
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (!argumentType.isNumeric()) {
                report(*call->arguments()[0], builtinName + " expects a number, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::F64);
        }

        if (builtinName == "f64_to_i64") {
            if (call->arguments().size() != 1) {
                report(*call, "f64_to_i64 expects exactly one argument");
                return Type(TypeKind::I64);
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (!argumentType.isNumeric()) {
                report(*call->arguments()[0], "f64_to_i64 expects a number, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::I64);
        }

        if (builtinName == "to_string_bool") {
            if (call->arguments().size() != 1) {
                report(*call, "to_string_bool expects exactly one argument");
                return Type(TypeKind::String);
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (!canImplicitlyConvert(argumentType, Type(TypeKind::Bool))) {
                report(*call->arguments()[0], "to_string_bool expects a bool, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::String);
        }

        if (builtinName == "str_to_i64") {
            if (call->arguments().size() != 1) {
                report(*call, "str_to_i64 expects exactly one argument");
                return Type(TypeKind::I64);
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (argumentType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "str_to_i64 expects a string, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::I64);
        }

        if (builtinName == "str_to_f64") {
            if (call->arguments().size() != 1) {
                report(*call, "str_to_f64 expects exactly one argument");
                return Type(TypeKind::F64);
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (argumentType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "str_to_f64 expects a string, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::F64);
        }

        if (builtinName == "str_index_of") {
            if (call->arguments().size() != 2) {
                report(*call, "str_index_of expects exactly two arguments");
                return Type(TypeKind::I64);
            }
            for (const auto& argument : call->arguments()) {
                Type argumentType = inferExpr(*argument);
                if (argumentType.kind() != TypeKind::String) {
                    report(*argument, "str_index_of expects string arguments, got '" + argumentType.name() + "'");
                }
            }
            return Type(TypeKind::I64);
        }

        if (builtinName == "str_contains") {
            if (call->arguments().size() != 2) {
                report(*call, "str_contains expects exactly two arguments");
                return Type(TypeKind::Bool);
            }
            for (const auto& argument : call->arguments()) {
                Type argumentType = inferExpr(*argument);
                if (argumentType.kind() != TypeKind::String) {
                    report(*argument, "str_contains expects string arguments, got '" + argumentType.name() + "'");
                }
            }
            return Type(TypeKind::Bool);
        }

        if (builtinName == "append_str") {
            if (call->arguments().size() != 2) {
                report(*call, "append_str expects exactly two arguments");
                return Type(TypeKind::String);
            }
            for (const auto& argument : call->arguments()) {
                Type argumentType = inferExpr(*argument);
                if (argumentType.kind() != TypeKind::String) {
                    report(*argument, "append_str expects string arguments, got '" + argumentType.name() + "'");
                }
            }
            return Type(TypeKind::String);
        }

        if (builtinName == "exit") {
            if (call->arguments().size() != 1) {
                report(*call, "exit expects exactly one argument");
                return Type::voidType();
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (!argumentType.isInteger()) {
                report(*call->arguments()[0], "exit expects an integer code, got '" + argumentType.name() + "'");
            }
            return Type::voidType();
        }

        if (builtinName == "eprint") {
            if (call->arguments().size() != 1) {
                report(*call, "eprint expects exactly one argument");
                return Type::voidType();
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (argumentType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "eprint expects a string, got '" + argumentType.name() + "'");
            }
            return Type::voidType();
        }

        if (builtinName == "file_exists") {
            if (call->arguments().size() != 1) {
                report(*call, "file_exists expects exactly one argument");
                return Type(TypeKind::Bool);
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (argumentType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "file_exists expects a string path, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::Bool);
        }

        if (builtinName == "clock_ms" || builtinName == "mono_ms") {
            if (!call->arguments().empty()) {
                report(*call, builtinName + " expects no arguments");
            }
            return Type(TypeKind::I64);
        }

        /* The counter name is checked at run time rather than here: it is an ordinary
         * string expression, so one code path serves a literal and a computed name. An
         * unknown name is refused there with a diagnostic (see miko_gc_stat), which is
         * what keeps a typo from reading as a zero. */
        if (builtinName == "gc_stat") {
            if (call->arguments().size() != 1) {
                report(*call, "gc_stat expects exactly one argument");
                return Type(TypeKind::I64);
            }
            Type argumentType = inferExpr(*call->arguments()[0]);
            if (argumentType.kind() != TypeKind::String) {
                report(*call->arguments()[0], "gc_stat expects a counter name, got '" + argumentType.name() + "'");
            }
            return Type(TypeKind::I64);
        }

        // T123 raw memory. The first argument must be a declared `ptr`, never a string:
        // both reach LLVM as `ptr`, so letting a string through would hand out a byte
        // offset into a managed string's payload, and a store there would overwrite the
        // header that len() reads. This check is the reason the builtin exists at all
        // rather than a `ptr + i64` operator - an operator would have to decide from a
        // type tag the reader cannot see.
        if (builtinName == "ptr_offset" || builtinName == "ptr_load_i64" || builtinName == "ptr_store_i64"
            || builtinName == "ptr_load_ptr" || builtinName == "ptr_store_ptr"
            || builtinName == "ptr_load_i32" || builtinName == "ptr_store_i32"
            || builtinName == "ptr_load_u8" || builtinName == "ptr_store_u8") {
            const bool isStore = builtinName == "ptr_store_i64" || builtinName == "ptr_store_ptr"
                              || builtinName == "ptr_store_i32" || builtinName == "ptr_store_u8";
            const std::size_t expected = isStore ? 3 : 2;
            if (call->arguments().size() != expected) {
                report(*call, builtinName + " expects " + std::to_string(expected) + " arguments");
                for (const auto& argument : call->arguments()) {
                    inferExpr(*argument);
                }
                return builtinName == "ptr_offset" ? Type(TypeKind::Ptr)
                     : builtinName == "ptr_load_ptr" ? Type(TypeKind::Ptr)
                     : isStore ? Type::voidType() : Type(TypeKind::I64);
            }
            Type pointerType = inferExpr(*call->arguments()[0]);
            if (pointerType.kind() != TypeKind::Ptr) {
                report(*call->arguments()[0], builtinName + " expects a declared ptr as its first argument, got '" + pointerType.name() + "'");
            }
            for (std::size_t index = 1; index < call->arguments().size(); ++index) {
                Type argumentType = inferExpr(*call->arguments()[index]);
                // Argument 1 is always the byte offset. In the store forms, argument 2 is
                // the value being stored, and its type follows the builtin: i64 for
                // ptr_store_i64, a declared ptr for ptr_store_ptr. A string in either
                // place would put a managed payload address, or a number, into a
                // collector field that the sweep later dereferences.
                if (index == 1) {
                    if (!argumentType.isInteger()) {
                        report(*call->arguments()[index], builtinName + " expects an integer offset, got '" + argumentType.name() + "'");
                    }
                } else if (builtinName == "ptr_store_ptr") {
                    // The literal 0 is the null pointer, and it is the only integer
                    // accepted here. A page's bitmaps start as NULL, so the collector
                    // must be able to write null into a pointer field, and there is no
                    // `null` keyword. Any other integer would be a ptr -> i64
                    // conversion in disguise, which T88 refuses.
                    const auto* integer = dynamic_cast<const IntegerExpr*>(call->arguments()[index].get());
                    const bool isZeroLiteral = integer != nullptr && integer->value() == "0";
                    if (argumentType.kind() != TypeKind::Ptr && !isZeroLiteral) {
                        report(*call->arguments()[index], builtinName + " expects a declared ptr or the literal 0 as its third argument, got '" + argumentType.name() + "'");
                    }
                } else if (!argumentType.isInteger()) {
                    report(*call->arguments()[index], builtinName + " expects an integer value, got '" + argumentType.name() + "'");
                }
            }
            return builtinName == "ptr_offset" ? Type(TypeKind::Ptr)
                 : builtinName == "ptr_load_ptr" ? Type(TypeKind::Ptr)
                 : isStore ? Type::voidType() : Type(TypeKind::I64);
        }

        const auto function = functions_.find(call->callee());
        if (function == functions_.end()) {
            report(*call, "unknown function '" + call->callee() + "'");
            for (const auto& argument : call->arguments()) {
                inferExpr(*argument);
            }
            return Type::unknown();
        }

        const FunctionSignature& signature = function->second;
        if (call->arguments().size() != signature.parameters.size()) {
            report(*call, "function '" + call->callee() + "' expects " + std::to_string(signature.parameters.size())
                   + " argument(s), got " + std::to_string(call->arguments().size()));
        }

        for (std::size_t i = 0; i < call->arguments().size(); ++i) {
            Type argumentType = inferExpr(*call->arguments()[i]);
            if (i < signature.parameters.size()) {
                Type parameterType = signature.parameters[i];
                if (!canImplicitlyConvert(argumentType, parameterType)) {
                    report(*call->arguments()[i], "argument " + std::to_string(i + 1) + " of function '" + call->callee()
                           + "' expects '" + parameterType.name() + "', got '" + argumentType.name() + "'");
                }
            }
        }
        return signature.returnType;
    }

    report(expression, "unknown expression node");
    return Type::unknown();
}

void Sema::pushScope() {
    scopes_.emplace_back();
}

void Sema::popScope() {
    scopes_.pop_back();
}

bool Sema::declareSymbol(const std::string& name, Type type, bool isConst) {
    auto& scope = scopes_.back();
    if (scope.find(name) != scope.end()) {
        report("symbol '" + name + "' is already declared in this scope");
        return false;
    }

    scope.emplace(name, SymbolInfo{name, type, isConst});
    return true;
}

const SymbolInfo* Sema::lookupSymbol(const std::string& name) const {
    for (auto scope = scopes_.rbegin(); scope != scopes_.rend(); ++scope) {
        const auto it = scope->find(name);
        if (it != scope->end()) {
            return &it->second;
        }
    }

    return nullptr;
}

const StructInfo* Sema::lookupStruct(const std::string& name) const {
    const auto found = structs_.find(name);
    if (found == structs_.end()) {
        return nullptr;
    }
    return &found->second;
}

const EnumInfo* Sema::lookupEnum(const std::string& name) const {
    const auto found = enums_.find(name);
    if (found == enums_.end()) {
        return nullptr;
    }
    return &found->second;
}

Type Sema::resolveType(Type type) const {
    // T117f: the element chain is walked, not recursed - same reason as
    // Type::fromName. A declared type only needs resolving at its LEAVES (a struct
    // name that is really an enum), so the wrappers are recorded and replayed.
    struct Wrapper {
        bool isVec;
        std::size_t length;
    };
    std::vector<Wrapper> wrappers;
    Type cursor = type;
    while (cursor.isArray() || cursor.isVec()) {
        wrappers.push_back({cursor.isVec(), cursor.arrayLength()});
        cursor = cursor.elementType();
    }

    if (!wrappers.empty()) {
        Type resolved = resolveType(cursor);
        for (std::size_t index = wrappers.size(); index-- > 0;) {
            resolved = wrappers[index].isVec ? Type::vecOf(resolved)
                                             : Type::arrayOf(resolved, wrappers[index].length);
        }
        return resolved;
    }

    if (type.kind() == TypeKind::Struct && structs_.find(type.structName()) == structs_.end()) {
        if (enums_.find(type.structName()) != enums_.end()) {
            return Type::enumOf(type.structName());
        }
    }
    return type;
}

void Sema::report(const std::string& message) {
    errors_.push_back(message);
}

void Sema::report(const AstNode& node, const std::string& message) {
    const SourceLocation& location = node.location();
    if (!location.file.empty()) {
        errors_.push_back(location.file + ":" + std::to_string(location.line) + ":" + std::to_string(location.column) + ": " + message);
        return;
    }

    report(message);
}

void Sema::record(const std::string& message) {
    typeLog_.push_back(message);
}

} // namespace miko
