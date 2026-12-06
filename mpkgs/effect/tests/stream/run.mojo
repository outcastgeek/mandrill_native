"""Canonical runtime acceptance target for bounded stream/sink ownership."""
from runtime import main as runtime_main
from bounds import main as bounds_main
from refusal import main as refusal_main
from fold import main as fold_main
from fold_refusal import main as fold_refusal_main
from cancellation import main as cancellation_main
from transform import main as transform_main
from transform_cleanup import main as transform_cleanup_main


def main() raises:
    runtime_main()
    bounds_main()
    refusal_main()
    fold_main()
    fold_refusal_main()
    cancellation_main()
    transform_main()
    transform_cleanup_main()
