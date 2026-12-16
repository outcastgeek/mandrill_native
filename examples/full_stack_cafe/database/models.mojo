"""Cafe SQL domain models (`MenuItem`, `OrderCustomization`, `PickupOrder`, `OrderTxOutcome`)."""

from effect import MemoryError
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import SqlError


def on_sql_mem(err: MemoryError) -> SqlError:
    """Map regional `MemoryError` to `SqlError` for `EffectConstruction`."""
    return SqlError.from_memory(err)


def format_cents(amount_cents: Int64) -> String:
    """Format an integer cent amount as `$D.CC`."""
    var total = Int(amount_cents) if amount_cents >= Int64(0) else 0
    var dollars = total // 100
    var cents = total % 100
    var c_str = String(cents) if cents >= 10 else String("0") + String(cents)
    return String("$") + String(dollars) + "." + c_str


@fieldwise_init
struct MenuItem(Copyable, Movable, UnsafeAuditedCapture):
    """One localized cafe menu drink loaded from `cafe_menu_items`."""

    var id: Int64
    var slug: String
    var name_en: String
    var name_fr: String
    var description_en: String
    var description_fr: String
    var price_cents: Int64

    @staticmethod
    def audit_capture():
        pass

    def formatted_price(self) -> String:
        return format_cents(self.price_cents)


@fieldwise_init
struct OrderCustomization(Copyable, Movable, UnsafeAuditedCapture):
    """Customer drink customization validated against server-authoritative rules.
    """

    var size: String
    var temperature: String
    var milk: String
    var extra_shot: Bool
    var quantity: Int64
    var note: String

    @staticmethod
    def audit_capture():
        pass

    @staticmethod
    def standard(var note: String = String("")) -> Self:
        return Self(
            String("medium"),
            String("hot"),
            String("whole"),
            False,
            Int64(1),
            note^,
        )


@fieldwise_init
struct OrderPricingResult(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Server-computed per-unit and line-total prices in cents."""

    var unit_price_cents: Int64
    var total_price_cents: Int64

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct PickupOrder(Copyable, Movable, UnsafeAuditedCapture):
    """One persisted coffee order from `cafe_pickup_orders`."""

    var id: Int64
    var username: String
    var item_slug: String
    var status: String
    var note: String
    var size: String
    var temperature: String
    var milk: String
    var extra_shot: Bool
    var quantity: Int64
    var unit_price_cents: Int64
    var total_price_cents: Int64

    @staticmethod
    def audit_capture():
        pass

    def formatted_unit_price(self) -> String:
        return format_cents(self.unit_price_cents)

    def formatted_total_price(self) -> String:
        return format_cents(self.total_price_cents)

    def progress_percent(self) -> Int:
        if self.status == "placed":
            return 25
        if self.status == "preparing":
            return 60
        if self.status == "ready":
            return 90
        if self.status == "collected":
            return 100
        return 0

    def can_cancel(self) -> Bool:
        return self.status == "placed"

    def can_collect(self) -> Bool:
        return self.status == "ready"

    def next_barista_status(self) -> String:
        if self.status == "placed":
            return String("preparing")
        if self.status == "preparing":
            return String("ready")
        return String("")

    def summary_specs(self) -> String:
        var out = (
            self.size
            + " · "
            + self.temperature
            + " · "
            + self.milk
            + " milk"
        )
        if self.extra_shot:
            out += " · +shot"
        if self.quantity > Int64(1):
            out += " · x" + String(self.quantity)
        return out^


struct OrderTxOutcome(Copyable, Movable, UnsafeAuditedCapture):
    """Typed result of a linear `SqlTransaction` order command (domain rejection vs committed row).
    """

    var ok: Bool
    var http_status: UInt16
    var error_code: StaticString
    var order: Optional[PickupOrder]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        ok: Bool,
        http_status: UInt16,
        error_code: StaticString,
        var order: Optional[PickupOrder],
    ):
        self.ok = ok
        self.http_status = http_status
        self.error_code = error_code
        self.order = order^

    def __init__(out self, *, copy: Self):
        self.ok = copy.ok
        self.http_status = copy.http_status
        self.error_code = copy.error_code
        if case .some(ref ord) = copy.order:
            self.order = ord.copy()
        else:
            self.order = None

    @staticmethod
    def committed(var order: PickupOrder) -> Self:
        return Self(True, UInt16(200), "", Optional(order^))

    @staticmethod
    def created(var order: PickupOrder) -> Self:
        return Self(True, UInt16(201), "", Optional(order^))

    @staticmethod
    def rejected(http_status: UInt16, error_code: StaticString) -> Self:
        return Self(False, http_status, error_code, None)
