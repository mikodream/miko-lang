#pragma once

#include <cstddef>
#include <string>

namespace miko {

struct SourceLocation {
    std::string file;
    std::size_t line = 1;
    std::size_t column = 1;
    std::size_t offset = 0;
};

// SourceSpan is additive. Existing callers continue to use SourceLocation as
// the token or AST start position, while new diagnostics can retain an end.
struct SourceSpan {
    SourceLocation start;
    SourceLocation end;
};

} // namespace miko
