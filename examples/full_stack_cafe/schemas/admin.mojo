"""Typed `MerJsonWritable` DTOs and JSON/form request extractors for Cafe RBAC Admin endpoints."""

from std.collections.string import StringSpan
from effect import PreparedMemory, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from effect.schema.issue import SchemaIssue
from effect.schema.owned_writer import JsonWriter
from effect_server_web import WebError, parse_json_document
from mer.http import MerJsonWritable
from .codec import cafe_json_parse_policy
from .json_fields import _decode_form, _json_opt_str


# ---------------------------------------------------------------------------
# 1. Typed `MerJsonWritable` Response DTOs (Zero Hand-Concatenated JSON)
# ---------------------------------------------------------------------------


struct AdminRoleItem(Copyable, MerJsonWritable, Movable, UnsafeAuditedCapture):
    """One persisted identity role summary returned by `GET /admin/roles`."""

    var id: String
    var name: String
    var concurrency_stamp: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var id: String,
        var name: String,
        var concurrency_stamp: String,
    ):
        self.id = id^
        self.name = name^
        self.concurrency_stamp = concurrency_stamp^

    def __init__(out self, *, copy: Self):
        self.id = copy.id.copy()
        self.name = copy.name.copy()
        self.concurrency_stamp = copy.concurrency_stamp.copy()

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("id"))
        w.string(StringSpan(self.id))
        w.property(StringSpan("name"))
        w.string(StringSpan(self.name))
        w.property(StringSpan("concurrency_stamp"))
        w.string(StringSpan(self.concurrency_stamp))
        w.end_object()


struct AdminRoleListResponse(
    Copyable, MerJsonWritable, Movable, UnsafeAuditedCapture
):
    """Paginated role listing returned by `GET /admin/roles`."""

    var roles: List[AdminRoleItem]
    var next_cursor: Optional[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var roles: List[AdminRoleItem],
        var next_cursor: Optional[String] = None,
    ):
        self.roles = roles^
        self.next_cursor = next_cursor^

    def __init__(out self, *, copy: Self):
        self.roles = copy.roles.copy()
        var cur_copy: Optional[String] = None
        if case .some(ref cur) = copy.next_cursor:
            cur_copy = cur.copy()
        self.next_cursor = cur_copy^

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("roles"))
        w.begin_array()
        for i in range(len(self.roles)):
            self.roles[i].write_json(w)
        w.end_array()
        w.property(StringSpan("next_cursor"))
        if case .some(ref cur) = self.next_cursor:
            w.string(StringSpan(cur))
        else:
            w.null()
        w.end_object()


struct AdminAccountItem(
    Copyable, MerJsonWritable, Movable, UnsafeAuditedCapture
):
    """One persisted identity account summary returned by `GET /admin/accounts`."""

    var id: String
    var username: String
    var locked_out: Bool
    var concurrency_stamp: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var id: String,
        var username: String,
        locked_out: Bool,
        var concurrency_stamp: String,
    ):
        self.id = id^
        self.username = username^
        self.locked_out = locked_out
        self.concurrency_stamp = concurrency_stamp^

    def __init__(out self, *, copy: Self):
        self.id = copy.id.copy()
        self.username = copy.username.copy()
        self.locked_out = copy.locked_out
        self.concurrency_stamp = copy.concurrency_stamp.copy()

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("id"))
        w.string(StringSpan(self.id))
        w.property(StringSpan("username"))
        w.string(StringSpan(self.username))
        w.property(StringSpan("locked_out"))
        w.boolean(self.locked_out)
        w.property(StringSpan("concurrency_stamp"))
        w.string(StringSpan(self.concurrency_stamp))
        w.end_object()


struct AdminAccountListResponse(
    Copyable, MerJsonWritable, Movable, UnsafeAuditedCapture
):
    """Paginated account listing returned by `GET /admin/accounts`."""

    var accounts: List[AdminAccountItem]
    var next_cursor: Optional[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var accounts: List[AdminAccountItem],
        var next_cursor: Optional[String] = None,
    ):
        self.accounts = accounts^
        self.next_cursor = next_cursor^

    def __init__(out self, *, copy: Self):
        self.accounts = copy.accounts.copy()
        var cur_copy: Optional[String] = None
        if case .some(ref cur) = copy.next_cursor:
            cur_copy = cur.copy()
        self.next_cursor = cur_copy^

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("accounts"))
        w.begin_array()
        for i in range(len(self.accounts)):
            self.accounts[i].write_json(w)
        w.end_array()
        w.property(StringSpan("next_cursor"))
        if case .some(ref cur) = self.next_cursor:
            w.string(StringSpan(cur))
        else:
            w.null()
        w.end_object()


struct AdminMutationResponse(
    Copyable, MerJsonWritable, Movable, UnsafeAuditedCapture
):
    """Typed response returned by RBAC admin mutation endpoints."""

    var ok: Bool
    var action: String
    var target: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        ok: Bool,
        var action: String,
        var target: String,
    ):
        self.ok = ok
        self.action = action^
        self.target = target^

    def __init__(out self, *, copy: Self):
        self.ok = copy.ok
        self.action = copy.action.copy()
        self.target = copy.target.copy()

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("ok"))
        w.boolean(self.ok)
        w.property(StringSpan("action"))
        w.string(StringSpan(self.action))
        w.property(StringSpan("target"))
        w.string(StringSpan(self.target))
        w.end_object()


# ---------------------------------------------------------------------------
# 2. Typed Request Input Structs
# ---------------------------------------------------------------------------


struct AdminRoleNameInput(Copyable, Movable, UnsafeAuditedCapture):
    """Input for `POST /admin/roles` (optional `password` for step-up `RecentSelfGrant`)."""

    var name: String
    var password: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var name: String,
        var password: String = String(""),
    ):
        self.name = name^
        self.password = password^

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.password = copy.password.copy()

    def into_parts(deinit self) -> Tuple[String, String]:
        return (self.name^, self.password^)


struct AdminRoleRenameInput(Copyable, Movable, UnsafeAuditedCapture):
    """Input for `POST /admin/roles/rename` (optimistic concurrency + optional step-up password)."""

    var role_id: String
    var new_name: String
    var concurrency_stamp: String
    var password: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var role_id: String,
        var new_name: String,
        var concurrency_stamp: String,
        var password: String = String(""),
    ):
        self.role_id = role_id^
        self.new_name = new_name^
        self.concurrency_stamp = concurrency_stamp^
        self.password = password^

    def __init__(out self, *, copy: Self):
        self.role_id = copy.role_id.copy()
        self.new_name = copy.new_name.copy()
        self.concurrency_stamp = copy.concurrency_stamp.copy()
        self.password = copy.password.copy()

    def into_parts(deinit self) -> Tuple[String, String, String, String]:
        return (
            self.role_id^,
            self.new_name^,
            self.concurrency_stamp^,
            self.password^,
        )


struct AdminRoleDeleteInput(Copyable, Movable, UnsafeAuditedCapture):
    """Input for `POST /admin/roles/delete` (optimistic concurrency + optional step-up password)."""

    var role_id: String
    var concurrency_stamp: String
    var password: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var role_id: String,
        var concurrency_stamp: String,
        var password: String = String(""),
    ):
        self.role_id = role_id^
        self.concurrency_stamp = concurrency_stamp^
        self.password = password^

    def __init__(out self, *, copy: Self):
        self.role_id = copy.role_id.copy()
        self.concurrency_stamp = copy.concurrency_stamp.copy()
        self.password = copy.password.copy()

    def into_parts(deinit self) -> Tuple[String, String, String]:
        return (self.role_id^, self.concurrency_stamp^, self.password^)


struct AdminRoleClaimInput(Copyable, Movable, UnsafeAuditedCapture):
    """Input for `POST /admin/roles/claims/add` and `POST /admin/roles/claims/remove`."""

    var role_id: String
    var claim_type: String
    var claim_value: String
    var concurrency_stamp: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var role_id: String,
        var claim_type: String,
        var claim_value: String,
        var concurrency_stamp: String = String(""),
    ):
        self.role_id = role_id^
        self.claim_type = claim_type^
        self.claim_value = claim_value^
        self.concurrency_stamp = concurrency_stamp^

    def __init__(out self, *, copy: Self):
        self.role_id = copy.role_id.copy()
        self.claim_type = copy.claim_type.copy()
        self.claim_value = copy.claim_value.copy()
        self.concurrency_stamp = copy.concurrency_stamp.copy()

    def into_parts(deinit self) -> Tuple[String, String, String, String]:
        return (
            self.role_id^,
            self.claim_type^,
            self.claim_value^,
            self.concurrency_stamp^,
        )


struct AdminAccountRoleInput(Copyable, Movable, UnsafeAuditedCapture):
    """Input for `POST /admin/accounts/roles/assign` and `POST /admin/accounts/roles/revoke`."""

    var user_id: String
    var role_name: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var user_id: String, var role_name: String):
        self.user_id = user_id^
        self.role_name = role_name^

    def __init__(out self, *, copy: Self):
        self.user_id = copy.user_id.copy()
        self.role_name = copy.role_name.copy()

    def into_parts(deinit self) -> Tuple[String, String]:
        return (self.user_id^, self.role_name^)


struct AdminAccountClaimInput(Copyable, Movable, UnsafeAuditedCapture):
    """Input for `POST /admin/accounts/claims/add` and `POST /admin/accounts/claims/remove`."""

    var user_id: String
    var claim_type: String
    var claim_value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var user_id: String,
        var claim_type: String,
        var claim_value: String,
    ):
        self.user_id = user_id^
        self.claim_type = claim_type^
        self.claim_value = claim_value^

    def __init__(out self, *, copy: Self):
        self.user_id = copy.user_id.copy()
        self.claim_type = copy.claim_type.copy()
        self.claim_value = copy.claim_value.copy()

    def into_parts(deinit self) -> Tuple[String, String, String]:
        return (self.user_id^, self.claim_type^, self.claim_value^)


# ---------------------------------------------------------------------------
# 3. Typed JSON / Form Request Extractors
# ---------------------------------------------------------------------------


def _require_non_empty_field(
    val: String, err_msg: StaticString
) raises WebError:
    if val.byte_length() == 0:
        raise WebError.metadata(String(err_msg))


def extract_admin_role_name[
    o: ImmOrigin
](
    body: Span[mut=False, UInt8, o],
    is_json: Bool,
    ctrl_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
) raises WebError -> AdminRoleNameInput:
    """Decode `POST /admin/roles` JSON or form payload strictly."""
    if is_json:
        var doc = parse_json_document(body, cafe_json_parse_policy(), ctrl_mem)
        var root = doc.view()
        var name = _json_opt_str(
            root, "name", String(""), "name must be a string"
        )
        var password = _json_opt_str(
            root, "password", String(""), "password must be a string"
        )
        _require_non_empty_field(name, "name is required")
        return AdminRoleNameInput(name^, password^)
    var params = _decode_form(body, pay_alloc, "invalid UTF-8 form body")
    var name = params.get_string("name").or_else(String(""))
    var password = params.get_string("password").or_else(String(""))
    _require_non_empty_field(name, "name is required")
    return AdminRoleNameInput(name^, password^)


def extract_admin_role_rename[
    o: ImmOrigin
](
    body: Span[mut=False, UInt8, o],
    is_json: Bool,
    ctrl_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
) raises WebError -> AdminRoleRenameInput:
    """Decode `POST /admin/roles/rename` JSON or form payload strictly."""
    if is_json:
        var doc = parse_json_document(body, cafe_json_parse_policy(), ctrl_mem)
        var root = doc.view()
        var role_id = _json_opt_str(
            root, "role_id", String(""), "role_id must be a string"
        )
        var new_name = _json_opt_str(
            root, "new_name", String(""), "new_name must be a string"
        )
        var concurrency_stamp = _json_opt_str(
            root,
            "concurrency_stamp",
            String(""),
            "concurrency_stamp must be a string",
        )
        var password = _json_opt_str(
            root, "password", String(""), "password must be a string"
        )
        _require_non_empty_field(role_id, "role_id is required")
        _require_non_empty_field(new_name, "new_name is required")
        return AdminRoleRenameInput(
            role_id^, new_name^, concurrency_stamp^, password^
        )
    var params = _decode_form(body, pay_alloc, "invalid UTF-8 form body")
    var role_id = params.get_string("role_id").or_else(String(""))
    var new_name = params.get_string("new_name").or_else(String(""))
    var concurrency_stamp = params.get_string("concurrency_stamp").or_else(
        String("")
    )
    var password = params.get_string("password").or_else(String(""))
    _require_non_empty_field(role_id, "role_id is required")
    _require_non_empty_field(new_name, "new_name is required")
    return AdminRoleRenameInput(
        role_id^, new_name^, concurrency_stamp^, password^
    )


def extract_admin_role_delete[
    o: ImmOrigin
](
    body: Span[mut=False, UInt8, o],
    is_json: Bool,
    ctrl_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
) raises WebError -> AdminRoleDeleteInput:
    """Decode `POST /admin/roles/delete` JSON or form payload strictly."""
    if is_json:
        var doc = parse_json_document(body, cafe_json_parse_policy(), ctrl_mem)
        var root = doc.view()
        var role_id = _json_opt_str(
            root, "role_id", String(""), "role_id must be a string"
        )
        var concurrency_stamp = _json_opt_str(
            root,
            "concurrency_stamp",
            String(""),
            "concurrency_stamp must be a string",
        )
        var password = _json_opt_str(
            root, "password", String(""), "password must be a string"
        )
        _require_non_empty_field(role_id, "role_id is required")
        return AdminRoleDeleteInput(role_id^, concurrency_stamp^, password^)
    var params = _decode_form(body, pay_alloc, "invalid UTF-8 form body")
    var role_id = params.get_string("role_id").or_else(String(""))
    var concurrency_stamp = params.get_string("concurrency_stamp").or_else(
        String("")
    )
    var password = params.get_string("password").or_else(String(""))
    _require_non_empty_field(role_id, "role_id is required")
    return AdminRoleDeleteInput(role_id^, concurrency_stamp^, password^)


def extract_admin_role_claim[
    o: ImmOrigin
](
    body: Span[mut=False, UInt8, o],
    is_json: Bool,
    ctrl_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
) raises WebError -> AdminRoleClaimInput:
    """Decode `POST /admin/roles/claims/{add,remove}` JSON or form payload strictly."""
    if is_json:
        var doc = parse_json_document(body, cafe_json_parse_policy(), ctrl_mem)
        var root = doc.view()
        var role_id = _json_opt_str(
            root, "role_id", String(""), "role_id must be a string"
        )
        var claim_type = _json_opt_str(
            root, "claim_type", String(""), "claim_type must be a string"
        )
        var claim_value = _json_opt_str(
            root, "claim_value", String(""), "claim_value must be a string"
        )
        var concurrency_stamp = _json_opt_str(
            root,
            "concurrency_stamp",
            String(""),
            "concurrency_stamp must be a string",
        )
        _require_non_empty_field(role_id, "role_id is required")
        _require_non_empty_field(claim_type, "claim_type is required")
        _require_non_empty_field(claim_value, "claim_value is required")
        return AdminRoleClaimInput(
            role_id^, claim_type^, claim_value^, concurrency_stamp^
        )
    var params = _decode_form(body, pay_alloc, "invalid UTF-8 form body")
    var role_id = params.get_string("role_id").or_else(String(""))
    var claim_type = params.get_string("claim_type").or_else(String(""))
    var claim_value = params.get_string("claim_value").or_else(String(""))
    var concurrency_stamp = params.get_string("concurrency_stamp").or_else(
        String("")
    )
    _require_non_empty_field(role_id, "role_id is required")
    _require_non_empty_field(claim_type, "claim_type is required")
    _require_non_empty_field(claim_value, "claim_value is required")
    return AdminRoleClaimInput(
        role_id^, claim_type^, claim_value^, concurrency_stamp^
    )


def extract_admin_account_role[
    o: ImmOrigin
](
    body: Span[mut=False, UInt8, o],
    is_json: Bool,
    ctrl_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
) raises WebError -> AdminAccountRoleInput:
    """Decode `POST /admin/accounts/roles/{assign,revoke}` JSON or form payload strictly."""
    if is_json:
        var doc = parse_json_document(body, cafe_json_parse_policy(), ctrl_mem)
        var root = doc.view()
        var user_id = _json_opt_str(
            root, "user_id", String(""), "user_id must be a string"
        )
        var role_name = _json_opt_str(
            root, "role_name", String(""), "role_name must be a string"
        )
        _require_non_empty_field(user_id, "user_id is required")
        _require_non_empty_field(role_name, "role_name is required")
        return AdminAccountRoleInput(user_id^, role_name^)
    var params = _decode_form(body, pay_alloc, "invalid UTF-8 form body")
    var user_id = params.get_string("user_id").or_else(String(""))
    var role_name = params.get_string("role_name").or_else(String(""))
    _require_non_empty_field(user_id, "user_id is required")
    _require_non_empty_field(role_name, "role_name is required")
    return AdminAccountRoleInput(user_id^, role_name^)


def extract_admin_account_claim[
    o: ImmOrigin
](
    body: Span[mut=False, UInt8, o],
    is_json: Bool,
    ctrl_mem: PreparedMemory,
    pay_alloc: RegionAllocator,
) raises WebError -> AdminAccountClaimInput:
    """Decode `POST /admin/accounts/claims/{add,remove}` JSON or form payload strictly."""
    if is_json:
        var doc = parse_json_document(body, cafe_json_parse_policy(), ctrl_mem)
        var root = doc.view()
        var user_id = _json_opt_str(
            root, "user_id", String(""), "user_id must be a string"
        )
        var claim_type = _json_opt_str(
            root, "claim_type", String(""), "claim_type must be a string"
        )
        var claim_value = _json_opt_str(
            root, "claim_value", String(""), "claim_value must be a string"
        )
        _require_non_empty_field(user_id, "user_id is required")
        _require_non_empty_field(claim_type, "claim_type is required")
        _require_non_empty_field(claim_value, "claim_value is required")
        return AdminAccountClaimInput(user_id^, claim_type^, claim_value^)
    var params = _decode_form(body, pay_alloc, "invalid UTF-8 form body")
    var user_id = params.get_string("user_id").or_else(String(""))
    var claim_type = params.get_string("claim_type").or_else(String(""))
    var claim_value = params.get_string("claim_value").or_else(String(""))
    _require_non_empty_field(user_id, "user_id is required")
    _require_non_empty_field(claim_type, "claim_type is required")
    _require_non_empty_field(claim_value, "claim_value is required")
    return AdminAccountClaimInput(user_id^, claim_type^, claim_value^)
