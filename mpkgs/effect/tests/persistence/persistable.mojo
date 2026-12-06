"""Typed move-only record values and actual strict JSON wire; compile-only evidence."""
from std.testing import assert_true, assert_equal
from effect.persistence.persistable import (
    Persistable,
    RecordPolicy,
    PersistedRecordError,
)
from effect.persistence.version import RecordVersion
from effect.memory.storage import PreparedMemory, MemoryError
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    KeySegment,
    PreparedKeySegments,
    PreparedKeyError,
)
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.scalar import json_i64
from effect.schema.json import JsonValue
from effect.schema.issue import SchemaIssue
from effect.schema.context import ParseLimits
from effect.schema.variants.outcome_values import (
    StoredOutcome,
    _Success,
    _Expected,
)
from effect.core.outcome import Outcome


@fieldwise_init
struct Value[role: Int](Movable):
    var number: Int64


@fieldwise_init
struct Decode[role: Int](
    Movable, def(JsonValue) -> Outcome[Value[role], SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: JsonValue
    ) -> Outcome[Value[Self.role], SchemaIssue]:
        try:
            return .success(
                Value[Self.role](json_i64(self.memory).decode_ref(value))
            )
        except issue:
            return .failure(issue^)


@fieldwise_init
struct Encode[role: Int](
    Movable, def(Value[role]) -> Outcome[JsonValue, SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: Value[Self.role]
    ) -> Outcome[JsonValue, SchemaIssue]:
        try:
            return .success(json_i64(self.memory).encode_ref(value.number))
        except issue:
            return .failure(issue^)


def codec[
    role: Int
](memory: PreparedMemory) raises -> BoxedPureCodec[Value[role], JsonValue]:
    return BoxedPureCodec[Value[role], JsonValue].new(
        Decode[role](memory.try_clone()),
        Encode[role](memory.try_clone()),
        memory,
    )


struct Domain(KeyDomain):
    comptime TAG = "persistable"


@fieldwise_init
struct Segments(
    Movable, def(Value[0]) raises PreparedKeyError -> PreparedKeySegments
):
    var memory: PreparedMemory

    def __call__(
        self, input: Value[0]
    ) raises PreparedKeyError -> PreparedKeySegments:
        try:
            var parts = PreparedKeySegments(self.memory, 1)
            parts.append(KeySegment.unsigned(UInt64(input.number)))
            return parts^
        except failure:
            raise PreparedKeyError.refused(failure^)


def main() raises:
    var memory = PreparedMemory(2048, 65536)
    var namespace = KeyNamespace[Domain]("records", memory)
    var version: RecordVersion
    try:
        version = RecordVersion.new("v1", memory)
    except:
        raise Error("version")
    var limits = ParseLimits(65536, 32, 1024, 4096, 1024)
    var record: Persistable[Value[0], Value[1], Value[2], Domain]
    try:
        record = Persistable[Value[0], Value[1], Value[2], Domain].with_policy(
            namespace^,
            RecordPolicy.new(version^, limits),
            Segments(memory.try_clone()),
            codec[1](memory),
            codec[2](memory),
            memory,
        )
    except:
        raise Error("definition")
    var input = Value[0](7)
    var key = record.key(input)
    assert_true(len(key.as_bytes()) > 0)
    var success = StoredOutcome[Value[1], Value[2]].success(Value[1](11))
    var failure = StoredOutcome[Value[1], Value[2]].failure(Value[2](19))
    var success_bytes = record.encode(success)
    var failure_bytes = record.encode(failure)
    var decoded: StoredOutcome[Value[1], Value[2]]
    try:
        decoded = record.decode(success_bytes)
    except:
        raise Error("decode")
    var arm = decoded^.into_parts()
    assert_true(arm.isa[_Success[Value[1]]]())
    assert_equal(arm[_Success[Value[1]]].value.number, Int64(11))
    try:
        decoded = record.decode(failure_bytes)
    except:
        raise Error("decode error")
    var failed_arm = decoded^.into_parts()
    assert_true(failed_arm.isa[_Expected[Value[2]]]())
    assert_equal(failed_arm[_Expected[Value[2]]].value.number, Int64(19))
    var mismatch = False
    try:
        _ = record.decode(
            StringSpan('{"record_version":"v2","outcome":null}').as_bytes()
        )
    except issue:
        mismatch = issue.is_version_mismatch()
    assert_true(mismatch)
    var unknown = False
    try:
        _ = record.decode(
            StringSpan(
                '{"extra":0,"record_version":"v1","outcome":null}'
            ).as_bytes()
        )
    except issue:
        unknown = issue.is_codec()
    assert_true(unknown)
    _ = record.try_clone()
