"""Conservative evidence at erased stored-capture boundaries.

Ordinary structs are checked field by field. Opaque storage is accepted only
through exact primitive identity or an explicit unsafe ownership audit hook.
"""
from std.reflection import reflect
from std.atomic import Atomic
from std.builtin._enum import EnumLike
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import _MLIR
from std.utils import Variant
from .infallible import Infallible


trait UnsafeAuditedCapture:
    """Unsafe ownership evidence for an otherwise opaque representation.

    Implementors promise valid owner headers through retirement and recursively
    audit every retained application payload. The hook performs static checks
    only, never business work. A false implementation can hide dangling data;
    its explicitly unsafe declaration is not a compiler-proved ownership fact.
    """

    @staticmethod
    def audit_capture():
        ...


trait _ArrayShape:
    comptime _cabi_element_type: AnyType
    comptime _cabi_length: Int


__extension Array(_ArrayShape):
    pass


trait _VariantShape:
    @staticmethod
    def _capture_case_types() -> _MLIR.KGENParamListType[AnyType]:
        ...


__extension Variant(_VariantShape):
    @staticmethod
    def _capture_case_types() -> _MLIR.KGENParamListType[AnyType]:
        return Self.Ts.values


@inline(.always)
def _stdlib_container_capture[T: AnyType]() -> Bool:
    # Metadata locates the element types. Exact identity is the ownership
    # proof: user-defined conformances can omit stored fields.
    comptime if conforms_to(T, _ArrayShape):
        comptime element = T._cabi_element_type
        comptime if T == Array[element, T._cabi_length]:
            require_owned_capture[element]()
            return True
    comptime if conforms_to(T, IterableOwned):
        comptime element = T.IteratorOwnedType.Element
        comptime if T == List[element]:
            require_owned_capture[element]()
            return True
    comptime if conforms_to(T, _VariantShape):
        comptime cases = TypeList[Trait=AnyType, T._capture_case_types()]()
        comptime if T == Variant[*cases]:
            comptime for index in range(len(cases)):
                require_owned_capture[cases[index]]()
            return True
    comptime if conforms_to(T, __TupleLike):
        comptime elements = TypeList[Trait=AnyType, T.__element_types]()
        comptime if T == Tuple[*elements]:
            comptime for index in range(len(elements)):
                require_owned_capture[elements[index]]()
            return True
    comptime if conforms_to(T, EnumLike):
        comptime cases = TypeList[Trait=AnyType, T._enum_case_types]()
        comptime if len(cases) == 2:
            comptime payload = cases[1]
            comptime if conforms_to(payload, __TupleLike):
                comptime elements = TypeList[
                    Trait=AnyType, payload.__element_types
                ]()
                comptime if len(elements) == 1:
                    comptime element = elements[0]
                    comptime if T == Optional[element]:
                        require_owned_capture[element]()
                        return True
    return False


@inline(.always)
def require_owned_capture[T: AnyType]():
    """Reject unaudited references and opaque fields before origin erasure."""
    comptime if not conforms_to(T, Movable) or not conforms_to(T, Deinitable):
        # A reflected ref[T] compares equal to T on this compiler. Test value
        # ownership first so reference fields cannot match primitive identities.
        comptime assert False, (
            "stored capture contains a borrowed reference or opaque field "
            "without audited ownership evidence"
        )
    elif conforms_to(T, UnsafeAuditedCapture):
        T.audit_capture()
    elif (
        T == NoneType
        or T == Infallible
        or T == Bool
        or T == Int
        or T == UInt
        or T == Int8
        or T == Int16
        or T == Int32
        or T == Int64
        or T == Int128
        or T == UInt8
        or T == UInt16
        or T == UInt32
        or T == UInt64
        or T == UInt128
        or T == Float32
        or T == Float64
        or T == DType
        or T == String
        or T == StaticString
        or T == Atomic[Int64]
        or T == Atomic[UInt64]
        or T == Atomic[Int32]
        or T == Atomic[UInt32]
    ):
        pass
    elif _stdlib_container_capture[T]():
        pass
    elif reflect[T].is_struct():
        comptime fields = reflect[T].field_types()
        comptime for index in range(reflect[T].field_count()):
            require_owned_capture[fields[index]]()
    elif conforms_to(T, EnumLike):
        comptime cases = TypeList[Trait=AnyType, T._enum_case_types]()
        comptime for index in range(len(cases)):
            require_owned_capture[cases[index]]()
    else:
        comptime assert False, (
            "stored capture contains a borrowed reference or opaque field "
            "without audited ownership evidence"
        )
