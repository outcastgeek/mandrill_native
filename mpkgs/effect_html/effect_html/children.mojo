"""Zero-Tuple fixed-arity `HtmlNode` child groups (`_Children1`..`_Children12`) and `HtmlEscapingWriter`.

Avoids Mojo 1.3 `Tuple[*Cs](*children^)` / `VariadicPack::consume_elements` instantiation overhead
at `-O0` for the 1..12 child arities used across HTML elements, fragments, conditionals, and layout
pipelines, cutting nested-tree symbol sizes by ~50-200x with zero API change.
"""

from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .elements import HtmlNode
from .sink import HtmlSink


struct HtmlEscapingWriter[
    buf_origin: MutOrigin,
    sink_origin: MutOrigin,
](Writer):
    """Zero-allocation `Writer` that HTML-escapes every byte directly into `HtmlSink`.
    """

    var _sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin]

    @inline(.always)
    def __init__(
        out self,
        sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin],
    ):
        self._sink = sink

    @inline(.always)
    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        self._sink[].write_escaped_bytes(bytes)

    @inline(.always)
    def write_string(mut self, string: StringSpan):
        self._sink[].write_escaped_bytes(string.as_bytes())


@inline(.always)
def _assert_html_child[T: AnyType]():
    comptime assert conforms_to(T, HtmlNode) or conforms_to(
        T, Writable
    ), "Every HTML child must conform to HtmlNode or Writable"


@inline(.always)
def emit_child_item[
    T: AnyType, origin: MutOrigin
](item: T, mut sink: HtmlSink[origin]):
    """Emit a child item: `HtmlNode` via `emit_node`, or `Writable` via zero-alloc HTML escaping.
    """
    comptime if conforms_to(T, HtmlNode):
        item.emit_node(sink)
    elif conforms_to(T, Writable):
        if not sink.is_emitting():
            return
        var writer = HtmlEscapingWriter(Pointer(to=sink))
        item.write_to(writer)
    else:
        comptime assert False, "HTML child must conform to HtmlNode or Writable"


struct _Children1[C0: Movable & Deinitable](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()

    @inline(.always)
    def __init__(out self, var c0: Self.C0):
        _assert_html_child[Self.C0]()
        self.c0 = c0^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)


struct _Children2[C0: Movable & Deinitable, C1: Movable & Deinitable](
    HtmlNode, UnsafeAuditedCapture
):
    var c0: Self.C0
    var c1: Self.C1

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()

    @inline(.always)
    def __init__(out self, var c0: Self.C0, var c1: Self.C1):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        self.c0 = c0^
        self.c1 = c1^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)


struct _Children3[
    C0: Movable & Deinitable,
    C1: Movable & Deinitable,
    C2: Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()

    @inline(.always)
    def __init__(out self, var c0: Self.C0, var c1: Self.C1, var c2: Self.C2):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)


struct _Children4[
    C0: Movable & Deinitable,
    C1: Movable & Deinitable,
    C2: Movable & Deinitable,
    C3: Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)


struct _Children5[
    C0: Movable & Deinitable,
    C1: Movable & Deinitable,
    C2: Movable & Deinitable,
    C3: Movable & Deinitable,
    C4: Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3
    var c4: Self.C4

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()
        require_owned_capture[Self.C4]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
        var c4: Self.C4,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        _assert_html_child[Self.C4]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^
        self.c4 = c4^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)
        if sink.has_error():
            return
        emit_child_item(self.c4, sink)


struct _Children6[
    C0: Movable & Deinitable,
    C1: Movable & Deinitable,
    C2: Movable & Deinitable,
    C3: Movable & Deinitable,
    C4: Movable & Deinitable,
    C5: Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3
    var c4: Self.C4
    var c5: Self.C5

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()
        require_owned_capture[Self.C4]()
        require_owned_capture[Self.C5]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
        var c4: Self.C4,
        var c5: Self.C5,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        _assert_html_child[Self.C4]()
        _assert_html_child[Self.C5]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^
        self.c4 = c4^
        self.c5 = c5^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)
        if sink.has_error():
            return
        emit_child_item(self.c4, sink)
        if sink.has_error():
            return
        emit_child_item(self.c5, sink)


struct _Children7[
    C0: Movable & Deinitable,
    C1: Movable & Deinitable,
    C2: Movable & Deinitable,
    C3: Movable & Deinitable,
    C4: Movable & Deinitable,
    C5: Movable & Deinitable,
    C6: Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3
    var c4: Self.C4
    var c5: Self.C5
    var c6: Self.C6

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()
        require_owned_capture[Self.C4]()
        require_owned_capture[Self.C5]()
        require_owned_capture[Self.C6]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
        var c4: Self.C4,
        var c5: Self.C5,
        var c6: Self.C6,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        _assert_html_child[Self.C4]()
        _assert_html_child[Self.C5]()
        _assert_html_child[Self.C6]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^
        self.c4 = c4^
        self.c5 = c5^
        self.c6 = c6^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)
        if sink.has_error():
            return
        emit_child_item(self.c4, sink)
        if sink.has_error():
            return
        emit_child_item(self.c5, sink)
        if sink.has_error():
            return
        emit_child_item(self.c6, sink)


struct _Children8[
    C0: Movable & Deinitable,
    C1: Movable & Deinitable,
    C2: Movable & Deinitable,
    C3: Movable & Deinitable,
    C4: Movable & Deinitable,
    C5: Movable & Deinitable,
    C6: Movable & Deinitable,
    C7: Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3
    var c4: Self.C4
    var c5: Self.C5
    var c6: Self.C6
    var c7: Self.C7

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()
        require_owned_capture[Self.C4]()
        require_owned_capture[Self.C5]()
        require_owned_capture[Self.C6]()
        require_owned_capture[Self.C7]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
        var c4: Self.C4,
        var c5: Self.C5,
        var c6: Self.C6,
        var c7: Self.C7,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        _assert_html_child[Self.C4]()
        _assert_html_child[Self.C5]()
        _assert_html_child[Self.C6]()
        _assert_html_child[Self.C7]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^
        self.c4 = c4^
        self.c5 = c5^
        self.c6 = c6^
        self.c7 = c7^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)
        if sink.has_error():
            return
        emit_child_item(self.c4, sink)
        if sink.has_error():
            return
        emit_child_item(self.c5, sink)
        if sink.has_error():
            return
        emit_child_item(self.c6, sink)
        if sink.has_error():
            return
        emit_child_item(self.c7, sink)


struct _Children9[
    C0: Movable & Deinitable,
    C1: Movable & Deinitable,
    C2: Movable & Deinitable,
    C3: Movable & Deinitable,
    C4: Movable & Deinitable,
    C5: Movable & Deinitable,
    C6: Movable & Deinitable,
    C7: Movable & Deinitable,
    C8: Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3
    var c4: Self.C4
    var c5: Self.C5
    var c6: Self.C6
    var c7: Self.C7
    var c8: Self.C8

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()
        require_owned_capture[Self.C4]()
        require_owned_capture[Self.C5]()
        require_owned_capture[Self.C6]()
        require_owned_capture[Self.C7]()
        require_owned_capture[Self.C8]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
        var c4: Self.C4,
        var c5: Self.C5,
        var c6: Self.C6,
        var c7: Self.C7,
        var c8: Self.C8,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        _assert_html_child[Self.C4]()
        _assert_html_child[Self.C5]()
        _assert_html_child[Self.C6]()
        _assert_html_child[Self.C7]()
        _assert_html_child[Self.C8]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^
        self.c4 = c4^
        self.c5 = c5^
        self.c6 = c6^
        self.c7 = c7^
        self.c8 = c8^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)
        if sink.has_error():
            return
        emit_child_item(self.c4, sink)
        if sink.has_error():
            return
        emit_child_item(self.c5, sink)
        if sink.has_error():
            return
        emit_child_item(self.c6, sink)
        if sink.has_error():
            return
        emit_child_item(self.c7, sink)
        if sink.has_error():
            return
        emit_child_item(self.c8, sink)


struct _Children10[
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
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3
    var c4: Self.C4
    var c5: Self.C5
    var c6: Self.C6
    var c7: Self.C7
    var c8: Self.C8
    var c9: Self.C9

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()
        require_owned_capture[Self.C4]()
        require_owned_capture[Self.C5]()
        require_owned_capture[Self.C6]()
        require_owned_capture[Self.C7]()
        require_owned_capture[Self.C8]()
        require_owned_capture[Self.C9]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
        var c4: Self.C4,
        var c5: Self.C5,
        var c6: Self.C6,
        var c7: Self.C7,
        var c8: Self.C8,
        var c9: Self.C9,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        _assert_html_child[Self.C4]()
        _assert_html_child[Self.C5]()
        _assert_html_child[Self.C6]()
        _assert_html_child[Self.C7]()
        _assert_html_child[Self.C8]()
        _assert_html_child[Self.C9]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^
        self.c4 = c4^
        self.c5 = c5^
        self.c6 = c6^
        self.c7 = c7^
        self.c8 = c8^
        self.c9 = c9^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)
        if sink.has_error():
            return
        emit_child_item(self.c4, sink)
        if sink.has_error():
            return
        emit_child_item(self.c5, sink)
        if sink.has_error():
            return
        emit_child_item(self.c6, sink)
        if sink.has_error():
            return
        emit_child_item(self.c7, sink)
        if sink.has_error():
            return
        emit_child_item(self.c8, sink)
        if sink.has_error():
            return
        emit_child_item(self.c9, sink)


struct _Children11[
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
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3
    var c4: Self.C4
    var c5: Self.C5
    var c6: Self.C6
    var c7: Self.C7
    var c8: Self.C8
    var c9: Self.C9
    var c10: Self.C10

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()
        require_owned_capture[Self.C4]()
        require_owned_capture[Self.C5]()
        require_owned_capture[Self.C6]()
        require_owned_capture[Self.C7]()
        require_owned_capture[Self.C8]()
        require_owned_capture[Self.C9]()
        require_owned_capture[Self.C10]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
        var c4: Self.C4,
        var c5: Self.C5,
        var c6: Self.C6,
        var c7: Self.C7,
        var c8: Self.C8,
        var c9: Self.C9,
        var c10: Self.C10,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        _assert_html_child[Self.C4]()
        _assert_html_child[Self.C5]()
        _assert_html_child[Self.C6]()
        _assert_html_child[Self.C7]()
        _assert_html_child[Self.C8]()
        _assert_html_child[Self.C9]()
        _assert_html_child[Self.C10]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^
        self.c4 = c4^
        self.c5 = c5^
        self.c6 = c6^
        self.c7 = c7^
        self.c8 = c8^
        self.c9 = c9^
        self.c10 = c10^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)
        if sink.has_error():
            return
        emit_child_item(self.c4, sink)
        if sink.has_error():
            return
        emit_child_item(self.c5, sink)
        if sink.has_error():
            return
        emit_child_item(self.c6, sink)
        if sink.has_error():
            return
        emit_child_item(self.c7, sink)
        if sink.has_error():
            return
        emit_child_item(self.c8, sink)
        if sink.has_error():
            return
        emit_child_item(self.c9, sink)
        if sink.has_error():
            return
        emit_child_item(self.c10, sink)


struct _Children12[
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
](HtmlNode, UnsafeAuditedCapture):
    var c0: Self.C0
    var c1: Self.C1
    var c2: Self.C2
    var c3: Self.C3
    var c4: Self.C4
    var c5: Self.C5
    var c6: Self.C6
    var c7: Self.C7
    var c8: Self.C8
    var c9: Self.C9
    var c10: Self.C10
    var c11: Self.C11

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C0]()
        require_owned_capture[Self.C1]()
        require_owned_capture[Self.C2]()
        require_owned_capture[Self.C3]()
        require_owned_capture[Self.C4]()
        require_owned_capture[Self.C5]()
        require_owned_capture[Self.C6]()
        require_owned_capture[Self.C7]()
        require_owned_capture[Self.C8]()
        require_owned_capture[Self.C9]()
        require_owned_capture[Self.C10]()
        require_owned_capture[Self.C11]()

    @inline(.always)
    def __init__(
        out self,
        var c0: Self.C0,
        var c1: Self.C1,
        var c2: Self.C2,
        var c3: Self.C3,
        var c4: Self.C4,
        var c5: Self.C5,
        var c6: Self.C6,
        var c7: Self.C7,
        var c8: Self.C8,
        var c9: Self.C9,
        var c10: Self.C10,
        var c11: Self.C11,
    ):
        _assert_html_child[Self.C0]()
        _assert_html_child[Self.C1]()
        _assert_html_child[Self.C2]()
        _assert_html_child[Self.C3]()
        _assert_html_child[Self.C4]()
        _assert_html_child[Self.C5]()
        _assert_html_child[Self.C6]()
        _assert_html_child[Self.C7]()
        _assert_html_child[Self.C8]()
        _assert_html_child[Self.C9]()
        _assert_html_child[Self.C10]()
        _assert_html_child[Self.C11]()
        self.c0 = c0^
        self.c1 = c1^
        self.c2 = c2^
        self.c3 = c3^
        self.c4 = c4^
        self.c5 = c5^
        self.c6 = c6^
        self.c7 = c7^
        self.c8 = c8^
        self.c9 = c9^
        self.c10 = c10^
        self.c11 = c11^

    @inline(.always)
    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self.c0, sink)
        if sink.has_error():
            return
        emit_child_item(self.c1, sink)
        if sink.has_error():
            return
        emit_child_item(self.c2, sink)
        if sink.has_error():
            return
        emit_child_item(self.c3, sink)
        if sink.has_error():
            return
        emit_child_item(self.c4, sink)
        if sink.has_error():
            return
        emit_child_item(self.c5, sink)
        if sink.has_error():
            return
        emit_child_item(self.c6, sink)
        if sink.has_error():
            return
        emit_child_item(self.c7, sink)
        if sink.has_error():
            return
        emit_child_item(self.c8, sink)
        if sink.has_error():
            return
        emit_child_item(self.c9, sink)
        if sink.has_error():
            return
        emit_child_item(self.c10, sink)
        if sink.has_error():
            return
        emit_child_item(self.c11, sink)
