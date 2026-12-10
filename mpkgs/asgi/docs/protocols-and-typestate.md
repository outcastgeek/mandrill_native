# ASGI 3.0 Protocols, Typestates & Compile-Time Safety

`mpkgs/asgi` implements the normative **ASGI 3.0** specification across **HTTP 2.4**, **WebSocket 2.4**, and **Lifespan 2.0**, using Mojo 1.3 `comptime` constraints and linear/affine `deinit self` typestates so invalid protocol sequences fail to compile rather than failing at runtime.

## Complete `AsgiScope` Surface

`AsgiScope` ([types.mojo](../asgi/types.mojo)) caches Rust's `CAsgiScopeHeaderView` on construction, so scope metadata reads require **0 FFI calls**:

| Scope Field (ASGI 3.0) | Mojo Accessor(s) | Notes |
|---|---|---|
| `asgi["version"]` | `scope.asgi_version()` | `"3.0"` |
| `asgi["spec_version"]` | `scope.asgi_spec_version()` | `"2.4"` for HTTP/WebSocket, `"2.0"` for Lifespan |
| `type` | `scope.is_http()`, `scope.is_websocket()`, `scope.is_lifespan()` | Scope kind discriminator |
| `http_version` | `scope.http_version_code()` | `10` (`"1.0"`), `11` (`"1.1"`), `20` (`"2.0"`), `30` (`"3.0"`) |
| `method` | `scope.method_equals(...)`, `scope.method_string()` | Supports arbitrary methods (including WebDAV `PROPFIND`, etc.) |
| `scheme` | `scope.scheme_equals(...)`, `scope.scheme_string()` | `"http"` / `"ws"` |
| `path` | `scope.path_equals(...)`, `scope.path_starts_with(...)`, `scope.path_string()` | Percent-decoded lossless UTF-8 (`StringSpan(unsafe_from_utf8=...)`) |
| `raw_path` | `scope.raw_path_equals(...)`, `scope.raw_path_string()` | Original undecoded wire path bytes |
| `root_path` | `scope.root_path_equals(...)`, `scope.root_path_string()` | Configured via `AsgiServer.with_root_path(...)` |
| `query_string` | `scope.query_string()` | Raw query bytes after `?` |
| `client` | `scope.client_host_string()`, `scope.client_port()` | Peer IP + port |
| `server` | `scope.server_host_string()`, `scope.server_port()` | Bound server IP + port |
| `headers` | `scope.header_count()`, `scope.header_at(i)`, `scope.find_header(...)` | Lowercase header names per ASGI 3.0 |
| `subprotocols` (WS) | `scope.subprotocol_count()`, `scope.subprotocol_at(i)`, `scope.has_subprotocol(...)` | Parsed RFC 6455 `Sec-WebSocket-Protocol` tokens |
| `extensions` | `scope.extension_count()`, `scope.find_extension(id)` | Zero-copy entries projected by `AsgiExtensionHook` |

## Linear / Affine `deinit self` Protocol Typestates

All three ASGI protocol lifecycles are enforced statically via consuming `deinit self` transitions in [typestate.mojo](../asgi/typestate.mojo):

```mermaid
stateDiagram-v2
    state "HTTP Response (HttpResponseHandle)" as HTTP {
        [*] --> HTTP_UNSTARTED
        HTTP_UNSTARTED --> HTTP_DONE: complete_static / complete_bytes / complete_empty
        HTTP_UNSTARTED --> HTTP_STREAMING: start(status, headers, has_trailers)
        HTTP_STREAMING --> HTTP_STREAMING: send_chunk(more_body=True) [body_allowed=True]
        HTTP_STREAMING --> HTTP_DONE: finish_body() [has_trailers=False]
        HTTP_STREAMING --> HTTP_AWAIT_TRAILERS: finish_body() [has_trailers=True]
        HTTP_AWAIT_TRAILERS --> HTTP_DONE: send_trailers(trailers)
        HTTP_DONE --> [*]
    }
```

```mermaid
stateDiagram-v2
    state "WebSocket (WsSessionHandle)" as WS {
        [*] --> WS_CONNECTING
        WS_CONNECTING --> WS_OPEN: accept(subprotocol, headers)
        WS_CONNECTING --> WS_CLOSED: deny(code, reason) [HTTP 403]
        WS_OPEN --> WS_OPEN: send_text / send_bytes
        WS_OPEN --> WS_CLOSED: close(code, reason)
        WS_CLOSED --> [*]
    }
```

```mermaid
stateDiagram-v2
    state "Lifespan 2.0 (LifespanHandle)" as LS {
        [*] --> LIFESPAN_STARTING
        LIFESPAN_STARTING --> LIFESPAN_RUNNING: startup_complete()
        LIFESPAN_STARTING --> LIFESPAN_DONE: startup_failed(msg)
        LIFESPAN_RUNNING --> LIFESPAN_DONE: shutdown_complete() / shutdown_failed(msg)
        LIFESPAN_DONE --> [*]
    }
```

- **HTTP bodyless status enforcement:** `BodyStatus` and `HttpResponseHandle[phase, has_trailers, body_allowed]` reject non-empty bodies on `1xx`, `204`, `205 Reset Content`, and `304` at compile time (and Rust's `is_bodyless_status` enforces the identical set at the C-ABI boundary).
- **WebSocket `disconnect.reason`:** On `ASGI_EVENT_WS_DISCONNECT`, `event.close_code` provides the RFC 6455 close code and `event.disconnect_reason()` decodes the peer's UTF-8 close reason losslessly.
- **Parameterized `HeaderBuf[MaxHeaders: Int = 16]`:** Stack-allocated header builder (zero heap allocations) supporting arbitrary compile-time capacities such as `HeaderBuf[32]` for responses with >16 headers.

## Compile-Time Validators (`static_http.mojo` & `routes.mojo`)

| Type / Helper | Compile-Time Guarantee |
|---|---|
| `HttpStatus[code]` | Valid HTTP status (`100..599`) |
| `BodyStatus[code]` | Valid status allowed to carry a response body (rejects `1xx`, `204`, `205`, `304`) |
| `StaticHeader[name, value, h2]` | Lowercase RFC 9110 header name, no CRLF injection (`\r`/`\n`), optional HTTP/2 hop-by-hop rejection (`connection`, `keep-alive`, `transfer-encoding`, `upgrade`, `proxy-connection`) |
| `StaticMethod[method]` | Non-empty uppercase HTTP token |
| `ProtocolSpec[protos, timeout, ws, lifespan]` | Validates protocol bitmask and timeout constraints |
| `StaticRouteTable[N, ROUTES]` | Rejects duplicate `(method, path)` entries at compile time; dispatches using length-first `comptime` byte comparison |
| `static_headers_1` / `static_headers_2` | `.rodata`-backed stack header pairs for zero-copy static replies |

## `AsgiPolicy[E, R]` Error, Defect & Refusal Semantics

`AsgiPolicy` ([policy.mojo](../asgi/policy.mojo)) mirrors `effect_server::ServerPolicy`:

- **Expected domain failure (`Exit.failure(expected(e))`):** Invokes `policy.on_error(e, construction)` if response headers have not yet been committed (e.g., mapping domain validation errors to HTTP `422`).
- **Defect (`Exit.failure(defected(d))`):** Never invokes `on_error`; sends default HTTP `500 Internal Server Error` (or WS `1011`) when uncommitted and enabled by `HostPolicy`.
- **Capacity refusal (`Exit.failure(refused(r))`):** Sends default HTTP `503 Service Unavailable` when uncommitted and enabled by `HostPolicy`.
- **Observation hook (`policy.on_exit`):** Receives the terminal `Exit[NoneType, E]` and `AsgiScope` for telemetry/logging.

## Compile-Fail Negative Test Coverage (`pixi run check-negative`)

All 12 negative fixtures under [tests/unit/negative/](../tests/unit/negative/) are asserted to fail compilation with exit code `1`:

| Fixture | Invalid Pattern Rejected at Compile Time |
|---|---|
| `neg_double_http_start.mojo` | Calling `http.response.start` twice on one `HttpResponseHandle` |
| `neg_body_after_finish.mojo` | Sending a body chunk after `finish_body()` (`HTTP_DONE`) |
| `neg_body_on_204.mojo` | Sending a non-empty body on HTTP `204 No Content` |
| `neg_undeclared_trailers.mojo` | Sending trailers without declaring `has_trailers=True` at start |
| `neg_ws_send_before_accept.mojo` | Sending WebSocket frames in `WS_CONNECTING` before `accept()` |
| `neg_ws_send_after_close.mojo` | Sending WebSocket frames in `WS_CLOSED` after `close()` |
| `neg_uppercase_header.mojo` | Uppercase HTTP header name in `StaticHeader` |
| `neg_crlf_header.mojo` | `\r`/`\n` header injection in `StaticHeader` |
| `neg_h2_hop_by_hop_header.mojo` | HTTP/2 forbidden hop-by-hop header (`connection`) |
| `neg_duplicate_routes.mojo` | Duplicate `(method, path)` in `StaticRouteTable` |
| `neg_over_budget_segments.mojo` | Segment sum exceeding root `MemoryBudgetBlueprint` budget |
| `neg_aliased_memory_tags.mojo` | Duplicate/aliased segment tag types in `MemoryBudgetBlueprint` |
