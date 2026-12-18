# expected-error: ReverseUrlError: route references an unregistered route name
"""Negative proof #50: `tr.path["unknown_route"]()` referencing an unregistered route MUST fail compile-time check."""

from mer import Configurator, GET, I18nSchema, MerLocalizer, make_translator


struct _Schema(Copyable, I18nSchema, ImplicitlyCopyable, Movable):
    comptime LOCALE_COUNT: Int = 1

    @staticmethod
    def has_key(key: StaticString) -> Bool:
        return key == "home_title"

    @staticmethod
    def arg_count(key: StaticString) -> Int:
        _ = key
        return 0

    @staticmethod
    def has_arg(key: StaticString, arg: StaticString) -> Bool:
        _ = key
        _ = arg
        return False

    @staticmethod
    def locale_at(index: Int) -> StaticString:
        if index == 0:
            return StaticString("en-US")
        return StaticString("")


def main():
    comptime CFG = (
        Configurator()
        .route_prefix_context["/{lang}"](
            Configurator().add_route["home", "/", GET]()
        )
        .commit()
    )
    var loc = MerLocalizer.fallback(String("en-US"))
    var tr = make_translator[_Schema, type_of(CFG)](loc)
    _ = tr.path["unknown_route"]()
