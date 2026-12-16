"""Compile-fail proof: composing two HtmlWrappers with incompatible non-NoneType contexts fails."""

from effect_html import HtmlNode, HtmlSink, HtmlWrapper, div, pipe, ref_node


@fieldwise_init
struct _CtxA(Copyable):
    var a: Int


@fieldwise_init
struct _CtxB(Copyable):
    var b: Int


struct _WrapA(Copyable, HtmlWrapper, ImplicitlyCopyable):
    comptime Ctx = _CtxA

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: _CtxA, mut sink: HtmlSink[o]):
        _ = ctx
        div[ref_node(inner)].emit_node(sink)


struct _WrapB(Copyable, HtmlWrapper, ImplicitlyCopyable):
    comptime Ctx = _CtxB

    @staticmethod
    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](inner: Inner, ctx: _CtxB, mut sink: HtmlSink[o]):
        _ = ctx
        div[ref_node(inner)].emit_node(sink)


def main():
    var _bad = pipe[_WrapA, _WrapB]()
    _ = _bad
