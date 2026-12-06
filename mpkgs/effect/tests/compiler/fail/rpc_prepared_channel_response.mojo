"""A real handler operation cannot stand in for an admitted transport exchange."""
from prepared_client import Codec, Channel, Domain, Environment
from prepared_in_process import Native as HandlerOperation
from effect.rpc.prepared.client import (
    PreparedRpcClient,
    PreparedRpcClientError,
    PreparedRpcChannel,
)
from effect.rpc.prepared.memory import PreparedRpcExchange
from effect.rpc.prepared.wire import PreparedRpcMetadataEntry
from effect.rpc.definition import RpcCallId
from effect.core.encoded import EncodedBytes
from effect.core.computation import EffectConstruction
from effect.memory.storage import MemoryError, SharedSlot
from effect.memory.buffer import PreparedValues


@fieldwise_init
struct MispairedChannel(PreparedRpcChannel):
    comptime Reservation = EncodedBytes
    comptime Error = MemoryError
    comptime Operation = HandlerOperation
    var actual: Channel

    def try_reserve(
        self, exchange: PreparedRpcExchange
    ) raises MemoryError -> EncodedBytes:
        return self.actual.try_reserve(exchange)

    def exchange(
        self, var reservation: EncodedBytes, var exchange: PreparedRpcExchange
    ) -> HandlerOperation:
        _ = reservation^
        _ = exchange^
        return HandlerOperation(True, False)


@export
def rejected(
    client: PreparedRpcClient[Codec],
    construction: EffectConstruction[
        PreparedRpcClientError[Domain, MemoryError], Environment
    ],
    channel: SharedSlot[MispairedChannel],
    request: SharedSlot[Bool],
    call: RpcCallId,
    metadata: SharedSlot[PreparedValues[PreparedRpcMetadataEntry]],
):
    # expected-error: prepared transport must return the admitted exchange
    _ = client.call[Environment, MispairedChannel](
        construction, channel, request, call, metadata
    )


def main():
    pass
