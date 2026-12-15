"""Negative proof #3: Duplicate renderer name in the same includepath MUST fail to compile."""

from mer.config import MerConfig


struct CsvRendererA:
    pass


struct CsvRendererB:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_renderer["csv", CsvRendererA]()
        .add_renderer["csv", CsvRendererB]()
        .commit()
    )
    _ = cfg
