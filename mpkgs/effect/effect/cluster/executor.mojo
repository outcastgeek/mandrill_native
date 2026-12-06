"""Cold entity execution selected by the original application environment."""
from ..core.computation import Effect, HasMemory
from ..core.encoded import EncodedValue
from .typed import ClusterAddress
from .types import SavedReply


trait ClusterExecutor(Movable):
    comptime Environment: HasMemory
    comptime Error: Movable & Deinitable
    comptime Bytes: EncodedValue

    def execute(
        self, var address: ClusterAddress, var encoded_request: Self.Bytes
    ) -> Effect[SavedReply[Self.Bytes], Self.Error, Self.Environment]:
        ...


trait HasClusterExecutor(HasMemory):
    comptime Executor: ClusterExecutor

    def cluster_executor(ref self) -> ref[self] Self.Executor:
        ...
