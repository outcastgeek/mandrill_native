# expected-error: ConfigurationConflictError: conflicting actions share the same discriminator without a strict outer includepath override
"""Negative proof #60: Duplicate `Configurator.add_request_method["current_cart", ...]` at the same includepath MUST fail at `.commit()`."""

from mer import Configurator, CoreEnv, MerSyncRequestMethodProvider


struct ProviderA(
    Copyable, ImplicitlyCopyable, MerSyncRequestMethodProvider, Movable
):
    comptime Value = String
    comptime REIFY: Bool = True
    comptime Env = CoreEnv

    def __init__(out self):
        pass

    @staticmethod
    def compute(mut env: CoreEnv) -> String:
        _ = env.has_request_state()
        return String("cart-a")


struct ProviderB(
    Copyable, ImplicitlyCopyable, MerSyncRequestMethodProvider, Movable
):
    comptime Value = String
    comptime REIFY: Bool = True
    comptime Env = CoreEnv

    def __init__(out self):
        pass

    @staticmethod
    def compute(mut env: CoreEnv) -> String:
        _ = env.has_request_state()
        return String("cart-b")


def main():
    var cfg = (
        Configurator()
        .add_request_method["current_cart", ProviderA]()
        .add_request_method["current_cart", ProviderB]()
        .commit()
    )
    _ = cfg
