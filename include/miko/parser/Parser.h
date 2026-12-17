#pragma once

#include "miko/ast/Ast.h"
#include "miko/diagnostic/Diagnostic.h"
#include "miko/lexer/Token.h"

#include <memory>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace miko {

class Parser {
public:
    explicit Parser(std::vector<Token> tokens);

    std::unique_ptr<Program> parseProgram();
    const std::vector<std::string>& errors() const;
    const DiagnosticBag& diagnostics() const;

private:
    const Token& current() const;
    const Token& peek(std::size_t lookahead = 1) const;
    const Token& previous() const;
    bool isAtEnd() const;
    bool check(TokenKind kind) const;
    bool match(TokenKind kind);
    const Token& advance();
    const Token& consume(TokenKind kind, const std::string& message);

    // The boundary a recovery loop must not cross. Each value names the construct
    // whose own parser consumes the closing token, so recovery hands control back
    // instead of walking over it.
    enum class SyncContext {
        Declaration,
        Block,
        Statement,
        Arguments,
        ArrayElements,
        StructLiteralFields,
        ForClause,
    };

    void synchronize(SyncContext context);
    void synchronizeDeclaration();
    void synchronizeBlock();
    void synchronizeStatement();
    void report(DiagnosticCode code, const Token& token, const std::string& message);
    void reportTooManyErrors();
    void recordLegacyError(const Token& token, const std::string& message);
    bool isStatementStart(TokenKind kind) const;
    bool isExpressionBoundary(TokenKind kind) const;

    // A single input may not produce unbounded output. Reaching the cap appends
    // one E_PARSE_TOO_MANY_ERRORS and jumps to EndOfFile so the remaining
    // recovery loops unwind instead of scanning the rest of the file.
    static constexpr std::size_t kMaxParseDiagnostics = 100;

    std::unique_ptr<ImportDecl> parseImport();
    std::unique_ptr<StructDecl> parseStruct(bool isPublic = false);
    std::unique_ptr<EnumDecl> parseEnum(bool isPublic = false);
    std::unique_ptr<FunctionDecl> parseFunction();
    std::unique_ptr<GlobalDecl> parseGlobalDecl();
    // `extern fn name(params): ret;` - a declaration with no body. Separate from
    // parseFunction because the two differ in what terminates them: a definition is
    // followed by a block, a declaration by a semicolon, and sharing one path would
    // mean the body parse decides which form it is after the fact.
    std::unique_ptr<FunctionDecl> parseExternFunction(bool isPublic = false);
    Parameter parseParameter();
    std::unique_ptr<BlockStmt> parseBlock();
    // Parses the branch after `else`. `else if` is a nested if wrapped in a
    // synthetic one-statement block, so the AST keeps if/else as a binary node.
    std::unique_ptr<BlockStmt> parseElseBlock();
    StmtPtr parseStatement();
    StmtPtr parseLetStatement(bool consumeTerminator = true);
    StmtPtr parseConstStatement(bool consumeTerminator = true);
    StmtPtr parseVariableDeclaration(bool isConst, bool consumeTerminator);
    StmtPtr parseAssignStatement(bool consumeTerminator = true);
    StmtPtr parseIndexAssignStatement(bool consumeTerminator = true);
    StmtPtr parseIfStatement();
    StmtPtr parseWhileStatement();
    StmtPtr parseForStatement();
    StmtPtr parseBreakStatement();
    StmtPtr parseContinueStatement();
    StmtPtr parseReturnStatement();
    StmtPtr parseExpressionStatement(bool consumeTerminator = true);
    StmtPtr parseForIncrement();

    ExprPtr parseExpression();
    ExprPtr parseBinaryExpression(int minPrecedence);
    ExprPtr parseUnaryExpression();
    ExprPtr parsePostfixExpression();
    ExprPtr parsePrimary();
    std::vector<ExprPtr> parseArguments();
    std::vector<ExprPtr> parseArrayElements();
    std::vector<StructFieldInit> parseStructLiteralFields();
    std::string parseTypeName();

    static int precedence(TokenKind kind);
    static bool isBinaryOperator(TokenKind kind);

    std::vector<Token> tokens_;
    std::size_t index_ = 0;
    std::vector<std::string> errors_;
    DiagnosticBag diagnostics_;
    Token errorToken_;

    // Deduplication key is (start offset, code), per docs/F2_PARSER_AST_PLAN.md:
    // one token can legitimately carry two different codes, and the same code
    // must not repeat for the same offset. A single "last offset" cannot express
    // either half of that.
    std::set<std::pair<std::size_t, int>> diagnosticKeys_;
    std::size_t diagnosticCount_ = 0;
    bool tooManyErrors_ = false;

    // End of the most recently *consumed* token. Every node's span end reads this
    // instead of previous().end, because a failed consume() does not advance and
    // previous() would then point at an unrelated token.
    SourceLocation lastConsumedEnd_;
};

} // namespace miko
