"""Derive named records and tagged enums with explicit codecs and caller policy."""
from std.utils import Variant
from effect.schema.derive.record import EffectJsonSchema, RecordSchemaBuilder
from effect.schema.derive.tagged_enum import (
    EffectJsonSchemaEnum,
    EffectJsonSchemaUnit,
    EnumSchemaBuilder,
)
from effect.schema.records.resources import RecordResources
from effect.schema.scalar import json_i64, json_bool
from effect.schema.context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaPolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.schema.json import JsonParser
from effect.schema.owned_writer import JsonWriter, JsonWriterPolicy
from effect.memory.storage import HasMemory, PreparedMemory


@fieldwise_init
struct Application(HasMemory):
    var selected: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.selected


@fieldwise_init
struct Settings(EffectJsonSchema):
    var attempts: Int64
    var enabled: Bool


def construct_settings(var fields: Tuple[Int64, Bool]) -> Settings:
    # This owned constructor bridge consumes exactly the declared field types.
    # Names and borrowed field getters come from the real Settings declaration.
    var attempts, enabled = fields^
    return Settings(attempts, enabled)


@fieldwise_init
struct Stop(EffectJsonSchemaUnit):
    pass


@fieldwise_init
struct Command(EffectJsonSchemaEnum):
    comptime Variants = Variant[Stop, Settings]
    var arm: Self.Variants


def workflow(environment: Application, policy: ParsePolicy) raises:
    var memory = environment.memory().try_clone()
    var resources = RecordResources.ordinary(memory, policy)
    var integer = json_i64(memory)
    var boolean = json_bool(memory)
    var builder: RecordSchemaBuilder[Settings]
    try:
        builder = RecordSchemaBuilder[Settings].new(
            "application settings schema", memory
        )
    except defect:
        raise Error(defect.message())
    var attempts: type_of(builder^.field(integer^))
    try:
        attempts = builder^.field(integer^)
    except defect:
        raise Error(defect.message())
    var fields: type_of(attempts^.field(boolean^))
    try:
        fields = attempts^.field(boolean^)
    except defect:
        raise Error(defect.message())
    var settings: type_of(
        fields^.finish(construct_settings, policy, resources^)
    )
    try:
        settings = fields^.finish(construct_settings, policy, resources^)
    except defect:
        raise Error(defect.message())

    var variants: EnumSchemaBuilder[Command]
    try:
        variants = EnumSchemaBuilder[Command].new(
            "kind", "payload", "application command schema", memory
        )
    except defect:
        raise Error(defect.message())
    var stopped: type_of(variants^.unit["stop", Stop]())
    try:
        stopped = variants^.unit["stop", Stop]()
    except defect:
        raise Error(defect.message())
    var payload = settings.try_clone()
    var configured: type_of(stopped^.variant["configure"](payload^))
    try:
        configured = stopped^.variant["configure"](payload^)
    except defect:
        raise Error(defect.message())
    var commands: type_of(configured^.finish(policy))
    try:
        commands = configured^.finish(policy)
    except defect:
        raise Error(defect.message())

    # The same caller-selected authority owns parser, descriptors, and output.
    # Ordinary construction needs no prepared parser, byte bank, or writer bank.
    var parser = JsonParser(memory)
    var context = ParseContext(SchemaPolicy(policy, 16, 128, 32, 1024), memory)
    var input = parser.parse_unconfigured(
        '{"kind":"configure","payload":{"attempts":3,"enabled":true}}'.as_bytes()
    )
    var command = commands.decode(input, context)
    commands.validate(command, context)
    var encoded = commands.encode(command, context)
    var roundtrip = commands.decode(encoded, context)
    var writer = JsonWriter.new(JsonWriterPolicy(4096, 16), memory)
    commands.write_json_ref(roundtrip, writer)
    var output = writer^.finish()
    _ = output^
    var stop = Command(Variant[Stop, Settings](Stop()))
    var stopped_json = commands.encode(stop, context)
    _ = commands.decode(stopped_json, context)


def main() raises:
    var environment = Application(PreparedMemory(1024, 131072))
    var policy = ParsePolicy(
        ParseLimits(4096, 16, 256, 16, 16),
        SchemaErrorMode.first(),
        UnknownFields.reject(),
        DuplicateFields.reject(),
    )
    workflow(environment, policy)
