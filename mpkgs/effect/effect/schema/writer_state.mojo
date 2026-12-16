"""R-backed structural writer storage and exact codec-boundary snapshots."""
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot, PoolLease
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.utils import Variant


@fieldwise_init
struct _Overflow(ImplicitlyCopyable):
    pass


@fieldwise_init
struct ByteLimitAttempt(ImplicitlyCopyable):
    var _arm: Variant[Int, _Overflow]

    @staticmethod
    def exceeded(attempted: Int) -> Self:
        return Self(Variant[Int, _Overflow](attempted))

    @staticmethod
    def overflow() -> Self:
        return Self(Variant[Int, _Overflow](_Overflow()))

    def is_overflow(self) -> Bool:
        return self._arm.isa[_Overflow]()

    def attempted(self) -> Optional[Int]:
        if self._arm.isa[Int]():
            return self._arm[Int]
        return None


@fieldwise_init
struct _TreeFrame(ImplicitlyCopyable):
    var node: Int
    var next: Int


@fieldwise_init
struct JsonWriterPolicy(ImplicitlyCopyable):
    var bytes: Int
    var depth: Int

    def validate(self) raises MemoryError:
        if self.bytes <= 0 or self.depth <= 0:
            raise MemoryError(MemoryError.InvalidRange)


@fieldwise_init
struct _Container(ImplicitlyCopyable):
    var object: Bool
    var serial: UInt64
    var count: Int
    var pending: Bool
    var names_base: Int
    var bytes_base: Int


@fieldwise_init
struct _NameSpan(ImplicitlyCopyable):
    var start: Int
    var end: Int


struct _WriterStorage(Movable):
    var output: PreparedValues[UInt8]
    var names: PreparedValues[UInt8]
    var index: PreparedValues[_NameSpan]
    var containers: PreparedValues[_Container]
    var serial: UInt64
    var tree: PreparedValues[_TreeFrame]

    def __init__(
        out self,
        memory: PreparedMemory,
        output: Int,
        names: Int,
        count: Int,
        depth: Int,
        tree: Int = 0,
    ) raises MemoryError:
        self.output = PreparedValues[UInt8](memory, output)
        self.names = PreparedValues[UInt8](memory, names)
        self.index = PreparedValues[_NameSpan](memory, count)
        self.containers = PreparedValues[_Container](memory, depth)
        self.serial = 0
        self.tree = PreparedValues[_TreeFrame](memory, tree)

    def reset(mut self):
        while len(self.output):
            _ = self.output.pop()
        while len(self.names):
            _ = self.names.pop()
        while len(self.index):
            _ = self.index.pop()
        while len(self.containers):
            _ = self.containers.pop()
        while len(self.tree):
            _ = self.tree.pop()
        self.serial = 0

    def into_output(deinit self) -> PreparedValues[UInt8]:
        _ = self.names^
        _ = self.index^
        _ = self.containers^
        _ = self.tree^
        _ = self.serial
        return self.output^


@fieldwise_init
struct _BoundaryStorage(Movable):
    var frames: PreparedValues[_Container]


@fieldwise_init
struct _BoundaryLease(Movable):
    var slot: PoolLease[_BoundaryStorage]

    def __deinit__(deinit self):
        while len(self.slot.value().frames):
            _ = self.slot.value().frames.pop()
        _ = self.slot^


struct WriterBoundary(Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[UInt8]
    var root: Bool
    var frames: Optional[PreparedValues[_Container]]
    var prepared: Optional[_BoundaryLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Exact identity owner plus either an owning typed vector or an
        # exclusive pool generation. No borrowed writer/container view escapes.
        require_owned_capture[SharedSlot[UInt8]]()
        require_owned_capture[PreparedValues[_Container]]()
        require_owned_capture[PoolLease[_BoundaryStorage]]()

    def __init__(
        out self,
        var owner: SharedSlot[UInt8],
        root: Bool,
        var frames: Optional[PreparedValues[_Container]],
        var prepared: Optional[_BoundaryLease],
    ):
        self.owner = owner^
        self.root = root
        self.frames = frames^
        self.prepared = prepared^

    def count(self) -> Int:
        if self.frames:
            return len(self.frames.value())
        return len(self.prepared.value().slot.value().frames)

    def frame(self, index: Int) -> _Container:
        if self.frames:
            return self.frames.value()._unsafe_at(index)
        return self.prepared.value().slot.value().frames._unsafe_at(index)
