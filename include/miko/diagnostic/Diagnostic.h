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
    LexInvalidNumber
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

    bool empty() const;
    std::size_t errorCount() const;
    const std::vector<Diagnostic>& diagnostics() const;

private:
    std::vector<Diagnostic> diagnostics_;
};

} // namespace miko
