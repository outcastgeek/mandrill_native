"""Transport-neutral HTTP with caller-selected physical ownership."""
from .transport import (
    TransportFactory,
    PreparedTransportFuture,
    TransportFuture,
    HttpTransport,
    HasHttpTransport,
    check_http_transport,
)
from .headers import (
    HttpHeadersCapacity,
    HttpHeadersMemory,
    HttpHeadersBuilder,
    HttpHeaders,
    HttpHeadersIter,
)
from .request import (
    HttpRequestBytes,
    HttpRequestText,
    HttpMethod,
    HttpStatus,
    RequestOptions,
    HttpRequest,
    HttpRequestMemoryCapacity,
    HttpRequestMemory,
)
from .body import (
    HttpBodyMemoryCapacity,
    HttpBodyMemory,
    HttpBodyStorage,
    HttpBodyBytes,
    HttpBodyText,
    HttpBodyReadError,
    TextFailure,
    ReadAuthority,
)
from .response import (
    HttpBody,
    OwnedHttpBody,
    HttpBodyRead,
    HttpResponseStorage,
    HttpResponse,
    HttpResponseClose,
    text,
)
from .construction import (
    FetchFailure,
    HttpResponseContext,
    http_request,
    HttpResponseRejectionCause,
    HttpResponseRejection,
    HttpTransportError,
    HttpResponseConstruction,
    PreparedHttpResponse,
)
from .memory import HttpResponseMemoryCapacity, HttpResponseMemory
from .lifecycle import RegionalHttpBody
from .scoped import request, with_response, fetch_text
