"""The six managed JSON kinds, including the boolean scalar payload."""
from std.utils import Variant


@fieldwise_init
struct _Null(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Number(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _String(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Array(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Object(ImplicitlyCopyable):
    pass


struct PreparedJsonKind(Copyable, Equatable, Movable):
    var _arm: Variant[_Null, Bool, _Number, _String, _Array, _Object]

    def __init__(
        out self,
        *,
        var arm: Variant[_Null, Bool, _Number, _String, _Array, _Object],
    ):
        self._arm = arm^

    def __init__(out self, *, copy: Self):
        self._arm = copy._arm.copy()

    @staticmethod
    def null() -> Self:
        return Self(
            arm=Variant[_Null, Bool, _Number, _String, _Array, _Object](_Null())
        )

    @staticmethod
    def boolean(value: Bool) -> Self:
        return Self(
            arm=Variant[_Null, Bool, _Number, _String, _Array, _Object](value)
        )

    @staticmethod
    def number() -> Self:
        return Self(
            arm=Variant[_Null, Bool, _Number, _String, _Array, _Object](
                _Number()
            )
        )

    @staticmethod
    def string() -> Self:
        return Self(
            arm=Variant[_Null, Bool, _Number, _String, _Array, _Object](
                _String()
            )
        )

    @staticmethod
    def array() -> Self:
        return Self(
            arm=Variant[_Null, Bool, _Number, _String, _Array, _Object](
                _Array()
            )
        )

    @staticmethod
    def object() -> Self:
        return Self(
            arm=Variant[_Null, Bool, _Number, _String, _Array, _Object](
                _Object()
            )
        )

    def tag(self) -> Int:
        from .json import ValueKind

        if self._arm.isa[_Null]():
            return ValueKind.null
        if self._arm.isa[Bool]():
            return ValueKind.boolean
        if self._arm.isa[_Number]():
            return ValueKind.number
        if self._arm.isa[_String]():
            return ValueKind.string
        if self._arm.isa[_Array]():
            return ValueKind.array
        return ValueKind.object

    def boolean_value(self) -> Optional[Bool]:
        if self._arm.isa[Bool]():
            return self._arm[Bool]
        return None

    def __eq__(self, other: Self) -> Bool:
        return (
            self.tag() == other.tag()
            and self.boolean_value() == other.boolean_value()
        )

    def __ne__(self, other: Self) -> Bool:
        return not self.__eq__(other)
