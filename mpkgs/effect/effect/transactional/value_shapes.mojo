"""Exact native recursive TxValue shapes; ownership alone is insufficient."""
from std.builtin.enum_like import EnumLike
from std.builtin.tuple import __TupleLike


def _require_element[T: AnyType]():
    from .core import require_tx_value

    comptime if conforms_to(T, Movable) and conforms_to(T, Deinitable):
        require_tx_value[T]()
    else:
        comptime assert (
            False
        ), "transaction value elements must own their payloads"


def _stdlib_tx_value[T: Movable & Deinitable]() -> Bool:
    # Iterator metadata discovers a type; exact List identity proves which
    # storage contract is being accepted. User iterable conformance proves none.
    comptime if conforms_to(T, IterableOwned):
        comptime element = T.IteratorOwnedType.Element
        comptime if T == List[element]:
            _require_element[element]()
            return True
    comptime if conforms_to(T, __TupleLike):
        comptime elements = TypeList[Trait=AnyType, T.__element_types]()
        comptime if T == Tuple[*elements] and (
            len(elements) == 2 or len(elements) == 3
        ):
            comptime for index in range(len(elements)):
                _require_element[elements[index]]()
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
                        _require_element[element]()
                        return True
    return False
