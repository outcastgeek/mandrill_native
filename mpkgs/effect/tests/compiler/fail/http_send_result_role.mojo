"""HTTP request, capability, mapper and native result roles reject mismatches."""
from effect.core.computation import EffectConstruction, HasMemory
from effect.core.outcome import Outcome, Defect
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.runtime.poll import PendingOperation, RunContext
from effect.http.body import (
    HttpBodyMemory,
    HttpBodyMemoryCapacity,
    HttpBodyStorage,
    HttpBodyReadError,
)
from effect.http.headers import HttpHeaders
from effect.http.request import (
    HttpRequest,
    HttpRequestText,
    HttpRequestBytes,
    HttpMethod,
    RequestOptions,
)
from effect.http.response import HttpBody, HttpResponse, HttpResponseStorage
from effect.http.construction import (
    PreparedHttpResponse,
    HttpTransportError,
    HttpResponseContext,
    FetchFailure,
    http_request,
)
from effect.http.transport import (
    HttpTransport,
    HasHttpTransport,
    check_http_transport,
)


def read_error() -> HttpBodyReadError:
    return HttpBodyReadError.from_defect(Defect(1, "read"))


def close_error() -> Defect:
    return Defect(2, "close")


def send_error() -> HttpTransportError[Int]:
    return HttpTransportError[Int].from_defect(Defect(3, "send"))


def integer_error() -> Int:
    return 4


struct Operation[
    Value: Movable & Deinitable,
    Error: Movable & Deinitable,
    on_error: def() thin -> Error,
](PendingOperation):
    comptime A = Self.Value
    comptime E = Self.Error

    def __init__(out self):
        pass

    def cancelled(self) -> Self.E:
        return Self.on_error()

    def driver_lost(self) -> Self.E:
        return Self.on_error()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        return None


struct Body[
    ReadOp: PendingOperation,
    CloseOp: PendingOperation,
    make_read: def(var HttpBodyStorage) thin -> ReadOp,
](HttpBody):
    comptime Read = Self.ReadOp
    comptime Close = Self.CloseOp

    def __init__(out self):
        pass

    def read(
        self,
        var destination: HttpBodyStorage,
        memory: PreparedMemory,
        mut context: RunContext,
    ) raises MemoryError -> Self.Read:
        return Self.make_read(destination^)

    def abort(self) -> Outcome[NoneType, Defect]:
        return Outcome[NoneType, Defect].success(None)


comptime Read = Operation[HttpBodyStorage, HttpBodyReadError, read_error]
comptime Close = Operation[NoneType, Defect, close_error]


def make_read(var destination: HttpBodyStorage) -> Read:
    return Read()


comptime GoodBody = Body[Read, Close, make_read]
comptime GoodSend = Operation[
    HttpResponse[GoodBody, Int], HttpTransportError[Int], send_error
]


def make_send() -> GoodSend:
    return GoodSend()


struct Provider[SendOp: PendingOperation, make_send: def() thin -> SendOp](
    HttpTransport
):
    comptime Body = GoodBody
    comptime Error = Int
    comptime Send = Self.SendOp

    def __init__(out self):
        pass

    def send(
        self,
        var request: HttpRequest,
        mut context: RunContext,
        var response: PreparedHttpResponse[Self.Body, Self.Error],
        memory: PreparedMemory,
    ) raises MemoryError -> Self.Send:
        return Self.make_send()


@fieldwise_init
struct Environment(HasHttpTransport, HasMemory):
    comptime Transport = Provider[GoodSend, make_send]
    var frames: PreparedMemory
    var native: Self.Transport

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def http_transport(ref self) -> ref[self] Self.Transport:
        return self.native


@fieldwise_init
struct MissingTransport(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def mapper(var failure: FetchFailure) -> Int:
    return 1


def wrong_mapper(var failure: FetchFailure) -> String:
    return "wrong role"


comptime BadSendResult = Operation[Int, HttpTransportError[Int], send_error]
comptime BadSendError = Operation[
    HttpResponse[GoodBody, Int], Int, integer_error
]
comptime BadReadResult = Operation[Int, HttpBodyReadError, read_error]
comptime BadReadError = Operation[HttpBodyStorage, Int, integer_error]


def make_bad_send_result() -> BadSendResult:
    return BadSendResult()


def make_bad_send_error() -> BadSendError:
    return BadSendError()


def make_bad_read_result(var destination: HttpBodyStorage) -> BadReadResult:
    return BadReadResult()


def make_bad_read_error(var destination: HttpBodyStorage) -> BadReadError:
    return BadReadError()


def wrong_send_result():
    # expected-error: HTTP send must return its owned response
    check_http_transport[Provider[BadSendResult, make_bad_send_result]]()


def main():
    wrong_send_result()
