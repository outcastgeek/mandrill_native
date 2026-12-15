"""Concrete C-ABI export verifying 100% pure-Mojo `effect_html` compilation."""

from effect_html import cls, inert_html, measure_html


@export("effect_html_native_measure_smoke")
def native_html_measure_smoke() abi("C") -> Int32:
    """Measure a static pure-Mojo HTML fragment and return its UTF-8 byte length (> 0).
    """
    var h = inert_html()
    var node = h.div((cls("cafe"),), (h.text("hello"),))
    try:
        var n = measure_html(node, 256)
        return Int32(n)
    except:
        return Int32(0)
