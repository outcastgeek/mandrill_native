"""Consolidated test suite: tests/parallel (2/3)."""

from max_loss_cleanup import main as _run_max_loss_cleanup
from max_owner_loss import main as _run_max_owner_loss
from max_pending_effect import main as _run_max_pending_effect
from max_settlement import main as _run_max_settlement
from race import main as _run_race


def main() raises:
    _run_max_loss_cleanup()
    _run_max_owner_loss()
    _run_max_pending_effect()
    _run_max_settlement()
    _run_race()
