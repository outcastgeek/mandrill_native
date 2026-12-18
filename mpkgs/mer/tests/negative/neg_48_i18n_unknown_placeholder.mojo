# expected-error: I18nError: translation supplied an undeclared placeholder argument name
"""Negative proof #48: `tr.t["pickup_heading"](arg["usr"]("alice"))` supplying an unknown placeholder name MUST fail compile-time check."""

from mer import I18nSchema, MerLocalizer, arg, make_translator


struct _Schema(Copyable, I18nSchema, ImplicitlyCopyable, Movable):
    comptime LOCALE_COUNT: Int = 1

    @staticmethod
    def has_key(key: StaticString) -> Bool:
        return key == "home_title" or key == "pickup_heading"

    @staticmethod
    def arg_count(key: StaticString) -> Int:
        if key == "pickup_heading":
            return 1
        return 0

    @staticmethod
    def has_arg(key: StaticString, arg: StaticString) -> Bool:
        if key == "pickup_heading":
            return arg == "user"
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
    _ = tr.t["pickup_heading"](arg["usr"]("alice"))
