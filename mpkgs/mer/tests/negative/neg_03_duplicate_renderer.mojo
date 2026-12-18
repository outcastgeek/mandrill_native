# expected-error: ConfigurationConflictError: conflicting actions share the same discriminator without a strict outer includepath override
"""Negative proof #3: Duplicate renderer name in the same includepath MUST fail to compile."""

from mer import Configurator


struct CsvRendererA:
    pass


struct CsvRendererB:
    pass


def main():
    var cfg = (
        Configurator()
        .add_renderer["csv", CsvRendererA]()
        .add_renderer["csv", CsvRendererB]()
        .commit()
    )
    _ = cfg
