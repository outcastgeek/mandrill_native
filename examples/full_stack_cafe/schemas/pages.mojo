"""`MerJsonWritable` record for `<script type="application/json">` page bootstrap data."""

from std.collections.string import StringSpan
from effect import PreparedMemory
from effect.schema.issue import SchemaIssue
from effect.schema.owned_writer import JsonWriter
from effect_server_web import WebError
from mer.http import MerJsonWritable
from .codec import encode_writable_string


@fieldwise_init
struct PageBootstrap(MerJsonWritable, Movable):
    var page: String
    var locale: String
    var user: String
    var item_count: Int64

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("page"))
        w.string(StringSpan(self.page))
        w.property(StringSpan("locale"))
        w.string(StringSpan(self.locale))
        w.property(StringSpan("user"))
        w.string(StringSpan(self.user))
        w.property(StringSpan("item_count"))
        w.i64(self.item_count)
        w.end_object()


def encode_page_bootstrap_json(
    control_memory: PreparedMemory,
    page: StaticString,
    locale: String,
    user: String = String(""),
    item_count: Int64 = Int64(0),
) raises WebError -> String:
    """Encode `PageBootstrap` via `JsonWriter` for safe `<script type="application/json">`."""
    return encode_writable_string(
        PageBootstrap(String(page), locale.copy(), user.copy(), item_count),
        control_memory,
    )
