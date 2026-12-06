"""Owning no-context constructors over the canonical callback codec."""
from .directions import CallbackCodec
from ..ast import SchemaAst
from ..context import ParseContext
from ..issue import SchemaIssue
from ...core.computation import Effect
from ...core.capture import require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, HasMemory


@fieldwise_init
struct _WithoutContext[
    Input: Movable & Deinitable,
    Output: Movable & Deinitable,
    R: HasMemory,
    F: def(var Input) -> Effect[Output, SchemaIssue, R],
](
    Movable,
    def(
        var Input, var Optional[ParseContext]
    ) -> Effect[Output, SchemaIssue, R],
):
    var callback: Self.F

    def __call__(
        self, var value: Self.Input, var context: Optional[ParseContext]
    ) -> Effect[Self.Output, SchemaIssue, Self.R]:
        # Codec::with_ast intentionally discards invocation state before calling
        # a no-context direction. The canonical outer boundary still owns it.
        return self.callback(value^)


def codec_with_ast[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    E: HasMemory,
    F: def(var Encoded) -> Effect[A, SchemaIssue, D],
    G: def(var A) -> Effect[Encoded, SchemaIssue, E],
](
    var metadata: SchemaAst,
    var decode: F,
    var encode: G,
    memory: PreparedMemory,
) raises MemoryError -> CallbackCodec[
    A,
    Encoded,
    D,
    E,
    _WithoutContext[Encoded, A, D, F],
    _WithoutContext[A, Encoded, E, G],
]:
    require_owned_capture[F]()
    require_owned_capture[G]()
    comptime Decode = _WithoutContext[Encoded, A, D, F]
    comptime Encode = _WithoutContext[A, Encoded, E, G]
    return CallbackCodec[A, Encoded, D, E, Decode, Encode].with_context(
        metadata^, Decode(decode^), Encode(encode^), memory
    )


def new_codec[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    E: HasMemory,
    F: def(var Encoded) -> Effect[A, SchemaIssue, D],
    G: def(var A) -> Effect[Encoded, SchemaIssue, E],
](
    var decode: F, var encode: G, memory: PreparedMemory
) raises SchemaIssue -> CallbackCodec[
    A,
    Encoded,
    D,
    E,
    _WithoutContext[Encoded, A, D, F],
    _WithoutContext[A, Encoded, E, G],
]:
    var metadata = SchemaAst.opaque(memory)
    try:
        return codec_with_ast[A, Encoded, D, E](
            metadata^, decode^, encode^, memory
        )
    except error:
        raise SchemaIssue.backing(error)
