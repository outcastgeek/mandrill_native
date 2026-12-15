# `mpkgs/effect_html`

A **100% pure-Mojo** effectful HTML5, SVG, ARIA, and Datastar hypermedia DSL for Mojo 1.3 — inspired by [Foldkit](https://foldkit.dev/) and engineered for whole-program consumer-owned regional memory (`mpkgs/effect`) and zero-copy ASGI 3.0 streaming (`mpkgs/asgi`).

- **Zero Rust crates, zero FFI, zero intermediate VDOM, zero heap `String`s.**
- **Zero hidden allocations or default memory budgets:** every byte is emitted straight into a consumer-supplied `Span[mut=True, UInt8, origin]` or `RegionAllocation` (`RegionAllocator`) with explicit `max_bytes`, sticky `HtmlError` refusal, and atomic `checkpoint`/`rollback`.

## Three-Tier Architecture

1. **Tier A — Zero-Copy Regional Sink & Single-Pass Security (`effect_html/sink.mojo`):**
   - `comptime`-evaluable validators: `is_valid_html_tag`, `is_valid_html_attr` (allows Datastar colons `:` and double-underscore modifiers `__` such as `data-on:keydown__window`, `data-class:active`, `data-attr:aria-expanded`, while rejecting empty names, `<= 0x20`, `0x7F`, `'`, `"`, `<`, `>`, `/`, `=`), `is_void_tag`, `is_raw_text_tag`.
   - `HtmlError` with distinct `Memory(MemoryError)`, `NullByte`, `RawTextBreakout`, `CommentBreakout`, `InvalidAttributeName`, `InvalidTagName`, and `UnsafeUrl` kinds.
   - `TrustedHtml[origin]` explicit non-implicit provenance wrapper (`from_static`, `unsafe_trusted`).
   - `HtmlSink[origin]` (`Writer`) with bulk-copy fast path: 5-char HTML escaping (`& < > " '`), `\r` -> `&#13;`, NUL rejection, control-stripping `javascript:` / `vbscript:` URL neutralization (`write_sanitized_url`) and strict rejection (`write_strict_url`), raw-text breakout refusal (`</script`, `</style`, `<!--` case-insensitively), comment breakout refusal (`-->`, `--!>`, leading `>`/`->`, trailing `<!-`), and script-safe JSON escaping (`\u003c`, `\u003e`, `\u0026`).

2. **Tier B — Comptime Monomorphic DSL, `AttrBag` Merging & Headless Primitives:**
   - **`effect_html/attrs.mojo`:** `HtmlAttr`, `StaticAttr`, `StaticBoolAttr`, `OptionalAttr`, `IntAttr`, `UrlAttr`, `ClassAttr`, `StyleAttr`, `DatastarEventAttr`, `DatastarPrefixedAttr`, `DynamicAttr`, consumer-bounded `AttrBag[origin, Cap]`, `AttrMerge`, plus ARIA (`role`, `aria_*`, `tabindex`) and SVG (`view_box`, `fill`, `stroke`, `stroke_width`, `d`, `xmlns`, ...) helpers. Spreading `AttrBag` with sibling attributes automatically **merges** `class` (space-joined), `style` (semicolon-joined), and repeated Datastar `data-on:*` handlers (`; `-chained).
   - **`effect_html/elements.mojo`:** `Element[Tag, Attrs, Children]` (`Tuple` + `TypeList` + `comptime for`), `VoidElement[Tag, Attrs]` (children unrepresentable), `TextAreaElement[Attrs, value_origin]` (forbids children and `TrustedHtml`), `TextNode`, `StaticTextNode`, `TrustedHtmlNode`, `EmptyNode`, `WhenNode`, `OptionalNode`, `Fragment`, `EachNode` / `EachWithCtxNode` / `EachRangeNode`, `CommentNode`, `DoctypeNode`, `NoncedScriptNode`, `ScriptJsonNode`, `NoncedStyleNode`, `CsrfHiddenInputNode`.
   - **`effect_html/builder.mojo`:** Re-entrant, zero-global capability-scoped `HtmlBuilder[Caps, ctx_origin]` (`HTML_CAP_NONE`, `HTML_CAP_NONCE`, `HTML_CAP_LOCALE`, `HTML_CAP_CSRF`, `HTML_CAP_DATASTAR`) and `inert_html()`. Inline `<script>`/`<style>` require `HTML_CAP_NONCE` (auto-injecting `nonce="..."`), `csrf_hidden_input` requires `HTML_CAP_CSRF`, and Datastar helpers require `HTML_CAP_DATASTAR`.
   - **`effect_html/headless.mojo`:** Foldkit `packages/ui`-inspired `HeadlessFieldAttrs` (`headless_text_field`) and `HeadlessDialogAttrs` (`headless_dialog`) with `to_view` layout inversion.

3. **Tier C — Effectful Rendering, Tier-1 `fast_sync`, Progressive Streaming SSR & Datastar SSE:**
   - **`effect_html/effect.mojo` (pure `effect`, zero ASGI dependency):** `measure_html`, `render_to_span`, `render_to_allocation`, `HasHtmlMemory`, `render_allocation_effect`, `render_allocation_with_env_effect`.
   - **`effect_html/asgi.mojo` (`mpkgs/asgi` integration):** `render_html_bytes` (zero-copy `ASGI_BYTES_MOJO_OWNED`), `render_html_effect`, `render_html_with_env_effect`, `render_quick_html` (Tier-1 1-FFI `fast_sync`), `HtmlStreamPlan` + `stream_html_with_slot` (progressive streaming SSR over linear `HttpResponseHandle`), `datastar_patch_elements`, `datastar_patch_signals`, and linear SSE senders (`start_datastar_sse`, `send_datastar_patch_elements`, `send_datastar_patch_signals`, `finish_datastar_sse`).

## Verification

```bash
# Precompile, compile-check positive sources, and verify all compile-fail negative tests
zig build package check-sources check-negative -j1

# Build & run 100% pure-Mojo core unit tests (zero Rust archives)
zig build build-core-tests -j1 -Doptimize=ReleaseFast
./zig-out/bin/test_effect_html_core

# Build & run full runtime + live ASGI progressive streaming SSR & Datastar SSE tests
zig build build-unit-tests -j1 -Doptimize=ReleaseFast -Dasgi-archive=<path/to/libasgi_server.a>
./zig-out/bin/test_effect_html_runtime
```
