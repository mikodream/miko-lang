// A tiny driver for the F1 lexer contract.
//
// It prints one machine-readable line per token and per diagnostic so the
// PowerShell runner can assert the six lexer diagnostics and the F0 span
// convention without a build-system target: this file, Lexer.cpp, Token.cpp and
// Diagnostic.cpp are compiled directly by the runner.
//
// Every token is also checked against three invariants; a violation prints a
// MISMATCH line, which the runner treats as a failure:
//   - span.start equals the legacy Token::location accessor,
//   - span.end.offset - span.start.offset equals the lexeme length in bytes,
//   - span.end.offset is never before span.start.offset (half-open [start, end)).

#include "miko/diagnostic/Diagnostic.h"
#include "miko/lexer/Lexer.h"
#include "miko/lexer/Token.h"

#include <fstream>
#include <iostream>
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
        case '\\':
            out += "\\\\";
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

} // namespace

int main(int argc, char** argv) {
    if (argc != 2) {
        std::cerr << "usage: miko-lexer-probe <file.miko>\n";
        return 2;
    }

    std::ifstream input(argv[1], std::ios::binary);
    if (!input) {
        std::cerr << "miko-lexer-probe: cannot read " << argv[1] << '\n';
        return 2;
    }

    std::ostringstream buffer;
    buffer << input.rdbuf();
    const std::string source = buffer.str();

    miko::Lexer lexer(argv[1], source);
    const std::vector<miko::Token> tokens = lexer.lexAll();

    for (const miko::Token& token : tokens) {
        const miko::SourceSpan& span = token.span;
        std::cout << "TOKEN " << miko::tokenKindName(token.kind) << ' ' << span.start.line << ':'
                  << span.start.column << ' ' << span.end.line << ':' << span.end.column << ' '
                  << span.start.offset << ".." << span.end.offset << " `" << escapeText(token.lexeme)
                  << "`\n";

        if (token.location.file != span.start.file || token.location.line != span.start.line ||
            token.location.column != span.start.column || token.location.offset != span.start.offset) {
            std::cout << "MISMATCH legacy-location " << miko::tokenKindName(token.kind) << '\n';
        }
        if (span.end.offset < span.start.offset) {
            std::cout << "MISMATCH reversed-span " << miko::tokenKindName(token.kind) << '\n';
        }
        if (span.end.offset - span.start.offset != token.lexeme.size()) {
            std::cout << "MISMATCH span-size " << miko::tokenKindName(token.kind) << '\n';
        }
    }

    for (const miko::Diagnostic& diagnostic : lexer.diagnostics()) {
        std::cout << "DIAG " << miko::diagnosticCodeName(diagnostic.code) << ' '
                  << miko::diagnosticSeverityName(diagnostic.severity) << ' '
                  << diagnostic.span.start.line << ':' << diagnostic.span.start.column << ' '
                  << diagnostic.span.end.line << ':' << diagnostic.span.end.column << ' '
                  << diagnostic.message << '\n';
    }

    std::cout << "SUMMARY tokens=" << tokens.size()
              << " diagnostics=" << lexer.diagnostics().size() << '\n';

    return 0;
}
