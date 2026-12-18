"""Per-request Pyramid state (`MerRequestState`) owned linearly inside `MerEnv`.

Pinned in a single `SlotLease[MerRequestState]` in consumer's `control_mem` for
the exact duration of one HTTP request and released deterministically via `ensuring_with_storage`:
- `request`: live unparameterized `MerRequest` (headers, cookies, matchdict, traversal context,
  `AsgiScope`, `MerResponseDraft`, security identity, locale).
- Live FIFO `response_callbacks` (invoked on success before `NewResponse` subscribers).
- Live FIFO `finished_callbacks` (invoked unconditionally on EVERY exit path via `ensuring`).
- `db_session`: scoped `Optional[MerDbSession]` bound by `mer_tm` while a transaction is active.
- Per-request session entries (`session_get`/`session_set`/`session_delete`/`session_invalidate`)
  backing `set_session_factory` + automatic cookie save in response callback.
- `reified_slots`: regional `MerReifiedMethodSlots` backing `add_request_method(..., reify=True)`.
- `subrequest_depth`: recursion guard for `invoke_subrequest`.

Kept completely unparameterized so `MerEnv` never duplicates `MerServices` structural MLIR types
across `_request` / `_parent_requests` slots while preserving 100% typed `ref Services` callbacks.
"""

from effect.core.capture import UnsafeAuditedCapture
from ..http.request import MerRequest
from ..http.response import MerResponse
from .db_session import MerDbSession
from .request_methods import MerReifiedMethodSlots


# ---------------------------------------------------------------------------
# 1. Per-Request Live Callback Signatures (Zero-Cycle, Zero Type Bloat)
# ---------------------------------------------------------------------------

comptime MerStateResponseCallbackWithServices[
    Services: Movable & Deinitable
] = def(mut MerRequest, mut MerResponse, Services) thin -> None

comptime MerStateResponseCallback = def(
    mut MerRequest, mut MerResponse
) thin -> None

comptime MerStatePureResponseCallback = def(mut MerResponse) thin -> None

comptime MerStateFinishedCallbackWithServices[
    Services: Movable & Deinitable
] = def(mut MerRequest, Services) thin -> None

comptime MerStateFinishedCallback = def(mut MerRequest) thin -> None

comptime MerStatePureFinishedCallback = def() thin -> None

comptime _ErasedRespWithSvcCb = def(
    mut MerRequest, mut MerResponse, Int
) thin -> None

comptime _ErasedFinWithSvcCb = def(mut MerRequest, Int) thin -> None


struct _StateResponseCbEntry(Copyable, Movable, UnsafeAuditedCapture):
    var _svc_cb: Optional[_ErasedRespWithSvcCb]
    var _req_cb: Optional[MerStateResponseCallback]
    var _pure_cb: Optional[MerStatePureResponseCallback]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        svc_cb: Optional[_ErasedRespWithSvcCb] = None,
        req_cb: Optional[MerStateResponseCallback] = None,
        pure_cb: Optional[MerStatePureResponseCallback] = None,
    ):
        var s: Optional[_ErasedRespWithSvcCb] = None
        if case .some(fn_ptr) = svc_cb:
            s = fn_ptr
        var r: Optional[MerStateResponseCallback] = None
        if case .some(fn_ptr) = req_cb:
            r = fn_ptr
        var p: Optional[MerStatePureResponseCallback] = None
        if case .some(fn_ptr) = pure_cb:
            p = fn_ptr
        self._svc_cb = s^
        self._req_cb = r^
        self._pure_cb = p^

    def __init__(out self, *, copy: Self):
        var s: Optional[_ErasedRespWithSvcCb] = None
        if case .some(fn_ptr) = copy._svc_cb:
            s = fn_ptr
        var r: Optional[MerStateResponseCallback] = None
        if case .some(fn_ptr) = copy._req_cb:
            r = fn_ptr
        var p: Optional[MerStatePureResponseCallback] = None
        if case .some(fn_ptr) = copy._pure_cb:
            p = fn_ptr
        self._svc_cb = s^
        self._req_cb = r^
        self._pure_cb = p^

    def invoke(
        self,
        mut req: MerRequest,
        mut resp: MerResponse,
        svc_addr: Int,
    ):
        if case .some(fn_ptr) = self._svc_cb:
            fn_ptr(req, resp, svc_addr)
        elif case .some(fn_ptr) = self._req_cb:
            fn_ptr(req, resp)
        elif case .some(fn_ptr) = self._pure_cb:
            fn_ptr(resp)


struct _StateFinishedCbEntry(Copyable, Movable, UnsafeAuditedCapture):
    var _svc_cb: Optional[_ErasedFinWithSvcCb]
    var _req_cb: Optional[MerStateFinishedCallback]
    var _pure_cb: Optional[MerStatePureFinishedCallback]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        svc_cb: Optional[_ErasedFinWithSvcCb] = None,
        req_cb: Optional[MerStateFinishedCallback] = None,
        pure_cb: Optional[MerStatePureFinishedCallback] = None,
    ):
        var s: Optional[_ErasedFinWithSvcCb] = None
        if case .some(fn_ptr) = svc_cb:
            s = fn_ptr
        var r: Optional[MerStateFinishedCallback] = None
        if case .some(fn_ptr) = req_cb:
            r = fn_ptr
        var p: Optional[MerStatePureFinishedCallback] = None
        if case .some(fn_ptr) = pure_cb:
            p = fn_ptr
        self._svc_cb = s^
        self._req_cb = r^
        self._pure_cb = p^

    def __init__(out self, *, copy: Self):
        var s: Optional[_ErasedFinWithSvcCb] = None
        if case .some(fn_ptr) = copy._svc_cb:
            s = fn_ptr
        var r: Optional[MerStateFinishedCallback] = None
        if case .some(fn_ptr) = copy._req_cb:
            r = fn_ptr
        var p: Optional[MerStatePureFinishedCallback] = None
        if case .some(fn_ptr) = copy._pure_cb:
            p = fn_ptr
        self._svc_cb = s^
        self._req_cb = r^
        self._pure_cb = p^

    def invoke(self, mut req: MerRequest, svc_addr: Int):
        if case .some(fn_ptr) = self._svc_cb:
            fn_ptr(req, svc_addr)
        elif case .some(fn_ptr) = self._req_cb:
            fn_ptr(req)
        elif case .some(fn_ptr) = self._pure_cb:
            fn_ptr()


def _invoke_typed_resp_svc[
    Services: Movable & Deinitable,
    cb: MerStateResponseCallbackWithServices[Services],
](mut req: MerRequest, mut resp: MerResponse, svc_addr: Int):
    var ptr = Pointer[Services, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=svc_addr
    )
    cb(req, resp, ptr[])


def _invoke_typed_fin_svc[
    Services: Movable & Deinitable,
    cb: MerStateFinishedCallbackWithServices[Services],
](mut req: MerRequest, svc_addr: Int):
    var ptr = Pointer[Services, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=svc_addr
    )
    cb(req, ptr[])


# ---------------------------------------------------------------------------
# 2. Per-Request Session Key-Value Entry
# ---------------------------------------------------------------------------


struct _SessionKV(Copyable, Movable, UnsafeAuditedCapture):
    var key: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, key: String, value: String):
        self.key = key.copy()
        self.value = value.copy()

    def __init__(out self, *, copy: Self):
        self.key = copy.key.copy()
        self.value = copy.value.copy()


# ---------------------------------------------------------------------------
# 3. Unified Unparameterized Per-Request State (`MerRequestState`)
# ---------------------------------------------------------------------------


struct MerRequestState(Movable, UnsafeAuditedCapture):
    """Per-request Pyramid state leased in `control_mem` for the lifetime of one HTTP request."""

    var request: MerRequest
    var _response_callbacks: List[_StateResponseCbEntry]
    var _finished_callbacks: List[_StateFinishedCbEntry]
    var db_session: Optional[MerDbSession]
    var _session_entries: List[_SessionKV]
    var session_dirty: Bool
    var session_invalidated: Bool
    var reified_slots: MerReifiedMethodSlots
    var subrequest_depth: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerRequest.audit_capture()
        MerDbSession.audit_capture()
        MerReifiedMethodSlots.audit_capture()

    def __init__(
        out self,
        var request: MerRequest,
        subrequest_depth: Int = 0,
    ):
        self.request = request^
        self._response_callbacks = List[_StateResponseCbEntry]()
        self._finished_callbacks = List[_StateFinishedCbEntry]()
        self.db_session = None
        self._session_entries = List[_SessionKV]()
        self.session_dirty = False
        self.session_invalidated = False
        self.reified_slots = MerReifiedMethodSlots()
        self.subrequest_depth = subrequest_depth

    # -----------------------------------------------------------------------
    # Live Pyramid Request Callbacks (FIFO)
    # -----------------------------------------------------------------------

    def add_response_callback_with_services[
        Services: Movable & Deinitable,
        cb: MerStateResponseCallbackWithServices[Services],
    ](mut self):
        self._response_callbacks.append(
            _StateResponseCbEntry(svc_cb=_invoke_typed_resp_svc[Services, cb])
        )

    def add_response_callback(mut self, cb: MerStateResponseCallback):
        self._response_callbacks.append(_StateResponseCbEntry(req_cb=cb))

    def add_pure_response_callback(mut self, cb: MerStatePureResponseCallback):
        self._response_callbacks.append(_StateResponseCbEntry(pure_cb=cb))

    def add_finished_callback_with_services[
        Services: Movable & Deinitable,
        cb: MerStateFinishedCallbackWithServices[Services],
    ](mut self):
        self._finished_callbacks.append(
            _StateFinishedCbEntry(svc_cb=_invoke_typed_fin_svc[Services, cb])
        )

    def add_finished_callback(mut self, cb: MerStateFinishedCallback):
        self._finished_callbacks.append(_StateFinishedCbEntry(req_cb=cb))

    def add_pure_finished_callback(mut self, cb: MerStatePureFinishedCallback):
        self._finished_callbacks.append(_StateFinishedCbEntry(pure_cb=cb))

    def response_callback_count(self) -> Int:
        return len(self._response_callbacks)

    def finished_callback_count(self) -> Int:
        return len(self._finished_callbacks)

    def drain_response_callbacks[
        Services: Movable & Deinitable
    ](
        mut self,
        mut response: MerResponse,
        ref services: Services,
    ):
        """Drain and execute all queued response callbacks in strict FIFO order (supports callbacks
        adding further response callbacks cleanly).
        """
        var svc_addr = Int(Pointer(to=services))
        while len(self._response_callbacks) > 0:
            var batch = self._response_callbacks^
            self._response_callbacks = List[_StateResponseCbEntry]()
            for i in range(len(batch)):
                batch[i].invoke(self.request, response, svc_addr)

    def drain_finished_callbacks[
        Services: Movable & Deinitable
    ](mut self, ref services: Services):
        """Drain and execute all queued finished callbacks unconditionally in strict FIFO order."""
        var svc_addr = Int(Pointer(to=services))
        while len(self._finished_callbacks) > 0:
            var batch = self._finished_callbacks^
            self._finished_callbacks = List[_StateFinishedCbEntry]()
            for i in range(len(batch)):
                batch[i].invoke(self.request, svc_addr)

    # -----------------------------------------------------------------------
    # Scoped DB Session Binding (`mer_tm`)
    # -----------------------------------------------------------------------

    def bind_db_session(mut self, var session: MerDbSession):
        self.db_session = session^

    def clear_db_session(mut self):
        if self.db_session:
            self.db_session.value().invalidate()
        self.db_session = None

    def has_db_session(self) -> Bool:
        return Bool(self.db_session)

    def is_db_session_doomed(self) -> Bool:
        if self.request.dbsession_is_doomed():
            return True
        if case .some(ref sess) = self.db_session:
            return sess.is_doomed()
        return False

    def doom_db_session(mut self):
        self.request.mark_dbsession_doomed()
        if self.db_session:
            self.db_session.value().doom()

    # -----------------------------------------------------------------------
    # Per-Request Session Store (`set_session_factory`)
    # -----------------------------------------------------------------------

    def session_get(self, key: String) -> Optional[String]:
        for i in range(len(self._session_entries)):
            if self._session_entries[i].key == key:
                return self._session_entries[i].value.copy()
        return None

    def session_set(mut self, key: String, value: String):
        self.session_dirty = True
        self.session_invalidated = False
        for i in range(len(self._session_entries)):
            if self._session_entries[i].key == key:
                self._session_entries[i].value = value.copy()
                return
        self._session_entries.append(_SessionKV(key, value))

    def session_delete(mut self, key: String) -> Bool:
        for i in range(len(self._session_entries)):
            if self._session_entries[i].key == key:
                _ = self._session_entries.pop(i)
                self.session_dirty = True
                return True
        return False

    def session_invalidate(mut self):
        self._session_entries = List[_SessionKV]()
        self.session_dirty = True
        self.session_invalidated = True

    def session_entry_count(self) -> Int:
        return len(self._session_entries)

    def session_entry_at(self, idx: Int) -> Tuple[String, String]:
        return (
            self._session_entries[idx].key.copy(),
            self._session_entries[idx].value.copy(),
        )
