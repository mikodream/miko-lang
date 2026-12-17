#include "miko/parser/Parser.h"

#include <algorithm>
#include <sstream>
#include <utility>

namespace miko {

namespace {

template <typename T, typename... Args>
std::unique_ptr<T> makeLocatedNode(const SourceLocation& location, Args&&... args) {
    auto node = std::make_unique<T>(std::forward<Args>(args)...);
    node->setLocation(location);
    return node;
}

// A token's span is usable when its start agrees with the legacy location field
// and the range is ordered. Lexer::makeToken (src/lexer/Lexer.cpp:269) passes one
// `start` into both fields, so every token the lexer produces satisfies this.
// Tokens built by hand (probe drivers, a synthesised EndOfFile) may not, and for
// those the honest answer is an empty range at the real location -- not a range
// at offset 0, and not a guess keyed on an empty file name.
SourceSpan tokenSpan(const Token& token) {
    const SourceSpan& span = token.span;
    const bool startAgrees = span.start.offset == token.location.offset
                          && span.start.line == token.location.line
                          && span.start.column == token.location.column;
    const bool ordered = span.end.offset >= span.start.offset;
    if (!startAgrees || !ordered) {
        return SourceSpan{token.location, token.location};
    }
    return span;
}

void setNodeSpan(AstNode& node, const SourceSpan& span) {
    node.setSpan(span);
}

// A parent range may never end before one of its children. lastConsumedEnd_ alone
// is not enough: a failed consume() that does not advance leaves it behind a child
// that was parsed successfully, so the parent would claim a range that excludes its
// own content. Taking the later of the two keeps the nesting property true for every
// input, including the ones where recovery jumps to EndOfFile.
SourceLocation laterEnd(SourceLocation consumed, const AstNode& child) {
    const SourceLocation& childEnd = child.span().end;
    return childEnd.offset > consumed.offset ? childEnd : consumed;
}

} // namespace

Parser::Parser(std::vector<Token> tokens) : tokens_(std::move(tokens)) {
    // Every loop below is guarded by isAtEnd(), and previous()/current() assume the
    // stream ends with EndOfFile. Callers that hand over a token vector without one
    // get it appended at the end of the last real token, which is the insertion
    // point a "missing token at end of file" diagnostic should point at.
    if (tokens_.empty() || tokens_.back().kind != TokenKind::EndOfFile) {
        const SourceLocation location = tokens_.empty() ? SourceLocation{} : tokenSpan(tokens_.back()).end;
        tokens_.push_back(Token{TokenKind::EndOfFile, "", location, SourceSpan{location, location}});
    }
    lastConsumedEnd_ = tokenSpan(tokens_.back()).start;
    errorToken_ = tokens_.back();
    errorToken_.kind = TokenKind::Invalid;
    errorToken_.lexeme.clear();
}

std::unique_ptr<Program> Parser::parseProgram() {
    std::vector<std::unique_ptr<ImportDecl>> imports;
    std::vector<std::unique_ptr<StructDecl>> structs;
    std::vector<std::unique_ptr<EnumDecl>> enums;
    std::vector<std::unique_ptr<FunctionDecl>> functions;
    std::vector<std::unique_ptr<GlobalDecl>> globals;

    while (!isAtEnd()) {
        if (check(TokenKind::KwImport)) {
            if (auto import = parseImport()) {
                imports.push_back(std::move(import));
            }
        } else if (check(TokenKind::KwLet)) {
            if (auto global = parseGlobalDecl()) {
                globals.push_back(std::move(global));
            }
        } else if (check(TokenKind::KwConst)) {
            // T105 v1: top-level const is not supported. Reject, do not recover into a
            // valid declaration - the program must not compile.
            const Token offending = current();
            recordLegacyError(offending, "top-level const is not supported: use let");
            report(DiagnosticCode::ParseExpectedDeclaration, offending, "top-level const is not supported: use let");
            synchronizeDeclaration();
        } else if (check(TokenKind::KwStruct)) {
            if (auto structure = parseStruct()) {
                structs.push_back(std::move(structure));
            }
        } else if (check(TokenKind::KwEnum)) {
            if (auto enumeration = parseEnum()) {
                enums.push_back(std::move(enumeration));
            }
        } else if (check(TokenKind::KwFn) || check(TokenKind::KwPub)) {
            if (check(TokenKind::KwPub) && peek().kind == TokenKind::KwStruct) {
                advance();
                if (auto structure = parseStruct(true)) {
                    structs.push_back(std::move(structure));
                }
                continue;
            }
            if (check(TokenKind::KwPub) && peek().kind == TokenKind::KwEnum) {
                advance();
                if (auto enumeration = parseEnum(true)) {
                    enums.push_back(std::move(enumeration));
                }
                continue;
            }
            if (check(TokenKind::KwPub) && peek().kind == TokenKind::KwExtern) {
                advance();
                if (auto declaration = parseExternFunction(true)) {
                    functions.push_back(std::move(declaration));
                }
                continue;
            }
            if (auto function = parseFunction()) {
                functions.push_back(std::move(function));
            }
        } else if (check(TokenKind::KwExtern)) {
            if (auto declaration = parseExternFunction()) {
                functions.push_back(std::move(declaration));
            }
        } else {
            const Token offending = current();
            recordLegacyError(offending, "expected declaration");
            report(DiagnosticCode::ParseExpectedDeclaration, offending, "expected declaration");
            synchronizeDeclaration();
        }
    }

    auto program = std::make_unique<Program>(std::move(imports), std::move(structs), std::move(enums), std::move(functions));
    for (auto& global : globals) {
        program->addGlobal(std::move(global));
    }
    if (!tokens_.empty()) {
        program->setLocation(tokens_.front().location);
    }
    // Program covers the whole token stream: from the first non-EndOfFile token to
    // the insertion point of the synthesised EndOfFile. An empty program is an empty
    // range at that insertion point rather than a range starting at offset 0.
    {
        const Token& eof = tokens_.empty() ? errorToken_ : tokens_.back();
        const SourceLocation insertion = tokenSpan(eof).start;
        SourceLocation first = insertion;
        for (const Token& token : tokens_) {
            if (token.kind != TokenKind::EndOfFile) {
                first = tokenSpan(token).start;
                break;
            }
        }
        setNodeSpan(*program, SourceSpan{first, insertion});
    }
    // Recovery reports a parent failure after the child failures that caused it,
    // so hand the bag out in offset order. Stable, so diagnostics that share an
    // offset keep the order they were produced in.
    diagnostics_.sortBySpanStartStable();
    return program;
}

const std::vector<std::string>& Parser::errors() const {
    return errors_;
}

const DiagnosticBag& Parser::diagnostics() const {
    return diagnostics_;
}

const Token& Parser::current() const {
    return tokens_[std::min(index_, tokens_.size() - 1)];
}

const Token& Parser::peek(std::size_t lookahead) const {
    const std::size_t target = index_ + lookahead;
    if (target >= tokens_.size()) {
        return tokens_.back();
    }

    return tokens_[target];
}

const Token& Parser::previous() const {
    // index_ is 0 for an empty file and for a parse that was cut short before the
    // first advance; tokens_[index_ - 1] would index outside the vector.
    if (index_ == 0) {
        return tokens_.front();
    }
    return tokens_[index_ - 1];
}

bool Parser::isAtEnd() const {
    return current().kind == TokenKind::EndOfFile;
}

bool Parser::check(TokenKind kind) const {
    if (isAtEnd()) {
        return kind == TokenKind::EndOfFile;
    }

    return current().kind == kind;
}

bool Parser::match(TokenKind kind) {
    if (!check(kind)) {
        return false;
    }

    advance();
    return true;
}

const Token& Parser::advance() {
    if (!isAtEnd()) {
        ++index_;
        // Recorded here and nowhere else: it is the end of the last token that was
        // actually consumed, which is what every construct's span end needs. A
        // failed consume() does not advance, so previous() cannot answer that
        // question afterwards.
        lastConsumedEnd_ = tokenSpan(previous()).end;
    }

    return previous();
}

const Token& Parser::consume(TokenKind kind, const std::string& message) {
    if (check(kind)) {
        return advance();
    }

    const Token offending = current();
    if (offending.kind == TokenKind::Invalid) {
        // The lexer already rejected this position. A second diagnostic here would
        // be the parser re-reporting a lexical error, which docs/F2_PARSER_AST_PLAN.md
        // keeps out of the parser's remit; the token is consumed only so recovery
        // still moves forward.
        advance();
        errorToken_ = offending;
        errorToken_.kind = TokenKind::Invalid;
        errorToken_.lexeme.clear();
        return errorToken_;
    }
    recordLegacyError(offending, message + ", got " + tokenKindName(offending.kind));
    report(DiagnosticCode::ParseExpectedToken, offending, message);
    errorToken_ = offending;
    errorToken_.kind = TokenKind::Invalid;
    errorToken_.lexeme.clear();
    return errorToken_;
}

void Parser::recordLegacyError(const Token& token, const std::string& message) {
    // The legacy channel is what the CLI prints, so it needs the same bound as the
    // bag. Without this the cap only muted the DiagnosticBag and the command line
    // still emitted one line per failure.
    if (tooManyErrors_ || errors_.size() >= kMaxParseDiagnostics) {
        return;
    }
    std::ostringstream error;
    error << token.location.file << ':' << token.location.line << ':' << token.location.column << ": " << message;
    errors_.push_back(error.str());
}

void Parser::report(DiagnosticCode code, const Token& token, const std::string& message) {
    if (tooManyErrors_) {
        return;
    }
    if (diagnosticCount_ >= kMaxParseDiagnostics) {
        reportTooManyErrors();
        return;
    }
    const SourceSpan span = tokenSpan(token);
    // (offset, code), not "the previous offset": the same token may legitimately
    // carry two different codes, and the same code must not repeat at one offset.
    if (!diagnosticKeys_.insert({span.start.offset, static_cast<int>(code)}).second) {
        return;
    }
    diagnostics_.error(code, span, message);
    ++diagnosticCount_;
}

void Parser::reportTooManyErrors() {
    if (tooManyErrors_) {
        return;
    }
    const Token& eof = tokens_.back();
    // Written directly rather than through recordLegacyError: that helper stops at
    // the cap, and this is the line that explains why the output stops.
    std::ostringstream announcement;
    announcement << eof.location.file << ':' << eof.location.line << ':' << eof.location.column
                 << ": too many parse errors; stopping";
    errors_.push_back(announcement.str());
    tooManyErrors_ = true;
    diagnostics_.error(DiagnosticCode::ParseTooManyErrors, tokenSpan(eof), "too many parse errors; stopping");
    // Every recovery loop is guarded by isAtEnd(), so jumping to the last token
    // makes each of them exit on its next iteration and unwinds the call stack.
    if (tokens_.size() > 1) {
        index_ = tokens_.size() - 1;
    }
}

bool Parser::isStatementStart(TokenKind kind) const {
    return kind == TokenKind::KwLet || kind == TokenKind::KwConst || kind == TokenKind::KwIf
        || kind == TokenKind::KwWhile || kind == TokenKind::KwFor || kind == TokenKind::KwBreak
        || kind == TokenKind::KwContinue || kind == TokenKind::KwReturn;
}

void Parser::synchronizeDeclaration() {
    while (!isAtEnd()) {
        if (current().kind == TokenKind::KwImport || current().kind == TokenKind::KwStruct
            || current().kind == TokenKind::KwEnum || current().kind == TokenKind::KwFn
            || current().kind == TokenKind::KwPub) {
            return;
        }
        if (current().kind == TokenKind::Semicolon) {
            advance();
            return;
        }
        advance();
    }
}

void Parser::synchronizeBlock() {
    synchronize(SyncContext::Block);
}

void Parser::synchronizeStatement() {
    synchronize(SyncContext::Statement);
}

void Parser::synchronize(SyncContext context) {
    // Recovery stops at the boundary that belongs to the construct being parsed,
    // and at EndOfFile. Every stop point is a token some enclosing parser owns;
    // stopping anywhere else leaves that parser demanding a token it will never
    // see, which is what produced cascades of "expected ';'" in the first place.
    while (!isAtEnd()) {
        const TokenKind kind = current().kind;
        switch (context) {
        case SyncContext::Block:
        case SyncContext::Statement:
            if (kind == TokenKind::RightBrace || isStatementStart(kind)) {
                return;
            }
            break;
        case SyncContext::Arguments:
        case SyncContext::StructLiteralFields:
            if (kind == TokenKind::RightParen || kind == TokenKind::RightBrace || kind == TokenKind::Comma) {
                return;
            }
            break;
        case SyncContext::ArrayElements:
            if (kind == TokenKind::RightBracket || kind == TokenKind::Comma) {
                return;
            }
            break;
        case SyncContext::ForClause:
            if (kind == TokenKind::LeftParen || kind == TokenKind::RightParen || kind == TokenKind::Semicolon
                || kind == TokenKind::LeftBrace) {
                return;
            }
            break;
        }
        if (kind == TokenKind::Semicolon) {
            advance();
            return;
        }
        advance();
    }
}

std::unique_ptr<ImportDecl> Parser::parseImport() {
    const Token& importToken = consume(TokenKind::KwImport, "expected 'import'");

    std::string path;
    bool isStringPath = false;
    if (match(TokenKind::StringLiteral)) {
        const std::string& lexeme = previous().lexeme;
        isStringPath = true;
        if (lexeme.size() >= 2) {
            path = lexeme.substr(1, lexeme.size() - 2);
        }
    } else {
        const Token& first = consume(TokenKind::Identifier, "expected module path after import");
        path = first.lexeme;
        while (match(TokenKind::Dot)) {
            const Token& segment = consume(TokenKind::Identifier, "expected module path segment after '.'");
            path += ".";
            path += segment.lexeme;
        }
    }

    std::string alias;
    if (match(TokenKind::KwAs)) {
        const Token& aliasToken = consume(TokenKind::Identifier, "expected import alias after 'as'");
        alias = aliasToken.lexeme;
    }

    consume(TokenKind::Semicolon, "expected ';' after import");
    auto node = makeLocatedNode<ImportDecl>(importToken.location, std::move(path), std::move(alias), isStringPath);
    setNodeSpan(*node, SourceSpan{tokenSpan(importToken).start, lastConsumedEnd_});
    return node;
}

std::unique_ptr<StructDecl> Parser::parseStruct(bool isPublic) {
    SourceLocation location = current().location;
    const Token& structToken = consume(TokenKind::KwStruct, "expected 'struct'");
    if (!isPublic) {
        location = structToken.location;
    }
    const Token& name = consume(TokenKind::Identifier, "expected struct name");
    consume(TokenKind::LeftBrace, "expected '{' after struct name");

    std::vector<Parameter> fields;
    while (!check(TokenKind::RightBrace) && !isAtEnd()) {
        const Token& fieldName = consume(TokenKind::Identifier, "expected struct field name");
        consume(TokenKind::Colon, "expected ':' after struct field name");
        fields.emplace_back(fieldName.lexeme, parseTypeName());
        if (!match(TokenKind::Semicolon)) {
            consume(TokenKind::Comma, "expected ';' or ',' after struct field");
        }
    }

    consume(TokenKind::RightBrace, "expected '}' after struct declaration");
    auto node = makeLocatedNode<StructDecl>(location, name.lexeme, std::move(fields), isPublic);
    setNodeSpan(*node, SourceSpan{tokenSpan(structToken).start, lastConsumedEnd_});
    return node;
}

std::unique_ptr<EnumDecl> Parser::parseEnum(bool isPublic) {
    SourceLocation location = current().location;
    const Token& enumToken = consume(TokenKind::KwEnum, "expected 'enum'");
    if (!isPublic) {
        location = enumToken.location;
    }
    const Token& name = consume(TokenKind::Identifier, "expected enum name");
    consume(TokenKind::LeftBrace, "expected '{' after enum name");

    std::vector<std::string> members;
    while (!check(TokenKind::RightBrace) && !isAtEnd()) {
        const Token& member = consume(TokenKind::Identifier, "expected enum member name");
        if (std::find(members.begin(), members.end(), member.lexeme) != members.end()) {
            const std::string duplicate = "enum '" + name.lexeme
                + "' already has a member named '" + member.lexeme + "'";
            recordLegacyError(member, duplicate);
            report(DiagnosticCode::ParseUnexpectedToken, member, duplicate);
        } else {
            members.push_back(member.lexeme);
        }
        if (!match(TokenKind::Comma)) {
            break;
        }
    }

    consume(TokenKind::RightBrace, "expected '}' after enum declaration");
    auto node = makeLocatedNode<EnumDecl>(location, name.lexeme, std::move(members), isPublic);
    setNodeSpan(*node, SourceSpan{tokenSpan(enumToken).start, lastConsumedEnd_});
    return node;
}

std::unique_ptr<FunctionDecl> Parser::parseFunction() {
    bool isPublic = false;
    SourceLocation location = current().location;
    if (match(TokenKind::KwPub)) {
        isPublic = true;
    }

    const Token& functionToken = consume(TokenKind::KwFn, "expected 'fn'");
    if (!isPublic) {
        location = functionToken.location;
    }
    const Token& name = consume(TokenKind::Identifier, "expected function name");
    consume(TokenKind::LeftParen, "expected '(' after function name");

    std::vector<Parameter> parameters;
    if (!check(TokenKind::RightParen)) {
        do {
            parameters.push_back(parseParameter());
        } while (match(TokenKind::Comma));
    }

    // A parameter list that runs into something other than ')' is skipped to the
    // boundary this construct owns. Without it the walk continued into the body
    // and reported a missing '(' there instead, one error per token.
    if (!check(TokenKind::RightParen)) {
        synchronize(SyncContext::Arguments);
    }
    consume(TokenKind::RightParen, "expected ')' after parameter list");

    std::string returnType;
    if (match(TokenKind::Colon) || match(TokenKind::Arrow)) {
        returnType = parseTypeName();
    }

    auto body = parseBlock();
    const SourceLocation declarationEnd = laterEnd(lastConsumedEnd_, *body);
    auto node = makeLocatedNode<FunctionDecl>(location, name.lexeme, std::move(parameters), std::move(returnType), std::move(body), isPublic);
    setNodeSpan(*node, SourceSpan{tokenSpan(functionToken).start, declarationEnd});
    return node;
}

// T105: top-level `let name: T = literal;` -> GlobalDecl (Program owns it).
// v1 requires both the type annotation and an initializer; the semantic
// restrictions (allowed types, literal-only) live in Sema.
std::unique_ptr<GlobalDecl> Parser::parseGlobalDecl() {
    const Token& letToken = consume(TokenKind::KwLet, "expected 'let'");
    const Token& name = consume(TokenKind::Identifier, "expected variable name");
    if (!match(TokenKind::Colon)) {
        report(DiagnosticCode::ParseExpectedDeclaration, name, "top-level let '" + name.lexeme + "' needs a type annotation");
        synchronizeDeclaration();
        return nullptr;
    }
    std::string explicitType = parseTypeName();
    if (!match(TokenKind::Equal)) {
        report(DiagnosticCode::ParseExpectedDeclaration, name, "top-level let '" + name.lexeme + "' needs an initializer");
        synchronizeDeclaration();
        return nullptr;
    }
    ExprPtr initializer = parseExpression();
    consume(TokenKind::Semicolon, "expected ';' after top-level let");
    SourceLocation declarationEnd = lastConsumedEnd_;
    if (initializer) {
        declarationEnd = laterEnd(declarationEnd, *initializer);
    }
    auto node = makeLocatedNode<GlobalDecl>(letToken.location, name.lexeme, std::move(explicitType), std::move(initializer));
    setNodeSpan(*node, SourceSpan{tokenSpan(letToken).start, declarationEnd});
    return node;
}

// `extern fn name(params): ret;`
//
// A declaration with no body and a required return type. The `;` is required and a
// `{` is refused: a declaration that also has a body is a contradiction, and
// accepting it would make the two forms mean the same thing while behaving
// differently once codegen has an opinion about which one it is.
//
// The node is a FunctionDecl with isExtern set, so the type checker's existing
// signature handling applies to it unchanged - arity and argument types are checked
// against the declared parameters exactly as for a definition. What it must NOT do
// is reach the code generator as a definition; that refusal is explicit there.
std::unique_ptr<FunctionDecl> Parser::parseExternFunction(bool isPublic) {
    const Token& externToken = consume(TokenKind::KwExtern, "expected 'extern'");
    SourceLocation location = externToken.location;
    consume(TokenKind::KwFn, "expected 'fn' after 'extern'");
    const Token& name = consume(TokenKind::Identifier, "expected function name");
    consume(TokenKind::LeftParen, "expected '(' after function name");

    std::vector<Parameter> parameters;
    if (!check(TokenKind::RightParen)) {
        do {
            parameters.push_back(parseParameter());
        } while (match(TokenKind::Comma));
    }
    if (!check(TokenKind::RightParen)) {
        synchronize(SyncContext::Arguments);
    }
    consume(TokenKind::RightParen, "expected ')' after parameter list");

    if (check(TokenKind::LeftBrace)) {
        report(DiagnosticCode::ParseExpectedDeclaration, current(),
               "an extern declaration has no body");
        auto emptyBody = std::make_unique<BlockStmt>(std::vector<StmtPtr>{});
        auto node = makeLocatedNode<FunctionDecl>(location, name.lexeme, std::move(parameters),
                                                  std::string(), std::move(emptyBody), isPublic);
        node->setExtern(true);
        return node;
    }

    std::string returnType;
    if (match(TokenKind::Colon) || match(TokenKind::Arrow)) {
        returnType = parseTypeName();
    } else {
        report(DiagnosticCode::ParseExpectedDeclaration, current(),
               "an extern declaration needs a return type");
    }

    consume(TokenKind::Semicolon, "expected ';' after extern declaration");

    auto emptyBody = std::make_unique<BlockStmt>(std::vector<StmtPtr>{});
    auto node = makeLocatedNode<FunctionDecl>(location, name.lexeme, std::move(parameters),
                                              std::move(returnType), std::move(emptyBody), isPublic);
    node->setExtern(true);
    return node;
}

Parameter Parser::parseParameter() {    const Token& name = consume(TokenKind::Identifier, "expected parameter name");
    consume(TokenKind::Colon, "expected ':' after parameter name");
    return Parameter(name.lexeme, parseTypeName());
}

std::unique_ptr<BlockStmt> Parser::parseBlock() {
    const Token& blockToken = consume(TokenKind::LeftBrace, "expected '{' before block");

    std::vector<StmtPtr> statements;
    while (!check(TokenKind::RightBrace) && !isAtEnd()) {
        // parseStatement() has no null path: every branch ends in a parse that
        // returns a node, the last one being an expression statement. The recovery
        // call that used to sit in the else branch therefore never ran, and a
        // statement parse that consumed nothing would have spun here forever.
        // The progress guard is what keeps this loop finite for any input.
        const std::size_t before = index_;
        statements.push_back(parseStatement());
        if (index_ == before && !isAtEnd()) {
            advance();
        }
    }

    // A block that never closed ends at the EndOfFile insertion point, not at the
    // last token it managed to read: the range then covers every statement inside
    // it and still starts and ends on token boundaries. The last statement can also
    // reach past that point when its own parse was cut short, so the later of the
    // two wins.
    const bool hasClosingBrace = check(TokenKind::RightBrace);
    consume(TokenKind::RightBrace, "expected '}' after block");
    SourceLocation blockEnd = hasClosingBrace ? lastConsumedEnd_ : tokenSpan(tokens_.back()).start;
    if (!statements.empty() && statements.back()) {
        blockEnd = laterEnd(blockEnd, *statements.back());
    }
    auto node = makeLocatedNode<BlockStmt>(blockToken.location, std::move(statements));
    setNodeSpan(*node, SourceSpan{tokenSpan(blockToken).start, blockEnd});
    return node;
}

StmtPtr Parser::parseStatement() {
    if (check(TokenKind::KwLet)) {
        return parseLetStatement();
    }

    if (check(TokenKind::KwConst)) {
        return parseConstStatement();
    }

    if (check(TokenKind::KwIf)) {
        return parseIfStatement();
    }

    if (check(TokenKind::KwWhile)) {
        return parseWhileStatement();
    }

    if (check(TokenKind::KwFor)) {
        return parseForStatement();
    }

    if (check(TokenKind::KwBreak)) {
        return parseBreakStatement();
    }

    if (check(TokenKind::KwContinue)) {
        return parseContinueStatement();
    }

    if (check(TokenKind::KwReturn)) {
        return parseReturnStatement();
    }

    if (check(TokenKind::Identifier) && peek().kind == TokenKind::LeftBracket) {
        return parseIndexAssignStatement();
    }

    if (check(TokenKind::Identifier) && peek().kind == TokenKind::Equal) {
        return parseAssignStatement();
    }

    return parseExpressionStatement();
}

StmtPtr Parser::parseLetStatement(bool consumeTerminator) {
    return parseVariableDeclaration(false, consumeTerminator);
}

StmtPtr Parser::parseConstStatement(bool consumeTerminator) {
    return parseVariableDeclaration(true, consumeTerminator);
}

StmtPtr Parser::parseVariableDeclaration(bool isConst, bool consumeTerminator) {
    const Token& declarationToken = consume(isConst ? TokenKind::KwConst : TokenKind::KwLet, isConst ? "expected 'const'" : "expected 'let'");
    const Token& name = consume(TokenKind::Identifier, "expected variable name");

    std::string explicitType;
    if (match(TokenKind::Colon)) {
        explicitType = parseTypeName();
    }

    ExprPtr initializer;
    if (match(TokenKind::Equal)) {
        initializer = parseExpression();
    }

    if (consumeTerminator) {
        consume(TokenKind::Semicolon, isConst ? "expected ';' after const statement" : "expected ';' after let statement");
    }
    SourceLocation statementEnd = lastConsumedEnd_;
    if (initializer) {
        statementEnd = laterEnd(statementEnd, *initializer);
    }
    auto node = makeLocatedNode<LetStmt>(declarationToken.location, name.lexeme, std::move(explicitType), std::move(initializer), isConst);
    setNodeSpan(*node, SourceSpan{tokenSpan(declarationToken).start, statementEnd});
    return node;
}

StmtPtr Parser::parseAssignStatement(bool consumeTerminator) {
    const Token& name = consume(TokenKind::Identifier, "expected variable name");
    consume(TokenKind::Equal, "expected '=' in assignment");
    ExprPtr value = parseExpression();
    if (consumeTerminator) {
        consume(TokenKind::Semicolon, "expected ';' after assignment");
    }
    SourceLocation statementEnd = lastConsumedEnd_;
    if (value) {
        statementEnd = laterEnd(statementEnd, *value);
    }
    auto node = makeLocatedNode<AssignStmt>(name.location, name.lexeme, std::move(value));
    setNodeSpan(*node, SourceSpan{tokenSpan(name).start, statementEnd});
    return node;
}

StmtPtr Parser::parseIndexAssignStatement(bool consumeTerminator) {
    const Token& name = consume(TokenKind::Identifier, "expected array variable name");
    consume(TokenKind::LeftBracket, "expected '[' before index expression");
    ExprPtr index = parseExpression();
    consume(TokenKind::RightBracket, "expected ']' after index expression");
    consume(TokenKind::Equal, "expected '=' in array element assignment");
    ExprPtr value = parseExpression();
    if (consumeTerminator) {
        consume(TokenKind::Semicolon, "expected ';' after array element assignment");
    }
    SourceLocation statementEnd = lastConsumedEnd_;
    if (index) {
        statementEnd = laterEnd(statementEnd, *index);
    }
    if (value) {
        statementEnd = laterEnd(statementEnd, *value);
    }
    auto node = makeLocatedNode<IndexAssignStmt>(name.location, name.lexeme, std::move(index), std::move(value));
    setNodeSpan(*node, SourceSpan{tokenSpan(name).start, statementEnd});
    return node;
}

std::unique_ptr<BlockStmt> Parser::parseElseBlock() {
    // `else if` - the else branch is another if statement rather than a block.
    // Before this, `else` unconditionally demanded '{', so `else if` was
    // reported as "expected '{' before block, got KwIf" by this frontend while
    // the self-hosted one accepted it: the same program was valid or invalid
    // depending on which compiler you used.
    if (check(TokenKind::KwIf)) {
        const SourceLocation location = peek().location;
        StmtPtr nested = parseIfStatement();
        // The synthetic block exists only to keep the two-branch AST shape, so it
        // claims exactly the range of the if statement it wraps. Giving it its own
        // braces-derived range would describe tokens that are not in the source.
        const SourceSpan nestedSpan = nested->span();
        std::vector<StmtPtr> statements;
        statements.push_back(std::move(nested));
        auto wrapper = std::make_unique<BlockStmt>(std::move(statements));
        wrapper->setLocation(location);
        setNodeSpan(*wrapper, nestedSpan);
        return wrapper;
    }
    return parseBlock();
}

StmtPtr Parser::parseIfStatement() {
    const Token& ifToken = consume(TokenKind::KwIf, "expected 'if'");
    if (match(TokenKind::LeftParen)) {
        ExprPtr condition = parseExpression();
        consume(TokenKind::RightParen, "expected ')' after if condition");
        auto thenBlock = parseBlock();
        std::unique_ptr<BlockStmt> elseBlock;
        if (match(TokenKind::KwElse)) {
            elseBlock = parseElseBlock();
        }
        const SourceLocation statementEnd = lastConsumedEnd_;
        auto node = makeLocatedNode<IfStmt>(ifToken.location, std::move(condition), std::move(thenBlock), std::move(elseBlock));
        setNodeSpan(*node, SourceSpan{tokenSpan(ifToken).start, statementEnd});
        return node;
    }

    ExprPtr condition = parseExpression();
    auto thenBlock = parseBlock();
    std::unique_ptr<BlockStmt> elseBlock;
    if (match(TokenKind::KwElse)) {
        elseBlock = parseElseBlock();
    }
    const SourceLocation statementEnd = lastConsumedEnd_;
    auto node = makeLocatedNode<IfStmt>(ifToken.location, std::move(condition), std::move(thenBlock), std::move(elseBlock));
    setNodeSpan(*node, SourceSpan{tokenSpan(ifToken).start, statementEnd});
    return node;
}

StmtPtr Parser::parseWhileStatement() {
    const Token& whileToken = consume(TokenKind::KwWhile, "expected 'while'");
    if (match(TokenKind::LeftParen)) {
        ExprPtr condition = parseExpression();
        consume(TokenKind::RightParen, "expected ')' after while condition");
        auto body = parseBlock();
        const SourceLocation statementEnd = lastConsumedEnd_;
        auto node = makeLocatedNode<WhileStmt>(whileToken.location, std::move(condition), std::move(body));
        setNodeSpan(*node, SourceSpan{tokenSpan(whileToken).start, statementEnd});
        return node;
    }

    ExprPtr condition = parseExpression();
    auto body = parseBlock();
    const SourceLocation statementEnd = lastConsumedEnd_;
    auto node = makeLocatedNode<WhileStmt>(whileToken.location, std::move(condition), std::move(body));
    setNodeSpan(*node, SourceSpan{tokenSpan(whileToken).start, statementEnd});
    return node;
}

StmtPtr Parser::parseForStatement() {
    const Token& forToken = consume(TokenKind::KwFor, "expected 'for'");
    const bool hasParen = match(TokenKind::LeftParen);

    StmtPtr initializer;
    if (!check(TokenKind::Semicolon)) {
        if (check(TokenKind::KwLet)) {
            initializer = parseLetStatement(false);
        } else if (check(TokenKind::KwConst)) {
            initializer = parseConstStatement(false);
        } else if (check(TokenKind::Identifier) && peek().kind == TokenKind::LeftBracket) {
            initializer = parseIndexAssignStatement(false);
        } else if (check(TokenKind::Identifier) && peek().kind == TokenKind::Equal) {
            initializer = parseAssignStatement(false);
        } else {
            initializer = parseExpressionStatement(false);
        }
    }
    consume(TokenKind::Semicolon, "expected ';' after for initializer");

    ExprPtr condition;
    if (!check(TokenKind::Semicolon)) {
        condition = parseExpression();
    }
    if (!check(TokenKind::Semicolon)) {
        synchronize(SyncContext::ForClause);
    }
    consume(TokenKind::Semicolon, "expected ';' after for condition");

    StmtPtr increment;
    if ((hasParen && !check(TokenKind::RightParen)) || (!hasParen && !check(TokenKind::LeftBrace))) {
        increment = parseForIncrement();
    }

    if (hasParen) {
        if (!check(TokenKind::RightParen)) {
            synchronize(SyncContext::ForClause);
        }
        consume(TokenKind::RightParen, "expected ')' after for clauses");
    }

    auto body = parseBlock();
    const SourceLocation statementEnd = body->span().end;
    auto node = makeLocatedNode<ForStmt>(forToken.location, std::move(initializer), std::move(condition), std::move(increment), std::move(body));
    setNodeSpan(*node, SourceSpan{tokenSpan(forToken).start, statementEnd});
    return node;
}

StmtPtr Parser::parseBreakStatement() {
    const Token& breakToken = consume(TokenKind::KwBreak, "expected 'break'");
    consume(TokenKind::Semicolon, "expected ';' after break");
    auto node = makeLocatedNode<BreakStmt>(breakToken.location);
    setNodeSpan(*node, SourceSpan{tokenSpan(breakToken).start, lastConsumedEnd_});
    return node;
}

StmtPtr Parser::parseContinueStatement() {
    const Token& continueToken = consume(TokenKind::KwContinue, "expected 'continue'");
    consume(TokenKind::Semicolon, "expected ';' after continue");
    auto node = makeLocatedNode<ContinueStmt>(continueToken.location);
    setNodeSpan(*node, SourceSpan{tokenSpan(continueToken).start, lastConsumedEnd_});
    return node;
}

StmtPtr Parser::parseReturnStatement() {
    const Token& returnToken = consume(TokenKind::KwReturn, "expected 'return'");

    ExprPtr value;
    if (!check(TokenKind::Semicolon)) {
        value = parseExpression();
    }

    consume(TokenKind::Semicolon, "expected ';' after return statement");
    SourceLocation statementEnd = lastConsumedEnd_;
    if (value) {
        statementEnd = laterEnd(statementEnd, *value);
    }
    auto node = makeLocatedNode<ReturnStmt>(returnToken.location, std::move(value));
    setNodeSpan(*node, SourceSpan{tokenSpan(returnToken).start, statementEnd});
    return node;
}

StmtPtr Parser::parseExpressionStatement(bool consumeTerminator) {
    ExprPtr expression = parseExpression();
    const SourceLocation location = expression->location();
    // The statement starts where its expression starts, which for a parenthesised
    // expression is the '(' rather than the inner operand.
    const SourceLocation statementStart = expression->span().start;
    if (consumeTerminator) {
        consume(TokenKind::Semicolon, "expected ';' after expression");
    }
    const SourceLocation statementEnd = laterEnd(lastConsumedEnd_, *expression);
    auto node = makeLocatedNode<ExprStmt>(location, std::move(expression));
    setNodeSpan(*node, SourceSpan{statementStart, statementEnd});
    return node;
}

StmtPtr Parser::parseForIncrement() {
    if (check(TokenKind::Identifier) && peek().kind == TokenKind::Equal) {
        return parseAssignStatement(false);
    }
    if (check(TokenKind::Identifier) && peek().kind == TokenKind::LeftBracket) {
        return parseIndexAssignStatement(false);
    }
    return parseExpressionStatement(false);
}

ExprPtr Parser::parseExpression() {
    return parseBinaryExpression(1);
}

ExprPtr Parser::parseBinaryExpression(int minPrecedence) {
    ExprPtr left = parseUnaryExpression();

    while (isBinaryOperator(current().kind) && precedence(current().kind) >= minPrecedence) {
        const Token op = advance();
        const int opPrecedence = precedence(op.kind);
        ExprPtr right = parseBinaryExpression(opPrecedence + 1);
        const SourceSpan leftSpan = left->span();
        const SourceSpan rightSpan = right->span();
        auto node = makeLocatedNode<BinaryExpr>(op.location, op.lexeme, std::move(left), std::move(right));
        setNodeSpan(*node, SourceSpan{leftSpan.start, rightSpan.end});
        left = std::move(node);
    }

    return left;
}

ExprPtr Parser::parseUnaryExpression() {
    if (match(TokenKind::Bang) || match(TokenKind::Minus)) {
        const Token op = previous();
        ExprPtr operand = parseUnaryExpression();
        const SourceSpan operandSpan = operand->span();
        auto node = makeLocatedNode<UnaryExpr>(op.location, op.lexeme, std::move(operand));
        setNodeSpan(*node, SourceSpan{tokenSpan(op).start, operandSpan.end});
        return node;
    }

    return parsePostfixExpression();
}

ExprPtr Parser::parsePostfixExpression() {
    ExprPtr expression = parsePrimary();

    while (true) {
        if (match(TokenKind::LeftParen)) {
            auto* callee = dynamic_cast<VariableExpr*>(expression.get());
            if (!callee) {
                const Token offending = previous();
                recordLegacyError(offending, "only named functions can be called");
                report(DiagnosticCode::ParseInvalidCallTarget, offending, "only named functions can be called");
                parseArguments();
                continue;
            }

            const SourceLocation location = expression->location();
            const SourceSpan receiverSpan = expression->span();
            std::string name = callee->name();
            // The sub-parse runs first, then the end is read: leaving both inside
            // the setNodeSpan call would make the read order unspecified.
            std::vector<ExprPtr> arguments = parseArguments();
            const SourceLocation callEnd = lastConsumedEnd_;
            auto node = makeLocatedNode<CallExpr>(location, std::move(name), std::move(arguments));
            setNodeSpan(*node, SourceSpan{receiverSpan.start, callEnd});
            expression = std::move(node);
            continue;
        }

        if (match(TokenKind::LeftBracket)) {
            const Token bracket = previous();
            ExprPtr index = parseExpression();
            consume(TokenKind::RightBracket, "expected ']' after index expression");
            const SourceLocation indexEnd = lastConsumedEnd_;
            const SourceSpan targetSpan = expression->span();
            auto node = makeLocatedNode<IndexExpr>(bracket.location, std::move(expression), std::move(index));
            setNodeSpan(*node, SourceSpan{targetSpan.start, indexEnd});
            expression = std::move(node);
            continue;
        }

        if (match(TokenKind::Dot)) {
            const Token& field = consume(TokenKind::Identifier, "expected field name after '.'");

            if (check(TokenKind::LeftBrace) && (peek().kind == TokenKind::RightBrace
                || (peek().kind == TokenKind::Identifier && peek(2).kind == TokenKind::Colon))) {
                auto* qualifier = dynamic_cast<VariableExpr*>(expression.get());
                if (!qualifier) {
                    recordLegacyError(field, "struct literal type must be a name");
                    report(DiagnosticCode::ParseUnexpectedToken, field, "struct literal type must be a name");
                    advance();
                    const SourceSpan targetSpan = expression->span();
                    std::vector<StructFieldInit> fields = parseStructLiteralFields();
                    const SourceLocation literalEnd = lastConsumedEnd_;
                    auto node = makeLocatedNode<StructLiteralExpr>(field.location, field.lexeme, std::move(fields));
                    setNodeSpan(*node, SourceSpan{targetSpan.start, literalEnd});
                    expression = std::move(node);
                    continue;
                }

                advance();
                const SourceSpan targetSpan = expression->span();
                std::vector<StructFieldInit> fields = parseStructLiteralFields();
                const SourceLocation literalEnd = lastConsumedEnd_;
                auto node = makeLocatedNode<StructLiteralExpr>(
                    qualifier->location(), qualifier->name() + "." + field.lexeme, std::move(fields));
                setNodeSpan(*node, SourceSpan{targetSpan.start, literalEnd});
                expression = std::move(node);
                continue;
            }

            if (check(TokenKind::LeftParen)) {
                auto* qualifier = dynamic_cast<VariableExpr*>(expression.get());
                if (qualifier) {
                    advance();
                    const SourceSpan targetSpan = expression->span();
                    std::vector<ExprPtr> arguments = parseArguments();
                    const SourceLocation callEnd = lastConsumedEnd_;
                    auto node = makeLocatedNode<CallExpr>(
                        qualifier->location(), qualifier->name() + "." + field.lexeme, std::move(arguments));
                    setNodeSpan(*node, SourceSpan{targetSpan.start, callEnd});
                    expression = std::move(node);
                    continue;
                }
            }

            const SourceSpan targetSpan = expression->span();
            auto node = makeLocatedNode<FieldAccessExpr>(field.location, std::move(expression), field.lexeme);
            setNodeSpan(*node, SourceSpan{targetSpan.start, tokenSpan(field).end});
            expression = std::move(node);
            continue;
        }

        break;
    }

    return expression;
}

ExprPtr Parser::parsePrimary() {
    if (match(TokenKind::LeftBracket)) {
        const Token bracket = previous();
        std::vector<ExprPtr> elements = parseArrayElements();
        const SourceLocation arrayEnd = lastConsumedEnd_;
        auto node = makeLocatedNode<ArrayExpr>(bracket.location, std::move(elements));
        setNodeSpan(*node, SourceSpan{tokenSpan(bracket).start, arrayEnd});
        return node;
    }

    if (match(TokenKind::IntegerLiteral)) {
        const Token token = previous();
        auto node = makeLocatedNode<IntegerExpr>(token.location, token.lexeme);
        setNodeSpan(*node, tokenSpan(token));
        return node;
    }

    if (match(TokenKind::FloatLiteral)) {
        const Token token = previous();
        auto node = makeLocatedNode<FloatExpr>(token.location, token.lexeme);
        setNodeSpan(*node, tokenSpan(token));
        return node;
    }

    if (match(TokenKind::StringLiteral)) {
        const Token token = previous();
        auto node = makeLocatedNode<StringExpr>(token.location, token.lexeme);
        setNodeSpan(*node, tokenSpan(token));
        return node;
    }

    if (match(TokenKind::CharLiteral)) {
        const Token token = previous();
        auto node = makeLocatedNode<CharExpr>(token.location, token.lexeme);
        setNodeSpan(*node, tokenSpan(token));
        return node;
    }

    if (match(TokenKind::KwTrue)) {
        const Token token = previous();
        auto node = makeLocatedNode<BoolExpr>(token.location, true);
        setNodeSpan(*node, tokenSpan(token));
        return node;
    }

    if (match(TokenKind::KwFalse)) {
        const Token token = previous();
        auto node = makeLocatedNode<BoolExpr>(token.location, false);
        setNodeSpan(*node, tokenSpan(token));
        return node;
    }

    if (match(TokenKind::Identifier)) {
        const Token name = previous();

        // Enum member access: `Color::Red` (optionally module-qualified:
        // `module.Color::Red`). Join into a single variable name; Sema and
        // the backends resolve the qualified name against declared enums.
        if (check(TokenKind::DoubleColon) || (check(TokenKind::Dot) && peek().kind == TokenKind::Identifier && peek(2).kind == TokenKind::DoubleColon)) {
            std::string qualified = name.lexeme;
            while (true) {
                if (check(TokenKind::Dot)) {
                    advance();
                    const Token& segment = consume(TokenKind::Identifier, "expected identifier after '.'");
                    qualified += ".";
                    qualified += segment.lexeme;
                    continue;
                }
                if (check(TokenKind::DoubleColon)) {
                    advance();
                    const Token& member = consume(TokenKind::Identifier, "expected enum member after '::'");
                    qualified += "::";
                    qualified += member.lexeme;
                    break;
                }
                break;
            }
            if (check(TokenKind::DoubleColon) || qualified.find("::") != std::string::npos) {
                const SourceLocation qualifiedEnd = lastConsumedEnd_;
                auto node = makeLocatedNode<VariableExpr>(name.location, qualified);
                setNodeSpan(*node, SourceSpan{tokenSpan(name).start, qualifiedEnd});
                return node;
            }
        }

        if (check(TokenKind::LeftBrace) && (peek().kind == TokenKind::RightBrace
            || (peek().kind == TokenKind::Identifier && peek(2).kind == TokenKind::Colon))) {
            advance();
            std::vector<StructFieldInit> fields = parseStructLiteralFields();
            const SourceLocation literalEnd = lastConsumedEnd_;
            auto node = makeLocatedNode<StructLiteralExpr>(name.location, name.lexeme, std::move(fields));
            setNodeSpan(*node, SourceSpan{tokenSpan(name).start, literalEnd});
            return node;
        }
        auto node = makeLocatedNode<VariableExpr>(name.location, name.lexeme);
        setNodeSpan(*node, tokenSpan(name));
        return node;
    }

    if (match(TokenKind::LeftParen)) {
        const Token openToken = previous();
        ExprPtr expression = parseExpression();
        consume(TokenKind::RightParen, "expected ')' after expression");
        // The node keeps its own type -- the AST shape is what Sema and the
        // backends dispatch on -- but its range grows to the parentheses, which is
        // the region the source actually shows. dump() never prints a span, so this
        // is invisible to the AST text. When the ')' is missing, lastConsumedEnd_
        // is the end of what was read, which stays a token boundary.
        setNodeSpan(*expression, SourceSpan{tokenSpan(openToken).start, lastConsumedEnd_});
        return expression;
    }

    const Token offending = current();
    if (offending.kind == TokenKind::Invalid) {
        // Same rule as consume(): an Invalid token is a recovery marker whose
        // diagnostic belongs to the lexer. Placeholder keeps callers non-null.
        if (!isAtEnd()) {
            advance();
        }
        auto placeholder = makeLocatedNode<VariableExpr>(offending.location, "<error>");
        setNodeSpan(*placeholder, tokenSpan(offending));
        return placeholder;
    }
    recordLegacyError(offending, "expected expression, got " + std::string(tokenKindName(offending.kind)));
    report(DiagnosticCode::ParseExpectedExpression, offending, "expected expression");
    // A closing token belongs to the construct that is being parsed, not to the
    // expression that failed. Consuming it made the enclosing parser report its own
    // missing terminator on top of this error, which is the cascade that turned
    // `P { x: }` into two diagnostics. Leaving it in place costs nothing: every
    // caller either stops at the boundary or consumes it as its own terminator.
    if (!isAtEnd() && !isExpressionBoundary(offending.kind)) {
        advance();
    }

    auto placeholder = makeLocatedNode<VariableExpr>(offending.location, "<error>");
    setNodeSpan(*placeholder, tokenSpan(offending));
    return placeholder;
}

bool Parser::isExpressionBoundary(TokenKind kind) const {
    return kind == TokenKind::RightParen || kind == TokenKind::RightBracket || kind == TokenKind::RightBrace
        || kind == TokenKind::Comma || kind == TokenKind::Semicolon;
}

std::vector<ExprPtr> Parser::parseArguments() {
    std::vector<ExprPtr> arguments;

    if (!check(TokenKind::RightParen)) {
        do {
            arguments.push_back(parseExpression());
        } while (match(TokenKind::Comma));
    }

    if (!check(TokenKind::RightParen)) {
        synchronize(SyncContext::Arguments);
    }
    consume(TokenKind::RightParen, "expected ')' after arguments");
    return arguments;
}

std::vector<ExprPtr> Parser::parseArrayElements() {
    std::vector<ExprPtr> elements;

    if (!check(TokenKind::RightBracket)) {
        do {
            elements.push_back(parseExpression());
        } while (match(TokenKind::Comma));
    }

    if (!check(TokenKind::RightBracket)) {
        synchronize(SyncContext::ArrayElements);
    }
    consume(TokenKind::RightBracket, "expected ']' after array literal");
    return elements;
}

std::vector<StructFieldInit> Parser::parseStructLiteralFields() {
    std::vector<StructFieldInit> fields;

    if (!check(TokenKind::RightBrace)) {
        do {
            const Token& name = consume(TokenKind::Identifier, "expected struct literal field name");
            consume(TokenKind::Colon, "expected ':' after struct literal field name");
            fields.emplace_back(name.lexeme, parseExpression());
        } while (match(TokenKind::Comma));
    }

    if (!check(TokenKind::RightBrace)) {
        synchronize(SyncContext::StructLiteralFields);
    }
    consume(TokenKind::RightBrace, "expected '}' after struct literal");
    return fields;
}

std::string Parser::parseTypeName() {
    if (match(TokenKind::LeftBracket)) {
        std::string elementType = parseTypeName();
        consume(TokenKind::Semicolon, "expected ';' after array element type");
        const Token& length = consume(TokenKind::IntegerLiteral, "expected array length");
        consume(TokenKind::RightBracket, "expected ']' after array type");
        return "[" + elementType + "; " + length.lexeme + "]";
    }

    if (check(TokenKind::Identifier) && current().lexeme == "vec" && peek().kind == TokenKind::Less) {
        advance();
        advance();
        std::string elementType = parseTypeName();
        consume(TokenKind::Greater, "expected '>' after vec element type");
        return "vec<" + elementType + ">";
    }

    const Token& typeName = consume(TokenKind::Identifier, "expected type name");
    std::string name = typeName.lexeme;
    while (match(TokenKind::Dot)) {
        const Token& segment = consume(TokenKind::Identifier, "expected type name segment after '.'");
        name += ".";
        name += segment.lexeme;
    }
    return name;
}

int Parser::precedence(TokenKind kind) {
    switch (kind) {
    case TokenKind::OrOr:
        return 1;
    case TokenKind::AndAnd:
        return 2;
    case TokenKind::Pipe:
        return 3;
    case TokenKind::Caret:
        return 4;
    case TokenKind::Ampersand:
        return 5;
    case TokenKind::EqualEqual:
    case TokenKind::BangEqual:
        return 6;
    case TokenKind::Less:
    case TokenKind::LessEqual:
    case TokenKind::Greater:
    case TokenKind::GreaterEqual:
        return 7;
    case TokenKind::ShiftLeft:
    case TokenKind::ShiftRight:
        return 8;
    case TokenKind::Plus:
    case TokenKind::Minus:
        return 9;
    case TokenKind::Star:
    case TokenKind::Slash:
    case TokenKind::Percent:
        return 10;
    default:
        return 0;
    }
}

bool Parser::isBinaryOperator(TokenKind kind) {
    return precedence(kind) > 0;
}

} // namespace miko
