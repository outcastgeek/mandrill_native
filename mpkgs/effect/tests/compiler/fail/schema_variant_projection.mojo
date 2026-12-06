"""A declared variant projection must borrow the child codec's exact payload."""
from effect.schema.variants.runtime_tagged import TaggedEnumBuilder
from effect.schema.variants.tagged import VariantProjection
from effect.schema.scalar import ScalarCodec, _I64
from effect.schema.ast_text import SchemaText


@fieldwise_init
struct Domain(Movable):
    var flag: Bool


@fieldwise_init
struct WrongProjection(VariantProjection):
    comptime Container = Domain
    comptime Payload = Bool

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.Payload, origin]
    ]:
        return Pointer[Self.Payload, origin](
            unsafe_from_address=Int(Pointer(to=value[].flag))
        )


def construct(var number: Int64) -> Domain:
    return Domain(number != 0)


def wrong(
    var builder: TaggedEnumBuilder[Domain],
    var codec: ScalarCodec[_I64],
    var tag: SchemaText,
) raises:
    # expected-error: variant roles must agree exactly
    _ = builder^.variant(tag^, codec^, WrongProjection(), construct)


from std.sys import size_of
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
)
from effect.schema.scalar import json_i64
from effect.schema.writer import PreparedJsonWriterPool
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey


struct Documents:
    pass


struct Text:
    pass


def main() raises:
    var memory = PreparedMemory(64, 16384)
    var parser = PreparedJsonParserPool(
        Region[Documents](RegionKey[Documents](), 4, 256),
        PreparedMemory(12, 4096),
        memory,
        PreparedJsonParserCapacity(32, 1024, 8),
    )
    var text = PreparedBytePool(
        Region[Text](RegionKey[Text](), 8, size_of[ByteBuffer]()),
        PreparedMemory(8, 1024),
        memory,
        1024,
    )
    var writers = PreparedJsonWriterPool(text, PreparedMemory(4, 4096), 8)
    var builder = TaggedEnumBuilder[Domain].new(
        SchemaText.from_text("kind", memory),
        SchemaText.from_text("value", memory),
        memory,
        parser,
    )
    wrong(
        builder^,
        json_i64(parser, writers),
        SchemaText.from_text("number", memory),
    )
