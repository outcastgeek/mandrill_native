"""RFC 9110 `Accept` and `Accept-Language` content negotiation over `effect_server::select_representation_from_headers`."""

from std.ffi import c_size_t
from .errors import AsgiError
from .ffi import (
    ASGI_INPUT_ERR_NONE,
    ASGI_OK,
    CAsgiHeaderPair,
    CAsgiMediaOffer,
    CAsgiSlice,
    ffi_bridge_negotiate_accept,
    ffi_bridge_negotiate_accept_headers,
    ffi_bridge_validate_media_type,
)
from .types import AsgiScope


struct MediaOffer:
    """Ergonomic constructors for C-ABI `CAsgiMediaOffer` negotiation alternatives.
    """

    @staticmethod
    def from_static(
        media: StaticString, language: StaticString = ""
    ) -> CAsgiMediaOffer:
        return CAsgiMediaOffer(
            CAsgiSlice.from_static(media), CAsgiSlice.from_static(language)
        )

    @staticmethod
    def from_spans(
        media: Span[UInt8, _], language: Span[UInt8, _]
    ) -> CAsgiMediaOffer:
        return CAsgiMediaOffer(
            CAsgiSlice.from_span(media), CAsgiSlice.from_span(language)
        )


def validate_media_type(media: StaticString) raises AsgiError:
    """Validate a concrete MIME media type and parameters via `effect_server::media_parts`.
    """
    var detail = ASGI_INPUT_ERR_NONE
    var st = ffi_bridge_validate_media_type(
        CAsgiSlice.from_static(media), detail
    )
    if st != ASGI_OK:
        raise AsgiError.from_status(st)


def validate_media_type_bytes(media: Span[UInt8, _]) raises AsgiError:
    var detail = ASGI_INPUT_ERR_NONE
    var st = ffi_bridge_validate_media_type(CAsgiSlice.from_span(media), detail)
    if st != ASGI_OK:
        raise AsgiError.from_status(st)


def negotiate_accept(
    scope: AsgiScope, offers: Span[CAsgiMediaOffer, _]
) raises AsgiError -> Optional[Int]:
    """Select the best matching offer index on `scope` (`None` => HTTP `406 Not Acceptable`).
    """
    var inv = scope.invocation_handle()
    if inv == c_size_t(0) or len(offers) == 0:
        raise AsgiError.invalid()
    var matched = UInt8(0)
    var selected = c_size_t(0)
    var detail = ASGI_INPUT_ERR_NONE
    var st = ffi_bridge_negotiate_accept(
        inv,
        c_size_t(Int(offers.unsafe_ptr())),
        c_size_t(len(offers)),
        matched,
        selected,
        detail,
    )
    if st != ASGI_OK:
        raise AsgiError.from_status(st)
    if matched == UInt8(0):
        return None
    return Int(selected)


def negotiate_accept_headers(
    headers: Span[CAsgiHeaderPair, _], offers: Span[CAsgiMediaOffer, _]
) raises AsgiError -> Optional[Int]:
    """Select the best matching offer index against raw header pairs (`None` => `406 Not Acceptable`).
    """
    if len(offers) == 0:
        raise AsgiError.invalid()
    var hdr_ptr = c_size_t(0)
    if len(headers) > 0:
        hdr_ptr = c_size_t(Int(headers.unsafe_ptr()))
    var matched = UInt8(0)
    var selected = c_size_t(0)
    var detail = ASGI_INPUT_ERR_NONE
    var st = ffi_bridge_negotiate_accept_headers(
        hdr_ptr,
        c_size_t(len(headers)),
        c_size_t(Int(offers.unsafe_ptr())),
        c_size_t(len(offers)),
        matched,
        selected,
        detail,
    )
    if st != ASGI_OK:
        raise AsgiError.from_status(st)
    if matched == UInt8(0):
        return None
    return Int(selected)
