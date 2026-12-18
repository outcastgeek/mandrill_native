"""Stock lock guard retaining its exact admitted telemetry owner through unlock."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import SharedSlot


struct OwnerLock[T: Movable & Deinitable, origin: ImmOrigin]:
    var _owner: Pointer[SharedSlot[Self.T], Self.origin]
    var _lock: BlockingScopedLock[origin=MutUnsafeUntrackedOrigin]

    def __init__(
        out self,
        owner: Pointer[SharedSlot[Self.T], Self.origin],
        gate: Pointer[BlockingSpinLock, MutUnsafeUntrackedOrigin],
    ):
        self._owner = owner
        self._lock = BlockingScopedLock(gate)

    def __enter__(mut self):
        self._lock.__enter__()

    def __exit__(mut self):
        self._lock.__exit__()
        _ = self._owner[]
