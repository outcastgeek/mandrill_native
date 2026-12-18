"""Compile-fail proof: emitting a contextful BoundPipe without calling (ctx) fails at comptime."""

from std.collections import Array
from effect_html import HtmlNode, HtmlSink, HtmlWrapper, div, p, pipe, ref_node


@fieldwise_init
struct _ReqCtx(Copyable):
    var title: StaticString


struct _WrapDoc(Copyable, HtmlWrapper, ImplicitlyCopyable):
    comptime Ctx = _ReqCtx

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: _ReqCtx, mut sink: HtmlSink[o]):
        div[ctx.title, ref_node(inner)].emit_node(sink)


def main():
    var buf = Array[UInt8, 64](fill=UInt8(0))
    var sink = HtmlSink(Span(buf))
    comptime shell = pipe[_WrapDoc]()
    # Must fail: shell | p["hi"] has non-NoneType Ctx and was not called with (ctx)
    (shell | p["hi"]).emit_node(sink)
