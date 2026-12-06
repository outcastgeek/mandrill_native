"""Complete batch routing validates bytes before a source mutation is issued."""
from .binding import HydrationBinding
from .description import HydrationRuntimeError
from .bytes import HydrationBytesInspector
from .types import HydrationError
from .wire import strict_wire_policy, unsigned
from ...schema.json import JsonParser, PreparedJsonValue, ValueKind
from ...schema.context import ParseLimits
from ...schema.issue import SchemaIssue, SchemaResource
from ...memory.storage import PreparedMemory
from ...memory.buffer import PreparedValues
from ...core.outcome import Outcome


def _route_view[
    B: Movable & Deinitable, E: HydrationRuntimeError, origin: ImmOrigin
](
    root: PreparedJsonValue[origin],
    bindings: PreparedValues[HydrationBinding[B, E]],
) raises SchemaIssue -> Outcome[Int, HydrationError]:
    if root.kind() != ValueKind.object:
        return Outcome[Int, HydrationError].failure(
            HydrationError.invalid_record()
        )
    var atom = root.get("atom")
    if not atom or atom.value().kind() != ValueKind.array:
        return Outcome[Int, HydrationError].failure(
            HydrationError.invalid_record()
        )
    var next = atom.value().first_child()
    while next:
        var item = next.take()
        var token = item.number_token()
        if not token:
            return Outcome[Int, HydrationError].failure(
                HydrationError.invalid_record()
            )
        var number = unsigned(token.value())
        if not number or number.value() > 255:
            return Outcome[Int, HydrationError].failure(
                HydrationError.invalid_record()
            )
        next = item.next_sibling()
    for index in range(len(bindings)):
        var expected = bindings.as_span()[index].atom.as_bytes()
        if len(expected) != len(atom.value()):
            continue
        var matches = True
        var child = atom.value().first_child()
        for position in range(len(expected)):
            var item = child.take()
            var token = item.number_token()
            var number = unsigned(token.value())
            if number.value() != UInt64(expected[position]):
                matches = False
            child = item.next_sibling()
        if matches:
            return Outcome[Int, HydrationError].success(index)
    return Outcome[Int, HydrationError].failure(HydrationError.unknown_atom())


def route_view[
    B: Movable & Deinitable, E: HydrationRuntimeError, origin: ImmOrigin
](
    root: PreparedJsonValue[origin],
    bindings: PreparedValues[HydrationBinding[B, E]],
) raises HydrationError -> Int:
    var result: Outcome[Int, HydrationError]
    try:
        result = _route_view(root, bindings)
    except issue:
        raise HydrationError.schema(issue^)
    return result^.take()


@fieldwise_init
struct RouteBytes[
    B: Movable & Deinitable, E: HydrationRuntimeError, origin: ImmOrigin
](HydrationBytesInspector):
    comptime Result = Int
    comptime Error = HydrationError
    var bindings: Pointer[
        PreparedValues[HydrationBinding[Self.B, Self.E]], Self.origin
    ]
    var controls: PreparedMemory
    var limits: ParseLimits

    def inspect[
        input_origin: ImmOrigin
    ](
        self, bytes: Span[mut=False, UInt8, input_origin]
    ) raises HydrationError -> Int:
        if len(bytes) > self.limits.bytes:
            raise HydrationError.schema(SchemaIssue.limit(SchemaResource.Bytes))
        var parser: JsonParser
        try:
            parser = JsonParser(self.controls)
        except error:
            raise HydrationError.memory(error)
        var root: JsonValue
        try:
            root = parser.parse(bytes, strict_wire_policy(self.limits))
        except issue:
            raise HydrationError.schema(issue^)
        return route_view(root.view(), self.bindings[])


from ...schema.json import JsonValue
