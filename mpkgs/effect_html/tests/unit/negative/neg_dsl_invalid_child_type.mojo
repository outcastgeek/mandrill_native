"""Negative compile-fail test (#39): DSL element rejects child not conforming to `HtmlNode` or `Writable`."""

from effect_html import div


struct _NotNodeOrWritable(Movable):
    var x: Int

    def __init__(out self):
        self.x = 0


def main():
    _ = div[_NotNodeOrWritable()]
