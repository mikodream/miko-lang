#pragma once

#include <string>
#include <memory>

namespace miko {

enum class TypeKind {
    Unknown,
    Void,
    Byte,
    Char,
    I32,
    I64,
    F32,
    F64,
    Bool,
    String,
    // A raw address. Deliberately not reachable from any numeric type: a pointer is
    // not an integer, and canImplicitlyConvert's per-direction list refuses every
    // ptr <-> number and ptr <-> string pairing by falling through to `return false`.
    // Equal to no other type but itself, so `let p: ptr = 0;` and `let n: i64 = p;`
    // are both compile errors rather than silently-true arithmetic.
    Ptr,
    Struct,
    Enum,
    Vec
};

class Type {
public:
    Type() = default;
    explicit Type(TypeKind kind);
    Type(Type elementType, std::size_t arrayLength);
    Type(const Type& other);
    Type& operator=(const Type& other);
    Type(Type&& other) noexcept = default;
    Type& operator=(Type&& other) noexcept = default;

    TypeKind kind() const;
    bool isUnknown() const;
    bool isVoid() const;
    bool isNumeric() const;
    bool isInteger() const;
    bool isFloat() const;
    bool isArray() const;
    bool isVec() const;
    bool isEnum() const;
    const Type& elementType() const;
    std::size_t arrayLength() const;
    const std::string& structName() const;
    std::string name() const;

    static Type unknown();
    static Type voidType();
    static Type arrayOf(Type elementType, std::size_t arrayLength);
    static Type vecOf(Type elementType);
    static Type structOf(std::string name);
    static Type enumOf(std::string name);
    static Type fromName(const std::string& name);

private:
    TypeKind kind_ = TypeKind::Unknown;
    std::unique_ptr<Type> elementType_;
    std::size_t arrayLength_ = 0;
    std::string structName_;
};

bool canImplicitlyConvert(Type from, Type to);
Type commonType(Type left, Type right);
bool operator==(Type left, Type right);
bool operator!=(Type left, Type right);

} // namespace miko
