"""JSON (`effect.schema`) & URL-encoded form (`MerFormParams`) request decoders for Cafe."""

from std.collections.string import StringSpan
from effect import MemoryError, PreparedMemory, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from effect.schema.json import PreparedJsonValue
from effect.schema.numbers.managed import ManagedNumber
from asgi import AsgiError
from effect_server_identity import SecretBytes
from effect_server_web import WebError, parse_json_document
from mer.http import MerFormParams
from ..database import OrderCustomization
from .codec import cafe_json_parse_policy
from .identity_auth import parse_login_request_json


def _map_asgi_form_error(err: AsgiError, msg: StaticString) -> WebError:
    if err.is_memory():
        var code = (
            err.memory_code
            if err.memory_code != 0
            else MemoryError.NoSlot
        )
        return WebError.memory(MemoryError(code, err.requested, err.available))
    return WebError.metadata(String(msg))


def _decode_form(
    raw: Span[mut=False, UInt8, _],
    payload_alloc: RegionAllocator,
    err_msg: StaticString,
) raises WebError -> MerFormParams:
    try:
        return MerFormParams.decode_url_encoded(raw, payload_alloc)
    except err:
        raise _map_asgi_form_error(err, err_msg)


def _try_parse_i64_span(s: StringSpan) -> Optional[Int64]:
    if case .some(num) = ManagedNumber.parse(s.as_bytes()):
        return num.as_i64()
    return None


def _json_opt_str[
    o: ImmOrigin
](
    root: PreparedJsonValue[o],
    key: StaticString,
    default: String,
    err_msg: StaticString,
    strict_type: Bool = True,
) raises WebError -> String:
    var type_mismatch = False
    var found: Optional[String] = None
    try:
        if case .some(val) = root.get(StringSpan(key)):
            if case .some(s) = val.as_str():
                found = String(s)
            elif strict_type:
                type_mismatch = True
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String(err_msg))
    if type_mismatch:
        raise WebError.metadata(String(err_msg))
    if case .some(ref res) = found:
        return res.copy()
    return default.copy()


def _json_opt_i64[
    o: ImmOrigin
](
    root: PreparedJsonValue[o],
    key: StaticString,
    allow_str: Bool,
    err_msg: StaticString,
) raises WebError -> Optional[Int64]:
    var bad = False
    var found: Optional[Int64] = None
    try:
        if case .some(val) = root.get(StringSpan(key)):
            if case .some(tok) = val.number_token():
                found = _try_parse_i64_span(tok)
                if not found:
                    bad = True
            elif allow_str:
                if case .some(s) = val.as_str():
                    if len(s.as_bytes()) > 0:
                        found = _try_parse_i64_span(s)
                        if not found:
                            bad = True
                else:
                    bad = True
            else:
                bad = True
    except issue:
        if case .some(mem_err) = issue.memory:
            raise WebError.memory(mem_err)
        raise WebError.metadata(String(err_msg))
    if bad:
        raise WebError.metadata(String(err_msg))
    return found


def extract_credentials_body[
    o: ImmOrigin
](
    raw: Span[mut=False, UInt8, o],
    is_json: Bool,
    control_memory: PreparedMemory,
    payload_alloc: RegionAllocator,
    secret_alloc: RegionAllocator,
) raises WebError -> Tuple[String, SecretBytes]:
    """Decode `(username, password_secret)` directly into volatile-zeroed regional `SecretBytes`."""
    if is_json:
        var req = parse_login_request_json(raw, control_memory)
        var username = String(req.username.as_str())
        try:
            var pw_sec = SecretBytes.from_region(
                secret_alloc, req.password.as_str().as_bytes()
            )
            _ = req^
            return (username^, pw_sec^)
        except mem_err:
            raise WebError.memory(mem_err)
    var params = _decode_form(raw, payload_alloc, "invalid UTF-8 form body")
    var username = params.get_string("username").or_else(String(""))
    if not params.contains("password"):
        return (username^, SecretBytes())
    try:
        var pw_sec = params.extract_secret("password", secret_alloc)
        return (username^, pw_sec^)
    except err:
        raise _map_asgi_form_error(err, "invalid password form field")


@fieldwise_init
struct CollectInput(Movable, UnsafeAuditedCapture):
    var order_id: Int64
    var item: String
    var note: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[Int64, String, String]:
        return (self.order_id, self.item^, self.note^)


def extract_collect_input[
    o: ImmOrigin
](
    raw: Span[mut=False, UInt8, o],
    is_json: Bool,
    control_memory: PreparedMemory,
    payload_alloc: RegionAllocator,
) raises WebError -> CollectInput:
    """Decode pickup collect payload: optional `order_id` or legacy `{item, note}`."""
    if is_json:
        var doc = parse_json_document(
            raw, cafe_json_parse_policy(), control_memory
        )
        var root = doc.view()
        var order_id = _json_opt_i64(
            root, "order_id", True, "invalid order_id field"
        ).or_else(Int64(0))
        var item = _json_opt_str(
            root, "item", String(""), "invalid collect JSON payload", False
        )
        var note = _json_opt_str(
            root, "note", String(""), "invalid collect JSON payload", False
        )
        return CollectInput(order_id, item^, note^)
    var params = _decode_form(raw, payload_alloc, "invalid UTF-8 form body")
    var oid_str = params.get_string("order_id").or_else(String(""))
    var order_id = Int64(0)
    if oid_str.byte_length() > 0:
        guard case .some(val) = _try_parse_i64_span(StringSpan(oid_str)) else:
            raise WebError.metadata(String("invalid order_id form field"))
        order_id = val
    return CollectInput(
        order_id,
        params.get_string("item").or_else(String("")),
        params.get_string("note").or_else(String("")),
    )


@fieldwise_init
struct PlaceOrderInput(Movable, UnsafeAuditedCapture):
    var item: String
    var custom: OrderCustomization

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, OrderCustomization]:
        return (self.item^, self.custom^)


def extract_place_order_input[
    o: ImmOrigin
](
    raw: Span[mut=False, UInt8, o],
    is_json: Bool,
    control_memory: PreparedMemory,
    payload_alloc: RegionAllocator,
) raises WebError -> PlaceOrderInput:
    """Decode `POST /orders` JSON or form payload strictly without silent clamps."""
    if is_json:
        var doc = parse_json_document(
            raw, cafe_json_parse_policy(), control_memory
        )
        var root = doc.view()
        var item = _json_opt_str(root, "item", String(""), "item must be a string")
        var size = _json_opt_str(
            root, "size", String("medium"), "size must be a string"
        )
        var temperature = _json_opt_str(
            root, "temperature", String("hot"), "temperature must be a string"
        )
        var milk = _json_opt_str(
            root, "milk", String("whole"), "milk must be a string"
        )
        var note = _json_opt_str(root, "note", String(""), "note must be a string")
        var quantity = _json_opt_i64(
            root, "quantity", False, "quantity must be an integer"
        ).or_else(Int64(1))
        var extra_shot = False
        try:
            if case .some(ev) = root.get(StringSpan("extra_shot")):
                extra_shot = ev.as_bool()
        except issue:
            if case .some(mem_err) = issue.memory:
                raise WebError.memory(mem_err)
            raise WebError.metadata(String("invalid place-order JSON payload"))
        return PlaceOrderInput(
            item^,
            OrderCustomization(
                size^, temperature^, milk^, extra_shot, quantity, note^
            ),
        )
    var params = _decode_form(raw, payload_alloc, "invalid UTF-8 form body")
    var form_item = params.get_string("item").or_else(String(""))
    var form_size = params.get_string("size").or_else(String(""))
    var form_temp = params.get_string("temperature").or_else(String(""))
    var form_milk = params.get_string("milk").or_else(String(""))
    var form_extra = params.get_string("extra_shot").or_else(String(""))
    var form_qty_str = params.get_string("quantity").or_else(String(""))
    var form_note = params.get_string("note").or_else(String(""))
    if form_size.byte_length() == 0:
        form_size = String("medium")
    if form_temp.byte_length() == 0:
        form_temp = String("hot")
    if form_milk.byte_length() == 0:
        form_milk = String("whole")
    var form_extra_shot = (
        form_extra == "true" or form_extra == "1" or form_extra == "on"
    )
    var form_qty = Int64(1)
    if form_qty_str.byte_length() > 0:
        guard case .some(val) = _try_parse_i64_span(
            StringSpan(form_qty_str)
        ) else:
            raise WebError.metadata(String("invalid quantity form field"))
        form_qty = val
    return PlaceOrderInput(
        form_item^,
        OrderCustomization(
            form_size^,
            form_temp^,
            form_milk^,
            form_extra_shot,
            form_qty,
            form_note^,
        ),
    )


def extract_order_id_field[
    o: ImmOrigin
](
    raw: Span[mut=False, UInt8, o],
    is_json: Bool,
    control_memory: PreparedMemory,
    payload_alloc: RegionAllocator,
) raises WebError -> Int64:
    """Decode required positive integer `order_id` from JSON or form payload."""
    if is_json:
        var doc = parse_json_document(
            raw, cafe_json_parse_policy(), control_memory
        )
        var order_id = _json_opt_i64(
            doc.view(), "order_id", True, "invalid order_id JSON payload"
        ).or_else(Int64(0))
        if order_id <= Int64(0):
            raise WebError.metadata(String("order_id must be positive"))
        return order_id
    var params = _decode_form(raw, payload_alloc, "invalid order_id form payload")
    var oid_str: String
    try:
        oid_str = params.require_string("order_id")
    except err:
        raise _map_asgi_form_error(err, "order_id must be positive")
    guard case .some(val) = _try_parse_i64_span(StringSpan(oid_str)) else:
        raise WebError.metadata(String("order_id must be positive"))
    if val <= Int64(0):
        raise WebError.metadata(String("order_id must be positive"))
    return val
