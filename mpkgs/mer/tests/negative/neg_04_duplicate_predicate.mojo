# expected-error: ConfigurationConflictError: conflicting actions share the same discriminator without a strict outer includepath override
"""Negative proof #4: Duplicate custom predicate name in the same includepath MUST fail to compile."""

from mer import Configurator


struct PredA:
    pass


struct PredB:
    pass


def main():
    var cfg = (
        Configurator()
        .add_view_predicate["custom_flag", PredA]()
        .add_view_predicate["custom_flag", PredB]()
        .commit()
    )
    _ = cfg
