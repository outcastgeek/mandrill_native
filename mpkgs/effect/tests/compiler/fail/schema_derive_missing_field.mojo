"""A derived record factory must select every actual declared field."""
from effect.schema.derive.record import EffectJsonSchema, RecordSchemaBuilder
from effect.schema.scalar import ScalarCodec, _I64
from effect.schema.records.pure import RecordResources
from effect.core.defect import Defect
from effect.memory.storage import PreparedMemory


@fieldwise_init
struct Settings(EffectJsonSchema):
    var number: Int64
    var enabled: Bool


def partial_constructor(var fields: Tuple[Int64]) -> Settings:
    return Settings(fields[0], False)


@export
def missing_field(
    var codec: ScalarCodec[_I64],
    var resources: RecordResources,
    memory: PreparedMemory,
) raises Defect:
    var builder = RecordSchemaBuilder[Settings].new("settings factory", memory)
    var selected = builder^.field(codec^)
    var policy = resources.policy
    # expected-error: select exactly one codec for every declared record field
    _ = selected^.finish(partial_constructor, policy, resources^)


def main():
    pass
