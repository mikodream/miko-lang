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
    // T117f: iterative teardown of a deep element chain - see Type.cpp. Declaring
    // this would suppress the defaulted moves above, which are kept explicit for
    // exactly that reason.
    ~Type();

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
    // T117e / T117f: name() and fromName() walk the element chain with a loop and
    // delegate the LEAF to these. They are private because a leaf-only conversion is
    // not a complete one: calling nameAtom on an array type would print a name that
    // is missing its brackets.
    std::string name() const;

    static Type unknown();
    static Type voidType();
    static Type arrayOf(Type elementType, std::size_t arrayLength);
    static Type vecOf(Type elementType);
    static Type structOf(std::string name);
    static Type enumOf(std::string name);
    static Type fromName(const std::string& name);

private:
    std::string nameAtom() const;
    static Type fromNameAtom(const std::string& name);

    TypeKind kind_ = TypeKind::Unknown;
    std::unique_ptr<Type> elementType_;
    std::size_t arrayLength_ = 0;
    std::string structName_;
};

bool canImplicitlyConvert(Type from, Type to);
Type commonType(Type left, Type right);
// T117f: by const reference. By value, one comparison copied an entire nested array
// type chain, which is both a stack cost and a heap cost on the type-checking path.
bool operator==(const Type& left, const Type& right);
bool operator!=(const Type& left, const Type& right);

} // namespace miko
