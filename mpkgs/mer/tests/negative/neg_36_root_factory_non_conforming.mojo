"""Negative proof #36: `Configurator.set_root_factory[NotAFactory]()` with a non-conforming factory type MUST fail `set_root_factory` trait validation at compile time."""

from mer import Configurator


struct NotAFactory:
    pass


def main():
    var cfg = Configurator().set_root_factory[NotAFactory]().commit()
    _ = cfg
