"""Caller-provisioned immutable HTTP request payloads and typed options."""
from ..memory.storage import CACHE_LINE_ALIGNMENT
from effect.encoding.bytes import (
    PreparedBytePool,
    PreparedBytes,
    SharedPreparedBytes,
)
from std.sys import size_of
from std.utils import Variant
from effect.memory.storage import (
    PreparedMemory,
    Region,
    MemoryError,
    _checked_add,
)
from effect.core.capture import UnsafeAuditedCapture
from .headers import HttpHeaders


@fieldwise_init
struct HttpRequestBytes(Equatable, Movable, Sized):
    var _bytes: SharedPreparedBytes

    def __len__(self) -> Int:
        return len(self._bytes)

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._bytes.as_span()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._bytes.try_clone())

    def __eq__(self, other: Self) -> Bool:
        var left = self.as_span()
        var right = other.as_span()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True


struct HttpRequestText(
    Equatable, Movable, Sized, UnsafeAuditedCapture, Writable
):
    var _bytes: SharedPreparedBytes

    def __init__(out self, *, var unsafe_utf8: SharedPreparedBytes):
        """Unsafe: the immutable owner contains one complete valid UTF-8 field.
        """
        self._bytes = unsafe_utf8^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __len__(self) -> Int:
        return len(self._bytes)

    def as_str(self) -> StringSpan[origin_of(self)]:
        var bytes = self._bytes.as_span()
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_utf8=self._bytes.try_clone())

    def __eq__(self, other: Self) -> Bool:
        return self.as_str() == other.as_str()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct _Get(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Head(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Post(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Put(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Delete(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Patch(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Options(ImplicitlyCopyable, Movable):
    pass


comptime _MethodArm = Variant[
    _Get, _Head, _Post, _Put, _Delete, _Patch, _Options, HttpRequestText
]


struct HttpMethod(Equatable, Movable, UnsafeAuditedCapture):
    comptime Get = 1
    comptime Head = 2
    comptime Post = 3
    comptime Put = 4
    comptime Delete = 5
    comptime Patch = 6
    comptime Options = 7
    comptime Extension = 8
    var _arm: _MethodArm

    def __init__(
        out self,
        var arm: _MethodArm,
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def get() -> Self:
        return Self(_MethodArm(_Get()))

    @staticmethod
    def head() -> Self:
        return Self(_MethodArm(_Head()))

    @staticmethod
    def post() -> Self:
        return Self(_MethodArm(_Post()))

    @staticmethod
    def put() -> Self:
        return Self(_MethodArm(_Put()))

    @staticmethod
    def delete() -> Self:
        return Self(_MethodArm(_Delete()))

    @staticmethod
    def patch() -> Self:
        return Self(_MethodArm(_Patch()))

    @staticmethod
    def options() -> Self:
        return Self(_MethodArm(_Options()))

    @staticmethod
    def extension(var token: HttpRequestText) -> Self:
        return Self(_MethodArm(token^))

    def code(self) -> Int:
        if self._arm.isa[_Get]():
            return Self.Get
        if self._arm.isa[_Head]():
            return Self.Head
        if self._arm.isa[_Post]():
            return Self.Post
        if self._arm.isa[_Put]():
            return Self.Put
        if self._arm.isa[_Delete]():
            return Self.Delete
        if self._arm.isa[_Patch]():
            return Self.Patch
        if self._arm.isa[_Options]():
            return Self.Options
        return Self.Extension

    def extension_name(self) -> Optional[StringSpan[origin_of(self)]]:
        if self._arm.isa[HttpRequestText]():
            ref extension = self._arm[HttpRequestText]
            var text = extension.as_str()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(text.as_bytes().unsafe_ptr())
                    ),
                    length=text.byte_length(),
                )
            )
        return None

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[HttpRequestText]():
            return Self.extension(self._arm[HttpRequestText].try_clone())
        if self._arm.isa[_Get]():
            return Self.get()
        if self._arm.isa[_Head]():
            return Self.head()
        if self._arm.isa[_Post]():
            return Self.post()
        if self._arm.isa[_Put]():
            return Self.put()
        if self._arm.isa[_Delete]():
            return Self.delete()
        if self._arm.isa[_Patch]():
            return Self.patch()
        return Self.options()

    def __eq__(self, other: Self) -> Bool:
        if self.code() != other.code():
            return False
        if self._arm.isa[HttpRequestText]():
            return self._arm[HttpRequestText] == other._arm[HttpRequestText]
        return True


@fieldwise_init
struct HttpStatus(Equatable, ImplicitlyCopyable):
    var code: UInt16

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def is_success(self) -> Bool:
        return self.code >= 200 and self.code < 300


@fieldwise_init
struct RequestOptions(Movable):
    var method: HttpMethod
    var headers: HttpHeaders
    var body: Optional[HttpRequestBytes]

    def try_clone(self) raises MemoryError -> Self:
        var method = self.method.try_clone()
        var headers = self.headers.try_clone()
        var body: Optional[HttpRequestBytes] = None
        if case .some(ref original) = self.body:
            body = original.try_clone()
        return Self(method^, headers^, body^)


@fieldwise_init
struct HttpRequest(Movable):
    var url: HttpRequestText
    var options: RequestOptions

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.url.try_clone(), self.options.try_clone())


@fieldwise_init
struct HttpRequestMemoryCapacity(ImplicitlyCopyable):
    var urls: Int
    var url_bytes: Int
    var extension_methods: Int
    var extension_method_bytes: Int
    var bodies: Int
    var body_bytes: Int


@fieldwise_init
struct HttpRequestMemory(Movable):
    var _urls: PreparedBytePool
    var _methods: PreparedBytePool
    var _bodies: PreparedBytePool
    var _controls: PreparedMemory
    var _capacity: HttpRequestMemoryCapacity

    @staticmethod
    def storage_bytes(
        capacity: HttpRequestMemoryCapacity,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        """Sufficient standalone pool, byte and publication-control regions.

        Region geometry is explicit at prepare; a containing MemoryPlan's own
        metadata and its selected shared backing geometry remain separate.
        """
        if (
            capacity.urls < 0
            or capacity.extension_methods < 0
            or capacity.bodies < 0
            or capacity.url_bytes < 0
            or capacity.extension_method_bytes < 0
            or capacity.body_bytes < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var urls = PreparedBytePool.storage_bytes(
            capacity.urls, max(1, capacity.url_bytes), alignment
        )
        var methods = PreparedBytePool.storage_bytes(
            capacity.extension_methods,
            max(1, capacity.extension_method_bytes),
            alignment,
        )
        var bodies = PreparedBytePool.storage_bytes(
            capacity.bodies, max(1, capacity.body_bytes), alignment
        )
        var publications = _checked_add(
            _checked_add(capacity.urls, capacity.extension_methods),
            capacity.bodies,
        )
        var controls = PreparedMemory.storage_bytes(
            publications, size_of[PreparedBytes](), alignment
        )
        return _checked_add(
            _checked_add(_checked_add(urls, methods), bodies), controls
        )

    @staticmethod
    def prepare[
        U: AnyType, M: AnyType, B: AnyType
    ](
        var urls: Region[U],
        var methods: Region[M],
        var bodies: Region[B],
        backing: PreparedMemory,
        controls: PreparedMemory,
        capacity: HttpRequestMemoryCapacity,
    ) raises MemoryError -> Self:
        if (
            capacity.urls < 0
            or capacity.extension_methods < 0
            or capacity.bodies < 0
            or capacity.url_bytes < 0
            or capacity.extension_method_bytes < 0
            or capacity.body_bytes < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        if (
            capacity.urls != urls._memory.usage().capacity
            or capacity.extension_methods != methods._memory.usage().capacity
            or capacity.bodies != bodies._memory.usage().capacity
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var url_pool = PreparedBytePool(
            urls^, backing, controls, max(1, capacity.url_bytes)
        )
        var method_pool = PreparedBytePool(
            methods^, backing, controls, max(1, capacity.extension_method_bytes)
        )
        var body_pool = PreparedBytePool(
            bodies^, backing, controls, max(1, capacity.body_bytes)
        )
        return Self(
            url_pool^, method_pool^, body_pool^, controls.try_clone(), capacity
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._urls.try_clone(),
            self._methods.try_clone(),
            self._bodies.try_clone(),
            self._controls.try_clone(),
            self._capacity,
        )

    def url(self, value: StringSpan) raises MemoryError -> HttpRequestText:
        var cell = self._urls.checkout()
        if value.byte_length() > self._capacity.url_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge,
                value.byte_length(),
                self._capacity.url_bytes,
            )
        cell.extend(value.as_bytes())
        return HttpRequestText(unsafe_utf8=cell^.share(self._controls))

    def url_parts[
        origin: ImmOrigin
    ](
        self, parts: Span[mut=False, StringSpan[origin], _]
    ) raises MemoryError -> HttpRequestText:
        var length = 0
        for part in parts:
            if part.byte_length() > Int.max - length:
                raise MemoryError(MemoryError.ArithmeticOverflow)
            length += part.byte_length()
        var cell = self._urls.checkout()
        if length > self._capacity.url_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge, length, self._capacity.url_bytes
            )
        for part in parts:
            cell.extend(part.as_bytes())
        return HttpRequestText(unsafe_utf8=cell^.share(self._controls))

    def extension_method(
        self, value: StringSpan
    ) raises MemoryError -> HttpMethod:
        var cell = self._methods.checkout()
        if value.byte_length() > self._capacity.extension_method_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge,
                value.byte_length(),
                self._capacity.extension_method_bytes,
            )
        cell.extend(value.as_bytes())
        return HttpMethod.extension(
            HttpRequestText(unsafe_utf8=cell^.share(self._controls))
        )

    def body(
        self, value: Span[mut=False, UInt8, _]
    ) raises MemoryError -> HttpRequestBytes:
        var cell = self._bodies.checkout()
        if len(value) > self._capacity.body_bytes:
            raise MemoryError(
                MemoryError.ValueTooLarge, len(value), self._capacity.body_bytes
            )
        cell.extend(value)
        return HttpRequestBytes(cell^.share(self._controls))

    def request(
        self, url: StringSpan, var method: HttpMethod, var headers: HttpHeaders
    ) raises MemoryError -> HttpRequest:
        return HttpRequest(
            self.url(url), RequestOptions(method^, headers^, None)
        )

    def request_with_body(
        self,
        url: StringSpan,
        var method: HttpMethod,
        var headers: HttpHeaders,
        body: Span[mut=False, UInt8, _],
    ) raises MemoryError -> HttpRequest:
        var selected_url = self.url(url)
        var selected_body = self.body(body)
        return HttpRequest(
            selected_url^, RequestOptions(method^, headers^, selected_body^)
        )
