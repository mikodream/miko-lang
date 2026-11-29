// A tiny driver for the F2 parser/AST contract.
//
// It prints machine-readable lines so the PowerShell runner can assert diagnostic
// codes, offsets and node spans without a build-system target: this file,
// Parser.cpp, Ast.cpp, Lexer.cpp, Token.cpp and Diagnostic.cpp are compiled
// directly by the runner, so tests/frontend adds no CMake surface.
//
// Output vocabulary (one record per line):
//   DIAG <code> <severity> <line:col> <line:col> <startOffset> <endOffset> <message>
//   NODE <path> <startOffset>..<endOffset>          depth-first, path is like Program/Function[0]/Block
//   DUMP                                            followed by program->dump() verbatim
//   SUMMARY tokens=<n> nodes=<n> diagnostics=<n> legacy=<n> tooMany=<bool>
//   MISMATCH <invariant> <detail>                   the runner treats any of these as a failure
//
// Four invariants are checked in-process (docs/F2_PARSER_AST_PLAN.md §169-175):
//   INV1 half-open ordered: every span has start.offset <= end.offset
//   INV2 parent contains child: a child's span lies inside its parent's span
//   INV3 token boundary alignment: span ends land on a token end (or a token start,
//        which covers a zero-width insertion point)
//   INV4 offset <-> line/column agreement, recomputed from the source text
//
// An Invalid token is a lexer diagnostic, so INV checks skip nodes whose span came
// from one; the runner asserts the diagnostic counts instead.

#include "miko/ast/Ast.h"
#include "miko/diagnostic/Diagnostic.h"
#include "miko/lexer/Lexer.h"
#include "miko/lexer/Token.h"
#include "miko/parser/Parser.h"

#include <fstream>
#include <iostream>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace {

std::string escapeText(const std::string& text) {
    static const char* kHex = "0123456789ABCDEF";
    std::string out;
    for (const unsigned char ch : text) {
        switch (ch) {
        case '\n':
            out += "\\n";
            break;
        case '\r':
            out += "\\r";
            break;
        case '\t':
            out += "\\t";
            break;
        default:
            if (ch >= 0x20 && ch < 0x7f) {
                out += static_cast<char>(ch);
            } else {
                out += "\\x";
                out += kHex[ch >> 4];
                out += kHex[ch & 0xf];
            }
            break;
        }
    }
    return out;
}

// Recomputes the 1-based line and column of a byte offset. CRLF is handled the way
// the lexer handles it: only '\n' advances the line, and the column counts bytes.
std::pair<std::size_t, std::size_t> lineColumnAt(const std::string& source, std::size_t offset) {
    std::size_t line = 1;
    std::size_t column = 1;
    const std::size_t limit = offset < source.size() ? offset : source.size();
    for (std::size_t i = 0; i < limit; ++i) {
        if (source[i] == '\n') {
            ++line;
            column = 1;
        } else {
            ++column;
        }
    }
    return {line, column};
}

class Walker {
public:
    Walker(const std::string& source,
           const std::set<std::size_t>& tokenStarts,
           const std::set<std::size_t>& tokenEnds)
        : source_(source), tokenStarts_(tokenStarts), tokenEnds_(tokenEnds) {
    }

    void visit(const miko::AstNode& node, const std::string& path, const miko::AstNode* parent) {
        ++nodes_;
        const miko::SourceSpan& span = node.span();
        std::cout << "NODE " << path << ' ' << span.start.offset << ".." << span.end.offset << '\n';

        checkSpan(node, path);
        if (parent) {
            const miko::SourceSpan& outer = parent->span();
            if (span.start.offset < outer.start.offset || span.end.offset > outer.end.offset) {
                std::cout << "MISMATCH INV2-parent-contains-child " << path << ' ' << span.start.offset << ".."
                          << span.end.offset << " outside " << outer.start.offset << ".." << outer.end.offset
                          << '\n';
            }
        }

        walkChildren(node, path);
    }

private:
    void checkSpan(const miko::AstNode& node, const std::string& path) {
        const miko::SourceSpan& span = node.span();
        // A node with no file never came from a real token (default-constructed
        // stub); it is not a span claim, so it is not checked.
        if (span.start.file.empty() && span.end.file.empty() && span.start.offset == 0
            && span.end.offset == 0) {
            return;
        }
        if (span.end.offset < span.start.offset) {
            std::cout << "MISMATCH INV1-reversed " << path << '\n';
            return;
        }
        if (tokenStarts_.count(span.start.offset) == 0 && tokenEnds_.count(span.start.offset) == 0) {
            std::cout << "MISMATCH INV3-start-not-a-boundary " << path << ' ' << span.start.offset << '\n';
        }
        if (tokenEnds_.count(span.end.offset) == 0 && tokenStarts_.count(span.end.offset) == 0) {
            std::cout << "MISMATCH INV3-end-not-a-boundary " << path << ' ' << span.end.offset << '\n';
        }
        const auto startColumn = lineColumnAt(source_, span.start.offset);
        if (startColumn.first != span.start.line || startColumn.second != span.start.column) {
            std::cout << "MISMATCH INV4-start-line-column " << path << " wants "
                      << startColumn.first << ':' << startColumn.second << " has " << span.start.line << ':'
                      << span.start.column << '\n';
        }
        const auto endColumn = lineColumnAt(source_, span.end.offset);
        if (endColumn.first != span.end.line || endColumn.second != span.end.column) {
            std::cout << "MISMATCH INV4-end-line-column " << path << " wants " << endColumn.first << ':'
                      << endColumn.second << " has " << span.end.line << ':' << span.end.column << '\n';
        }
    }

    void walkChildren(const miko::AstNode& node, const std::string& path) {
        if (const auto* program = dynamic_cast<const miko::Program*>(&node)) {
            walkList(program->imports(), path + "/Import", &node);
            walkList(program->structs(), path + "/Struct", &node);
            walkList(program->enums(), path + "/Enum", &node);
            walkList(program->functions(), path + "/Function", &node);
            return;
        }
        if (const auto* function = dynamic_cast<const miko::FunctionDecl*>(&node)) {
            // body() returns a reference; a declaration parsed by Parser always
            // carries one, so there is no nullable case to guard here.
            visit(function->body(), path + "/Block", &node);
            return;
        }
        if (const auto* block = dynamic_cast<const miko::BlockStmt*>(&node)) {
            std::size_t index = 0;
            for (const auto& statement : block->statements()) {
                if (statement) {
                    visit(*statement, path + "/Stmt[" + std::to_string(index++) + "]", &node);
                }
            }
            return;
        }
        if (const auto* ifStatement = dynamic_cast<const miko::IfStmt*>(&node)) {
            visit(ifStatement->condition(), path + "/Cond", &node);
            visit(ifStatement->thenBlock(), path + "/Then", &node);
            if (ifStatement->elseBlock()) {
                visit(*ifStatement->elseBlock(), path + "/Else", &node);
            }
            return;
        }
        if (const auto* whileStatement = dynamic_cast<const miko::WhileStmt*>(&node)) {
            visit(whileStatement->condition(), path + "/Cond", &node);
            visit(whileStatement->body(), path + "/Body", &node);
            return;
        }
        if (const auto* forStatement = dynamic_cast<const miko::ForStmt*>(&node)) {
            if (forStatement->initializer()) {
                visit(*forStatement->initializer(), path + "/Init", &node);
            }
            if (forStatement->condition()) {
                visit(*forStatement->condition(), path + "/Cond", &node);
            }
            if (forStatement->increment()) {
                visit(*forStatement->increment(), path + "/Increment", &node);
            }
            visit(forStatement->body(), path + "/Body", &node);
            return;
        }
        if (const auto* let = dynamic_cast<const miko::LetStmt*>(&node)) {
            if (let->initializer()) {
                visit(*let->initializer(), path + "/Init", &node);
            }
            return;
        }
        if (const auto* exprStatement = dynamic_cast<const miko::ExprStmt*>(&node)) {
            visit(exprStatement->expression(), path + "/Expr", &node);
            return;
        }
        if (const auto* returnStatement = dynamic_cast<const miko::ReturnStmt*>(&node)) {
            if (returnStatement->value()) {
                visit(*returnStatement->value(), path + "/Value", &node);
            }
            return;
        }
        if (const auto* binary = dynamic_cast<const miko::BinaryExpr*>(&node)) {
            visit(binary->left(), path + "/Left", &node);
            visit(binary->right(), path + "/Right", &node);
            return;
        }
        if (const auto* unary = dynamic_cast<const miko::UnaryExpr*>(&node)) {
            visit(unary->operand(), path + "/Operand", &node);
            return;
        }
        if (const auto* call = dynamic_cast<const miko::CallExpr*>(&node)) {
            std::size_t index = 0;
            for (const auto& argument : call->arguments()) {
                if (argument) {
                    visit(*argument, path + "/Arg[" + std::to_string(index++) + "]", &node);
                }
            }
            return;
        }
        if (const auto* index2 = dynamic_cast<const miko::IndexExpr*>(&node)) {
            visit(index2->target(), path + "/Target", &node);
            visit(index2->index(), path + "/Index", &node);
            return;
        }
        if (const auto* array = dynamic_cast<const miko::ArrayExpr*>(&node)) {
            std::size_t index = 0;
            for (const auto& element : array->elements()) {
                if (element) {
                    visit(*element, path + "/Elem[" + std::to_string(index++) + "]", &node);
                }
            }
            return;
        }
    }

    template <typename List>
    void walkList(const List& items, const std::string& prefix, const miko::AstNode* parent) {
        std::size_t index = 0;
        for (const auto& item : items) {
            if (item) {
                visit(*item, prefix + "[" + std::to_string(index++) + "]", parent);
            }
        }
    }

    const std::string& source_;
    const std::set<std::size_t>& tokenStarts_;
    const std::set<std::size_t>& tokenEnds_;
    std::size_t nodes_ = 0;

public:
    std::size_t nodeCount() const {
        return nodes_;
    }
};

} // namespace

int main(int argc, char** argv) {
    if (argc != 2 && argc != 3) {
        std::cerr << "usage: miko-frontend-probe <file.miko> [--empty-stream]\n";
        return 2;
    }
    const bool emptyStream = (argc == 3 && std::string(argv[2]) == "--empty-stream");

    // Direct check of the ordering contract, independent of any program text:
    // diagnostics are inserted far-out-of-order and one pair shares an offset, so
    // this fails if the sort is missing or if it is not stable.
    {
        miko::DiagnosticBag ordering;
        const auto addAt = [&ordering](std::size_t offset, const char* message) {
            miko::SourceLocation location;
            location.offset = offset;
            ordering.error(miko::DiagnosticCode::ParseExpectedToken, miko::SourceSpan{location, location},
                           message);
        };
        addAt(90, "third");
        addAt(10, "first");
        addAt(10, "first-tie");
        addAt(50, "second");
        ordering.sortBySpanStartStable();
        const char* want[] = {"first", "first-tie", "second", "third"};
        const std::vector<miko::Diagnostic>& sorted = ordering.diagnostics();
        bool ok = sorted.size() == 4;
        for (std::size_t i = 0; ok && i < 4; ++i) {
            ok = sorted[i].message == want[i];
        }
        std::cout << (ok ? "SORTCHECK ok" : "SORTCHECK MISMATCH") << '\n';
        if (!ok) {
            std::cout << "MISMATCH SORTCHECK-order";
            for (const miko::Diagnostic& diagnostic : sorted) {
                std::cout << ' ' << diagnostic.span.start.offset << ':' << diagnostic.message;
            }
            std::cout << '\n';
        }
    }

    std::ifstream input(argv[1], std::ios::binary);
    if (!input) {
        std::cerr << "miko-frontend-probe: cannot read " << argv[1] << '\n';
        return 2;
    }
    std::ostringstream buffer;
    buffer << input.rdbuf();
    const std::string source = buffer.str();

    miko::Lexer lexer(argv[1], source);
    std::vector<miko::Token> tokens = lexer.lexAll();

    if (emptyStream) {
        // Direct boundary runs: the stream shapes that make previous() and
        // current() live at index 0. Each must produce a Program and no crash.
        // A stream with exactly one token is the case where advance() cannot
        // increment -- it is already at EndOfFile -- and still asks for previous().
        const std::vector<std::string> shapes = {"no-tokens", "eof-only", "one-stray-token"};
        for (const std::string& shape : shapes) {
            std::vector<miko::Token> stream;
            if (shape == "eof-only") {
                miko::SourceLocation at;
                stream.push_back(miko::Token{miko::TokenKind::EndOfFile, "", at, miko::SourceSpan{at, at}});
            } else if (shape == "one-stray-token") {
                miko::SourceLocation at;
                at.line = 1;
                at.column = 1;
                stream.push_back(miko::Token{miko::TokenKind::RightParen, ")", at, miko::SourceSpan{at, at}});
            }
            miko::Parser boundary(std::move(stream));
            std::unique_ptr<miko::Program> boundaryProgram = boundary.parseProgram();
            const miko::SourceSpan& span = boundaryProgram->span();
            std::cout << "STREAM " << shape << " nodes=" << boundaryProgram->functions().size()
                      << " diagnostics=" << boundary.diagnostics().diagnostics().size() << " span="
                      << span.start.offset << ".." << span.end.offset << '\n';
            if (span.start.offset != 0 || span.end.offset != 0) {
                std::cout << "MISMATCH STREAM-span " << shape << '\n';
            }
        }
        std::cout << "SUMMARY nodes=0 diagnostics=0 legacy=0 tooMany=false\n";
        return 0;
    }

    // Lexer diagnostics are printed first and under their own tag: the parser is
    // required not to re-emit a lexical failure, so the runner asserts the two
    // channels stay disjoint rather than merely counting.
    for (const miko::Diagnostic& diagnostic : lexer.diagnostics()) {
        std::cout << "LEXDIAG " << miko::diagnosticCodeName(diagnostic.code) << ' '
                  << miko::diagnosticSeverityName(diagnostic.severity) << ' ' << diagnostic.span.start.line << ':'
                  << diagnostic.span.start.column << ' ' << diagnostic.span.start.offset << ' '
                  << diagnostic.span.end.offset << ' ' << escapeText(diagnostic.message) << '\n';
    }

    std::set<std::size_t> tokenStarts;
    std::set<std::size_t> tokenEnds;
    for (const miko::Token& token : tokens) {
        tokenStarts.insert(token.span.start.offset);
        tokenEnds.insert(token.span.end.offset);
    }

    miko::Parser parser(std::move(tokens));
    std::unique_ptr<miko::Program> program = parser.parseProgram();

    Walker walker(source, tokenStarts, tokenEnds);
    walker.visit(*program, "Program", nullptr);

    std::cout << "DUMP\n";
    program->dump(std::cout);

    const miko::DiagnosticBag& bag = parser.diagnostics();
    std::size_t previousOffset = 0;
    bool hasPrevious = false;
    for (const miko::Diagnostic& diagnostic : bag.diagnostics()) {
        std::cout << "DIAG " << miko::diagnosticCodeName(diagnostic.code) << ' '
                  << miko::diagnosticSeverityName(diagnostic.severity) << ' ' << diagnostic.span.start.line << ':'
                  << diagnostic.span.start.column << ' ' << diagnostic.span.end.line << ':'
                  << diagnostic.span.end.column << ' ' << diagnostic.span.start.offset << ' '
                  << diagnostic.span.end.offset << ' ' << escapeText(diagnostic.message) << '\n';
        // INV5: recovery reports a parent failure after the failures that caused
        // it, so the bag has to be sorted before it leaves parseProgram().
        if (hasPrevious && diagnostic.span.start.offset < previousOffset) {
            std::cout << "MISMATCH INV5-diagnostics-out-of-order " << diagnostic.span.start.offset << " after "
                      << previousOffset << '\n';
        }
        previousOffset = diagnostic.span.start.offset;
        hasPrevious = true;
    }

    bool tooMany = false;
    for (const miko::Diagnostic& diagnostic : bag.diagnostics()) {
        if (diagnostic.code == miko::DiagnosticCode::ParseTooManyErrors) {
            tooMany = true;
        }
    }
    std::cout << "SUMMARY nodes=" << walker.nodeCount() << " diagnostics=" << bag.diagnostics().size()
              << " legacy=" << parser.errors().size() << " tooMany=" << (tooMany ? "true" : "false") << '\n';

    return 0;
}
