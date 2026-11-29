#include "miko/diagnostic/Diagnostic.h"

#include <algorithm>
#include <utility>

namespace miko {

const char* diagnosticCodeName(DiagnosticCode code) {
    switch (code) {
    case DiagnosticCode::LexInvalidCharacter:
        return "E_LEX_INVALID_CHARACTER";
    case DiagnosticCode::LexUnterminatedString:
        return "E_LEX_UNTERMINATED_STRING";
    case DiagnosticCode::LexUnterminatedChar:
        return "E_LEX_UNTERMINATED_CHAR";
    case DiagnosticCode::LexUnterminatedComment:
        return "E_LEX_UNTERMINATED_COMMENT";
    case DiagnosticCode::LexInvalidEscape:
        return "E_LEX_INVALID_ESCAPE";
    case DiagnosticCode::LexInvalidNumber:
        return "E_LEX_INVALID_NUMBER";
    case DiagnosticCode::ParseUnexpectedToken:
        return "E_PARSE_UNEXPECTED_TOKEN";
    case DiagnosticCode::ParseExpectedToken:
        return "E_PARSE_EXPECTED_TOKEN";
    case DiagnosticCode::ParseExpectedDeclaration:
        return "E_PARSE_EXPECTED_DECLARATION";
    case DiagnosticCode::ParseExpectedExpression:
        return "E_PARSE_EXPECTED_EXPRESSION";
    case DiagnosticCode::ParseInvalidCallTarget:
        return "E_PARSE_INVALID_CALL_TARGET";
    case DiagnosticCode::ParseTooManyErrors:
        return "E_PARSE_TOO_MANY_ERRORS";
    }

    return "E_UNKNOWN";
}

const char* diagnosticSeverityName(DiagnosticSeverity severity) {
    switch (severity) {
    case DiagnosticSeverity::Note:
        return "note";
    case DiagnosticSeverity::Warning:
        return "warning";
    case DiagnosticSeverity::Error:
        return "error";
    }

    return "error";
}

void DiagnosticBag::clear() {
    diagnostics_.clear();
}

void DiagnosticBag::add(Diagnostic diagnostic) {
    diagnostics_.push_back(std::move(diagnostic));
}

void DiagnosticBag::error(DiagnosticCode code, SourceSpan span, std::string message) {
    add(Diagnostic{DiagnosticSeverity::Error, code, std::move(span), std::move(message), {}});
}

void DiagnosticBag::sortBySpanStartStable() {
    std::stable_sort(diagnostics_.begin(), diagnostics_.end(),
                     [](const Diagnostic& left, const Diagnostic& right) {
                         return left.span.start.offset < right.span.start.offset;
                     });
}

bool DiagnosticBag::empty() const {
    return diagnostics_.empty();
}

std::size_t DiagnosticBag::errorCount() const {
    std::size_t count = 0;
    for (const Diagnostic& diagnostic : diagnostics_) {
        if (diagnostic.severity == DiagnosticSeverity::Error) {
            ++count;
        }
    }
    return count;
}

const std::vector<Diagnostic>& DiagnosticBag::diagnostics() const {
    return diagnostics_;
}

} // namespace miko
