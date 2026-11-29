#pragma once

#include "miko/SourceLocation.h"

#include <string>
#include <vector>

namespace miko {

enum class DiagnosticSeverity {
    Note,
    Warning,
    Error
};

enum class DiagnosticCode {
    LexInvalidCharacter,
    LexUnterminatedString,
    LexUnterminatedChar,
    LexUnterminatedComment,
    LexInvalidEscape,
    LexInvalidNumber,
    ParseUnexpectedToken,
    ParseExpectedToken,
    ParseExpectedDeclaration,
    ParseExpectedExpression,
    ParseInvalidCallTarget,
    ParseTooManyErrors
};

struct Diagnostic {
    DiagnosticSeverity severity = DiagnosticSeverity::Error;
    DiagnosticCode code = DiagnosticCode::LexInvalidCharacter;
    SourceSpan span;
    std::string message;
    std::vector<std::string> notes;
};

const char* diagnosticCodeName(DiagnosticCode code);
const char* diagnosticSeverityName(DiagnosticSeverity severity);

class DiagnosticBag {
public:
    void clear();
    void add(Diagnostic diagnostic);
    void error(DiagnosticCode code, SourceSpan span, std::string message);

    // Orders diagnostics by span start offset, keeping production order for
    // diagnostics that share an offset. Parser recovery reports a parent failure
    // after the child failures that caused it, so production order is not offset
    // order; anything that renders or asserts diagnostics wants offset order.
    void sortBySpanStartStable();

    bool empty() const;
    std::size_t errorCount() const;
    const std::vector<Diagnostic>& diagnostics() const;

private:
    std::vector<Diagnostic> diagnostics_;
};

} // namespace miko
