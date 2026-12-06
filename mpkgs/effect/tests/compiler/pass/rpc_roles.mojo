"""The existing unary, prepared and stream helpers retain their distinct roles."""
from protocol import Increment, Environment as UnaryEnvironment
from prepared_client import (
    Codec,
    Channel,
    Domain,
    Environment as PreparedEnvironment,
)
from stream_handler import Value, Open, Environment as StreamEnvironment
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.typed_handler import RpcHandler
from effect.rpc.prepared.client import PreparedRpcClient, PreparedRpcClientError
from effect.rpc.prepared.wire import PreparedRpcMetadataEntry
from effect.rpc.definition import RpcCallId
from effect.rpc.streaming.types import RpcStreamOperation
from effect.rpc.streaming.handler import RpcStreamHandler
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.memory.buffer import PreparedValues
from effect.core.computation import EffectConstruction


def unary_roles(
    var operation: RpcOperation[Int64, Int64, Int64], memory: PreparedMemory
) raises MemoryError -> RpcHandler[Int64, Int64, Int64, UnaryEnvironment]:
    return RpcHandler[Int64, Int64, Int64, UnaryEnvironment].new(
        operation^, Increment(memory.try_clone()), memory
    )


def prepared_roles(
    client: PreparedRpcClient[Codec],
    construction: EffectConstruction[
        PreparedRpcClientError[Domain, MemoryError], PreparedEnvironment
    ],
    channel: SharedSlot[Channel],
    request: SharedSlot[Bool],
    call: RpcCallId,
    metadata: SharedSlot[PreparedValues[PreparedRpcMetadataEntry]],
):
    var program = client.call[PreparedEnvironment, Channel](
        construction, channel, request, call, metadata
    )
    _ = program^


def stream_roles(
    var operation: RpcStreamOperation[Value[1], Value[2], Value[3], Value[4]],
    construction: EffectConstruction[Value[4], StreamEnvironment],
    memory: PreparedMemory,
) raises MemoryError -> RpcStreamHandler[
    Value[1], Value[2], Value[3], Value[4], StreamEnvironment
]:
    return RpcStreamHandler[
        Value[1], Value[2], Value[3], Value[4], StreamEnvironment
    ].new(operation^, Open(construction.try_clone()), memory)


def main():
    _ = unary_roles
    _ = prepared_roles
    _ = stream_roles
