"""Affine unary admission owns separate fixed request and response backing."""
from std.sys import size_of, align_of
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    PreparedMemory,
    MemoryError,
    SlotPool,
    PoolLease,
    _checked_add,
)
from ...encoding.bytes import ByteBuffer
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..definition import RpcCallId


@fieldwise_init
struct PreparedRpcCapacity(ImplicitlyCopyable):
    var exchanges: Int
    var request: Int
    var response: Int

    def validate(self) raises MemoryError:
        if self.exchanges <= 0 or self.request < 0 or self.response < 0:
            raise MemoryError(MemoryError.InvalidRange)

    def storage_bytes(self) raises MemoryError -> Int:
        return PreparedRpcMemory.storage_bytes(self)


@fieldwise_init
struct _ExchangeSlot(Movable, UnsafeAuditedCapture):
    var request: ByteBuffer
    var response: ByteBuffer

    @staticmethod
    @inline(.always)
    def audit_capture():
        from ...memory.storage import BufferLease

        require_owned_capture[BufferLease]()


struct _Requests:
    pass


struct _Responses:
    pass


struct _Slots:
    pass


@fieldwise_init
struct PreparedRpcExchangeId(ImplicitlyCopyable):
    var address: Int
    var generation: Int


@fieldwise_init
struct PreparedRpcMemory(Movable, UnsafeAuditedCapture):
    var _slots: SlotPool[_ExchangeSlot]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ExchangeSlot]()

    @staticmethod
    def storage_bytes(capacity: PreparedRpcCapacity) raises MemoryError -> Int:
        capacity.validate()
        var total = PreparedMemory.storage_bytes(
            capacity.exchanges,
            size_of[_ExchangeSlot](),
            max(CACHE_LINE_ALIGNMENT, align_of[_ExchangeSlot]()),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                capacity.exchanges, max(1, capacity.request)
            ),
        )
        return _checked_add(
            total,
            PreparedMemory.storage_bytes(
                capacity.exchanges, max(1, capacity.response)
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedRpcCapacity
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var requests = plan.partition(
            Partition[_Requests](capacity.exchanges, max(1, capacity.request))
        )
        var responses = plan.partition(
            Partition[_Responses](capacity.exchanges, max(1, capacity.response))
        )
        var records = plan.partition(
            Partition[_Slots](
                capacity.exchanges,
                size_of[_ExchangeSlot](),
                max(CACHE_LINE_ALIGNMENT, align_of[_ExchangeSlot]()),
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {requests, responses, capacity} -> _ExchangeSlot:
            return _ExchangeSlot(
                ByteBuffer(requests._memory.allocate_bytes(capacity.request)),
                ByteBuffer(responses._memory.allocate_bytes(capacity.response)),
            )

        return Self(records^.prepare_pool[_ExchangeSlot](initialize))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._slots.try_clone())

    def try_admit(
        self, var call: RpcCallId
    ) raises MemoryError -> PreparedRpcExchange:
        return PreparedRpcExchange(call^, self._slots.try_checkout())

    def matches_exchange(
        self, id: PreparedRpcExchangeId, exchange: PreparedRpcExchange
    ) -> Bool:
        ref lease = exchange._slot._lease
        return (
            lease._unsafe_header == self._slots._unsafe_memory._unsafe_header
            and exchange.id().address == id.address
            and exchange.id().generation == id.generation
        )


@fieldwise_init
struct PreparedRpcExchange(Movable, UnsafeAuditedCapture):
    var _call: RpcCallId
    var _slot: PoolLease[_ExchangeSlot]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcCallId]()
        require_owned_capture[_ExchangeSlot]()

    def id(self) -> PreparedRpcExchangeId:
        return PreparedRpcExchangeId(
            self._slot.address(), self._slot.generation()
        )

    def call(ref self) -> ref[self] RpcCallId:
        return self._call

    def request(ref self) -> Span[mut=False, UInt8, origin_of(self)]:
        var span = self._slot.value().request.as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(span.unsafe_ptr())
            ),
            length=len(span),
        )

    def response(ref self) -> Span[mut=False, UInt8, origin_of(self)]:
        var span = self._slot.value().response.as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(span.unsafe_ptr())
            ),
            length=len(span),
        )

    def request_capacity(self) -> Int:
        return self._slot.value().request.capacity()

    def response_capacity(self) -> Int:
        return self._slot.value().response.capacity()

    def request_mut(mut self) -> ref[self] ByteBuffer:
        return Pointer[ByteBuffer, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._slot.value().request))
        )[]

    def response_mut(mut self) -> ref[self] ByteBuffer:
        return Pointer[ByteBuffer, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._slot.value().response))
        )[]

    def append_response(
        mut self, input: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        self.response_mut().extend(input)

    def __deinit__(deinit self):
        self._slot.value().request.clear()
        self._slot.value().response.clear()
        _ = self._call^
        _ = self._slot^
