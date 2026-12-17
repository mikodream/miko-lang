#include "miko/sema/Type.h"

#include <cctype>
#include <stdexcept>
#include <string_view>
#include <utility>
#include <vector>

namespace miko {

namespace {

std::string trim(std::string_view value) {
    std::size_t begin = 0;
    while (begin < value.size() && std::isspace(static_cast<unsigned char>(value[begin]))) {
        ++begin;
    }

    std::size_t end = value.size();
    while (end > begin && std::isspace(static_cast<unsigned char>(value[end - 1]))) {
        --end;
    }

    return std::string(value.substr(begin, end - begin));
}

} // namespace

Type::Type(TypeKind kind) : kind_(kind) {
}

Type::Type(Type elementType, std::size_t arrayLength)
    : kind_(TypeKind::Unknown),
      elementType_(std::make_unique<Type>(std::move(elementType))),
      arrayLength_(arrayLength) {
}

Type::Type(const Type& other)
    : kind_(other.kind_),
      elementType_(),
      arrayLength_(other.arrayLength_),
      structName_(other.structName_) {
    // T117f: copy the element chain with a loop, not by recursing into it.
    //
    // The recursive copy cost one frame per type level, and Type is passed BY VALUE
    // almost everywhere, so an 85-deep array type overflowed the stack on a copy
    // rather than on any of its own traversal. Measured with a pair of programs that
    // differ only in whether a `let` of that type exists: `struct Cell { a: <N-deep>; }`
    // alone passed at N=500, while the same struct plus `let c: Cell = ...;` died at
    // N=85. That is why the declared-type path stayed broken after fromName, name(),
    // resolveType and canImplicitlyConvert were made iterative: none of them copies.
    if (other.elementType_) {
        Type* tail = nullptr;
        const Type* source = other.elementType_.get();
        for (;;) {
            Type* node = new Type(source->kind_);
            node->arrayLength_ = source->arrayLength_;
            node->structName_ = source->structName_;
            if (tail == nullptr) {
                elementType_.reset(node);
            } else {
                tail->elementType_.reset(node);
            }
            tail = node;
            if (!source->elementType_) {
                break;
            }
            source = source->elementType_.get();
        }
    }
}

Type& Type::operator=(const Type& other) {
    if (this == &other) {
        return *this;
    }

    // Same loop as the copy constructor, via a temporary so a self-referential
    // assignment through a shared element cannot corrupt the chain mid-copy.
    Type copy(other);
    kind_ = copy.kind_;
    elementType_ = std::move(copy.elementType_);
    arrayLength_ = copy.arrayLength_;
    structName_ = std::move(copy.structName_);
    return *this;
}

// T117f: destroy the element chain iteratively.
//
// unique_ptr's destructor recurses into its pointee, so tearing down a deep array
// type cost one frame per level just as copying it did - and every Type is destroyed
// somewhere. The children are detached and released in a loop instead. Without this,
// the copy fix only moves the overflow from "let of a deep type" to "scope exit".
Type::~Type() {
    std::unique_ptr<Type> chain = std::move(elementType_);
    while (chain) {
        std::unique_ptr<Type> next = std::move(chain->elementType_);
        chain.reset();
        chain = std::move(next);
    }
}

TypeKind Type::kind() const {
    return kind_;
}

bool Type::isUnknown() const {
    return kind_ == TypeKind::Unknown && !isArray() && !isVec();
}

bool Type::isVoid() const {
    return kind_ == TypeKind::Void;
}

bool Type::isNumeric() const {
    return isInteger() || isFloat();
}

bool Type::isInteger() const {
    return kind_ == TypeKind::Byte || kind_ == TypeKind::Char || kind_ == TypeKind::I32 || kind_ == TypeKind::I64;
}

bool Type::isFloat() const {
    return kind_ == TypeKind::F32 || kind_ == TypeKind::F64;
}

bool Type::isArray() const {
    return elementType_ != nullptr && kind_ != TypeKind::Vec;
}

bool Type::isVec() const {
    return kind_ == TypeKind::Vec && elementType_ != nullptr;
}

bool Type::isEnum() const {
    return kind_ == TypeKind::Enum;
}

const Type& Type::elementType() const {
    if (!elementType_) {
        throw std::runtime_error("type is not an array");
    }
    return *elementType_;
}

std::size_t Type::arrayLength() const {
    return arrayLength_;
}

const std::string& Type::structName() const {
    return structName_;
}

std::string Type::name() const {
    // T117f: walk the element chain instead of recursing into it.
    //
    // This is the same shape as Type::fromName and it fails on the same input: a
    // deeply nested array type cost one frame per level, and name() is called for
    // every type a diagnostic or a --debug-types line mentions. The prefix is
    // accumulated outermost-first and the suffixes are appended innermost-first,
    // which is the order the recursive version produced.
    std::string prefix;
    std::vector<std::string> suffixes;
    const Type* cursor = this;
    while (cursor->isVec() || cursor->isArray()) {
        if (cursor->isVec()) {
            prefix += "vec<";
            suffixes.push_back(">");
            cursor = cursor->elementType_.get();
            continue;
        }
        prefix += "[";
        suffixes.push_back("; " + std::to_string(cursor->arrayLength_) + "]");
        cursor = cursor->elementType_.get();
    }
    if (!suffixes.empty()) {
        std::string result = std::move(prefix);
        result += cursor->nameAtom();
        for (std::size_t index = suffixes.size(); index-- > 0;) {
            result += suffixes[index];
        }
        return result;
    }

    return nameAtom();
}

std::string Type::nameAtom() const {
    if (kind_ == TypeKind::Struct || kind_ == TypeKind::Enum) {
        return structName_;
    }

    switch (kind_) {
    case TypeKind::Unknown:
        return "unknown";
    case TypeKind::Void:
        return "void";
    case TypeKind::Byte:
        return "byte";
    case TypeKind::Char:
        return "char";
    case TypeKind::I32:
        return "i32";
    case TypeKind::I64:
        return "i64";
    case TypeKind::F32:
        return "f32";
    case TypeKind::F64:
        return "f64";
    case TypeKind::Bool:
        return "bool";
    case TypeKind::String:
        return "string";
    case TypeKind::Ptr:
        return "ptr";
    case TypeKind::Struct:
    case TypeKind::Enum:
        return structName_;
    case TypeKind::Vec:
        return elementType_ ? "vec<" + elementType_->name() + ">" : "vec<?>";
    }

    return "unknown";
}

Type Type::unknown() {
    return Type(TypeKind::Unknown);
}

Type Type::voidType() {
    return Type(TypeKind::Void);
}

Type Type::arrayOf(Type elementType, std::size_t arrayLength) {
    return Type(std::move(elementType), arrayLength);
}

Type Type::vecOf(Type elementType) {
    Type result(TypeKind::Vec);
    result.elementType_ = std::make_unique<Type>(std::move(elementType));
    return result;
}

Type Type::structOf(std::string name) {
    Type result(TypeKind::Struct);
    result.structName_ = std::move(name);
    return result;
}

Type Type::enumOf(std::string name) {
    Type result(TypeKind::Enum);
    result.structName_ = std::move(name);
    return result;
}

Type Type::fromName(const std::string& name) {
    // T117f: nested array types are unwrapped with a loop, not by recursion.
    //
    // `[[[i32; 1]; 1]; 1]` used to cost one frame per level (this function recursing
    // on its own substring), so an 85-deep array type killed the process with
    // STATUS_STACK_OVERFLOW while merely DECLARING it - no access expression
    // involved. Measured with `struct Cell { a: <85-deep type>; }` and no `.a` at
    // all. That is why the mixed shape stopped at 84 after the access spine was
    // flattened: its spine was fixed and its element type was not.
    //
    // Each level wraps the type built so far, so the wrap ORDER has to be recorded
    // and replayed outermost-last: `[X; 1]` means "one X", i.e. the innermost bracket
    // is the deepest element type.
    // `trim` returns a std::string by value, so a view of its result would dangle
    // on the next iteration. The trimmed text is kept in a vector that never
    // reallocates its strings' contents (only the string objects move), and the view
    // is taken from the stored copy.
    std::string_view current(name);
    std::vector<std::string> trimmed;
    struct Wrapper {
        bool isVec;
        std::size_t length;
    };
    std::vector<Wrapper> wrappers;

    for (;;) {
        if (current.size() >= 5 && current.compare(0, 4, "vec<") == 0 && current.back() == '>') {
            wrappers.push_back({true, 0});
            current = current.substr(4, current.size() - 5);
            continue;
        }

        if (current.size() >= 5 && current.front() == '[' && current.back() == ']') {
            const std::string_view inner(current.data() + 1, current.size() - 2);
            const std::size_t separator = inner.rfind(';');
            if (separator == std::string_view::npos) {
                return Type::unknown();
            }
            try {
                const std::size_t length = static_cast<std::size_t>(std::stoull(trim(inner.substr(separator + 1))));
                wrappers.push_back({false, length});
            } catch (...) {
                return Type::unknown();
            }
            trimmed.push_back(trim(inner.substr(0, separator)));
            current = trimmed.back();
            continue;
        }
        break;
    }

    Type type = Type::fromNameAtom(std::string(current));
    for (std::size_t index = wrappers.size(); index-- > 0;) {
        if (type.isUnknown()) {
            return Type::unknown();
        }
        type = wrappers[index].isVec ? Type::vecOf(std::move(type))
                                     : Type::arrayOf(std::move(type), wrappers[index].length);
    }
    return type;
}

Type Type::fromNameAtom(const std::string& name) {

    if (name == "void") {
        return Type(TypeKind::Void);
    }
    if (name == "byte" || name == "u8") {
        return Type(TypeKind::Byte);
    }
    if (name == "char") {
        return Type(TypeKind::Char);
    }
    if (name == "i32" || name == "int") {
        return Type(TypeKind::I32);
    }
    if (name == "i64" || name == "long") {
        return Type(TypeKind::I64);
    }
    if (name == "f32" || name == "float") {
        return Type(TypeKind::F32);
    }
    if (name == "f64" || name == "double") {
        return Type(TypeKind::F64);
    }
    if (name == "bool") {
        return Type(TypeKind::Bool);
    }
    if (name == "string") {
        return Type(TypeKind::String);
    }
    // `ptr` is a raw address: no implicit conversion in either direction with a
    // number, a bool, a char or a string. Named here so the type exists; the
    // refusal side needs no entry because canImplicitlyConvert enumerates the
    // conversions it permits and falls through to `return false` for the rest.
    if (name == "ptr") {
        return Type(TypeKind::Ptr);
    }

    return Type::structOf(name);
}

bool canImplicitlyConvert(Type from, Type to) {
    // T117f: the element chain is unwrapped by a loop instead of by recursion.
    //
    // This was the last remaining per-level frame on the declared-type path. Once
    // Type::fromName, Type::name() and Sema::resolveType were iterative, an 85-deep
    // array type STILL overflowed the stack in --debug-types (and not in --debug-ast),
    // because initialising a variable of that type compares its element types
    // level by level. Same defect, one more place; recorded because the layer list is
    // completed by measurement, not by grep.
    //
    // Semantics are unchanged: each level must agree on the wrapper kind (and, for
    // arrays, the length), and the leaf comparison decides the rest.
    for (;;) {
        if (from == to) {
            return true;
        }

        // An unknown type means type inference already failed (or was deferred,
        // e.g. `vec_new()`); don't pile a second error on top of it.
        if (from.isUnknown() || to.isUnknown()) {
            return true;
        }

        if (from.isVec() || to.isVec()) {
            if (!(from.isVec() && to.isVec())) {
                return false;
            }
            from = from.elementType();
            to = to.elementType();
            continue;
        }

        if (from.isArray() || to.isArray()) {
            if (!(from.isArray() && to.isArray()) || from.arrayLength() != to.arrayLength()) {
                return false;
            }
            from = from.elementType();
            to = to.elementType();
            continue;
        }
        break;
    }

    if (from.kind() == TypeKind::Struct || to.kind() == TypeKind::Struct) {
        return from.kind() == TypeKind::Struct && to.kind() == TypeKind::Struct && from.structName() == to.structName();
    }

    if (from.isEnum() || to.isEnum()) {
        return from.isEnum() && to.isEnum() && from.structName() == to.structName();
    }

    if (from.kind() == TypeKind::Bool && (to.kind() == TypeKind::Byte || to.kind() == TypeKind::Char || to.kind() == TypeKind::I32)) {
        return true;
    }

    if ((from.kind() == TypeKind::Byte || from.kind() == TypeKind::Char) && (to.kind() == TypeKind::I32 || to.kind() == TypeKind::I64 || to.kind() == TypeKind::F32 || to.kind() == TypeKind::F64)) {
        return true;
    }

    if (from.kind() == TypeKind::I32 && (to.kind() == TypeKind::I64 || to.kind() == TypeKind::F32 || to.kind() == TypeKind::F64)) {
        return true;
    }

    if (from.kind() == TypeKind::I64 && to.kind() == TypeKind::F64) {
        return true;
    }

    if (from.kind() == TypeKind::F32 && to.kind() == TypeKind::F64) {
        return true;
    }

    if (from.isNumeric() && to.kind() == TypeKind::Bool) {
        return true;
    }

    return false;
}

Type commonType(Type left, Type right) {
    if (left.isUnknown()) {
        return right;
    }

    if (right.isUnknown()) {
        return left;
    }

    if (left.isArray() || right.isArray() || left.isVec() || right.isVec()
        || left.kind() == TypeKind::Struct || right.kind() == TypeKind::Struct
        || left.isEnum() || right.isEnum()
        || !left.isNumeric() || !right.isNumeric()) {
        return Type::unknown();
    }

    if (left == right) {
        return left;
    }

    if (left.kind() == TypeKind::F64 || right.kind() == TypeKind::F64) {
        return Type(TypeKind::F64);
    }

    if (left.kind() == TypeKind::F32 || right.kind() == TypeKind::F32) {
        return Type(TypeKind::F32);
    }

    if (left.kind() == TypeKind::I64 || right.kind() == TypeKind::I64) {
        return Type(TypeKind::I64);
    }

    if (left.kind() == TypeKind::I32 || right.kind() == TypeKind::I32) {
        return Type(TypeKind::I32);
    }

    return Type(TypeKind::I32);
}

bool operator==(const Type& left, const Type& right) {
    // T117f: compare element chains with a loop.
    //
    // Two separate reasons, both fatal on a deep type:
    //  - the parameters were BY VALUE, so a single comparison copied the whole
    //    chain, and a comparison happens once per level of every loop above it;
    //  - the body recursed on elementType().
    // Taking const& removes the copies without changing any call site (all of them
    // pass lvalues or temporaries).
    const Type* a = &left;
    const Type* b = &right;
    for (;;) {
        if (a == b) {
            return true;
        }
        if (a->isVec() || b->isVec()) {
            if (!(a->isVec() && b->isVec())) {
                return false;
            }
            a = &a->elementType();
            b = &b->elementType();
            continue;
        }
        if (a->isArray() || b->isArray()) {
            if (!(a->isArray() && b->isArray()) || a->arrayLength() != b->arrayLength()) {
                return false;
            }
            a = &a->elementType();
            b = &b->elementType();
            continue;
        }
        break;
    }

    if (a->kind() == TypeKind::Struct || b->kind() == TypeKind::Struct
        || a->isEnum() || b->isEnum()) {
        const bool bothStruct = a->kind() == TypeKind::Struct && b->kind() == TypeKind::Struct;
        const bool bothEnum = a->isEnum() && b->isEnum();
        return (bothStruct || bothEnum) && a->structName() == b->structName();
    }

    return a->kind() == b->kind();
}

bool operator!=(const Type& left, const Type& right) {
    return !(left == right);
}

} // namespace miko
