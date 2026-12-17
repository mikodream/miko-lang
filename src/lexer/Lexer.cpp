#include "miko/lexer/Lexer.h"

#include <cctype>
#include <unordered_map>
#include <utility>

namespace miko {

namespace {

bool isHexDigit(char ch) {
    return (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F');
}

// Exactly the set decodeStringLiteral/decodeCharLiteral accept, so the lexer
// rejects what those decoders would throw on instead of letting a corrupted
// string reach a later stage. '\x' is handled separately: it needs two hex
// digits after it, which is why it is not in this table.
bool isEscapeCharacter(char ch) {
    switch (ch) {
    case 'n':
    case 't':
    case 'r':
    case '0':
    case 'a':
    case 'b':
    case 'f':
    case 'v':
    case '\'':
    case '"':
    case '\\':
        return true;
    default:
        return false;
    }
}

bool isRadixDigit(char ch, int base) {
    if (ch >= '0' && ch <= '9') {
        return ch - '0' < base;
    }
    if (base == 16) {
        return (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F');
    }
    return false;
}

std::string quoted(char ch) {
    return std::string("'") + ch + "'";
}

} // namespace

Lexer::Lexer(std::string fileName, std::string source)
    : fileName_(std::move(fileName)), source_(std::move(source)) {
}

Token Lexer::nextToken() {
    skipWhitespaceAndComments();

    const SourceLocation start{fileName_, line_, column_, index_};
    const std::size_t startOffset = index_;

    if (isAtEnd()) {
        return makeToken(TokenKind::EndOfFile, start, startOffset);
    }

    const char ch = current();

    if (std::isalpha(static_cast<unsigned char>(ch)) || ch == '_') {
        return lexIdentifierOrKeyword();
    }

    if (std::isdigit(static_cast<unsigned char>(ch))) {
        return lexNumber();
    }

    if (ch == '"') {
        return lexString();
    }

    if (ch == '\'') {
        return lexChar();
    }

    advance();
    switch (ch) {
    case '+':
        return makeToken(TokenKind::Plus, start, startOffset);
    case '-':
        if (match('>')) {
            return makeToken(TokenKind::Arrow, start, startOffset);
        }
        return makeToken(TokenKind::Minus, start, startOffset);
    case '*':
        return makeToken(TokenKind::Star, start, startOffset);
    case '/':
        return makeToken(TokenKind::Slash, start, startOffset);
    case '%':
        return makeToken(TokenKind::Percent, start, startOffset);
    case '=':
        if (match('=')) {
            return makeToken(TokenKind::EqualEqual, start, startOffset);
        }
        return makeToken(TokenKind::Equal, start, startOffset);
    case '!':
        if (match('=')) {
            return makeToken(TokenKind::BangEqual, start, startOffset);
        }
        return makeToken(TokenKind::Bang, start, startOffset);
    case '<':
        if (match('=')) {
            return makeToken(TokenKind::LessEqual, start, startOffset);
        }
        if (match('<')) {
            return makeToken(TokenKind::ShiftLeft, start, startOffset);
        }
        return makeToken(TokenKind::Less, start, startOffset);
    case '>':
        if (match('=')) {
            return makeToken(TokenKind::GreaterEqual, start, startOffset);
        }
        if (match('>')) {
            return makeToken(TokenKind::ShiftRight, start, startOffset);
        }
        return makeToken(TokenKind::Greater, start, startOffset);
    case '&':
        if (match('&')) {
            return makeToken(TokenKind::AndAnd, start, startOffset);
        }
        return makeToken(TokenKind::Ampersand, start, startOffset);
    case '|':
        if (match('|')) {
            return makeToken(TokenKind::OrOr, start, startOffset);
        }
        return makeToken(TokenKind::Pipe, start, startOffset);
    case '^':
        return makeToken(TokenKind::Caret, start, startOffset);
    case '(':
        return makeToken(TokenKind::LeftParen, start, startOffset);
    case ')':
        return makeToken(TokenKind::RightParen, start, startOffset);
    case '{':
        return makeToken(TokenKind::LeftBrace, start, startOffset);
    case '}':
        return makeToken(TokenKind::RightBrace, start, startOffset);
    case '[':
        return makeToken(TokenKind::LeftBracket, start, startOffset);
    case ']':
        return makeToken(TokenKind::RightBracket, start, startOffset);
    case ',':
        return makeToken(TokenKind::Comma, start, startOffset);
    case '.':
        return makeToken(TokenKind::Dot, start, startOffset);
    case ':':
        if (match(':')) {
            return makeToken(TokenKind::DoubleColon, start, startOffset);
        }
        return makeToken(TokenKind::Colon, start, startOffset);
    case ';':
        return makeToken(TokenKind::Semicolon, start, startOffset);
    default:
        return lexInvalid(ch, start, startOffset);
    }
}

std::vector<Token> Lexer::lexAll() {
    std::vector<Token> tokens;

    while (true) {
        Token token = nextToken();
        const bool done = token.kind == TokenKind::EndOfFile;
        tokens.push_back(std::move(token));

        if (done) {
            break;
        }
    }

    return tokens;
}

const std::vector<Diagnostic>& Lexer::diagnostics() const {
    return diagnostics_;
}

char Lexer::current() const {
    if (isAtEnd()) {
        return '\0';
    }

    return source_[index_];
}

char Lexer::peek(std::size_t lookahead) const {
    const std::size_t nextIndex = index_ + lookahead;
    if (nextIndex >= source_.size()) {
        return '\0';
    }

    return source_[nextIndex];
}

bool Lexer::isAtEnd() const {
    return index_ >= source_.size();
}

bool Lexer::match(char expected) {
    if (isAtEnd() || current() != expected) {
        return false;
    }

    advance();
    return true;
}

char Lexer::advance() {
    const char ch = current();
    ++index_;

    if (ch == '\n') {
        ++line_;
        column_ = 1;
    } else {
        ++column_;
    }

    return ch;
}

void Lexer::skipWhitespaceAndComments() {
    while (!isAtEnd()) {
        const char ch = current();

        if (ch == ' ' || ch == '\r' || ch == '\t' || ch == '\n') {
            advance();
            continue;
        }

        if (ch == '/' && peek() == '/') {
            while (!isAtEnd() && current() != '\n') {
                advance();
            }
            continue;
        }

        if (ch == '/' && peek() == '*') {
            const SourceLocation commentStart{fileName_, line_, column_, index_};
            advance();
            advance();

            bool closed = false;
            while (!isAtEnd()) {
                if (current() == '*' && peek() == '/') {
                    advance();
                    advance();
                    closed = true;
                    break;
                }
                advance();
            }

            // The old lexer skipped a comment that ran to the end of the file and
            // handed the parser a clean EndOfFile token, so `/*` was silently
            // accepted. The token stream is unchanged here; only the diagnostic
            // is new, and it covers the whole unclosed comment.
            if (!closed) {
                report(DiagnosticCode::LexUnterminatedComment, commentStart, "unterminated block comment");
            }
            continue;
        }

        break;
    }
}

Token Lexer::makeToken(TokenKind kind, SourceLocation start, std::size_t startOffset) {
    const SourceLocation end{fileName_, line_, column_, index_};
    return Token{kind, source_.substr(startOffset, index_ - startOffset), start, SourceSpan{start, end}};
}

void Lexer::report(DiagnosticCode code, const SourceLocation& start, const std::string& message) {
    diagnostics_.push_back(Diagnostic{DiagnosticSeverity::Error, code, spanFrom(start), message, {}});
}

SourceSpan Lexer::spanFrom(const SourceLocation& start) const {
    return SourceSpan{start, SourceLocation{fileName_, line_, column_, index_}};
}

bool Lexer::scanDigitRun(int base, bool alnumRun, bool& hasDigit, std::string& reason) {
    bool ok = true;
    bool lastWasSeparator = true; // a separator is only legal between two digits

    const auto fail = [&ok, &reason](std::string why) {
        if (ok) {
            ok = false;
            reason = std::move(why);
        }
    };

    while (!isAtEnd()) {
        const char ch = current();

        if (isRadixDigit(ch, base)) {
            hasDigit = true;
            lastWasSeparator = false;
            advance();
            continue;
        }

        if (ch == '_') {
            if (!hasDigit) {
                fail("digit separator must follow a digit");
            } else if (lastWasSeparator) {
                fail("consecutive digit separators in numeric literal");
            }
            lastWasSeparator = true;
            advance();
            continue;
        }

        if (!alnumRun || !std::isalnum(static_cast<unsigned char>(ch))) {
            break;
        }

        // A letter that is not a digit of this base still belongs to the
        // malformed literal: claiming it keeps `0b102` and `0x1G` from being
        // split into a plausible literal plus a stray identifier.
        fail("invalid digit " + quoted(ch) + " for a base-" + std::to_string(base) + " integer literal");
        lastWasSeparator = false;
        advance();
    }

    if (hasDigit && lastWasSeparator) {
        fail("numeric literal may not end with a digit separator");
    }

    return ok;
}

bool Lexer::scanEscape(std::string& reason) {
    advance(); // the backslash

    if (isAtEnd()) {
        reason = "escape sequence ends the file";
        return false;
    }

    const char escaped = current();
    advance();

    if (escaped == 'x') {
        // \xNN is exactly two hexadecimal digits, matching decodeStringLiteral:
        // a third digit belongs to the following character.
        for (int i = 0; i < 2; ++i) {
            if (!isHexDigit(current())) {
                reason = "\\x escape needs two hex digits";
                return false;
            }
            advance();
        }
        return true;
    }

    if (!isEscapeCharacter(escaped)) {
        reason = "unknown escape sequence '\\" + std::string(1, escaped) + "'";
        return false;
    }

    return true;
}

Token Lexer::lexIdentifierOrKeyword() {
    const SourceLocation start{fileName_, line_, column_, index_};
    const std::size_t startOffset = index_;

    while (!isAtEnd()) {
        const char ch = current();
        if (!std::isalnum(static_cast<unsigned char>(ch)) && ch != '_') {
            break;
        }
        advance();
    }

    const std::string text = source_.substr(startOffset, index_ - startOffset);
    return makeToken(keywordKind(text), start, startOffset);
}

Token Lexer::lexNumber() {
    const SourceLocation start{fileName_, line_, column_, index_};
    const std::size_t startOffset = index_;

    // A malformed literal is reported once, at its first violation, and is still
    // returned as a single Invalid token so the span covers what was written.
    bool invalid = false;
    std::string reason;
    const auto markInvalid = [&invalid, &reason](std::string why) {
        if (!invalid) {
            invalid = true;
            reason = std::move(why);
        }
    };

    bool isFloat = false;

    // 0x / 0b / 0o literals: the radix digit run is claimed as a whole and is
    // always an integer, so no fractional part is looked for.
    if (current() == '0' && (peek() == 'x' || peek() == 'X' || peek() == 'b' || peek() == 'B' ||
                             peek() == 'o' || peek() == 'O')) {
        const char marker = peek();
        const int base = (marker == 'x' || marker == 'X') ? 16 : (marker == 'o' || marker == 'O') ? 8 : 2;
        advance();
        advance();

        bool hasDigit = false;
        std::string why;
        if (!scanDigitRun(base, true, hasDigit, why)) {
            markInvalid(why);
        }
        if (!hasDigit) {
            markInvalid("radix integer literal needs at least one digit after its prefix");
        }

        if (invalid) {
            report(DiagnosticCode::LexInvalidNumber, start, reason);
            return makeToken(TokenKind::Invalid, start, startOffset);
        }
        return makeToken(TokenKind::IntegerLiteral, start, startOffset);
    }

    // The integer run always starts on a digit, so its digit count is not read
    // here; scanDigitRun needs the out-parameter to reject a trailing separator.
    [[maybe_unused]] bool hasIntegerDigit = false;
    {
        std::string why;
        if (!scanDigitRun(10, false, hasIntegerDigit, why)) {
            markInvalid(why);
        }
    }

    if (current() == '.' && std::isdigit(static_cast<unsigned char>(peek()))) {
        isFloat = true;
        advance();
        [[maybe_unused]] bool hasFractionDigit = false;
        std::string why;
        if (!scanDigitRun(10, false, hasFractionDigit, why)) {
            markInvalid(why);
        }
    }

    // The exponent marker is claimed once it is written: `1e` and `1e+` are
    // malformed literals, not `1` followed by an identifier or a plus sign.
    if (current() == 'e' || current() == 'E') {
        isFloat = true;
        advance();
        if (current() == '+' || current() == '-') {
            advance();
        }

        bool hasExponentDigit = false;
        std::string why;
        if (!scanDigitRun(10, false, hasExponentDigit, why)) {
            markInvalid(why);
        }
        if (!hasExponentDigit) {
            markInvalid("exponent needs at least one digit");
        }
    }

    if (invalid) {
        report(DiagnosticCode::LexInvalidNumber, start, reason);
        return makeToken(TokenKind::Invalid, start, startOffset);
    }
    return makeToken(isFloat ? TokenKind::FloatLiteral : TokenKind::IntegerLiteral, start, startOffset);
}

Token Lexer::lexString() {
    const SourceLocation start{fileName_, line_, column_, index_};
    const std::size_t startOffset = index_;
    std::string escapeProblem;

    advance(); // the opening quote

    // A raw newline inside a string is accepted, as it always has been: the old
    // lexer only stopped at the closing quote or the end of the file, and
    // changing that would reject programs that compile today.
    while (!isAtEnd() && current() != '"') {
        if (current() != '\\') {
            advance();
            continue;
        }
        if (!scanEscape(escapeProblem)) {
            // Keep scanning to the closing quote; an unclosed string is the more
            // important diagnostic and takes precedence below.
            continue;
        }
    }

    if (isAtEnd()) {
        report(DiagnosticCode::LexUnterminatedString, start, "unterminated string literal");
        return makeToken(TokenKind::Invalid, start, startOffset);
    }

    advance(); // the closing quote

    if (!escapeProblem.empty()) {
        report(DiagnosticCode::LexInvalidEscape, start, "invalid escape sequence in string literal: " + escapeProblem);
        return makeToken(TokenKind::Invalid, start, startOffset);
    }
    return makeToken(TokenKind::StringLiteral, start, startOffset);
}

Token Lexer::lexChar() {
    const SourceLocation start{fileName_, line_, column_, index_};
    const std::size_t startOffset = index_;
    std::string escapeProblem;

    advance(); // the opening quote

    if (isAtEnd() || current() == '\n') {
        report(DiagnosticCode::LexUnterminatedChar, start, "unterminated character literal");
        return makeToken(TokenKind::Invalid, start, startOffset);
    }

    if (current() == '\'') {
        // ''
        advance();
        report(DiagnosticCode::LexUnterminatedChar, start, "empty character literal");
        return makeToken(TokenKind::Invalid, start, startOffset);
    }

    if (current() == '\\') {
        // A malformed escape is recorded; a literal that is also unclosed is
        // reported below in preference to it.
        (void)scanEscape(escapeProblem);
    } else {
        advance();
    }

    if (isAtEnd() || current() != '\'') {
        // `'a` at the end of a line is unterminated; `'ab'` has its closing quote
        // but carries a second character. E_LEX_UNTERMINATED_CHAR covers both by
        // contract (docs/DIAGNOSTICS.md: "未闭合或缺少有效字符"), so the message
        // names the defect that actually happened.
        report(DiagnosticCode::LexUnterminatedChar, start,
               hasClosingQuoteOnLine() ? "character literal must contain exactly one character"
                                       : "unterminated character literal");
        return makeToken(TokenKind::Invalid, start, startOffset);
    }

    advance(); // the closing quote

    if (!escapeProblem.empty()) {
        report(DiagnosticCode::LexInvalidEscape, start, "invalid escape sequence in character literal: " + escapeProblem);
        return makeToken(TokenKind::Invalid, start, startOffset);
    }
    return makeToken(TokenKind::CharLiteral, start, startOffset);
}

bool Lexer::hasClosingQuoteOnLine() const {
    for (std::size_t i = index_; i < source_.size(); ++i) {
        if (source_[i] == '\n') {
            return false;
        }
        if (source_[i] == '\'') {
            return true;
        }
    }
    return false;
}

Token Lexer::lexInvalid(char ch, SourceLocation start, std::size_t startOffset) {
    const unsigned char byte = static_cast<unsigned char>(ch);
    std::string message = "invalid character";
    if (byte >= 0x20 && byte < 0x7f) {
        message += " " + quoted(ch);
    } else {
        // An embedded NUL and the other unprintable bytes stay one Invalid token
        // exactly as before; only a readable spelling is added.
        static const char* kHex = "0123456789ABCDEF";
        message += " (byte 0x";
        message += kHex[byte >> 4];
        message += kHex[byte & 0xf];
        message += ')';
    }

    report(DiagnosticCode::LexInvalidCharacter, start, message);
    return makeToken(TokenKind::Invalid, std::move(start), startOffset);
}

TokenKind Lexer::keywordKind(const std::string& text) {
    static const std::unordered_map<std::string, TokenKind> keywords{
        {"fn", TokenKind::KwFn},
        {"let", TokenKind::KwLet},
        {"return", TokenKind::KwReturn},
        {"if", TokenKind::KwIf},
        {"else", TokenKind::KwElse},
        {"while", TokenKind::KwWhile},
        {"for", TokenKind::KwFor},
        {"break", TokenKind::KwBreak},
        {"continue", TokenKind::KwContinue},
        {"true", TokenKind::KwTrue},
        {"false", TokenKind::KwFalse},
        {"const", TokenKind::KwConst},
        {"pub", TokenKind::KwPub},
        {"as", TokenKind::KwAs},
        {"extern", TokenKind::KwExtern},
        {"import", TokenKind::KwImport},
        {"struct", TokenKind::KwStruct},
        {"enum", TokenKind::KwEnum},
    };

    const auto it = keywords.find(text);
    if (it != keywords.end()) {
        return it->second;
    }

    return TokenKind::Identifier;
}

} // namespace miko
