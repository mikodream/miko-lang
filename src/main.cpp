#include "miko/lexer/Lexer.h"
#include "miko/lexer/Token.h"
#include "miko/parser/Parser.h"
#include "miko/runtime/Interpreter.h"
#include "miko/sema/Sema.h"

#if MIKO_ENABLE_LLVM
#include "miko/codegen/NativeCompiler.h"
#endif

#include <cctype>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <sstream>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace {

constexpr const char* kUsage = R"(miko - lightweight static programming language

Usage:
  miko --version
  miko <input.miko> [options]

Options:
  --compile           Compile to native executable (requires LLVM)
  -o <path>           Output file path (default: <input>.exe on Windows, <input> on Unix)
  --target <triple>   Cross-compile target triple (e.g. x86_64-linux-gnu, aarch64-apple-darwin)
  --opt <0|1|2|3>     Optimization level (default: 0)
  --emit-ir           Emit LLVM IR (.ll) instead of executable
  --emit-obj          Emit object file (.o/.obj) instead of executable
  --emit-asm          Emit assembly (.s) instead of executable
  --keep-ir           Keep intermediate .ll file after linking
  --clang <path>      Path to clang for linking (default: clang)
  --debug-tokens      Print lexer tokens
  --debug-ast         Print parsed AST
  --debug-types       Print semantic type inference
  --run               Run the program with the tree-walk interpreter
  -- <args...>        Pass remaining arguments to the running Miko program
  --help              Print this help
  --version           Print compiler version

Examples:
  miko examples/hello.miko --debug-tokens
  miko examples/hello.miko --compile -o hello.exe
  miko examples/hello.miko --compile --target aarch64-linux-gnu -o hello_arm
  miko examples/hello.miko --compile --emit-ir --keep-ir -o hello.ll
  miko examples/hello.miko --compile --opt 2 -o hello.exe
)";

struct Options {
    bool showHelp = false;
    bool showVersion = false;
    bool showDoctor = false;
    std::string doctorParseLinkerFile;
    bool debugTokens = false;
    bool debugAst = false;
    bool debugTypes = false;
    bool runProgram = false;
    bool compile = false;
    bool emitIr = false;
    bool emitObj = false;
    bool emitAsm = false;
    bool keepIr = false;
    int optLevel = 0;
    std::string outputFile;
    std::string targetTriple;
    std::string clangPath;
    std::string inputFile;
    std::vector<std::string> programArgs;
};

struct LoadedProgram {
    std::unique_ptr<miko::Program> program;
    std::unordered_map<std::string, std::string> sources;
};

struct ModuleInfo {
    std::string path;
    std::string moduleName;
    std::unordered_map<std::string, std::string> exports;
    std::unordered_map<std::string, std::string> structExports;
    std::unordered_map<std::string, std::string> enumExports;
};

struct ImportNamespace {
    std::string moduleName;
    std::unordered_map<std::string, std::string> exports;
    std::unordered_map<std::string, std::string> structExports;
    std::unordered_map<std::string, std::string> enumExports;
};

struct ParsedDiagnostic {
    bool hasLocation = false;
    std::string file;
    std::size_t line = 0;
    std::size_t column = 0;
    std::string message;
};

Options parseArgs(const std::vector<std::string>& args) {
    Options options;

    for (std::size_t i = 1; i < args.size(); ++i) {
        const std::string& arg = args[i];

        if (arg == "--") {
            for (++i; i < args.size(); ++i) {
                options.programArgs.push_back(args[i]);
            }
            break;
        } else if (arg == "--help" || arg == "-h") {
            options.showHelp = true;
        } else if (arg == "--version") {
            options.showVersion = true;
        } else if (arg == "--doctor") {
            // Both spellings work: `miko doctor` reads like a command and `--doctor` like
            // a flag. The bare word is caught with the positional arguments below.
            options.showDoctor = true;
        } else if (arg == "--doctor-parse-linker") {
            // Hidden seam for the test: classify the linker name in a captured
            // `clang -###` dump instead of running clang.
            options.showDoctor = true;
            if (i + 1 < args.size()) {
                options.doctorParseLinkerFile = args[++i];
            }
        } else if (arg == "--debug-tokens") {
            options.debugTokens = true;
        } else if (arg == "--debug-ast") {
            options.debugAst = true;
        } else if (arg == "--debug-types") {
            options.debugTypes = true;
        } else if (arg == "--run") {
            options.runProgram = true;
        } else if (arg == "--compile") {
            options.compile = true;
        } else if (arg == "-o") {
            if (i + 1 >= args.size()) {
                throw std::runtime_error("-o requires a path argument");
            }
            options.outputFile = args[++i];
        } else if (arg == "--target") {
            if (i + 1 >= args.size()) {
                throw std::runtime_error("--target requires a triple argument");
            }
            options.targetTriple = args[++i];
        } else if (arg == "--opt") {
            if (i + 1 >= args.size()) {
                throw std::runtime_error("--opt requires a level (0-3)");
            }
            options.optLevel = std::stoi(args[++i]);
            if (options.optLevel < 0 || options.optLevel > 3) {
                throw std::runtime_error("--opt level must be 0, 1, 2, or 3");
            }
        } else if (arg == "--emit-ir") {
            options.emitIr = true;
        } else if (arg == "--emit-obj") {
            options.emitObj = true;
        } else if (arg == "--emit-asm") {
            options.emitAsm = true;
        } else if (arg == "--keep-ir") {
            options.keepIr = true;
        } else if (arg == "--clang") {
            if (i + 1 >= args.size()) {
                throw std::runtime_error("--clang requires a path argument");
            }
            options.clangPath = args[++i];
        } else if (!arg.empty() && arg[0] == '-') {
            throw std::runtime_error("unknown option: " + arg);
        } else if (options.inputFile.empty()) {
            // `miko doctor` - a bare word that is a command, not a file. Checked here so
            // that both spellings work and a file literally named "doctor" is the only
            // thing that would be ambiguous, which is a trade worth making for a command
            // people will type.
            if (arg == "doctor") {
                options.showDoctor = true;
            } else {
                options.inputFile = arg;
            }
        } else {
            throw std::runtime_error("unexpected argument: " + arg);
        }
    }

    return options;
}

std::string readFile(const std::string& path) {
    std::ifstream file(path, std::ios::binary);
    if (!file) {
        throw std::runtime_error("failed to open input file: " + path);
    }

    std::ostringstream buffer;
    buffer << file.rdbuf();
    return buffer.str();
}

std::vector<std::string> splitLines(const std::string& source) {
    std::vector<std::string> lines;
    std::string current;

    for (char ch : source) {
        if (ch == '\n') {
            if (!current.empty() && current.back() == '\r') {
                current.pop_back();
            }
            lines.push_back(current);
            current.clear();
        } else {
            current.push_back(ch);
        }
    }

    lines.push_back(current);
    return lines;
}

bool parseSize(const std::string& text, std::size_t start, std::size_t end, std::size_t& value) {
    if (start >= end) {
        return false;
    }

    std::size_t result = 0;
    for (std::size_t i = start; i < end; ++i) {
        if (text[i] < '0' || text[i] > '9') {
            return false;
        }
        result = result * 10 + static_cast<std::size_t>(text[i] - '0');
    }

    value = result;
    return true;
}

ParsedDiagnostic parseDiagnostic(const std::string& diagnostic) {
    for (std::size_t firstColon = 0; firstColon < diagnostic.size(); ++firstColon) {
        if (diagnostic[firstColon] != ':') {
            continue;
        }

        const std::size_t secondColon = diagnostic.find(':', firstColon + 1);
        if (secondColon == std::string::npos) {
            break;
        }

        const std::size_t thirdColon = diagnostic.find(':', secondColon + 1);
        if (thirdColon == std::string::npos) {
            break;
        }

        std::size_t line = 0;
        std::size_t column = 0;
        if (!parseSize(diagnostic, firstColon + 1, secondColon, line)
            || !parseSize(diagnostic, secondColon + 1, thirdColon, column)) {
            continue;
        }

        ParsedDiagnostic parsed;
        parsed.hasLocation = true;
        parsed.file = diagnostic.substr(0, firstColon);
        parsed.line = line;
        parsed.column = column;
        parsed.message = diagnostic.substr(thirdColon + 1);
        if (!parsed.message.empty() && parsed.message.front() == ' ') {
            parsed.message.erase(parsed.message.begin());
        }
        return parsed;
    }

    ParsedDiagnostic parsed;
    parsed.message = diagnostic;
    return parsed;
}

void printDiagnostic(std::ostream& out, const std::string& diagnostic, const std::string& source) {
    const ParsedDiagnostic parsed = parseDiagnostic(diagnostic);
    if (!parsed.hasLocation) {
        out << "error: " << diagnostic << '\n';
        return;
    }

    out << "error: " << parsed.message << '\n';
    out << " --> " << parsed.file << ':' << parsed.line << ':' << parsed.column << '\n';

    const std::vector<std::string> lines = splitLines(source);
    if (parsed.line == 0 || parsed.line > lines.size()) {
        return;
    }

    const std::string& line = lines[parsed.line - 1];
    const std::size_t width = std::to_string(parsed.line).size();
    out << std::setw(static_cast<int>(width)) << "" << " |\n";
    out << parsed.line << " | " << line << '\n';
    out << std::setw(static_cast<int>(width)) << "" << " | ";

    const std::size_t caretColumn = parsed.column == 0 ? 1 : parsed.column;
    for (std::size_t i = 1; i < caretColumn; ++i) {
        out << (i <= line.size() && line[i - 1] == '\t' ? '\t' : ' ');
    }
    out << "^\n";
}

void printDiagnostic(std::ostream& out, const std::string& diagnostic, const std::unordered_map<std::string, std::string>& sources) {
    const ParsedDiagnostic parsed = parseDiagnostic(diagnostic);
    if (!parsed.hasLocation) {
        out << "error: " << diagnostic << '\n';
        return;
    }

    const auto found = sources.find(parsed.file);
    if (found == sources.end()) {
        out << "error: " << parsed.message << '\n';
        out << " --> " << parsed.file << ':' << parsed.line << ':' << parsed.column << '\n';
        return;
    }

    printDiagnostic(out, diagnostic, found->second);
}

void printDiagnostics(std::ostream& out, const std::vector<std::string>& diagnostics, const std::string& source) {
    for (const std::string& diagnostic : diagnostics) {
        printDiagnostic(out, diagnostic, source);
    }
}

void printDiagnostics(std::ostream& out, const std::vector<std::string>& diagnostics, const std::unordered_map<std::string, std::string>& sources) {
    for (const std::string& diagnostic : diagnostics) {
        printDiagnostic(out, diagnostic, sources);
    }
}

std::unique_ptr<miko::Program> parseProgramOrThrow(const std::string& path, const std::string& source) {
    miko::Lexer lexer(path, source);
    std::vector<miko::Token> tokens = lexer.lexAll();

    for (const miko::Token& token : tokens) {
        if (token.kind == miko::TokenKind::Invalid) {
            throw std::runtime_error("invalid token at " + miko::formatToken(token));
        }
    }

    miko::Parser parser(std::move(tokens));
    std::unique_ptr<miko::Program> program = parser.parseProgram();

    if (!parser.errors().empty()) {
        std::ostringstream error;
        for (const std::string& message : parser.errors()) {
            const ParsedDiagnostic parsed = parseDiagnostic(message);
            error << "error: " << (parsed.hasLocation ? parsed.message : message) << '\n';
            if (parsed.hasLocation) {
                error << " --> " << parsed.file << ':' << parsed.line << ':' << parsed.column << '\n';
                const std::vector<std::string> lines = splitLines(source);
                if (parsed.line > 0 && parsed.line <= lines.size()) {
                    const std::size_t width = std::to_string(parsed.line).size();
                    error << std::setw(static_cast<int>(width)) << "" << " |\n";
                    error << parsed.line << " | " << lines[parsed.line - 1] << '\n';
                    error << std::setw(static_cast<int>(width)) << "" << " | ";
                    for (std::size_t i = 1; i < parsed.column; ++i) {
                        error << ' ';
                    }
                    error << "^\n";
                }
            }
        }
        throw std::runtime_error(error.str());
    }

    return program;
}

std::string canonicalPath(const std::filesystem::path& path) {
    std::error_code error;
    std::filesystem::path absolute = std::filesystem::absolute(path, error);
    if (error) {
        absolute = path;
    }

    std::filesystem::path normalized = std::filesystem::weakly_canonical(absolute, error);
    if (error) {
        normalized = absolute.lexically_normal();
    }

    return normalized.string();
}

std::string sanitizeModuleName(std::string value) {
    for (char& ch : value) {
        if (ch == '\\' || ch == '/' || ch == '-' || ch == ' ' || ch == ':') {
            ch = '.';
        }
    }
    return value;
}

std::string moduleNameFromImport(const miko::ImportDecl& import, const std::string& resolvedPath) {
    if (!import.isStringPath()) {
        return import.path();
    }

    std::filesystem::path path(resolvedPath);
    path.replace_extension("");
    return sanitizeModuleName(path.string());
}

std::string defaultAliasForImport(const miko::ImportDecl& import, const std::string& moduleName) {
    if (!import.alias().empty()) {
        return import.alias();
    }

    if (!import.isStringPath()) {
        const std::size_t dot = moduleName.rfind('.');
        return dot == std::string::npos ? moduleName : moduleName.substr(dot + 1);
    }

    std::filesystem::path path(import.path());
    path.replace_extension("");
    return path.filename().string();
}

// Is this directory the standard library root, or just a directory called stdlib?
//
// A directory name is not an identity. Searching upward for anything named `stdlib` finds
// a project's own src/stdlib, vendor/stdlib, or a tests/stdlib fixture - and then every
// `import core.string` in that project resolves against the wrong tree with no diagnostic
// at all. This repository is not immune: tests/stdlib exists and shadows the real one for
// cases under tests/diff, which is why the search used to walk past the real root in
// exactly the place the test corpus lives.
//
// Every sentinel must be present, as a regular file. Two details here were settled by
// measurement, not by preference:
//
//   * "any one of them" does not work. The first version of this accepted any single
//     sentinel, and the decoy it was written to stop still won: a project with
//     src/stdlib/core/string.miko satisfies a core/string.miko sentinel by definition,
//     which is exactly the shape of the defect. A sentinel that the decoy naturally
//     provides cannot tell the decoy apart. Requiring the whole set means a directory is
//     accepted only if it looks like a *complete* core/, not a fragment of one.
//
//   * is_regular_file, not exists. A directory named collections.miko satisfies exists()
//     and then every import that reaches it fails on a path that cannot be opened - the
//     check would be decoration.
//
// The cost of requiring the set is brittleness, paid down deliberately: dropping one of
// these files from the real stdlib now breaks every import at once. That is loud and
// immediate - it fails the build and the whole test corpus, naming the missing file - as
// opposed to the silent wrong-answer this function exists to prevent. Adding a required
// sentinel is a deliberate act for the same reason.
//
// Limit, stated because the guard should be read for what it is: a project that ships a
// complete replica of core/ passes this check. No filename test can separate that from the
// real thing; telling them apart needs an identity marker inside the stdlib itself.
bool looksLikeStdlibRoot(const std::filesystem::path& candidate) {
    static const char* const sentinels[] = {
        "core/collections.miko",
        "core/string.miko",
    };
    for (const char* sentinel : sentinels) {
        std::error_code ignored;
        if (!std::filesystem::is_regular_file(candidate / sentinel, ignored)) {
            return false;
        }
    }
    return true;
}

std::filesystem::path findStdlibRoot(const std::filesystem::path& start) {
    std::filesystem::path cursor = start;
    if (!std::filesystem::is_directory(cursor)) {
        cursor = cursor.parent_path();
    }

    while (!cursor.empty()) {
        std::error_code ignored;
        const std::filesystem::path candidate = cursor / "stdlib";
        if (std::filesystem::is_directory(candidate, ignored) && looksLikeStdlibRoot(candidate)) {
            return candidate;
        }

        const std::filesystem::path parent = cursor.parent_path();
        if (parent == cursor) {
            break;
        }
        cursor = parent;
    }

    // No fallback to current_path() / "stdlib". That guess returns a path that usually
    // does not exist, so the failure surfaced much later as "cannot open <some deep file>"
    // and named a symptom three steps away from the cause. Whoever hit it had to reason
    // backwards from an unrelated path to learn that no stdlib had been found.
    throw std::runtime_error(
        "stdlib not found: miko needs a directory containing core/collections.miko and "
        "core/string.miko (searched upward from " + start.string() + ")");
}

std::string resolveImportPath(const miko::ImportDecl& import, const std::filesystem::path& importerPath) {
    if (import.isStringPath()) {
        return canonicalPath(importerPath.parent_path() / import.path());
    }

    auto dottedPath = [](const std::filesystem::path& root, const std::string& dotted) {
        std::filesystem::path path = root;
        std::stringstream segments(dotted);
        std::string segment;
        while (std::getline(segments, segment, '.')) {
            path /= segment;
        }
        path.replace_extension(".miko");
        return path;
    };

    std::filesystem::path path = dottedPath(findStdlibRoot(importerPath), import.path());
    std::error_code ignored;
    if (std::filesystem::exists(path, ignored)) {
        return canonicalPath(path);
    }

    std::stringstream segments(import.path());
    std::string packageName;
    std::getline(segments, packageName, '.');
    std::string rest;
    std::getline(segments, rest, '\0');

    std::filesystem::path packageRoot = findStdlibRoot(importerPath).parent_path() / "packages" / packageName;
    if (!rest.empty() && rest.front() == '.') {
        rest.erase(rest.begin());
    }

    if (!rest.empty()) {
        path = dottedPath(packageRoot / "src", rest);
    } else {
        path = packageRoot / "src" / "main.miko";
    }
    if (std::filesystem::exists(path, ignored)) {
        return canonicalPath(path);
    }

    if (!rest.empty()) {
        path = dottedPath(packageRoot, rest);
    } else {
        path = packageRoot / "main.miko";
    }
    if (std::filesystem::exists(path, ignored)) {
        return canonicalPath(path);
    }

    path = dottedPath(findStdlibRoot(importerPath), import.path());
    return canonicalPath(path);
}

std::string physicalFunctionName(const std::string& moduleName, const std::string& localName, bool isEntryModule) {
    if (isEntryModule) {
        return localName;
    }

    std::string prefix = moduleName;
    for (char& ch : prefix) {
        if (!std::isalnum(static_cast<unsigned char>(ch))) {
            ch = '_';
        }
    }
    return "__miko_" + prefix + "__" + localName;
}

std::string physicalStructName(const std::string& moduleName, const std::string& localName, bool isEntryModule) {
    if (isEntryModule) {
        return localName;
    }

    std::string prefix = moduleName;
    for (char& ch : prefix) {
        if (!std::isalnum(static_cast<unsigned char>(ch))) {
            ch = '_';
        }
    }
    return "__miko_" + prefix + "__" + localName;
}

std::string trimCopy(const std::string& value) {
    std::size_t begin = 0;
    while (begin < value.size() && std::isspace(static_cast<unsigned char>(value[begin]))) {
        ++begin;
    }

    std::size_t end = value.size();
    while (end > begin && std::isspace(static_cast<unsigned char>(value[end - 1]))) {
        --end;
    }

    return value.substr(begin, end - begin);
}

std::string rewriteTypeName(
    const std::string& typeName,
    const std::unordered_map<std::string, std::string>& localStructs,
    const std::unordered_map<std::string, ImportNamespace>& namespaces,
    const miko::SourceLocation& location) {
    if (typeName.empty()) {
        return typeName;
    }

    if (typeName.size() >= 5 && typeName.front() == '[' && typeName.back() == ']') {
        const std::string inner = typeName.substr(1, typeName.size() - 2);
        const std::size_t separator = inner.rfind(';');
        if (separator == std::string::npos) {
            return typeName;
        }

        const std::string element = trimCopy(inner.substr(0, separator));
        const std::string length = trimCopy(inner.substr(separator + 1));
        return "[" + rewriteTypeName(element, localStructs, namespaces, location) + "; " + length + "]";
    }

    if (typeName.size() >= 5 && typeName.compare(0, 4, "vec<") == 0 && typeName.back() == '>') {
        const std::string element = typeName.substr(4, typeName.size() - 5);
        return "vec<" + rewriteTypeName(element, localStructs, namespaces, location) + ">";
    }

    const auto localIt = localStructs.find(typeName);
    if (localIt != localStructs.end()) {
        return localIt->second;
    }

    const std::size_t dot = typeName.find('.');
    if (dot == std::string::npos) {
        return typeName;
    }

    const std::string alias = typeName.substr(0, dot);
    const std::string exportedName = typeName.substr(dot + 1);
    const auto namespaceIt = namespaces.find(alias);
    if (namespaceIt == namespaces.end()) {
        return typeName;
    }

    const auto exportIt = namespaceIt->second.structExports.find(exportedName);
    if (exportIt != namespaceIt->second.structExports.end()) {
        return exportIt->second;
    }

    const auto enumExportIt = namespaceIt->second.enumExports.find(exportedName);
    if (enumExportIt != namespaceIt->second.enumExports.end()) {
        return enumExportIt->second;
    }

    throw std::runtime_error(location.file + ":" + std::to_string(location.line) + ":" + std::to_string(location.column)
                             + ": module alias '" + alias + "' does not export struct '" + exportedName + "'");
}

std::vector<miko::StmtPtr>& mutableStatements(miko::BlockStmt& block) {
    return const_cast<std::vector<miko::StmtPtr>&>(block.statements());
}

miko::Expr& mutableExpr(const miko::Expr& expression) {
    return const_cast<miko::Expr&>(expression);
}

miko::Stmt& mutableStmt(const miko::Stmt& statement) {
    return const_cast<miko::Stmt&>(statement);
}

using LocalEnumMap = std::unordered_map<std::string, std::string>;

void rewriteExpr(
    miko::Expr& expression,
    const std::unordered_map<std::string, std::string>& localFunctions,
    const std::unordered_map<std::string, std::string>& localStructs,
    const LocalEnumMap& localEnums,
    const std::unordered_map<std::string, ImportNamespace>& namespaces);

void rewriteStmt(
    miko::Stmt& statement,
    const std::unordered_map<std::string, std::string>& localFunctions,
    const std::unordered_map<std::string, std::string>& localStructs,
    const LocalEnumMap& localEnums,
    const std::unordered_map<std::string, ImportNamespace>& namespaces);

void rewriteBlock(
    miko::BlockStmt& block,
    const std::unordered_map<std::string, std::string>& localFunctions,
    const std::unordered_map<std::string, std::string>& localStructs,
    const LocalEnumMap& localEnums,
    const std::unordered_map<std::string, ImportNamespace>& namespaces) {
    for (auto& statement : mutableStatements(block)) {
        rewriteStmt(*statement, localFunctions, localStructs, localEnums, namespaces);
    }
}

void rewriteQualifiedCall(
    miko::CallExpr& call,
    const std::unordered_map<std::string, ImportNamespace>& namespaces) {
    const std::string& callee = call.callee();
    const std::size_t dot = callee.find('.');
    if (dot == std::string::npos) {
        return;
    }

    const std::string alias = callee.substr(0, dot);
    const std::string exportedName = callee.substr(dot + 1);
    const auto namespaceIt = namespaces.find(alias);
    if (namespaceIt == namespaces.end()) {
        return;
    }

    const auto exportIt = namespaceIt->second.exports.find(exportedName);
    if (exportIt == namespaceIt->second.exports.end()) {
        const miko::SourceLocation& location = call.location();
        throw std::runtime_error(location.file + ":" + std::to_string(location.line) + ":" + std::to_string(location.column)
                                 + ": module alias '" + alias + "' does not export function '" + exportedName + "'");
    }

    call.setCallee(exportIt->second);
}

void rewriteExpr(
    miko::Expr& expression,
    const std::unordered_map<std::string, std::string>& localFunctions,
    const std::unordered_map<std::string, std::string>& localStructs,
    const LocalEnumMap& localEnums,
    const std::unordered_map<std::string, ImportNamespace>& namespaces) {
    if (auto* variable = dynamic_cast<miko::VariableExpr*>(&expression)) {
        const std::string& name = variable->name();
        const std::size_t separator = name.find("::");
        if (separator != std::string::npos) {
            const std::string enumName = name.substr(0, separator);
            const auto localIt = localEnums.find(enumName);
            if (localIt != localEnums.end()) {
                variable->setName(localIt->second + name.substr(separator));
                return;
            }
            // Module-qualified member reference: `alias.Enum::Member`.
            const std::size_t dot = enumName.find('.');
            if (dot != std::string::npos) {
                const std::string alias = enumName.substr(0, dot);
                const std::string exportedName = enumName.substr(dot + 1);
                const auto namespaceIt = namespaces.find(alias);
                if (namespaceIt != namespaces.end()) {
                    const auto enumExportIt = namespaceIt->second.enumExports.find(exportedName);
                    if (enumExportIt != namespaceIt->second.enumExports.end()) {
                        variable->setName(enumExportIt->second + name.substr(separator));
                    }
                }
            }
        }
        return;
    }

    if (auto* call = dynamic_cast<miko::CallExpr*>(&expression)) {
        rewriteQualifiedCall(*call, namespaces);
        if (call->callee().find('.') == std::string::npos) {
            const auto localIt = localFunctions.find(call->callee());
            if (localIt != localFunctions.end()) {
                call->setCallee(localIt->second);
            }
        }
        for (auto& argument : call->arguments()) {
            rewriteExpr(*argument, localFunctions, localStructs, localEnums, namespaces);
        }
        return;
    }

    if (auto* binary = dynamic_cast<miko::BinaryExpr*>(&expression)) {
        rewriteExpr(mutableExpr(binary->left()), localFunctions, localStructs, localEnums, namespaces);
        rewriteExpr(mutableExpr(binary->right()), localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* unary = dynamic_cast<miko::UnaryExpr*>(&expression)) {
        rewriteExpr(mutableExpr(unary->operand()), localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* array = dynamic_cast<miko::ArrayExpr*>(&expression)) {
        for (const auto& element : array->elements()) {
            rewriteExpr(*element, localFunctions, localStructs, localEnums, namespaces);
        }
        return;
    }

    if (auto* index = dynamic_cast<miko::IndexExpr*>(&expression)) {
        rewriteExpr(mutableExpr(index->target()), localFunctions, localStructs, localEnums, namespaces);
        rewriteExpr(mutableExpr(index->index()), localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* field = dynamic_cast<miko::FieldAccessExpr*>(&expression)) {
        rewriteExpr(mutableExpr(field->target()), localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* literal = dynamic_cast<miko::StructLiteralExpr*>(&expression)) {
        auto localIt = localStructs.find(literal->typeName());
        if (localIt != localStructs.end()) {
            literal->setTypeName(localIt->second);
        } else {
            const std::string& typeName = literal->typeName();
            const std::size_t dot = typeName.find('.');
            if (dot != std::string::npos) {
                const std::string alias = typeName.substr(0, dot);
                const std::string exportedName = typeName.substr(dot + 1);
                const auto namespaceIt = namespaces.find(alias);
                if (namespaceIt != namespaces.end()) {
                    const auto exportIt = namespaceIt->second.structExports.find(exportedName);
                    if (exportIt == namespaceIt->second.structExports.end()) {
                        const miko::SourceLocation& location = literal->location();
                        throw std::runtime_error(location.file + ":" + std::to_string(location.line) + ":" + std::to_string(location.column)
                                                 + ": module alias '" + alias + "' does not export struct '" + exportedName + "'");
                    }
                    literal->setTypeName(exportIt->second);
                }
            }
        }

        for (auto& field : literal->fields()) {
            rewriteExpr(*field.second, localFunctions, localStructs, localEnums, namespaces);
        }
    }
}

void rewriteStmt(
    miko::Stmt& statement,
    const std::unordered_map<std::string, std::string>& localFunctions,
    const std::unordered_map<std::string, std::string>& localStructs,
    const LocalEnumMap& localEnums,
    const std::unordered_map<std::string, ImportNamespace>& namespaces) {
    if (auto* let = dynamic_cast<miko::LetStmt*>(&statement)) {
        if (!let->explicitType().empty()) {
            let->setExplicitType(rewriteTypeName(let->explicitType(), localStructs, namespaces, let->location()));
        }
        if (const miko::Expr* initializer = let->initializer()) {
            rewriteExpr(mutableExpr(*initializer), localFunctions, localStructs, localEnums, namespaces);
        }
        return;
    }

    if (auto* assign = dynamic_cast<miko::AssignStmt*>(&statement)) {
        rewriteExpr(mutableExpr(assign->value()), localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* assign = dynamic_cast<miko::IndexAssignStmt*>(&statement)) {
        rewriteExpr(mutableExpr(assign->index()), localFunctions, localStructs, localEnums, namespaces);
        rewriteExpr(mutableExpr(assign->value()), localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* returnStmt = dynamic_cast<miko::ReturnStmt*>(&statement)) {
        if (const miko::Expr* value = returnStmt->value()) {
            rewriteExpr(mutableExpr(*value), localFunctions, localStructs, localEnums, namespaces);
        }
        return;
    }

    if (auto* exprStmt = dynamic_cast<miko::ExprStmt*>(&statement)) {
        rewriteExpr(mutableExpr(exprStmt->expression()), localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* block = dynamic_cast<miko::BlockStmt*>(&statement)) {
        rewriteBlock(*block, localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* ifStmt = dynamic_cast<miko::IfStmt*>(&statement)) {
        rewriteExpr(mutableExpr(ifStmt->condition()), localFunctions, localStructs, localEnums, namespaces);
        rewriteBlock(const_cast<miko::BlockStmt&>(ifStmt->thenBlock()), localFunctions, localStructs, localEnums, namespaces);
        if (const miko::BlockStmt* elseBlock = ifStmt->elseBlock()) {
            rewriteBlock(const_cast<miko::BlockStmt&>(*elseBlock), localFunctions, localStructs, localEnums, namespaces);
        }
        return;
    }

    if (auto* whileStmt = dynamic_cast<miko::WhileStmt*>(&statement)) {
        rewriteExpr(mutableExpr(whileStmt->condition()), localFunctions, localStructs, localEnums, namespaces);
        rewriteBlock(const_cast<miko::BlockStmt&>(whileStmt->body()), localFunctions, localStructs, localEnums, namespaces);
        return;
    }

    if (auto* forStmt = dynamic_cast<miko::ForStmt*>(&statement)) {
        if (const miko::Stmt* initializer = forStmt->initializer()) {
            rewriteStmt(mutableStmt(*initializer), localFunctions, localStructs, localEnums, namespaces);
        }
        if (const miko::Expr* condition = forStmt->condition()) {
            rewriteExpr(mutableExpr(*condition), localFunctions, localStructs, localEnums, namespaces);
        }
        if (const miko::Stmt* increment = forStmt->increment()) {
            rewriteStmt(mutableStmt(*increment), localFunctions, localStructs, localEnums, namespaces);
        }
        rewriteBlock(const_cast<miko::BlockStmt&>(forStmt->body()), localFunctions, localStructs, localEnums, namespaces);
    }
}

void rewriteModuleDeclarations(
    std::vector<std::unique_ptr<miko::StructDecl>>& structs,
    std::vector<std::unique_ptr<miko::EnumDecl>>& enums,
    std::vector<std::unique_ptr<miko::FunctionDecl>>& functions,
    const std::string& moduleName,
    bool isEntryModule,
    const std::unordered_map<std::string, ImportNamespace>& namespaces) {
    std::unordered_map<std::string, std::string> localStructs;
    for (const auto& structure : structs) {
        localStructs[structure->name()] = physicalStructName(moduleName, structure->name(), isEntryModule);
    }

    LocalEnumMap localEnums;
    for (const auto& enumeration : enums) {
        localEnums[enumeration->name()] = physicalStructName(moduleName, enumeration->name(), isEntryModule);
    }

    for (auto& structure : structs) {
        for (miko::Parameter& field : structure->fields()) {
            field.setType(rewriteTypeName(field.type(), localStructs, namespaces, structure->location()));
        }
        structure->setName(localStructs[structure->name()]);
    }

    for (auto& enumeration : enums) {
        enumeration->setName(localEnums[enumeration->name()]);
    }

    std::unordered_map<std::string, std::string> localFunctions;
    for (const auto& function : functions) {
        localFunctions[function->name()] = physicalFunctionName(moduleName, function->name(), isEntryModule);
    }

    for (auto& function : functions) {
        for (miko::Parameter& parameter : function->parameters()) {
            parameter.setType(rewriteTypeName(parameter.type(), localStructs, namespaces, function->location()));
        }
        if (!function->returnType().empty()) {
            function->setReturnType(rewriteTypeName(function->returnType(), localStructs, namespaces, function->location()));
        }
    }

    for (auto& function : functions) {
        rewriteBlock(function->body(), localFunctions, localStructs, localEnums, namespaces);
        function->setName(localFunctions[function->name()]);
    }
}

std::string moduleNameForEntry(const std::string& path) {
    std::filesystem::path modulePath(path);
    modulePath.replace_extension("");
    return sanitizeModuleName(modulePath.filename().string());
}

ModuleInfo loadProgramRecursive(
    const std::string& path,
    std::vector<std::unique_ptr<miko::StructDecl>>& structs,
    std::vector<std::unique_ptr<miko::EnumDecl>>& enums,
    std::vector<std::unique_ptr<miko::FunctionDecl>>& functions,
    std::vector<std::unique_ptr<miko::GlobalDecl>>& globals,
    std::unordered_map<std::string, std::string>& sources,
    std::unordered_set<std::string>& loading,
    std::unordered_map<std::string, ModuleInfo>& loadedModules,
    bool isEntryModule,
    const std::string& requestedModuleName);

ImportNamespace loadImportNamespace(
    const miko::ImportDecl& import,
    const std::string& importerPath,
    std::vector<std::unique_ptr<miko::StructDecl>>& structs,
    std::vector<std::unique_ptr<miko::EnumDecl>>& enums,
    std::vector<std::unique_ptr<miko::FunctionDecl>>& functions,
    std::vector<std::unique_ptr<miko::GlobalDecl>>& globals,
    std::unordered_map<std::string, std::string>& sources,
    std::unordered_set<std::string>& loading,
    std::unordered_map<std::string, ModuleInfo>& loadedModules) {
    const std::string resolvedPath = resolveImportPath(import, importerPath);
    const std::string moduleName = moduleNameFromImport(import, resolvedPath);
    ModuleInfo module = loadProgramRecursive(resolvedPath, structs, enums, functions, globals, sources, loading, loadedModules, false, moduleName);
    return ImportNamespace{module.moduleName, module.exports, module.structExports, module.enumExports};
}

ModuleInfo loadProgramRecursive(
    const std::string& path,
    std::vector<std::unique_ptr<miko::StructDecl>>& structs,
    std::vector<std::unique_ptr<miko::EnumDecl>>& enums,
    std::vector<std::unique_ptr<miko::FunctionDecl>>& functions,
    std::vector<std::unique_ptr<miko::GlobalDecl>>& globals,
    std::unordered_map<std::string, std::string>& sources,
    std::unordered_set<std::string>& loading,
    std::unordered_map<std::string, ModuleInfo>& loadedModules,
    bool isEntryModule,
    const std::string& requestedModuleName) {
    const std::string canonical = canonicalPath(path);
    const auto loaded = loadedModules.find(canonical);
    if (loaded != loadedModules.end()) {
        return loaded->second;
    }
    if (loading.find(canonical) != loading.end()) {
        throw std::runtime_error("cyclic import involving " + canonical);
    }

    loading.insert(canonical);
    const std::string source = readFile(canonical);
    sources[canonical] = source;
    std::unique_ptr<miko::Program> parsed = parseProgramOrThrow(canonical, source);

    std::unordered_map<std::string, ImportNamespace> namespaces;
    for (const auto& import : parsed->imports()) {
        ImportNamespace imported = loadImportNamespace(*import, canonical, structs, enums, functions, globals, sources, loading, loadedModules);
        const std::string alias = defaultAliasForImport(*import, imported.moduleName);
        if (namespaces.find(alias) != namespaces.end()) {
            const miko::SourceLocation& location = import->location();
            throw std::runtime_error(location.file + ":" + std::to_string(location.line) + ":" + std::to_string(location.column)
                                     + ": duplicate import alias '" + alias + "'");
        }
        namespaces[alias] = std::move(imported);
    }

    const std::string moduleName = requestedModuleName.empty() ? moduleNameForEntry(canonical) : requestedModuleName;
    ModuleInfo info;
    info.path = canonical;
    info.moduleName = moduleName;

    std::unordered_map<std::string, std::string> exports;
    std::unordered_map<std::string, std::string> structExports;
    std::unordered_map<std::string, std::string> enumExports;
    for (const auto& structure : parsed->structs()) {
        if (isEntryModule || structure->isPublic()) {
            structExports[structure->name()] = physicalStructName(moduleName, structure->name(), isEntryModule);
        }
    }

    for (const auto& enumeration : parsed->enums()) {
        if (isEntryModule || enumeration->isPublic()) {
            enumExports[enumeration->name()] = physicalStructName(moduleName, enumeration->name(), isEntryModule);
        }
    }

    for (const auto& function : parsed->functions()) {
        if (isEntryModule || function->isPublic()) {
            exports[function->name()] = physicalFunctionName(moduleName, function->name(), isEntryModule);
        }
    }

    std::vector<std::unique_ptr<miko::StructDecl>> localStructs = parsed->takeStructs();
    std::vector<std::unique_ptr<miko::EnumDecl>> localEnums = parsed->takeEnums();
    std::vector<std::unique_ptr<miko::FunctionDecl>> localFunctions = parsed->takeFunctions();
    std::vector<std::unique_ptr<miko::GlobalDecl>> localGlobals = parsed->takeGlobals();
    rewriteModuleDeclarations(localStructs, localEnums, localFunctions, moduleName, isEntryModule, namespaces);
    info.exports = std::move(exports);
    info.structExports = std::move(structExports);
    info.enumExports = std::move(enumExports);

    for (auto& structure : localStructs) {
        structure->setPublic(true);
        structs.push_back(std::move(structure));
    }

    for (auto& enumeration : localEnums) {
        enumeration->setPublic(true);
        enums.push_back(std::move(enumeration));
    }

    for (auto& function : localFunctions) {
        function->setPublic(true);
        functions.push_back(std::move(function));
    }

    for (auto& global : localGlobals) {
        globals.push_back(std::move(global));
    }

    loading.erase(canonical);
    loadedModules[canonical] = info;
    return info;
}

LoadedProgram loadProgramWithImports(const std::string& inputPath, bool injectRuntimeFunctions = false) {
    std::vector<std::unique_ptr<miko::StructDecl>> structs;
    std::vector<std::unique_ptr<miko::EnumDecl>> enums;
    std::vector<std::unique_ptr<miko::FunctionDecl>> functions;
    std::vector<std::unique_ptr<miko::GlobalDecl>> globals;
    std::unordered_map<std::string, std::string> sources;
    std::unordered_set<std::string> loading;
    std::unordered_map<std::string, ModuleInfo> loadedModules;

    // T95: the three migrated runtime functions are Miko source. Load them as
    // another entry module so their LLVM symbols stay bare (`miko_char_at`,
    // not `__miko_miko_runtime__miko_char_at`). The interpreter path does not
    // ask for this injection; only --compile needs the generated definitions.
    //
    // T123 adds compiler/miko_gc.miko, which now defines miko_slab_alloc. The list
    // is here rather than in a config file because it has to stay in step with the
    // same list in compiler/main_ll.miko's runtime_source_paths - a file the C++
    // frontend never reads. When one of the two gains a file and the other does
    // not, the symptom is `undefined symbol: <the function just moved>`, which is
    // exactly how this list was found to be missing the second entry.
    if (injectRuntimeFunctions) {
        const std::vector<std::string> runtimePaths = {
            "compiler/miko_runtime.miko",
            "compiler/miko_gc.miko",
        };
        for (const auto& runtimePath : runtimePaths) {
            loadProgramRecursive(canonicalPath(runtimePath), structs, enums, functions, globals,
                                 sources, loading, loadedModules, true, "");
        }
    }
    loadProgramRecursive(canonicalPath(inputPath), structs, enums, functions, globals, sources, loading, loadedModules, true, "");
    auto program = std::make_unique<miko::Program>(std::vector<std::unique_ptr<miko::ImportDecl>>{}, std::move(structs), std::move(enums), std::move(functions));
    for (auto& global : globals) {
        program->addGlobal(std::move(global));
    }
    return LoadedProgram{std::move(program), std::move(sources)};
}

bool analyzeOrPrintErrors(const miko::Program& program, const std::unordered_map<std::string, std::string>& sources) {
    miko::Sema sema;
    if (sema.analyze(program)) {
        return true;
    }

    printDiagnostics(std::cerr, sema.errors(), sources);
    return false;
}

std::string defaultOutputPath(const std::string& inputFile, const Options& options) {
    std::filesystem::path p(inputFile);
    if (options.emitIr) {
        p.replace_extension(".ll");
        return p.string();
    }
    if (options.emitObj) {
#ifdef _WIN32
        p.replace_extension(".obj");
#else
        p.replace_extension(".o");
#endif
        return p.string();
    }
    if (options.emitAsm) {
        p.replace_extension(".s");
        return p.string();
    }

#ifdef _WIN32
    p.replace_extension(".exe");
#else
    p.replace_extension("");
#endif
    return p.string();
}

// ---------------------------------------------------------------- miko --doctor
//
// Answers "what will this binary actually do on this machine", so a user can tell a
// misconfigured toolchain from a language problem without reading the build system.
//
// Exit codes follow the same contract as the rest of the project: 0 means the report was
// produced, 78 means a prerequisite is missing (EX_CONFIG), and 1 is never returned -
// this answers a question about the machine, not a verdict about a program.

namespace {

// Classify a linker from `clang -###` output.
//
// Kept as a free function over a string, with no process spawning, so it can be driven by
// synthetic input in a test. That matters: the real thing is a child process whose output
// this machine may produce differently, and a classifier only ever exercised against
// live output is untested on the inputs that break it.
//
// The output needs care before matching. clang prints the path with backslashes doubled
// (`"C:\\Program Files\\LLVM\\bin\\lld-link"`), and the executable arrives without its
// extension. Matching naively finds neither, which is how the first version of this
// reported "unknown" on a machine whose linker was lld-link.
std::string classifyLinker(std::string text) {
    // Undo the doubled backslashes so a path can be matched as written.
    std::string flat;
    flat.reserve(text.size());
    for (std::size_t i = 0; i < text.size(); ++i) {
        flat.push_back(text[i]);
        if (text[i] == '\\' && i + 1 < text.size() && text[i + 1] == '\\') {
            ++i;  // skip the duplicate, keep one
        }
    }
    // Order matters: lld-link contains "link", so the specific names are tested first.
    // Every name below is matched as a whole word against a path separator or quote,
    // because "link.exe" as a bare substring also matches "lld-link.exe".
    struct Candidate {
        const char* name;
        const char* label;
    };
    static const Candidate candidates[] = {
        {"lld-link", "lld-link"},
        {"ld64.lld", "ld64.lld"},
        {"ld.lld", "ld.lld"},
        {"wasm-ld", "wasm-ld"},
        {"link.exe", "link.exe (MSVC)"},
    };
    for (const auto& candidate : candidates) {
        std::size_t at = flat.find(candidate.name);
        while (at != std::string::npos) {
            // Accept only when the character before is a path separator or a quote, so a
            // name inside a longer file name does not count.
            bool boundary = true;
            if (at > 0) {
                const char before = flat[at - 1];
                boundary = (before == '\\' || before == '/' || before == '"' || before == ' ');
            }
            if (boundary) {
                return candidate.label;
            }
            at = flat.find(candidate.name, at + 1);
        }
    }
    return "unknown";
}

// Run a command and capture its combined stdout and stderr. Small on purpose: the project
// spawns processes in two other places and neither captures output, so this exists rather
// than being borrowed.
std::string runCaptured(const std::string& command, int& exitCode) {
    std::string output;
    exitCode = -1;
#ifdef _WIN32
    FILE* pipe = _popen(command.c_str(), "r");
#else
    FILE* pipe = popen(command.c_str(), "r");
#endif
    if (pipe == nullptr) {
        return output;
    }
    char buffer[512];
    while (std::fgets(buffer, sizeof(buffer), pipe) != nullptr) {
        output += buffer;
    }
#ifdef _WIN32
    exitCode = _pclose(pipe);
#else
    int status = pclose(pipe);
    exitCode = (status == -1) ? -1 : (status / 256);
#endif
    return output;
}

// What the runtime says about its own collector.
//
// Deliberately read from the shipped runtime header rather than compiled in. The compiler
// and the runtime are separate artefacts: a constant in the compiler would keep claiming
// whatever was true when it was built, and the first thing that changes here is the
// runtime. When the header does not answer, the report says so instead of guessing.
std::string describeGc(std::string& detail) {
    namespace fs = std::filesystem;
    const char* candidates[] = {
        "runtime/miko_runtime.h",
        "../runtime/miko_runtime.h",
    };
    fs::path found;
    for (const char* candidate : candidates) {
        if (fs::exists(candidate)) {
            found = candidate;
            break;
        }
    }
    if (found.empty()) {
        detail = "runtime/miko_runtime.h was not found beside this binary";
        return "unknown";
    }
    std::ifstream header(found);
    if (!header) {
        detail = "runtime/miko_runtime.h could not be read";
        return "unknown";
    }
    // Look for an explicit capability declaration. None exists yet, which is why the
    // answer below is derived from what the file contains rather than assumed.
    std::string line;
    while (std::getline(header, line)) {
        if (line.find("MIKO_GC_HAS_OBJECT_GRAPH") != std::string::npos) {
            detail = "declared by " + found.string();
            if (line.find("1") != std::string::npos) {
                return "object graph present";
            }
            return "no object graph (stack-only marking)";
        }
    }
    // No declaration. The honest answer names the file consulted and what its absence
    // means, and stops there.
    //
    // What used to sit in this string was "... (current implementation marks only thread
    // stacks)". That parenthetical was wrong twice over. It was an assertion about the
    // implementation made by a binary that reads a header and can see none of the
    // implementation - and the comment above it already said not to do that. And it stopped
    // being true: once the collector began rooting container headers, "marks only thread
    // stacks" described a collector that no longer existed, and said so with the same
    // confidence as before.
    //
    // Absence means one thing only: the runtime does not declare the capability. When it
    // does, this flips by itself. Until then the answer is the length of what was measured.
    detail = found.string() + " does not declare MIKO_GC_HAS_OBJECT_GRAPH";
    return "not declared by the runtime";
}

}  // namespace

int runDoctor(const Options& options) {
    // A seam for the classifier, so it can be driven by text instead of by whatever
    // linker this machine happens to have. Needed in practice, not only in theory: the
    // first version of this reported "unknown" on a machine whose linker was lld-link,
    // and being able to feed it the exact captured output is what located the fault.
    if (!options.doctorParseLinkerFile.empty()) {
        std::ifstream input(options.doctorParseLinkerFile);
        if (!input) {
            std::cout << "doctor: cannot read " << options.doctorParseLinkerFile << '\n';
            return 78;
        }
        std::stringstream buffer;
        buffer << input.rdbuf();
        std::cout << classifyLinker(buffer.str()) << '\n';
        return 0;
    }

    std::cout << "miko doctor\n";
    std::cout << "  version:  " << MIKO_VERSION << '\n';
    std::cout << "  target:   " << MIKO_BUILD_TARGET << "  (built for)\n";
#if MIKO_ENABLE_LLVM
    std::cout << "  llvm:     " << MIKO_BUILD_LLVM << "  (linked against)\n";
#else
    // No version at all, deliberately. Printing a number here would look like the version
    // check ran and passed, when in this build neither the version gate nor the link probe
    // executed - find_package(LLVM) is inside if(MIKO_ENABLE_LLVM), so it never ran. A
    // report must be the same length as what was actually verified.
    std::cout << "  llvm:     none - this build has no LLVM; version gate, link probe and "
                 "cpp-llvm/self-llvm backends do not apply\n";
#endif
    std::cout << "  cxx:      " << MIKO_BUILD_CXX << '\n';
    std::cout << "  commit:   " << MIKO_BUILD_COMMIT << '\n';

    // The link step's compiler. Ask the link script instead of re-implementing its search
    // order: two copies of "MIKO_CC, then PATH, then these directories" would drift, and
    // the one that drifted would be the one the user is asking about.
    std::string toolchain = "miko.toolchain";
    std::string linkScript;
    {
        namespace fs = std::filesystem;
        std::ifstream descriptor(toolchain);
        if (!descriptor) {
            descriptor.open("../miko.toolchain");
        }
        if (descriptor) {
            std::getline(descriptor, linkScript);
            while (!linkScript.empty() &&
                   (linkScript.back() == '\r' || linkScript.back() == '\n' || linkScript.back() == ' ')) {
                linkScript.pop_back();
            }
        }
    }

    std::string clangPath;
    int status = 0;
    if (linkScript.empty()) {
        std::cout << "  link:     miko.toolchain not found beside this binary\n";
    } else {
        std::string quoted = "\"" + linkScript + "\" --print-cc";
#ifdef _WIN32
        // A .bat needs cmd to run it, and the redirection of stderr is what makes a
        // missing script visible instead of silent.
        quoted = "cmd /c " + quoted + " 2>&1";
#endif
        std::string printed = runCaptured(quoted, status);
        while (!printed.empty() && (printed.back() == '\n' || printed.back() == '\r')) {
            printed.pop_back();
        }
        if (status == 0 && !printed.empty()) {
            clangPath = printed;
        }
        std::cout << "  link:     " << linkScript << " -> "
                  << (clangPath.empty() ? std::string("no compiler found") : clangPath) << '\n';
    }

    if (!clangPath.empty()) {
        int versionStatus = 0;
        std::string versionText = runCaptured("\"" + clangPath + "\" --version 2>&1", versionStatus);
        std::size_t newline = versionText.find('\n');
        std::string firstLine = versionText.substr(0, newline == std::string::npos ? versionText.size() : newline);
        if (!firstLine.empty() && firstLine.back() == '\r') {
            firstLine.pop_back();
        }
        std::cout << "  clang:    " << firstLine << '\n';

        // Which linker will clang drive. Asked, not guessed: miko-link.bat does not name a
        // linker, so the answer belongs to whatever clang this machine resolved.
        //
        // Two routes were tried and the third kept, because measurement rejected the first
        // two. Recorded because both look reasonable on paper:
        //
        //   clang -### + 2>&1           clang writes -### to stderr. _popen captures stdout,
        //                               and the appended 2>&1 does not help: _popen passes
        //                               the string to cmd /c, which strips the quotes around
        //                               "C:\Program Files\...", so the child never starts
        //                               and the answer looks like "no linker recognised".
        //
        //   drop the shell, _spawnv     correct in principle and it fixed the quoting, but
        //   + redirect to a file        the redirect itself is refused here: "echo hi >
        //                               file" from the same child exits 1 with "Access is
        //                               denied", while "clang --version" with no redirect
        //                               exits 0. The spawn was never the problem.
        //
        // So the answer is obtained from commands clang writes to stdout, through the pipe
        // that demonstrably works: -dumpmachine names the triple, --print-prog-name=<name>
        // reports the path clang itself would use for a given tool. Nothing is guessed from
        // the triple alone; the triple only decides which names are worth asking about, and
        // clang's own answer decides the rest.
        namespace fs = std::filesystem;
        int tripleStatus = 0;
        std::string triple = runCaptured("\"" + clangPath + "\" -dumpmachine 2>&1", tripleStatus);
        while (!triple.empty() && (triple.back() == '\n' || triple.back() == '\r' || triple.back() == ' ')) {
            triple.pop_back();
        }

        // Ordered by what clang prefers on each target. The last entry of each row is the
        // system linker, which clang falls back to when the bundled one is absent.
        std::vector<std::string> candidateNames;
        if (triple.find("windows") != std::string::npos) {
            candidateNames = {"lld-link", "link"};
        } else if (triple.find("darwin") != std::string::npos || triple.find("apple") != std::string::npos) {
            candidateNames = {"ld64.lld", "ld"};
        } else if (!triple.empty()) {
            candidateNames = {"ld.lld", "ld"};
        }

        std::string linker = "unknown";
        std::string linkerDetail;
        for (const auto& name : candidateNames) {
            int queryStatus = 0;
            std::string answer = runCaptured(
                "\"" + clangPath + "\" --print-prog-name=" + name + " 2>&1", queryStatus);
            while (!answer.empty() && (answer.back() == '\n' || answer.back() == '\r')) {
                answer.pop_back();
            }
            // clang echoes the bare name when it cannot resolve it, and a path when it can.
            // A path is only believed if the file is actually there, so this cannot report
            // a linker that is missing.
            //
            // The extension is absent from clang's answer: --print-prog-name=lld-link
            // prints "C:\Program Files\LLVM\bin\lld-link", while the file on disk is
            // lld-link.exe. Testing the string as given reports "no linker" on a machine
            // that has one, which is the same wrong answer in a new place, so the
            // platform's suffix is tried as well before concluding anything.
            std::string resolvedPath;
            if (!answer.empty() && answer != name) {
                if (fs::exists(answer)) {
                    resolvedPath = answer;
                }
#ifdef _WIN32
                else if (fs::exists(answer + ".exe")) {
                    resolvedPath = answer + ".exe";
                }
#endif
            }
            const bool resolved = !resolvedPath.empty();
            if (resolved) {
                linker = classifyLinker("\"" + resolvedPath + "\"");
                if (linker == "unknown") {
                    // The path resolved but the name is not one this build parses. Report
                    // what was found rather than pretending not to know.
                    linker = name;
                }
                linkerDetail = "asked clang, resolved to " + resolvedPath;
                break;
            }
        }
        if (linker == "unknown") {
            if (triple.empty()) {
                linkerDetail = "clang -dumpmachine produced nothing, so no linker could be asked about";
            } else {
                std::string tried;
                for (const auto& name : candidateNames) {
                    tried += (tried.empty() ? "" : ", ") + name;
                }
                linkerDetail = "clang resolved none of " + tried +
                               " to an existing file on target " + triple;
            }
        }
        std::cout << "  linker:   " << linker << '\n';
        if (!linkerDetail.empty()) {
            std::cout << "            " << linkerDetail << '\n';
        }
    }

    // Available backends. The interpreter always exists; the two LLVM backends depend on
    // what was built.
#if MIKO_ENABLE_LLVM
    std::cout << "  backends: interp, cpp-llvm";
#else
    std::cout << "  backends: interp  (built without LLVM: no cpp-llvm or self-llvm)";
#endif
    {
        namespace fs = std::filesystem;
        const bool haveSources = fs::exists("compiler") || fs::exists("../compiler");
        const bool haveSelf = fs::exists("dist/miko") || fs::exists("dist/miko.exe") ||
                              fs::exists("../dist/miko") || fs::exists("../dist/miko.exe");
#if MIKO_ENABLE_LLVM
        if (haveSources) {
            std::cout << ", self-llvm (sources present)";
        } else if (haveSelf) {
            std::cout << ", self-llvm (dist/miko present)";
        } else {
            std::cout << "\n            no self-llvm: neither compiler/ sources nor dist/miko found";
        }
#endif
    }
    std::cout << '\n';

    std::string gcDetail;
    const std::string gc = describeGc(gcDetail);
    std::cout << "  gc:       " << gc << '\n';
    // No "from " prefix here. Both shapes this receives are already complete: "declared by
    // <path>" and "<path> does not declare MIKO_GC_HAS_OBJECT_GRAPH". Prefixing them produced
    // "from declared by runtime/miko_runtime.h", which is what happens when a format string
    // is written for one of two cases.
    if (!gcDetail.empty()) {
        std::cout << "            " << gcDetail << '\n';
    }

    // 78 when the thing the user would hit first is missing, 0 otherwise. Never 1: this
    // reports, it does not judge.
    if (clangPath.empty()) {
        std::cout << "\nEX_CONFIG: no C compiler for the link step was found.\n";
        std::cout << "  set MIKO_CC to a clang, or put one on PATH.\n";
        return 78;
    }
    std::cout << "\nready: a C compiler for the link step is available.\n";
    return 0;
}

int run(const Options& options) {
    if (options.showHelp) {
        std::cout << kUsage;
        return 0;
    }

    if (options.showDoctor) {
        return runDoctor(options);
    }

    if (options.showVersion) {
        std::cout << "miko " << MIKO_VERSION;
#if MIKO_ENABLE_LLVM
        std::cout << " (LLVM enabled)";
#else
        std::cout << " (LLVM disabled)";
#endif
        std::cout << '\n';
        // Provenance, from the same values BUILDINFO is written from. A binary that
        // cannot say which target it was built for, which LLVM it links and which
        // commit it came from answers "is this the build I think it is" with silence,
        // and that question comes up precisely when something behaves differently.
        //
        // MIKO_BUILD_LLVM carries "(UNSUPPORTED)" when the build was configured with
        // MIKO_ALLOW_UNTESTED_LLVM. That marker belongs here rather than only in the
        // configure log: the log does not travel with the binary, and an untested LLVM
        // is exactly the case where someone later needs to know.
        std::cout << "target: " << MIKO_BUILD_TARGET
                  << "  llvm: " << MIKO_BUILD_LLVM
                  << "  cxx: " << MIKO_BUILD_CXX
                  << "  commit: " << MIKO_BUILD_COMMIT << '\n';
        return 0;
    }

    if (options.inputFile.empty()) {
        std::cerr << kUsage;
        return 1;
    }

    const std::string source = readFile(options.inputFile);

    if (options.debugTokens) {
        miko::Lexer lexer(options.inputFile, source);
        for (const miko::Token& token : lexer.lexAll()) {
            std::cout << miko::formatToken(token) << '\n';
            if (token.kind == miko::TokenKind::Invalid) {
                return 1;
            }
        }
        return 0;
    }

    if (options.debugAst) {
        const std::unique_ptr<miko::Program> program = parseProgramOrThrow(options.inputFile, source);
        program->dump(std::cout);
        return 0;
    }

    if (options.debugTypes) {
        LoadedProgram loaded = loadProgramWithImports(options.inputFile);
        miko::Sema sema;
        if (!sema.analyze(*loaded.program)) {
            printDiagnostics(std::cerr, sema.errors(), loaded.sources);
            return 1;
        }

        sema.dumpTypes(std::cout);
        return 0;
    }

    if (options.runProgram) {
        LoadedProgram loaded = loadProgramWithImports(options.inputFile);
        if (!analyzeOrPrintErrors(*loaded.program, loaded.sources)) {
            return 1;
        }

        miko::Interpreter interpreter(std::cout, options.programArgs);
        if (!interpreter.run(*loaded.program)) {
            for (const std::string& error : interpreter.errors()) {
                std::cerr << "error: " << error << '\n';
            }
            return 1;
        }

        return 0;
    }

    if (options.compile) {
#if MIKO_ENABLE_LLVM
        const int emitModeCount = (options.emitIr ? 1 : 0) + (options.emitObj ? 1 : 0) + (options.emitAsm ? 1 : 0);
        if (emitModeCount > 1) {
            std::cerr << "error: choose only one of --emit-ir, --emit-obj, or --emit-asm\n";
            return 1;
        }

        LoadedProgram loaded = loadProgramWithImports(options.inputFile, true);
        if (!analyzeOrPrintErrors(*loaded.program, loaded.sources)) {
            return 1;
        }

        miko::NativeCompileOptions compileOpts;
        compileOpts.inputPath = options.inputFile;
        compileOpts.outputPath = options.outputFile.empty() ? defaultOutputPath(options.inputFile, options) : options.outputFile;
        compileOpts.targetTriple = options.targetTriple;
        compileOpts.optLevel = options.optLevel;
        compileOpts.keepIr = options.keepIr;
        compileOpts.emitIr = options.emitIr;
        compileOpts.emitObj = options.emitObj;
        compileOpts.emitBc = false;
        compileOpts.emitAsm = options.emitAsm;
        compileOpts.clangPath = options.clangPath.empty() ? "clang" : options.clangPath;

        miko::NativeCompileResult result = miko::compileNativeExecutable(*loaded.program, compileOpts);

        if (!result.success) {
            for (const std::string& error : result.errors) {
                std::cerr << "error: " << error << '\n';
            }
            return 1;
        }

        std::cout << "compiled " << options.inputFile << " -> " << compileOpts.outputPath;
        if (!result.objPath.empty()) {
            std::cout << " (object: " << result.objPath << ")";
        }
        if (!result.asmPath.empty()) {
            std::cout << " (asm: " << result.asmPath << ")";
        }
        if (!result.irPath.empty()) {
            std::cout << " (ir: " << result.irPath << ")";
        }
        std::cout << '\n';
        return 0;
#else
        std::cerr << "error: --compile requires LLVM support. Rebuild with -DMIKO_ENABLE_LLVM=ON\n";
        return 1;
#endif
    }

    std::cerr << "error: no compilation stage selected yet. Try --compile, --run, --debug-tokens, --debug-ast, or --debug-types.\n";
    return 1;
}

} // namespace

int main(int argc, char** argv) {
    try {
        const std::vector<std::string> args(argv, argv + argc);
        return run(parseArgs(args));
    } catch (const std::exception& error) {
        const std::string message = error.what();
        if (message.rfind("error:", 0) == 0) {
            std::cerr << message;
            if (message.empty() || message.back() != '\n') {
                std::cerr << '\n';
            }
        } else {
            std::cerr << "error: " << message << '\n';
        }
        return 1;
    }
}
