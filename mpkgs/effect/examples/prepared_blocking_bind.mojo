"""A prepared quote feeds an owned receipt callback on the selected MAX lane."""

from std.atomic import Atomic
from std.sys import size_of
from max.gpu.host import DeviceContext
from effect import (
    Defect,
    Effect,
    FailurePolicy,
    FailureReason,
    Finalization,
    HasMemory,
    MemoryError,
    MemoryPlan,
    Outcome,
    Partition,
    PreparedMemory,
    ProviderFailure,
    Refusal,
    RegionKey,
    SharedSlot,
    SlotLease,
)
from effect.runtime.max_cpu import HasMAXBlockingProvider, MAXCPUProvider
from effect.memory.layout import MemoryLayout
from effect.runtime.prepared_graph import (
    BlockingBind,
    Ready,
    blocking_bind_recipe_layout,
    try_bind_stored_blocking,
)


@fieldwise_init
struct PricingError(ImplicitlyCopyable):
    comptime InvalidQuantity = 1
    comptime Capacity = 2
    comptime Consumed = 3
    comptime Interrupted = 4
    comptime Provider = 5
    comptime Defect = 6
    comptime Finalization = 7
    var code: Int
    var detail: Int


struct Errors(FailurePolicy):
    comptime E = PricingError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> PricingError:
        return PricingError(PricingError.Capacity, reason.code)

    def interruption(self) -> PricingError:
        return PricingError(PricingError.Interrupted, 0)

    def provider_failure(self, reason: ProviderFailure) -> PricingError:
        return PricingError(PricingError.Provider, reason.code)

    def defect(self, var reason: Defect) -> PricingError:
        return PricingError(PricingError.Defect, 0)

    def finalization(
        self, var reason: Finalization[PricingError]
    ) -> PricingError:
        return PricingError(PricingError.Finalization, 0)


@fieldwise_init
struct Request(Movable):
    var units: Int


@fieldwise_init
struct Quote(Movable):
    var units: Int
    var unit_price: Int


@fieldwise_init
struct Options(Movable):
    var receipt_number: Int

    def take(deinit self) -> Int:
        return self.receipt_number


@fieldwise_init
struct Charge(Movable):
    var quote: Quote
    var receipt_number: Int


@fieldwise_init
struct Receipt(Movable):
    var number: Int
    var total: Int
    var units: Int


@fieldwise_init
struct Pricing(Movable):
    var unit_price: Int
    var delivery: Int


comptime OwnedReceipt = SlotLease[Receipt]


@fieldwise_init
struct Application(HasMAXBlockingProvider, HasMemory):
    comptime blocking_width = 1
    var sources: PreparedMemory
    var composites: PreparedMemory
    var callbacks: PreparedMemory
    var execution: PreparedMemory
    var outputs: PreparedMemory
    var selected: MAXCPUProvider[1]
    var pricing: SharedSlot[Pricing]
    var calls: SharedSlot[Atomic[Int]]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.execution

    def blocking_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.selected


comptime QuoteEffect = Effect[Quote, PricingError, Application]
comptime ReceiptEffect = Effect[OwnedReceipt, PricingError, Application]


def project(app: Application) raises MemoryError -> Application:
    return Application(
        app.sources.try_clone(),
        app.composites.try_clone(),
        app.callbacks.try_clone(),
        app.execution.try_clone(),
        app.outputs.try_clone(),
        app.selected.try_clone(),
        app.pricing.try_clone(),
        app.calls.try_clone(),
    )


def source_pool(app: Application) raises MemoryError -> PreparedMemory:
    return app.sources.try_clone()


def composite_pool(app: Application) raises MemoryError -> PreparedMemory:
    return app.composites.try_clone()


def callback_pool(app: Application) raises MemoryError -> PreparedMemory:
    return app.callbacks.try_clone()


def capacity(error: MemoryError) -> PricingError:
    return PricingError(PricingError.Capacity, error.code)


def consumed() -> PricingError:
    return PricingError(PricingError.Consumed, 0)


def quote(
    var request: Request, mut app: Application
) -> Outcome[Quote, FailureReason[PricingError]]:
    if request.units <= 0:
        return .failure(
            FailureReason[PricingError].expected(
                PricingError(PricingError.InvalidQuantity, request.units)
            )
        )
    return .success(Quote(request.units, app.pricing.value().unit_price))


comptime QuoteDescription = Ready[
    Request, Quote, PricingError, Application, quote
]


def describe(var request: Request) -> QuoteDescription:
    return QuoteDescription(request^)


def charge(var options: Options, var value: Quote) -> Charge:
    # The dependent callback is assembled from the predecessor's owned value.
    return Charge(value^, options^.take())


def invoice(
    value: Charge, mut app: Application
) -> Outcome[OwnedReceipt, PricingError]:
    _ = app.calls._unsafe_mut_pointer()[].fetch_add(1)
    var total = (
        value.quote.units * value.quote.unit_price
        + app.pricing.value().delivery
    )
    try:
        var owned = app.outputs.reserve[Receipt]().initialize(
            Receipt(value.receipt_number, total, value.quote.units)
        )
        return .success(owned^)
    except error:
        return .failure(capacity(error))


comptime Bound = BlockingBind[
    QuoteDescription,
    OwnedReceipt,
    PricingError,
    Application,
    Options,
    Charge,
    project,
    callback_pool,
    charge,
    invoice,
    capacity,
]


struct SourceRows:
    pass


struct CompositeRows:
    pass


struct CallbackRows:
    pass


struct ExecutionRows:
    pass


struct ProviderRows:
    pass


struct PricingRow:
    pass


struct CallsRow:
    pass


struct OutputRow:
    pass


def main() raises:
    var source_layout = QuoteEffect.prepared_graph_recipe_layout[
        Request, QuoteDescription, describe
    ]()
    var composite_layout = blocking_bind_recipe_layout[
        QuoteDescription,
        OwnedReceipt,
        PricingError,
        Application,
        Options,
        Charge,
        project,
        callback_pool,
        charge,
        invoice,
        capacity,
    ]()
    # The real Charge cell is reserved before the quote's business callback.
    var callback_layout = MemoryLayout.of[Charge]()
    var execution_layout = Bound.execution_layout().maximum(
        ReceiptEffect.prepared_graph_execution_layout[Bound]()
    )
    var provider_layout = MAXCPUProvider[1].control_layout()
    var plan = MemoryPlan(1024 * 1024)
    var sources = plan.partition(
        Partition[SourceRows](
            1, source_layout.size(), source_layout.alignment()
        )
    )
    var composites = plan.partition(
        Partition[CompositeRows](
            1, composite_layout.size(), composite_layout.alignment()
        )
    )
    var callbacks = plan.partition(
        Partition[CallbackRows](
            1, callback_layout.size(), callback_layout.alignment()
        )
    )
    var execution = plan.partition(
        Partition[ExecutionRows](
            64, execution_layout.size(), execution_layout.alignment()
        )
    )
    var controls = plan.partition(
        Partition[ProviderRows](
            1, provider_layout.size(), provider_layout.alignment()
        )
    )
    var pricing_row = plan.partition(
        Partition[PricingRow](1, size_of[Pricing]())
    )
    var calls_row = plan.partition(
        Partition[CallsRow](1, size_of[Atomic[Int]]())
    )
    var output_row = plan.partition(Partition[OutputRow](1, size_of[Receipt]()))
    var sealed = plan^.seal()
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](
        contexts^, controls.select(RegionKey[ProviderRows]())
    )
    var pricing = (
        pricing_row.select(RegionKey[PricingRow]())
        .reserve[Pricing]()
        .initialize(Pricing(1250, 400))
        .share()
    )
    var calls = (
        calls_row.select(RegionKey[CallsRow]())
        .reserve[Atomic[Int]]()
        .initialize(Atomic(0))
        .share()
    )
    var app = Application(
        sources.select(RegionKey[SourceRows]()).try_clone(),
        composites.select(RegionKey[CompositeRows]()).try_clone(),
        callbacks.select(RegionKey[CallbackRows]()).try_clone(),
        execution.select(RegionKey[ExecutionRows]()).try_clone(),
        output_row.select(RegionKey[OutputRow]()).try_clone(),
        provider^,
        pricing^,
        calls^,
    )
    var source = QuoteEffect.try_prepared_graph_in[
        Request, QuoteDescription, source_pool, describe, capacity, consumed
    ](app, Request(3))
    var witness = QuoteEffect.prepared_graph_recipe_witness[
        Request, QuoteDescription, describe
    ]()
    var program: ReceiptEffect
    try:
        program = try_bind_stored_blocking[
            Quote,
            QuoteDescription,
            OwnedReceipt,
            PricingError,
            Application,
            Options,
            Charge,
            composite_pool,
            project,
            callback_pool,
            charge,
            invoice,
            capacity,
            consumed,
        ](source^, witness, app, Options(1043))
    except refused:
        var reason, original = refused^.into_parts()
        print("Blocking composition refused:", reason.code)
        _ = original^
        return
    print("Before evaluation, receipt callbacks:", app.calls.value().load())
    var result = program.run(app, Errors())
    try:
        var owned = result^.take()
        print("Receipt:", owned.value().number, "total:", owned.value().total)
        print("Owned quote quantity:", owned.value().units)
    except error:
        print("Pricing failed:", error.code, error.detail)
