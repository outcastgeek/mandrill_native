"""Pure-Mojo `effect_html` composition primitives, RAII `HtmlWriter`, and zero-alloc attr helpers.

Provides:
- `HtmlEscapingWriter` + `emit_child_item` / `validate_child_pack` (zero-alloc auto-escaped `Writable` children)
- `RefNode` / `ref_node` (origin-tracked immutable borrow of any `HtmlNode`)
- `WhenMulti` / `WhenGate` / `when` (`when(cond)[...]` and `when(cond, node)`)
- `FragMulti` / `FragBuilder` / `frag` (`frag[...]`)
- `PrefixedStaticAttr`, `PrefixedWritableAttr`, `OptionalPrefixedAttr`, `OptionalUrlAttr`, `ConditionalAttr`
  plus `nonempty_attr`, `nonempty_url_attr`, `data`, `data_w`, `data_nonempty`, `aria`, `aria_w`, `when_attr`
- `OpenableTag`, `HtmlWriter`, `OpenTagScope` (`with w.open(ul(cls="...")): ...`)
- `BlockNode` / `block` and `EachBlockNode` / `each_block` / `each` (capturing closures over `HtmlWriter`)
"""

from std.builtin.tuple import __TupleLike
from std.collections import Array
from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .attrs import (
    HtmlAttr,
    OptionalAttr,
    _EventNameSet,
    _bytes_eq,
    _emit_event_fragment,
)
from .children import (
    HtmlEscapingWriter,
    _Children1,
    _Children2,
    _Children3,
    _Children4,
    _Children5,
    _Children6,
    _Children7,
    _Children8,
    _Children9,
    _Children10,
    _Children11,
    _Children12,
    emit_child_item,
)
from .elements import EmptyNode, HtmlNode, WhenNode
from .sink import HtmlSink, is_valid_html_attr


# ---------------------------------------------------------------------------
# 1. OpenableTag trait for RAII `with w.open(...):` scoping
# ---------------------------------------------------------------------------


trait OpenableTag(Movable & Deinitable):
    """Tag whose opening `<tag ...>` and closing `</tag>` can be bracketed by `HtmlWriter.open`.
    """

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        ...

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        ...


# ---------------------------------------------------------------------------
# 2. Polymorphic child pack & tuple validation/emission
# ---------------------------------------------------------------------------


def validate_child_pack[*Cs: AnyType]():
    """Compile-time proof that every child type conforms to `HtmlNode` or `Writable`.
    """
    comptime for i in range(len(Cs)):
        comptime assert conforms_to(Cs[i], HtmlNode) or conforms_to(
            Cs[i], Writable
        ), "Every HTML child must conform to HtmlNode or Writable"


def validate_child_tuple[Children: __TupleLike & Movable & Deinitable]():
    """Compile-time proof that every tuple element conforms to `HtmlNode` or `Writable`.
    """
    comptime child_types = TypeList[Trait=AnyType, Children.__element_types]()
    comptime assert (
        Children == Tuple[*child_types]
    ), "HTML children container must be a Tuple"
    comptime for i in range(len(child_types)):
        comptime assert conforms_to(child_types[i], HtmlNode) or conforms_to(
            child_types[i], Writable
        ), "Every HTML child must conform to HtmlNode or Writable"


trait _EmitChildTuple:
    def _emit_child_tuple_impl[
        origin: MutOrigin
    ](self, mut sink: HtmlSink[origin]):
        ...


__extension Tuple(_EmitChildTuple):
    def _emit_child_tuple_impl[
        origin: MutOrigin
    ](self, mut sink: HtmlSink[origin]):
        comptime n = len(Self.Ts)
        comptime if n == 0:
            return
        comptime for i in range(n):
            emit_child_item(self[i], sink)
            if sink.has_error():
                return


def emit_child_tuple[
    Children: __TupleLike & Movable & Deinitable, origin: MutOrigin
](children: Children, mut sink: HtmlSink[origin]):
    """Emit every child in a heterogeneous `Tuple` of `HtmlNode` / `Writable` values.
    """
    comptime child_types = TypeList[Trait=AnyType, Children.__element_types]()
    comptime assert Children == Tuple[*child_types]
    comptime if conforms_to(Children, _EmitChildTuple):
        children._emit_child_tuple_impl(sink)
    else:
        comptime assert False, "HTML children container must be a Tuple"


def audit_child_tuple[Children: __TupleLike & Movable & Deinitable]():
    """Audit ownership of a child tuple for `UnsafeAuditedCapture`."""
    require_owned_capture[Children]()


# ---------------------------------------------------------------------------
# 3. RefNode: Origin-tracked zero-copy borrow of any HtmlNode
# ---------------------------------------------------------------------------


struct RefNode[Inner: HtmlNode, origin: ImmOrigin](
    Copyable, HtmlNode, ImplicitlyCopyable
):
    """Origin-tracked zero-copy borrow of any `HtmlNode` (eliminates raw `Pointer` wrappers).
    """

    var _ptr: Pointer[Self.Inner, Self.origin]

    @inline(.always)
    def __init__(out self, ptr: Pointer[Self.Inner, Self.origin]):
        self._ptr = ptr

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        self._ptr[].emit_node(sink)


def ref_node[
    Inner: HtmlNode, o: ImmOrigin
](ref[o] inner: Inner) -> RefNode[Inner, o]:
    """Borrow an `HtmlNode` by tracked immutable origin with zero copies."""
    return RefNode[Inner, o](Pointer(to=inner))


# ---------------------------------------------------------------------------
# 4. Conditional `when(cond)[...]` / `when(cond, node)` & `frag[...]`
# ---------------------------------------------------------------------------


struct EitherNode[T: AnyType, F: AnyType](
    HtmlNode, UnsafeAuditedCapture
) where (
    conforms_to(T, Movable)
    and conforms_to(T, Deinitable)
    and conforms_to(F, Movable)
    and conforms_to(F, Deinitable)
):
    """Heterogeneous conditional branch: emits `when_true` (`HtmlNode`/`Writable`) if `condition`, else `when_false`.
    """

    var condition: Bool
    var when_true: Self.T
    var when_false: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.F]()

    def __init__(
        out self,
        condition: Bool,
        var when_true: Self.T,
        var when_false: Self.F,
    ):
        comptime assert conforms_to(Self.T, HtmlNode) or conforms_to(
            Self.T, Writable
        ), "EitherNode true branch must conform to HtmlNode or Writable"
        comptime assert conforms_to(Self.F, HtmlNode) or conforms_to(
            Self.F, Writable
        ), "EitherNode false branch must conform to HtmlNode or Writable"
        self.condition = condition
        self.when_true = when_true^
        self.when_false = when_false^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if self.condition:
            emit_child_item(self.when_true, sink)
        else:
            emit_child_item(self.when_false, sink)


def either[
    T: AnyType, F: AnyType
](condition: Bool, var when_true: T, var when_false: F) -> EitherNode[
    T, F
] where (
    conforms_to(T, Movable)
    and conforms_to(T, Deinitable)
    and conforms_to(F, Movable)
    and conforms_to(F, Deinitable)
):
    """Declarative if/else accepting any two heterogeneous `HtmlNode` or `Writable` branches.
    """
    return EitherNode[T, F](condition, when_true^, when_false^)


struct WhenGroup[Children: HtmlNode](HtmlNode, UnsafeAuditedCapture):
    """Zero-Tuple conditional node emitting `Children` when `condition == True`.
    """

    var condition: Bool
    var children: Self.Children

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Children]()

    @inline(.always)
    def __init__(out self, condition: Bool, var children: Self.Children):
        self.condition = condition
        self.children = children^

    def or_else[
        Alt: AnyType
    ](deinit self, var alt: Alt) -> EitherNode[
        Self.Children, Alt
    ] where conforms_to(Alt, Movable) and conforms_to(Alt, Deinitable):
        return EitherNode[Self.Children, Alt](
            self.condition, self.children^, alt^
        )

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        guard self.condition else:
            return
        self.children.emit_node(sink)


struct WhenMulti[*Cs: AnyType](HtmlNode, UnsafeAuditedCapture) where (
    Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
):
    """Conditional node emitting zero or more `HtmlNode`/`Writable` children when `condition == True`.
    """

    var condition: Bool
    var children: Tuple[*Self.Cs]

    @staticmethod
    @inline(.always)
    def audit_capture():
        audit_child_tuple[Tuple[*Self.Cs]]()

    @inline(.always)
    def __init__(out self, condition: Bool, var children: Tuple[*Self.Cs]):
        validate_child_pack[*Self.Cs]()
        self.condition = condition
        self.children = children^

    def or_else[
        Alt: AnyType
    ](deinit self, var alt: Alt) -> EitherNode[
        FragMulti[*Self.Cs], Alt
    ] where conforms_to(Alt, Movable) and conforms_to(Alt, Deinitable):
        """Attach an alternative `HtmlNode`/`Writable` branch (`when(cond)[...].or_else(...)`).
        """
        return EitherNode[FragMulti[*Self.Cs], Alt](
            self.condition, FragMulti[*Self.Cs](self.children^), alt^
        )

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        guard self.condition else:
            return
        emit_child_tuple(self.children, sink)


@fieldwise_init
struct WhenGate(Copyable, ImplicitlyCopyable, Movable):
    """Bracketable conditional builder returned by `when(cond)` for `when(cond)[...]`.
    """

    var condition: Bool

    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> WhenGroup[_Children1[C0]]:
        return WhenGroup[_Children1[C0]](self.condition, _Children1[C0](c0^))

    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> WhenGroup[_Children2[C0, C1]]:
        return WhenGroup[_Children2[C0, C1]](
            self.condition, _Children2[C0, C1](c0^, c1^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> WhenGroup[
        _Children3[C0, C1, C2]
    ]:
        return WhenGroup[_Children3[C0, C1, C2]](
            self.condition, _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> WhenGroup[
        _Children4[C0, C1, C2, C3]
    ]:
        return WhenGroup[_Children4[C0, C1, C2, C3]](
            self.condition, _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> WhenGroup[_Children5[C0, C1, C2, C3, C4]]:
        return WhenGroup[_Children5[C0, C1, C2, C3, C4]](
            self.condition,
            _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^),
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> WhenGroup[_Children6[C0, C1, C2, C3, C4, C5]]:
        return WhenGroup[_Children6[C0, C1, C2, C3, C4, C5]](
            self.condition,
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> WhenGroup[_Children7[C0, C1, C2, C3, C4, C5, C6]]:
        return WhenGroup[_Children7[C0, C1, C2, C3, C4, C5, C6]](
            self.condition,
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> WhenGroup[_Children8[C0, C1, C2, C3, C4, C5, C6, C7]]:
        return WhenGroup[_Children8[C0, C1, C2, C3, C4, C5, C6, C7]](
            self.condition,
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> WhenMulti[*Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return WhenMulti[*Cs](self.condition, Tuple[*Cs](*children^))


@inline(.always)
def when[Inner: HtmlNode](condition: Bool, var inner: Inner) -> WhenNode[Inner]:
    """Conditional single-node helper (`when(cond, node)`)."""
    return WhenNode[Inner](condition, inner^)


@inline(.always)
def when(condition: Bool) -> WhenGate:
    """Conditional multi-child gate (`when(cond)[child1, child2, ...]`)."""
    return WhenGate(condition)


struct FragMulti[*Cs: AnyType](HtmlNode, UnsafeAuditedCapture) where (
    Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
):
    """Wrapper-less sequence of heterogeneous `HtmlNode` and `Writable` children.
    """

    var children: Tuple[*Self.Cs]

    @staticmethod
    @inline(.always)
    def audit_capture():
        audit_child_tuple[Tuple[*Self.Cs]]()

    @inline(.always)
    def __init__(out self, var children: Tuple[*Self.Cs]):
        validate_child_pack[*Self.Cs]()
        self.children = children^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_tuple(self.children, sink)


struct FragBuilder(Copyable, ImplicitlyCopyable, Movable):
    """Zero-size bracketable fragment builder (`frag[child1, child2, ...]`)."""

    def __init__(out self):
        pass

    def __call__(self) -> EmptyNode:
        return EmptyNode()

    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> _Children1[C0]:
        return _Children1[C0](c0^)

    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> _Children2[C0, C1]:
        return _Children2[C0, C1](c0^, c1^)

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> _Children3[C0, C1, C2]:
        return _Children3[C0, C1, C2](c0^, c1^, c2^)

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> _Children4[
        C0, C1, C2, C3
    ]:
        return _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> _Children5[C0, C1, C2, C3, C4]:
        return _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> _Children6[C0, C1, C2, C3, C4, C5]:
        return _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^)

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> _Children7[C0, C1, C2, C3, C4, C5, C6]:
        return _Children7[C0, C1, C2, C3, C4, C5, C6](
            c0^, c1^, c2^, c3^, c4^, c5^, c6^
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> _Children8[C0, C1, C2, C3, C4, C5, C6, C7]:
        return _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
            c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]:
        return _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
            c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]:
        return _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
            c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10]:
        return _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
            c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11]:
        return _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
            c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
        )

    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> FragMulti[*Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return FragMulti[*Cs](Tuple[*Cs](*children^))


comptime frag = FragBuilder()


# ---------------------------------------------------------------------------
# 5. Zero-allocation ergonomic attribute helpers (`data`, `aria`, `nonempty_attr`, `when_attr`)
# ---------------------------------------------------------------------------


def _is_prefixed_data_on(prefix: StaticString, suffix: StaticString) -> Bool:
    if prefix != "data-":
        return False
    var sb = suffix.as_bytes()
    if len(sb) <= 3:
        return False
    return (
        sb[0] == UInt8(ord("o"))
        and sb[1] == UInt8(ord("n"))
        and sb[2] == UInt8(ord(":"))
    )


struct PrefixedStaticAttr[
    Prefix: StaticString, Suffix: StaticString, origin: ImmOrigin
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    """Compile-time validated prefixed attribute (`data-<Suffix>`, `aria-<Suffix>`).
    """

    comptime MAX_EVENT_SLOTS = (
        1 if _is_prefixed_data_on(Self.Prefix, Self.Suffix) else 0
    )

    var value: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self
            == PrefixedStaticAttr[Self.Prefix, Self.Suffix, ImmStaticOrigin]
        ), "PrefixedStaticAttr in Effect capture must have ImmStaticOrigin"

    def __init__(out self, value: StringSpan[Self.origin]):
        comptime assert is_valid_html_attr(
            Self.Prefix
        ), "Invalid HTML attribute prefix"
        comptime assert is_valid_html_attr(
            Self.Suffix
        ), "Invalid HTML attribute suffix"
        self.value = value

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime if not _is_prefixed_data_on(Self.Prefix, Self.Suffix):
            sink.write_byte(UInt8(0x20))
            sink.write_static[Self.Prefix]()
            sink.write_static[Self.Suffix]()
            sink.write_static['="']()
            sink.write_escaped_attr(self.value)
            sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        comptime if _is_prefixed_data_on(Self.Prefix, Self.Suffix):
            var sb = Self.Suffix.as_bytes()
            names.add_suffix(sb[3 : len(sb)])

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        comptime if _is_prefixed_data_on(Self.Prefix, Self.Suffix):
            var sb = Self.Suffix.as_bytes()
            var my_suffix = sb[3 : len(sb)]
            if _bytes_eq(event_suffix, my_suffix):
                _emit_event_fragment(
                    event_suffix,
                    self.value.as_bytes(),
                    sink,
                    has_any,
                    last_semicolon,
                )


struct PrefixedWritableAttr[
    Prefix: StaticString,
    Suffix: StaticString,
    V: Writable & Movable & Deinitable,
](HtmlAttr, UnsafeAuditedCapture):
    """Compile-time validated prefixed attribute (`data-<Suffix>`, `aria-<Suffix>`) streaming any `Writable` value.

    Escapes attribute values (`& < > \" '`, `\\r` -> `&#13;`, rejects `\\0`) with
    atomic checkpoint/rollback on sticky `HtmlError` and zero intermediate `String`
    allocations. Rejects mergeable `data-on:*` at compile time.
    """

    comptime MAX_EVENT_SLOTS = 0

    var value: Self.V

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.V]()

    def __init__(out self, var value: Self.V):
        comptime assert is_valid_html_attr(
            Self.Prefix
        ), "Invalid HTML attribute prefix"
        comptime assert is_valid_html_attr(
            Self.Suffix
        ), "Invalid HTML attribute suffix"
        comptime assert not _is_prefixed_data_on(Self.Prefix, Self.Suffix), (
            "PrefixedWritableAttr does not support mergeable 'data-on:*'; use"
            " datastar_event(...)"
        )
        self.value = value^

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        sink.write_byte(UInt8(0x20))
        sink.write_static[Self.Prefix]()
        sink.write_static[Self.Suffix]()
        sink.write_static['="']()
        if sink.has_error():
            sink.rollback(mark)
            return
        var w = sink.attr_escaped_writer()
        self.value.write_to(w)
        if sink.has_error():
            sink.rollback(mark)
            return
        sink.write_byte(UInt8(ord('"')))
        if sink.has_error():
            sink.rollback(mark)

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct OptionalPrefixedAttr[
    Prefix: StaticString, Suffix: StaticString, origin: ImmOrigin
](Copyable, HtmlAttr, Movable, UnsafeAuditedCapture):
    """Compile-time validated prefixed attribute emitted only when value is `.some(...)`.
    """

    comptime MAX_EVENT_SLOTS = (
        1 if _is_prefixed_data_on(Self.Prefix, Self.Suffix) else 0
    )

    var value: Optional[StringSpan[Self.origin]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self
            == OptionalPrefixedAttr[Self.Prefix, Self.Suffix, ImmStaticOrigin]
        ), "OptionalPrefixedAttr in Effect capture must have ImmStaticOrigin"

    def __init__(out self, value: Optional[StringSpan[Self.origin]]):
        comptime assert is_valid_html_attr(
            Self.Prefix
        ), "Invalid HTML attribute prefix"
        comptime assert is_valid_html_attr(
            Self.Suffix
        ), "Invalid HTML attribute suffix"
        self.value = value

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime if not _is_prefixed_data_on(Self.Prefix, Self.Suffix):
            if case .some(val) = self.value:
                sink.write_byte(UInt8(0x20))
                sink.write_static[Self.Prefix]()
                sink.write_static[Self.Suffix]()
                sink.write_static['="']()
                sink.write_escaped_attr(val)
                sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        comptime if _is_prefixed_data_on(Self.Prefix, Self.Suffix):
            if self.value:
                var sb = Self.Suffix.as_bytes()
                names.add_suffix(sb[3 : len(sb)])

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        comptime if _is_prefixed_data_on(Self.Prefix, Self.Suffix):
            if case .some(val) = self.value:
                var sb = Self.Suffix.as_bytes()
                var my_suffix = sb[3 : len(sb)]
                if _bytes_eq(event_suffix, my_suffix):
                    _emit_event_fragment(
                        event_suffix,
                        val.as_bytes(),
                        sink,
                        has_any,
                        last_semicolon,
                    )


struct OptionalUrlAttr[Name: StaticString, origin: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    """Auto-sanitized optional URL attribute omitted when `None` (`href`, `src`, `action`, `formaction`).
    """

    comptime MAX_EVENT_SLOTS = 0

    var value: Optional[StringSpan[Self.origin]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert Self == OptionalUrlAttr[Self.Name, ImmStaticOrigin], (
            "OptionalUrlAttr stored in an Effect capture must have"
            " ImmStaticOrigin"
        )

    def __init__(out self, value: Optional[StringSpan[Self.origin]]):
        comptime assert is_valid_html_attr(
            Self.Name
        ), "Invalid optional URL HTML attribute name"
        self.value = value

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if case .some(val) = self.value:
            sink.write_byte(UInt8(0x20))
            sink.write_static[Self.Name]()
            sink.write_static['="']()
            sink.write_sanitized_url(val)
            sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct ConditionalAttr[A: HtmlAttr](HtmlAttr, UnsafeAuditedCapture):
    """Conditional attribute combinator emitting `attr` iff `condition == True`.
    """

    comptime MAX_EVENT_SLOTS = Self.A.MAX_EVENT_SLOTS

    var condition: Bool
    var attr: Self.A

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    @inline(.always)
    def __init__(out self, condition: Bool, var attr: Self.A):
        self.condition = condition
        self.attr = attr^

    @inline(.always)
    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if self.condition:
            self.attr.emit_direct(sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        if self.condition:
            self.attr.emit_class_parts(sink, has_any)

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        if self.condition:
            self.attr.emit_style_parts(sink, has_any, last_semicolon)

    @inline(.always)
    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        if self.condition:
            self.attr.collect_event_suffixes(names)

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        if self.condition:
            self.attr.emit_event_parts(
                event_suffix, sink, has_any, last_semicolon
            )


def nonempty_attr[
    o: ImmOrigin, //, Name: StaticString
](val: StringSpan[o]) -> OptionalAttr[Name, o]:
    """Emit `<Name>="..."` only when `val` is non-empty (zero heap allocation).
    """
    guard len(val.as_bytes()) > 0 else:
        return OptionalAttr[Name, o](None)
    return OptionalAttr[Name, o](Optional(val))


def nonempty_url_attr[
    o: ImmOrigin, //, Name: StaticString
](val: StringSpan[o]) -> OptionalUrlAttr[Name, o]:
    """Emit sanitized URL `<Name>="..."` only when `val` is non-empty (zero heap allocation).
    """
    guard len(val.as_bytes()) > 0 else:
        return OptionalUrlAttr[Name, o](None)
    return OptionalUrlAttr[Name, o](Optional(val))


def data[
    o: ImmOrigin, //, Suffix: StaticString
](val: StringSpan[o]) -> PrefixedStaticAttr["data-", Suffix, o]:
    """Emit `data-<Suffix>="..."` with comptime suffix validation and zero heap allocation.
    """
    return PrefixedStaticAttr["data-", Suffix, o](val)


def data_w[
    Suffix: StaticString, V: Writable & Movable & Deinitable
](var val: V) -> PrefixedWritableAttr["data-", Suffix, V]:
    """Emit `data-<Suffix>="..."` by streaming any `Writable` directly into `HtmlSink` (zero heap allocation).
    """
    return PrefixedWritableAttr["data-", Suffix, V](val^)


def data_nonempty[
    o: ImmOrigin, //, Suffix: StaticString
](val: StringSpan[o]) -> OptionalPrefixedAttr["data-", Suffix, o]:
    """Emit `data-<Suffix>="..."` only when `val` is non-empty."""
    guard len(val.as_bytes()) > 0 else:
        return OptionalPrefixedAttr["data-", Suffix, o](None)
    return OptionalPrefixedAttr["data-", Suffix, o](Optional(val))


def aria[
    o: ImmOrigin, //, Suffix: StaticString
](val: StringSpan[o]) -> PrefixedStaticAttr["aria-", Suffix, o]:
    """Emit `aria-<Suffix>="..."` with comptime suffix validation and zero heap allocation.
    """
    return PrefixedStaticAttr["aria-", Suffix, o](val)


def aria_w[
    Suffix: StaticString, V: Writable & Movable & Deinitable
](var val: V) -> PrefixedWritableAttr["aria-", Suffix, V]:
    """Emit `aria-<Suffix>="..."` by streaming any `Writable` directly into `HtmlSink` (zero heap allocation).
    """
    return PrefixedWritableAttr["aria-", Suffix, V](val^)


@inline(.always)
def when_attr[A: HtmlAttr](cond: Bool, var attr: A) -> ConditionalAttr[A]:
    """Emit `attr` only when `cond` is True (participates in class/style/event merging).
    """
    return ConditionalAttr[A](cond, attr^)


# ---------------------------------------------------------------------------
# 6. HtmlWriter, RAII OpenTagScope, and capturing BlockNode / EachBlockNode
# ---------------------------------------------------------------------------


struct OpenTagScope[
    OpenT: OpenableTag,
    buf_origin: MutOrigin,
    sink_origin: MutOrigin,
](Movable):
    """RAII scope returned by `w.open(tag)` guaranteeing balanced `<tag ...>` and `</tag>`.
    """

    var _tag: Self.OpenT
    var _sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin]
    var _opened: Bool

    def __init__(
        out self,
        var tag: Self.OpenT,
        sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin],
    ):
        self._tag = tag^
        self._sink = sink
        self._opened = False

    @inline(.always)
    def __enter__(mut self):
        self._tag.emit_open(self._sink[])
        self._opened = True

    @inline(.always)
    def __exit__(mut self):
        if self._opened:
            self._tag.emit_close(self._sink[])
            self._opened = False


struct HtmlWriter[
    buf_origin: MutOrigin,
    sink_origin: MutOrigin,
](Movable):
    """Origin-tracked streaming HTML writer for capturing `block` / `each_block` closures.
    """

    var _sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin]

    @inline(.always)
    def __init__(
        out self,
        sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin],
    ):
        self._sink = sink

    @inline(.always)
    def emit[Node: HtmlNode](mut self, node: Node):
        """Emit any `HtmlNode` into the underlying `HtmlSink`."""
        node.emit_node(self._sink[])

    @inline(.always)
    def __lshift__[T: AnyType](mut self, item: T):
        """Emit any `HtmlNode` or `Writable` directly (`w << li[...]`)."""
        emit_child_item(item, self._sink[])

    @inline(.always)
    def text[o: ImmOrigin, //](mut self, content: StringSpan[o]):
        """Emit HTML-escaped text directly into the underlying `HtmlSink`."""
        self._sink[].write_escaped_bytes(content.as_bytes())

    def write_writable[T: Writable](mut self, value: T):
        """Format and HTML-escape any `Writable` directly into the underlying `HtmlSink`.
        """
        guard self._sink[].is_emitting() else:
            return
        var writer = HtmlEscapingWriter(self._sink)
        value.write_to(writer)

    @inline(.always)
    def has_error(self) -> Bool:
        """Return True if the underlying `HtmlSink` has recorded a sticky `HtmlError`.
        """
        return self._sink[].has_error()

    def open[
        OpenT: OpenableTag
    ](mut self, var open_tag: OpenT) -> OpenTagScope[
        OpenT, Self.buf_origin, Self.sink_origin
    ]:
        """Open `<tag ...>` on `__enter__` and guarantee balanced `</tag>` on `__exit__`.
        """
        return OpenTagScope[OpenT, Self.buf_origin, Self.sink_origin](
            open_tag^, self._sink
        )


struct BlockNode[
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so]) -> None
](HtmlNode):
    """First-class `HtmlNode` wrapping an origin-polymorphic capturing closure over `HtmlWriter`.
    """

    var _f: Self.F

    @inline(.always)
    def __init__(out self, var f: Self.F):
        self._f = f^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var writer = HtmlWriter(Pointer(to=sink))
        self._f(writer)


def block[
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so]) -> None
](var f: F) -> BlockNode[F]:
    """Wrap a capturing `def(mut w: HtmlWriter) {...}:` closure as an `HtmlNode`.
    """
    return BlockNode[F](f^)


struct EachBlockNode[
    T: Movable & Deinitable,
    io: ImmOrigin,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](HtmlNode):
    """Zero-copy dynamic iteration over a borrowed `Span[T]` invoking a capturing closure per item.
    """

    var items: Span[mut=False, Self.T, Self.io]
    var _f: Self.F

    def __init__(
        out self,
        items: Span[mut=False, Self.T, Self.io],
        var f: Self.F,
    ):
        self.items = items
        self._f = f^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var writer = HtmlWriter(Pointer(to=sink))
        for i in range(len(self.items)):
            self._f(writer, self.items[i], i)
            if sink.has_error():
                return


def each_block[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](items: Span[mut=False, T, io], var f: F) -> EachBlockNode[T, io, F]:
    """Iterate `items` calling a zero-copy capturing `def(mut w: HtmlWriter, item: T, idx: Int)` closure.
    """
    return EachBlockNode[T, io, F](items, f^)


def each_block[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](ref[io] items: List[T], var f: F) -> EachBlockNode[
    T, List[T]._InteriorOrigin[io], F
]:
    """Iterate a `List[T]` directly with interior-origin tracking and zero item copies.
    """
    return EachBlockNode[T, List[T]._InteriorOrigin[io], F](Span(items), f^)


def each_block[
    T: Movable & Deinitable,
    N: Int,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](ref[io] items: Array[T, N], var f: F) -> EachBlockNode[T, io, F]:
    """Iterate a fixed-size `Array[T, N]` directly with zero item copies."""
    return EachBlockNode[T, io, F](Span(items), f^)


def each[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](items: Span[mut=False, T, io], var f: F) -> EachBlockNode[T, io, F]:
    """Shorthand alias for `each_block(items, f^)`."""
    return EachBlockNode[T, io, F](items, f^)


def each[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](ref[io] items: List[T], var f: F) -> EachBlockNode[
    T, List[T]._InteriorOrigin[io], F
]:
    """Shorthand alias for `each_block(list, f^)` with interior-origin tracking.
    """
    return EachBlockNode[T, List[T]._InteriorOrigin[io], F](Span(items), f^)


def each[
    T: Movable & Deinitable,
    N: Int,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](ref[io] items: Array[T, N], var f: F) -> EachBlockNode[T, io, F]:
    """Shorthand alias for `each_block(array, f^)`."""
    return EachBlockNode[T, io, F](Span(items), f^)


struct ForEachNode[
    T: Movable & Deinitable,
    io: ImmOrigin,
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], T) -> None,
](HtmlNode):
    """Zero-copy loop over `Span[T]` / `List[T]` / `Array[T, N]` invoking `lambda (mut w: HtmlWriter, item)`.
    """

    var items: Span[mut=False, Self.T, Self.io]
    var _f: Self.F

    def __init__(
        out self,
        items: Span[mut=False, Self.T, Self.io],
        var f: Self.F,
    ):
        self.items = items
        self._f = f^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var writer = HtmlWriter(Pointer(to=sink))
        for i in range(len(self.items)):
            self._f(writer, self.items[i])
            if sink.has_error():
                return


struct ForEachIndexedNode[
    T: Movable & Deinitable,
    io: ImmOrigin,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](HtmlNode):
    """Zero-copy indexed loop over `Span[T]` / `List[T]` / `Array[T, N]` invoking `lambda (mut w: HtmlWriter, item, idx)`.
    """

    var items: Span[mut=False, Self.T, Self.io]
    var _f: Self.F

    def __init__(
        out self,
        items: Span[mut=False, Self.T, Self.io],
        var f: Self.F,
    ):
        self.items = items
        self._f = f^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var writer = HtmlWriter(Pointer(to=sink))
        for i in range(len(self.items)):
            self._f(writer, self.items[i], i)
            if sink.has_error():
                return


def for_each[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], T) -> None,
](items: Span[mut=False, T, io], var f: F) -> ForEachNode[T, io, F]:
    """Iterate a borrowed `Span[T]` with zero item copies (`lambda (mut w: HtmlWriter, item): w << ...`).
    """
    return ForEachNode[T, io, F](items, f^)


def for_each[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], T) -> None,
](ref[io] items: List[T], var f: F) -> ForEachNode[
    T, List[T]._InteriorOrigin[io], F
]:
    """Iterate a `List[T]` directly without `Span(...)` wrapper noise or item copies.
    """
    return ForEachNode[T, List[T]._InteriorOrigin[io], F](Span(items), f^)


def for_each[
    T: Movable & Deinitable,
    N: Int,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], T) -> None,
](ref[io] items: Array[T, N], var f: F) -> ForEachNode[T, io, F]:
    """Iterate a fixed-size `Array[T, N]` directly without `Span(...)` wrapper noise or item copies.
    """
    return ForEachNode[T, io, F](Span(items), f^)


def for_each[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](items: Span[mut=False, T, io], var f: F) -> ForEachIndexedNode[T, io, F]:
    """Iterate a borrowed `Span[T]` with index (`lambda (mut w: HtmlWriter, item, idx): w << ...`).
    """
    return ForEachIndexedNode[T, io, F](items, f^)


def for_each[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](ref[io] items: List[T], var f: F) -> ForEachIndexedNode[
    T, List[T]._InteriorOrigin[io], F
]:
    """Iterate a `List[T]` with index (`lambda (mut w: HtmlWriter, item, idx): w << ...`).
    """
    return ForEachIndexedNode[T, List[T]._InteriorOrigin[io], F](
        Span(items), f^
    )


def for_each[
    T: Movable & Deinitable,
    N: Int,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](
        mut HtmlWriter[bo, so], T, Int
    ) -> None,
](ref[io] items: Array[T, N], var f: F) -> ForEachIndexedNode[T, io, F]:
    """Iterate an `Array[T, N]` with index (`lambda (mut w: HtmlWriter, item, idx): w << ...`).
    """
    return ForEachIndexedNode[T, io, F](Span(items), f^)


struct RepeatNode[
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], Int) -> None
](HtmlNode):
    """Declarative index loop `0 .. count - 1` invoking `lambda (mut w: HtmlWriter, i)`.
    """

    var count: Int
    var _f: Self.F

    def __init__(out self, count: Int, var f: Self.F):
        self.count = count
        self._f = f^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var writer = HtmlWriter(Pointer(to=sink))
        for i in range(self.count):
            self._f(writer, i)
            if sink.has_error():
                return


def repeat[
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], Int) -> None
](count: Int, var f: F) -> RepeatNode[F]:
    """Emit `count` items using `lambda (mut w: HtmlWriter, i): w << ...`.
    """
    return RepeatNode[F](count, f^)


struct WhenSomeOrNode[
    T: Movable & Deinitable,
    io: ImmOrigin,
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], T) -> None,
    Alt: AnyType,
](HtmlNode) where (conforms_to(Alt, Movable) and conforms_to(Alt, Deinitable)):
    """Conditional `Optional[T]` emitter invoking `f` when `.some(val)` or emitting `alt` when `.none`.
    """

    var opt: Pointer[Optional[Self.T], Self.io]
    var _f: Self.F
    var alt: Self.Alt

    def __init__(
        out self,
        opt: Pointer[Optional[Self.T], Self.io],
        var f: Self.F,
        var alt: Self.Alt,
    ):
        comptime assert conforms_to(Self.Alt, HtmlNode) or conforms_to(
            Self.Alt, Writable
        ), "WhenSomeOrNode fallback must conform to HtmlNode or Writable"
        self.opt = opt
        self._f = f^
        self.alt = alt^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if case .some(ref val) = self.opt[]:
            var writer = HtmlWriter(Pointer(to=sink))
            self._f(writer, val)
        else:
            emit_child_item(self.alt, sink)


struct WhenSomeNode[
    T: Movable & Deinitable,
    io: ImmOrigin,
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], T) -> None,
](HtmlNode):
    """Conditional `Optional[T]` emitter invoking `lambda (mut w: HtmlWriter, val)` when present.
    """

    var opt: Pointer[Optional[Self.T], Self.io]
    var _f: Self.F

    def __init__(
        out self, opt: Pointer[Optional[Self.T], Self.io], var f: Self.F
    ):
        self.opt = opt
        self._f = f^

    def or_else[
        Alt: AnyType
    ](deinit self, var alt: Alt) -> WhenSomeOrNode[
        Self.T, Self.io, Self.F, Alt
    ] where (conforms_to(Alt, Movable) and conforms_to(Alt, Deinitable)):
        """Emit `alt` (`HtmlNode` or `Writable`) when `opt` is `.none`."""
        return WhenSomeOrNode[Self.T, Self.io, Self.F, Alt](
            self.opt, self._f^, alt^
        )

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if case .some(ref val) = self.opt[]:
            var writer = HtmlWriter(Pointer(to=sink))
            self._f(writer, val)


def when_some[
    T: Movable & Deinitable,
    io: ImmOrigin,
    //,
    F: def[bo: MutOrigin, so: MutOrigin](mut HtmlWriter[bo, so], T) -> None,
](ref[io] opt: Optional[T], var f: F) -> WhenSomeNode[T, io, F]:
    """Emit when `opt` is `.some(val)`, borrowing `val` with zero copies."""
    return WhenSomeNode[T, io, F](Pointer(to=opt), f^)


# ---------------------------------------------------------------------------
# 6. General-Purpose Composable `HtmlNode` Pipelines (`NodeWrapper`/`Wrap` & `HtmlWrapper`/`HtmlPipe`)
# ---------------------------------------------------------------------------


trait NodeWrapper(Movable & Deinitable):
    """Composable transformation wrapping an inner `HtmlNode`, carrying only its own state.

    Use with `wrap(...)` to compose per-layer wrappers without any shared context god-struct:
    - Threading (`|`): `outer | inner | leaf` (or `outer | inner | frag[a, b]`)
    - Nesting (`[...]`): `outer[inner[a, b]]` (Hiccup/Reagent-style with implicit `frag[...]`)
    """

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        ...


struct _BorrowedNodeWrap[
    W: NodeWrapper,
    Inner: HtmlNode,
    w_origin: ImmOrigin,
    inner_origin: ImmOrigin,
](HtmlNode):
    """Zero-copy internal bridge forwarding an outer `NodeWrapper` into an inner `NodeWrapper`.
    """

    var _wrapper: Pointer[Self.W, Self.w_origin]
    var _inner: Pointer[Self.Inner, Self.inner_origin]

    def __init__(
        out self,
        wrapper: Pointer[Self.W, Self.w_origin],
        inner: Pointer[Self.Inner, Self.inner_origin],
    ):
        self._wrapper = wrapper
        self._inner = inner

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        self._wrapper[].wrap(self._inner[], sink)


struct ChainedWrapper[
    Outer: NodeWrapper,
    Inner: NodeWrapper,
](NodeWrapper, UnsafeAuditedCapture):
    """Zero-copy composition wrapping `Outer` around `Inner` where each layer owns its own fields.
    """

    var outer: Self.Outer
    var inner: Self.Inner

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Outer]()
        require_owned_capture[Self.Inner]()

    def __init__(out self, var outer: Self.Outer, var inner: Self.Inner):
        self.outer = outer^
        self.inner = inner^

    def wrap[
        View: HtmlNode, o: MutOrigin
    ](self, inner: View, mut sink: HtmlSink[o]):
        var mid = _BorrowedNodeWrap[
            Self.Inner, View, origin_of(self.inner), origin_of(inner)
        ](Pointer(to=self.inner), Pointer(to=inner))
        self.outer.wrap(mid, sink)


struct WrappedHtml[
    W: NodeWrapper,
    Inner: HtmlNode,
](HtmlNode, UnsafeAuditedCapture):
    """Any `Inner` `HtmlNode` composed with a `NodeWrapper` chain — directly usable as an `HtmlNode`.
    """

    var wrapper: Self.W
    var inner: Self.Inner

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.W]()
        require_owned_capture[Self.Inner]()

    def __init__(out self, var wrapper: Self.W, var inner: Self.Inner):
        self.wrapper = wrapper^
        self.inner = inner^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        self.wrapper.wrap(self.inner, sink)


@fieldwise_init
struct _StatelessPipeWrap[
    W: HtmlWrapper,
](Copyable, ImplicitlyCopyable, NodeWrapper, UnsafeAuditedCapture):
    """Zero-byte adapter allowing any context-free `HtmlWrapper` / `HtmlPipe` to compose with `Wrap`.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        comptime assert Self.W.Ctx == NoneType, (
            "Only context-free HtmlWrapper (Ctx == NoneType) can compose with"
            " Wrap"
        )
        var none_val = NoneType()
        var ctx_ptr = Pointer[Self.W.Ctx, origin_of(none_val)](
            unsafe_from_address=Int(Pointer(to=none_val))
        )
        Self.W.wrap(inner, ctx_ptr[], sink)


struct Wrap[
    W: NodeWrapper,
](NodeWrapper, UnsafeAuditedCapture):
    """Value-carrying composable HTML wrapper supporting `|` threading and `[...]` nesting.

    - `outer | inner` -> `Wrap[ChainedWrapper[Outer, Inner]]`
    - `outer | leaf_node` -> `WrappedHtml[Outer, Leaf]` (already an `HtmlNode`!)
    - `outer[child1, child2, ...]` -> `WrappedHtml[Outer, FragMulti[...]]` (already an `HtmlNode`!)
    - `outer()` -> `WrappedHtml[Outer, EmptyNode]`
    """

    var wrapper: Self.W

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.W]()

    def __init__(out self, var wrapper: Self.W):
        self.wrapper = wrapper^

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        self.wrapper.wrap(inner, sink)

    def __or__[
        Next: NodeWrapper
    ](deinit self, var next: Next) -> Wrap[ChainedWrapper[Self.W, Next]]:
        """Thread-compose another `NodeWrapper` or `Wrap[...]` inside this wrapper (`a | b`).
        """
        return Wrap[ChainedWrapper[Self.W, Next]](
            ChainedWrapper[Self.W, Next](self.wrapper^, next^)
        )

    def __or__[
        P: HtmlWrapper
    ](deinit self, next: P) -> Wrap[
        ChainedWrapper[Self.W, _StatelessPipeWrap[P]]
    ]:
        """Thread-compose a context-free `comptime` `HtmlWrapper` or `HtmlPipe` inside this `Wrap`.
        """
        comptime assert (
            P.Ctx == NoneType
        ), "Composing Wrap with HtmlPipe/HtmlWrapper requires Ctx == NoneType"
        _ = next
        return Wrap[ChainedWrapper[Self.W, _StatelessPipeWrap[P]]](
            ChainedWrapper[Self.W, _StatelessPipeWrap[P]](
                self.wrapper^, _StatelessPipeWrap[P]()
            )
        )

    def __or__[
        View: HtmlNode
    ](deinit self, var view: View) -> WrappedHtml[Self.W, View]:
        """Thread a concrete `HtmlNode` (e.g. `frag[...]`, tag, or page node) into this wrapper.
        """
        return WrappedHtml[Self.W, View](self.wrapper^, view^)

    def __getitem__[
        C0: Movable & Deinitable
    ](deinit self, var c0: C0) -> WrappedHtml[Self.W, _Children1[C0]]:
        return WrappedHtml[Self.W, _Children1[C0]](
            self.wrapper^, _Children1[C0](c0^)
        )

    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](deinit self, var c0: C0, var c1: C1) -> WrappedHtml[
        Self.W, _Children2[C0, C1]
    ]:
        return WrappedHtml[Self.W, _Children2[C0, C1]](
            self.wrapper^, _Children2[C0, C1](c0^, c1^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](deinit self, var c0: C0, var c1: C1, var c2: C2) -> WrappedHtml[
        Self.W, _Children3[C0, C1, C2]
    ]:
        return WrappedHtml[Self.W, _Children3[C0, C1, C2]](
            self.wrapper^, _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](
        deinit self, var c0: C0, var c1: C1, var c2: C2, var c3: C3
    ) -> WrappedHtml[Self.W, _Children4[C0, C1, C2, C3]]:
        return WrappedHtml[Self.W, _Children4[C0, C1, C2, C3]](
            self.wrapper^, _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        deinit self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> WrappedHtml[Self.W, _Children5[C0, C1, C2, C3, C4]]:
        return WrappedHtml[Self.W, _Children5[C0, C1, C2, C3, C4]](
            self.wrapper^,
            _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^),
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> WrappedHtml[Self.W, _Children6[C0, C1, C2, C3, C4, C5]]:
        return WrappedHtml[Self.W, _Children6[C0, C1, C2, C3, C4, C5]](
            self.wrapper^,
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    def __getitem__[
        *Cs: AnyType
    ](deinit self, var *children: *Cs) -> WrappedHtml[
        Self.W, FragMulti[*Cs]
    ] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        """Hiccup/Reagent-style component nesting (`outer[child1, child2, ...]`).
        """
        return WrappedHtml[Self.W, FragMulti[*Cs]](
            self.wrapper^, FragMulti[*Cs](Tuple[*Cs](*children^))
        )

    def __call__(deinit self) -> WrappedHtml[Self.W, EmptyNode]:
        """Wrap an empty fragment (`outer()`)."""
        return WrappedHtml[Self.W, EmptyNode](self.wrapper^, EmptyNode())

    def apply[
        View: HtmlNode
    ](deinit self, var view: View) -> WrappedHtml[Self.W, View]:
        """Apply this wrapper to `view` (equivalent to `outer | view`)."""
        return WrappedHtml[Self.W, View](self.wrapper^, view^)


def wrap[W: NodeWrapper](var w: W) -> Wrap[W]:
    """Lift any `NodeWrapper` into a composable `Wrap` supporting `|` threading and `[...]` nesting.
    """
    return Wrap[W](w^)


trait HtmlWrapper:
    """Zero-byte `comptime` transformation wrapping an inner `HtmlNode` with optional context `Ctx`.

    Compose arbitrarily many wrappers at `comptime` via `pipe[W1, W2, ...]()` or `|` / `.then[...]`.
    Set `comptime Ctx = NoneType` for context-free wrappers (which compose freely with any `Ctx`
    pipeline and with runtime `Wrap[...]` values).
    """

    comptime Ctx: Copyable & Deinitable

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: Self.Ctx, mut sink: HtmlSink[o]):
        ...


struct _BorrowedWrappedNode[
    Wrapper: HtmlWrapper,
    Inner: HtmlNode,
    inner_origin: ImmOrigin,
    ctx_origin: ImmOrigin,
](HtmlNode):
    """Zero-copy internal bridge forwarding an outer `HtmlWrapper` into an inner `HtmlWrapper`.
    """

    var _inner: Pointer[Self.Inner, Self.inner_origin]
    var _ctx: Pointer[Self.Wrapper.Ctx, Self.ctx_origin]

    def __init__(
        out self,
        inner: Pointer[Self.Inner, Self.inner_origin],
        ctx: Pointer[Self.Wrapper.Ctx, Self.ctx_origin],
    ):
        self._inner = inner
        self._ctx = ctx

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        Self.Wrapper.wrap(self._inner[], self._ctx[], sink)


struct ComposedWrapper[
    Outer: HtmlWrapper,
    Inner: HtmlWrapper,
](HtmlWrapper):
    """Compile-time composition wrapping `Outer` around `Inner` with zero copies or allocations.

    Allows `NoneType` wrappers to compose seamlessly with any typed `Ctx` wrapper.
    """

    comptime Ctx = Self.Inner.Ctx if Self.Outer.Ctx == NoneType else Self.Outer.Ctx

    @staticmethod
    def wrap[
        View: HtmlNode, o: MutOrigin
    ](inner: View, ctx: Self.Ctx, mut sink: HtmlSink[o]):
        comptime assert (
            Self.Outer.Ctx == Self.Inner.Ctx
            or Self.Outer.Ctx == NoneType
            or Self.Inner.Ctx == NoneType
        ), (
            "ComposedWrapper requires matching HtmlWrapper.Ctx types (or"
            " NoneType)"
        )
        comptime if Self.Outer.Ctx == NoneType:
            var outer_none = NoneType()
            var outer_ctx = Pointer[Self.Outer.Ctx, origin_of(outer_none)](
                unsafe_from_address=Int(Pointer(to=outer_none))
            )
            var inner_ctx = Pointer[Self.Inner.Ctx, origin_of(ctx)](
                unsafe_from_address=Int(Pointer(to=ctx))
            )
            var mid = _BorrowedWrappedNode[
                Self.Inner, View, origin_of(inner), origin_of(ctx)
            ](Pointer(to=inner), inner_ctx)
            Self.Outer.wrap(mid, outer_ctx[], sink)
        elif Self.Inner.Ctx == NoneType:
            var inner_none = NoneType()
            var inner_ctx = Pointer[Self.Inner.Ctx, origin_of(inner_none)](
                unsafe_from_address=Int(Pointer(to=inner_none))
            )
            var outer_ctx = Pointer[Self.Outer.Ctx, origin_of(ctx)](
                unsafe_from_address=Int(Pointer(to=ctx))
            )
            var mid = _BorrowedWrappedNode[
                Self.Inner, View, origin_of(inner), origin_of(inner_none)
            ](Pointer(to=inner), inner_ctx)
            Self.Outer.wrap(mid, outer_ctx[], sink)
        else:
            var outer_ctx = Pointer[Self.Outer.Ctx, origin_of(ctx)](
                unsafe_from_address=Int(Pointer(to=ctx))
            )
            var inner_ctx = Pointer[Self.Inner.Ctx, origin_of(ctx)](
                unsafe_from_address=Int(Pointer(to=ctx))
            )
            var mid = _BorrowedWrappedNode[
                Self.Inner, View, origin_of(inner), origin_of(ctx)
            ](Pointer(to=inner), inner_ctx)
            Self.Outer.wrap(mid, outer_ctx[], sink)


def _assert_compatible_ctx[Outer: HtmlWrapper, Inner: HtmlWrapper]():
    comptime assert (
        Outer.Ctx == Inner.Ctx or Outer.Ctx == NoneType or Inner.Ctx == NoneType
    ), "ComposedWrapper requires matching HtmlWrapper.Ctx types (or NoneType)"


struct WrappedNode[
    Wrapper: HtmlWrapper,
    Inner: HtmlNode,
](HtmlNode, UnsafeAuditedCapture):
    """Any `Inner` `HtmlNode` composed with a `comptime` `HtmlWrapper` pipeline and `ctx`.
    """

    var inner: Self.Inner
    var ctx: Self.Wrapper.Ctx

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Inner]()
        require_owned_capture[Self.Wrapper.Ctx]()

    def __init__(out self, var inner: Self.Inner, var ctx: Self.Wrapper.Ctx):
        self.inner = inner^
        self.ctx = ctx^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        Self.Wrapper.wrap(self.inner, self.ctx, sink)


struct BoundPipe[
    Wrapper: HtmlWrapper,
    View: HtmlNode,
](HtmlNode, UnsafeAuditedCapture):
    """An `HtmlNode` piped onto an `HtmlPipe` (`p1 | p2 | node` or `p1[a, b]`).

    - When `Wrapper.Ctx == NoneType`, `BoundPipe` IS directly emittable as an `HtmlNode`.
    - When `Wrapper.Ctx != NoneType`, invoke `(ctx)` to bind context and emit.
    """

    var view: Self.View

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert Self.Wrapper.Ctx == NoneType, (
            "BoundPipe with non-NoneType Ctx must be called with (ctx) before"
            " capturing as an HtmlNode"
        )
        require_owned_capture[Self.View]()

    def __init__(out self, var view: Self.View):
        self.view = view^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime assert (
            Self.Wrapper.Ctx == NoneType
        ), "BoundPipe requires calling (ctx) when HtmlWrapper.Ctx != NoneType"
        var none_val = NoneType()
        var ctx_ptr = Pointer[Self.Wrapper.Ctx, origin_of(none_val)](
            unsafe_from_address=Int(Pointer(to=none_val))
        )
        Self.Wrapper.wrap(self.view, ctx_ptr[], sink)

    def __call__(
        deinit self, var ctx: Self.Wrapper.Ctx
    ) -> WrappedNode[Self.Wrapper, Self.View]:
        """Supply `ctx` to materialize the composed `HtmlNode`."""
        return WrappedNode[Self.Wrapper, Self.View](self.view^, ctx^)


struct HtmlPipe[
    Wrapper: HtmlWrapper,
](Copyable, HtmlWrapper, ImplicitlyCopyable):
    """General-purpose `comptime` HTML composition pipeline (`pipe[A, B]() | C() | node`).

    Conforms to `HtmlWrapper` itself so nested pipelines compose freely via `|` or `pipe[...]`.
    Supports:
    - Threading (`|`): `p1 | p2 | node`, `p1 | Wrap(...) | node` (when `Ctx == NoneType`)
    - Nesting (`[...]`): `p1[child1, child2]` (directly an `HtmlNode` when `Ctx == NoneType`, or `(ctx)` when contextful)
    - Direct call: `p1(node, ctx)` or `p1(node)` (when `Ctx == NoneType`)
    Works transparently with `stream_outlet()` DSD Suspense.
    """

    comptime Ctx = Self.Wrapper.Ctx

    def __init__(out self):
        pass

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: Self.Wrapper.Ctx, mut sink: HtmlSink[o]):
        Self.Wrapper.wrap(inner, ctx, sink)

    def then[
        Next: HtmlWrapper
    ](self) -> HtmlPipe[ComposedWrapper[Self.Wrapper, Next]]:
        """Compose `Next` inside the current pipeline (outermost -> innermost).
        """
        comptime assert (
            Self.Wrapper.Ctx == Next.Ctx
            or Self.Wrapper.Ctx == NoneType
            or Next.Ctx == NoneType
        ), "HtmlPipe.then requires matching HtmlWrapper.Ctx types (or NoneType)"
        return HtmlPipe[ComposedWrapper[Self.Wrapper, Next]]()

    def __or__[
        Next: HtmlWrapper
    ](self, next: Next) -> HtmlPipe[ComposedWrapper[Self.Wrapper, Next]]:
        """Pipe-compose an `HtmlWrapper` or nested `HtmlPipe` inside this pipeline (`p1 | p2`).
        """
        comptime assert (
            Self.Wrapper.Ctx == Next.Ctx
            or Self.Wrapper.Ctx == NoneType
            or Next.Ctx == NoneType
        ), "HtmlPipe `|` requires matching HtmlWrapper.Ctx types (or NoneType)"
        _ = next
        return HtmlPipe[ComposedWrapper[Self.Wrapper, Next]]()

    def __or__[
        NW: NodeWrapper
    ](self, var next: NW) -> Wrap[
        ChainedWrapper[_StatelessPipeWrap[Self.Wrapper], NW]
    ]:
        """Compose a context-free `comptime` `HtmlPipe` with a value-carrying `NodeWrapper` / `Wrap`.
        """
        comptime assert Self.Wrapper.Ctx == NoneType, (
            "Composing HtmlPipe with Wrap/NodeWrapper requires HtmlPipe.Ctx =="
            " NoneType"
        )
        return Wrap[ChainedWrapper[_StatelessPipeWrap[Self.Wrapper], NW]](
            ChainedWrapper[_StatelessPipeWrap[Self.Wrapper], NW](
                _StatelessPipeWrap[Self.Wrapper](), next^
            )
        )

    def __or__[
        View: HtmlNode
    ](self, var view: View) -> BoundPipe[Self.Wrapper, View]:
        """Pipe a concrete `HtmlNode` onto this pipeline (`p1 | p2 | node` or `(p1 | p2 | node)(ctx)`).
        """
        return BoundPipe[Self.Wrapper, View](view^)

    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundPipe[Self.Wrapper, _Children1[C0]]:
        return BoundPipe[Self.Wrapper, _Children1[C0]](_Children1[C0](c0^))

    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundPipe[
        Self.Wrapper, _Children2[C0, C1]
    ]:
        return BoundPipe[Self.Wrapper, _Children2[C0, C1]](
            _Children2[C0, C1](c0^, c1^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundPipe[
        Self.Wrapper, _Children3[C0, C1, C2]
    ]:
        return BoundPipe[Self.Wrapper, _Children3[C0, C1, C2]](
            _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundPipe[
        Self.Wrapper, _Children4[C0, C1, C2, C3]
    ]:
        return BoundPipe[Self.Wrapper, _Children4[C0, C1, C2, C3]](
            _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundPipe[Self.Wrapper, _Children5[C0, C1, C2, C3, C4]]:
        return BoundPipe[Self.Wrapper, _Children5[C0, C1, C2, C3, C4]](
            _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)
        )

    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundPipe[Self.Wrapper, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundPipe[Self.Wrapper, _Children6[C0, C1, C2, C3, C4, C5]](
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^)
        )

    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundPipe[
        Self.Wrapper, FragMulti[*Cs]
    ] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        """Hiccup/Reagent-style component nesting (`p[child1, child2]` or `p[child1, child2](ctx)`).
        """
        return BoundPipe[Self.Wrapper, FragMulti[*Cs]](
            FragMulti[*Cs](Tuple[*Cs](*children^))
        )

    def apply[
        View: HtmlNode
    ](self, var view: View, var ctx: Self.Wrapper.Ctx) -> WrappedNode[
        Self.Wrapper, View
    ]:
        """Apply this pipeline to `view` with context `ctx` (equivalent to `(p | view)(ctx)`).
        """
        return WrappedNode[Self.Wrapper, View](view^, ctx^)

    def apply[
        View: HtmlNode
    ](self, var view: View) -> WrappedNode[Self.Wrapper, View]:
        """Apply a context-free pipeline (`Ctx == NoneType`) directly to `view`.
        """
        comptime assert Self.Wrapper.Ctx == NoneType, (
            "HtmlPipe.apply(view) without ctx requires HtmlWrapper.Ctx =="
            " NoneType"
        )
        var none_val = NoneType()
        var ctx_copy = Pointer[Self.Wrapper.Ctx, origin_of(none_val)](
            unsafe_from_address=Int(Pointer(to=none_val))
        )[].copy()
        return WrappedNode[Self.Wrapper, View](view^, ctx_copy^)


def pipe[W1: HtmlWrapper]() -> HtmlPipe[W1]:
    """Create a `comptime` `HtmlPipe` rooted at `W1` (extend arbitrarily via `|` or `.then[...]`).
    """
    return HtmlPipe[W1]()


def pipe[
    W1: HtmlWrapper, W2: HtmlWrapper
]() -> HtmlPipe[ComposedWrapper[W1, W2]]:
    """Create a `comptime` `HtmlPipe` threading `W1 | W2` outermost -> innermost.
    """
    _assert_compatible_ctx[W1, W2]()
    return HtmlPipe[ComposedWrapper[W1, W2]]()


def pipe[
    W1: HtmlWrapper, W2: HtmlWrapper, W3: HtmlWrapper
]() -> HtmlPipe[ComposedWrapper[W1, ComposedWrapper[W2, W3]]]:
    """Create a `comptime` `HtmlPipe` threading `W1 | W2 | W3` outermost -> innermost.
    """
    _assert_compatible_ctx[W2, W3]()
    _assert_compatible_ctx[W1, ComposedWrapper[W2, W3]]()
    return HtmlPipe[ComposedWrapper[W1, ComposedWrapper[W2, W3]]]()


def pipe[
    W1: HtmlWrapper, W2: HtmlWrapper, W3: HtmlWrapper, W4: HtmlWrapper
]() -> HtmlPipe[
    ComposedWrapper[W1, ComposedWrapper[W2, ComposedWrapper[W3, W4]]]
]:
    """Create a `comptime` `HtmlPipe` threading `W1 | W2 | W3 | W4` outermost -> innermost.
    """
    _assert_compatible_ctx[W3, W4]()
    _assert_compatible_ctx[W2, ComposedWrapper[W3, W4]]()
    _assert_compatible_ctx[W1, ComposedWrapper[W2, ComposedWrapper[W3, W4]]]()
    return HtmlPipe[
        ComposedWrapper[W1, ComposedWrapper[W2, ComposedWrapper[W3, W4]]]
    ]()


def pipe[
    W1: HtmlWrapper,
    W2: HtmlWrapper,
    W3: HtmlWrapper,
    W4: HtmlWrapper,
    W5: HtmlWrapper,
]() -> HtmlPipe[
    ComposedWrapper[
        W1, ComposedWrapper[W2, ComposedWrapper[W3, ComposedWrapper[W4, W5]]]
    ]
]:
    """Create a `comptime` `HtmlPipe` threading `W1 | W2 | W3 | W4 | W5` outermost -> innermost.
    """
    _assert_compatible_ctx[W4, W5]()
    _assert_compatible_ctx[W3, ComposedWrapper[W4, W5]]()
    _assert_compatible_ctx[W2, ComposedWrapper[W3, ComposedWrapper[W4, W5]]]()
    _assert_compatible_ctx[
        W1, ComposedWrapper[W2, ComposedWrapper[W3, ComposedWrapper[W4, W5]]]
    ]()
    return HtmlPipe[
        ComposedWrapper[
            W1,
            ComposedWrapper[W2, ComposedWrapper[W3, ComposedWrapper[W4, W5]]],
        ]
    ]()


def pipe[
    W1: HtmlWrapper,
    W2: HtmlWrapper,
    W3: HtmlWrapper,
    W4: HtmlWrapper,
    W5: HtmlWrapper,
    W6: HtmlWrapper,
]() -> HtmlPipe[
    ComposedWrapper[
        W1,
        ComposedWrapper[
            W2,
            ComposedWrapper[W3, ComposedWrapper[W4, ComposedWrapper[W5, W6]]],
        ],
    ]
]:
    """Create a `comptime` `HtmlPipe` threading 6 `HtmlWrapper`s (compose arbitrarily deeper via `|`).
    """
    comptime Tail4 = ComposedWrapper[W5, W6]
    comptime Tail3 = ComposedWrapper[W4, Tail4]
    comptime Tail2 = ComposedWrapper[W3, Tail3]
    comptime Tail1 = ComposedWrapper[W2, Tail2]
    _assert_compatible_ctx[W5, W6]()
    _assert_compatible_ctx[W4, Tail4]()
    _assert_compatible_ctx[W3, Tail3]()
    _assert_compatible_ctx[W2, Tail2]()
    _assert_compatible_ctx[W1, Tail1]()
    return HtmlPipe[ComposedWrapper[W1, Tail1]]()


def _apply_step_wrapper[
    W: AnyType, Inner: HtmlNode, o: MutOrigin
](wrapper: W, inner: Inner, mut sink: HtmlSink[o]):
    """Apply either a `NodeWrapper` or context-free `HtmlWrapper` (`Ctx == NoneType`).
    """
    comptime if conforms_to(W, NodeWrapper):
        wrapper.wrap(inner, sink)
    elif conforms_to(W, HtmlWrapper):
        comptime assert W.Ctx == NoneType, (
            "chain/thread steps conforming to HtmlWrapper must have Ctx =="
            " NoneType"
        )
        var none_val = NoneType()
        var ctx_ptr = Pointer[W.Ctx, origin_of(none_val)](
            unsafe_from_address=Int(Pointer(to=none_val))
        )
        W.wrap(inner, ctx_ptr[], sink)
    else:
        comptime assert False, (
            "Every wrapper step in chain/thread must conform to NodeWrapper"
            " or context-free HtmlWrapper"
        )


struct _ThreadWrapStep[
    idx: Int,
    tup_origin: ImmOrigin,
    inner_origin: ImmOrigin,
    Inner: HtmlNode,
    *Ws: AnyType,
](HtmlNode) where (
    Ws.all_conforms_to[Movable]() and Ws.all_conforms_to[Deinitable]()
):
    var _tup: Pointer[Tuple[*Self.Ws], Self.tup_origin]
    var _inner: Pointer[Self.Inner, Self.inner_origin]

    def __init__(
        out self,
        tup: Pointer[Tuple[*Self.Ws], Self.tup_origin],
        inner: Pointer[Self.Inner, Self.inner_origin],
    ):
        self._tup = tup
        self._inner = inner

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime if Self.idx >= len(Self.Ws):
            self._inner[].emit_node(sink)
        else:
            var rest = _ThreadWrapStep[
                Self.idx + 1,
                Self.tup_origin,
                Self.inner_origin,
                Self.Inner,
                *Self.Ws,
            ](self._tup, self._inner)
            _apply_step_wrapper(self._tup[][Self.idx], rest, sink)


struct ThreadWrap[*Ws: AnyType](NodeWrapper, UnsafeAuditedCapture) where (
    Ws.all_conforms_to[Movable]() and Ws.all_conforms_to[Deinitable]()
):
    """Flat MLIR `!kgen.pack`-backed wrapper chain of arbitrary length (`chain(w1, w2, ...)`).
    """

    var wrappers: Tuple[*Self.Ws]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Tuple[*Self.Ws]]()

    def __init__(out self, var wrappers: Tuple[*Self.Ws]):
        comptime for i in range(len(Self.Ws)):
            comptime assert conforms_to(Self.Ws[i], NodeWrapper) or conforms_to(
                Self.Ws[i], HtmlWrapper
            ), (
                "Every argument to chain(...) must conform to NodeWrapper or"
                " context-free HtmlWrapper"
            )
        self.wrappers = wrappers^

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        var step = _ThreadWrapStep[
            0, origin_of(self.wrappers), origin_of(inner), Inner, *Self.Ws
        ](Pointer(to=self.wrappers), Pointer(to=inner))
        step.emit_node(sink)


struct _ThreadNodeStep[
    idx: Int,
    tup_origin: ImmOrigin,
    *Steps: AnyType,
](HtmlNode) where (
    Steps.all_conforms_to[Movable]() and Steps.all_conforms_to[Deinitable]()
):
    var _tup: Pointer[Tuple[*Self.Steps], Self.tup_origin]

    @inline(.always)
    def __init__(out self, tup: Pointer[Tuple[*Self.Steps], Self.tup_origin]):
        self._tup = tup

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime last = len(Self.Steps) - 1
        comptime if Self.idx == last:
            emit_child_item(self._tup[][Self.idx], sink)
        else:
            var rest = _ThreadNodeStep[
                Self.idx + 1, Self.tup_origin, *Self.Steps
            ](self._tup)
            _apply_step_wrapper(self._tup[][Self.idx], rest, sink)


struct ThreadNode[*Steps: AnyType](HtmlNode, UnsafeAuditedCapture) where (
    Steps.all_conforms_to[Movable]() and Steps.all_conforms_to[Deinitable]()
):
    """Arbitrary-length Clojure `(-> outer group leaf)` HTML threading node backed by `!kgen.pack`.
    """

    var steps: Tuple[*Self.Steps]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Tuple[*Self.Steps]]()

    def __init__(out self, var steps: Tuple[*Self.Steps]):
        comptime assert (
            len(Self.Steps) >= 1
        ), "thread(...) requires at least one step"
        comptime last = len(Self.Steps) - 1
        comptime for i in range(last):
            comptime assert conforms_to(
                Self.Steps[i], NodeWrapper
            ) or conforms_to(Self.Steps[i], HtmlWrapper), (
                "Every non-final step in thread(...) must conform to"
                " NodeWrapper or context-free HtmlWrapper"
            )
        comptime assert conforms_to(Self.Steps[last], HtmlNode) or conforms_to(
            Self.Steps[last], Writable
        ), "Final step in thread(...) must conform to HtmlNode or Writable"
        self.steps = steps^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var step = _ThreadNodeStep[0, origin_of(self.steps), *Self.Steps](
            Pointer(to=self.steps)
        )
        step.emit_node(sink)


def chain[
    *Ws: AnyType
](var *wrappers: *Ws) -> Wrap[ThreadWrap[*Ws]] where (
    Ws.all_conforms_to[Movable]() and Ws.all_conforms_to[Deinitable]()
):
    """Compose arbitrarily many `NodeWrapper`s and/or context-free `HtmlPipe`s into one flat `Wrap`.
    """
    return Wrap[ThreadWrap[*Ws]](ThreadWrap[*Ws](Tuple[*Ws](*wrappers^)))


def thread[
    *Steps: AnyType
](var *steps: *Steps) -> ThreadNode[*Steps] where (
    Steps.all_conforms_to[Movable]() and Steps.all_conforms_to[Deinitable]()
):
    """Thread arbitrarily many outer wrappers onto a final `HtmlNode` (Mojo mirror of `(-> a b c)`).
    """
    return ThreadNode[*Steps](Tuple[*Steps](*steps^))
