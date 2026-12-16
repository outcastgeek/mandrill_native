"""Pluggable Pyramid-style renderers (`mer.renderers`) for `@mpkgs/mer`.

Zero reinvented template or JSON engines: every built-in renderer delegates directly to
workspace Effect libraries (`effect.schema`, `effect_server_web`, `effect_html`, `asgi`):
- `registry`: `MerRenderer`, `MerRenderContext`, `render`, `render_to_response`,
  `render_to_response_for_config`, `render_to_response_effect`, `active_renderer_name`,
  `effective_renderer_name`, `effective_renderer_name_string`, `lift_renderer_error`,
  `map_html_error_to_mer`
- `string`: `StringRenderer`, `render_string_response`, `render_string_span_response`
- `json`: `JsonRenderer`, `JsonWritableRenderer`, `MerJsonWritable`,
  `render_writable_json`, `render_schema_json`, `render_schema_json_with_policy`,
  `render_schema_json_string`
- `problem`: `ProblemJsonRenderer`, `render_problem_response`, `render_problem_bytes_direct`
- `html`: `HtmlRenderer`, `render_html_response`, `build_web_html_context`,
  `html_builder_for_request`, `html_builder_from_spans`, `render_localized_nonced_response`
- `suspense`: `SplitHtmlDocument`, `SuspenseRenderer`, `HtmlStreamRenderer`,
  `prepare_split_document`, `make_dsd_shadow_slot`, `render_dsd_shadow_root_chunk`,
  `render_dsd_slot_chunk`, `stream_suspense_response`, `stream_suspense_dsd_slot_response`,
  `stream_concurrent_suspense_response`
- `datastar`: `DatastarElementsPatch`, `DatastarSignalsPatch`, `DatastarSseRenderer`,
  `DatastarSignalsSseRenderer`, `MerDatastarSseStream`, `render_datastar_patch_elements`,
  `render_datastar_patch_signals`, `render_datastar_patch_signals_schema`
"""

from .registry import (
    MerRenderContext,
    MerRenderer,
    active_renderer_name,
    effective_renderer_name,
    effective_renderer_name_string,
    lift_renderer_error,
    map_html_error_to_mer,
    render,
    render_to_response,
    render_to_response_effect,
    render_to_response_for_config,
)
from .string import (
    RENDERER_NAME_STRING,
    StringRenderer,
    render_string_response,
    render_string_span_response,
)
from .json import (
    RENDERER_NAME_JSON,
    JsonRenderer,
    JsonWritableRenderer,
    MerJsonWritable,
    render_schema_json,
    render_schema_json_string,
    render_schema_json_with_policy,
    render_writable_json,
)
from .problem import (
    RENDERER_NAME_PROBLEM_JSON,
    ProblemJsonRenderer,
    render_problem_bytes_direct,
    render_problem_response,
)
from .html import (
    RENDERER_NAME_HTML,
    HtmlRenderer,
    build_web_html_context,
    html_builder_for_request,
    html_builder_from_spans,
    render_html_response,
    render_localized_nonced_response,
)
from .suspense import (
    HtmlStreamRenderer,
    RENDERER_NAME_HTML_STREAM,
    RENDERER_NAME_SUSPENSE,
    SplitHtmlDocument,
    SuspenseRenderer,
    make_dsd_shadow_slot,
    prepare_split_document,
    render_dsd_shadow_root_chunk,
    render_dsd_slot_chunk,
    stream_concurrent_suspense_response,
    stream_suspense_dsd_slot_response,
    stream_suspense_response,
)
from .datastar import (
    DATASTAR_MODE_AFTER,
    DATASTAR_MODE_APPEND,
    DATASTAR_MODE_BEFORE,
    DATASTAR_MODE_INNER,
    DATASTAR_MODE_OUTER,
    DATASTAR_MODE_PREPEND,
    DATASTAR_MODE_REMOVE,
    DATASTAR_MODE_REPLACE,
    DatastarElementsPatch,
    DatastarSignalsPatch,
    DatastarSignalsSseRenderer,
    DatastarSseRenderer,
    MerDatastarSseStream,
    RENDERER_NAME_DATASTAR_SSE,
    render_datastar_patch_elements,
    render_datastar_patch_signals,
    render_datastar_patch_signals_schema,
)
