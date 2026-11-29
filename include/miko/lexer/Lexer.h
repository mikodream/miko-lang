#pragma once

#include "miko/diagnostic/Diagnostic.h"
#include "miko/lexer/Token.h"

#include <cstddef>
#include <string>
#include <vector>

namespace miko {

class Lexer {
public:
    Lexer(std::string fileName, std::string source);

    Token nextToken();
    std::vector<Token> lexAll();

    // Structured diagnostics in scan order. Each entry follows the F0 contract: a
    // frozen DiagnosticCode, a SourceSpan with 0-based byte offsets and 1-based
    // line/column over the half-open range [start, end), and a human readable
    // message. Rendering is a later stage's decision, so nothing here changes
    // stdout, stderr or exit status.
    const std::vector<Diagnostic>& diagnostics() const;

private:
    char current() const;
    char peek(std::size_t lookahead = 1) const;
    bool isAtEnd() const;
    bool match(char expected);
    char advance();

    void skipWhitespaceAndComments();
    Token makeToken(TokenKind kind, SourceLocation start, std::size_t startOffset);
    void report(DiagnosticCode code, const SourceLocation& start, const std::string& message);
    SourceSpan spanFrom(const SourceLocation& start) const;

    // Scans the digit run of a numeric literal starting at the current byte.
    // `base` decides which characters are digits. `alnumRun` claims the whole
    // alphanumeric run instead of stopping at the first non-digit: a radix
    // literal needs that so `0b102` cannot survive as `0b10` followed by `2`,
    // while decimal literals keep the old token boundaries (`123abc` is still
    // `123` followed by `abc`). Returns false and fills `reason` on the first
    // violation.
    bool scanDigitRun(int base, bool alnumRun, bool& hasDigit, std::string& reason);

    // Scans one escape sequence; current() must be the backslash. Consumes the
    // backslash and the escape body. Returns false and fills `reason` when the
    // sequence is not one StringLiterals.h can decode.
    bool scanEscape(std::string& reason);

    Token lexIdentifierOrKeyword();
    Token lexNumber();
    Token lexString();
    Token lexChar();
    Token lexInvalid(char ch, SourceLocation start, std::size_t startOffset);

    // True when a single quote appears later on the current line. Used to tell a
    // closed-but-multi-character literal (`'ab'`) from an unclosed one (`'a`).
    bool hasClosingQuoteOnLine() const;

    static TokenKind keywordKind(const std::string& text);

    std::string fileName_;
    std::string source_;
    std::size_t index_ = 0;
    std::size_t line_ = 1;
    std::size_t column_ = 1;

    // F0 froze Diagnostic, DiagnosticCode and SourceSpan, and keeps DiagnosticBag
    // as the structured container for later stages. The lexer stores plain
    // Diagnostic values instead of a DiagnosticBag on purpose:
    // src/diagnostic/Diagnostic.cpp is not part of the miko target (F0 left CMake
    // untouched and the F1 batch is not allowed to change it), so calling
    // DiagnosticBag::error is an undefined reference at link time. Once that
    // translation unit joins MIKO_SOURCES this member becomes
    // `DiagnosticBag diagnostics_;` and report() calls diagnostics_.error(...);
    // nothing else about the contract changes.
    std::vector<Diagnostic> diagnostics_;
};

} // namespace miko
