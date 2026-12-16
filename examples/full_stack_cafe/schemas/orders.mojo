"""`MerJsonWritable` DTOs for coffee orders, menu catalog bootstrap, and WebSocket status."""

from std.collections.string import StringSpan
from effect import PreparedMemory, RegionAllocator
from effect.schema.issue import SchemaIssue
from effect.schema.owned_writer import JsonWriter
from asgi import AsgiBytes
from effect_server_web import WebError
from mer.http import MerJsonWritable
from ..database import MenuItem, PickupOrder
from .codec import encode_writable_asgi_bytes, encode_writable_string


def _write_pickup_order_object(
    mut w: JsonWriter, order: PickupOrder
) raises SchemaIssue:
    var total_fmt = order.formatted_total_price()
    var unit_fmt = order.formatted_unit_price()
    var specs = order.summary_specs()
    w.begin_object()
    w.property(StringSpan("id"))
    w.i64(order.id)
    w.property(StringSpan("order_id"))
    w.i64(order.id)
    w.property(StringSpan("username"))
    w.string(StringSpan(order.username))
    w.property(StringSpan("item"))
    w.string(StringSpan(order.item_slug))
    w.property(StringSpan("status"))
    w.string(StringSpan(order.status))
    w.property(StringSpan("size"))
    w.string(StringSpan(order.size))
    w.property(StringSpan("temperature"))
    w.string(StringSpan(order.temperature))
    w.property(StringSpan("milk"))
    w.string(StringSpan(order.milk))
    w.property(StringSpan("extra_shot"))
    w.boolean(order.extra_shot)
    w.property(StringSpan("quantity"))
    w.i64(order.quantity)
    w.property(StringSpan("unit_price_cents"))
    w.i64(order.unit_price_cents)
    w.property(StringSpan("total_price_cents"))
    w.i64(order.total_price_cents)
    w.property(StringSpan("formatted_unit"))
    w.string(StringSpan(unit_fmt))
    w.property(StringSpan("formatted_total"))
    w.string(StringSpan(total_fmt))
    w.property(StringSpan("summary_specs"))
    w.string(StringSpan(specs))
    w.property(StringSpan("progress_percent"))
    w.i64(Int64(order.progress_percent()))
    w.property(StringSpan("note"))
    w.string(StringSpan(order.note))
    w.end_object()


@fieldwise_init
struct OrderRecordResponse(MerJsonWritable, Movable):
    var order: PickupOrder

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        _write_pickup_order_object(w, self.order)


@fieldwise_init
struct OrderListResponse(MerJsonWritable, Movable):
    var orders: List[PickupOrder]

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("count"))
        w.i64(Int64(len(self.orders)))
        w.property(StringSpan("orders"))
        w.begin_array()
        for i in range(len(self.orders)):
            _write_pickup_order_object(w, self.orders[i])
        w.end_array()
        w.end_object()


@fieldwise_init
struct CollectOrderResponse(MerJsonWritable, Movable):
    var status: String
    var order_id: Int64
    var username: String
    var item: String
    var note: String

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("status"))
        w.string(StringSpan(self.status))
        w.property(StringSpan("order_id"))
        w.i64(self.order_id)
        w.property(StringSpan("username"))
        w.string(StringSpan(self.username))
        w.property(StringSpan("item"))
        w.string(StringSpan(self.item))
        w.property(StringSpan("note"))
        w.string(StringSpan(self.note))
        w.end_object()


@fieldwise_init
struct WsOrderStatusMessage(MerJsonWritable, Movable):
    var type: String
    var service: String
    var echo: String
    var ws_messages: Int64
    var orders_collected: Int64
    var requests_served: Int64

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("type"))
        w.string(StringSpan(self.type))
        w.property(StringSpan("service"))
        w.string(StringSpan(self.service))
        w.property(StringSpan("echo"))
        w.string(StringSpan(self.echo))
        w.property(StringSpan("ws_messages"))
        w.i64(self.ws_messages)
        w.property(StringSpan("orders_collected"))
        w.i64(self.orders_collected)
        w.property(StringSpan("requests_served"))
        w.i64(self.requests_served)
        w.end_object()


@fieldwise_init
struct MenuCatalogPayload(MerJsonWritable, Movable):
    var items: List[MenuItem]
    var is_fr: Bool

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_array()
        for i in range(len(self.items)):
            ref it = self.items[i]
            var name = it.name_fr.copy() if self.is_fr else it.name_en.copy()
            var desc = (
                it.description_fr.copy()
                if self.is_fr
                else it.description_en.copy()
            )
            var fmt = it.formatted_price()
            w.begin_object()
            w.property(StringSpan("slug"))
            w.string(StringSpan(it.slug))
            w.property(StringSpan("name"))
            w.string(StringSpan(name))
            w.property(StringSpan("description"))
            w.string(StringSpan(desc))
            w.property(StringSpan("price_cents"))
            w.i64(it.price_cents)
            w.property(StringSpan("formatted_price"))
            w.string(StringSpan(fmt))
            w.end_object()
        w.end_array()


def encode_menu_catalog_json(
    control_memory: PreparedMemory,
    items: List[MenuItem],
    is_fr: Bool,
) raises WebError -> String:
    """Encode live SQL menu catalog JSON via `JsonWriter` for client customizer/bag."""
    return encode_writable_string(
        MenuCatalogPayload(items.copy(), is_fr), control_memory
    )


def encode_ws_order_status_bytes(
    control_memory: PreparedMemory,
    payload_allocator: RegionAllocator,
    echo: StringSpan,
    ws_messages: Int64,
    orders_collected: Int64,
    requests_served: Int64,
) raises WebError -> AsgiBytes:
    """Encode `WsOrderStatusMessage` via `JsonWriter` straight into zero-copy `AsgiBytes`."""
    return encode_writable_asgi_bytes(
        WsOrderStatusMessage(
            String("order_status"),
            String("full-stack-cafe"),
            String(echo),
            ws_messages,
            orders_collected,
            requests_served,
        ),
        control_memory,
        payload_allocator,
    )
