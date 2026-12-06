from prepared import main as synchronous_and_effectful
from effect_prepared import main as prepared_effectful
from context_pool import main as context_pool


def main() raises:
    synchronous_and_effectful()
    prepared_effectful()
    context_pool()
