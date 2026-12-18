# expected-error: no matching overload for Configurator.add_view with unsupported return type BadStruct
"""Negative proof #33: Binding a view returning an unsupported struct (not `MerResponse`, `String`, `HtmlNode`, or `MerJsonWritable`) MUST fail `Configurator.add_view` overload resolution."""

from mer import Configurator, GET, Request


struct BadStruct(Copyable, Movable):
    var value: Int

    def __init__(out self, value: Int):
        self.value = value


def bad_view(req: Request) -> BadStruct:
    _ = req.is_live()
    return BadStruct(42)


def main():
    var cfg = (
        Configurator()
        .add_route["home", "/", GET]()
        .add_view[bad_view, route="home"]()
        .commit()
    )
    _ = cfg
