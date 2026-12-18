# expected-error: I18nError: singular pluralization key must declare {count}
"""Negative proof #49: `tr.plural["home_title", "menu_title"](3)` whose keys omit `{count}` MUST fail compile-time check."""

from mer import I18nSchema, MerLocalizer, make_translator


struct _Schema(Copyable, I18nSchema, ImplicitlyCopyable, Movable):
    comptime LOCALE_COUNT: Int = 1

    @staticmethod
    def has_key(key: StaticString) -> Bool:
        return key == "home_title" or key == "menu_title"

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
    var loc = MerLocalizer.fallback(String("en-US"))
    var tr = make_translator[_Schema](loc)
    _ = tr.plural["home_title", "menu_title"](3)
