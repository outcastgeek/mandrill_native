"""Compile the real addressed workflow/journal consumer through Cluster's API."""
from proxy import main as exercise_addressed_workflow


def main() raises:
    # This existing consumer creates the actual engine, reply region, typed
    # RPC operation, registered dispatcher and Cluster message store. Its
    # calls include encoded addressed delivery and wrong-run rejection.
    exercise_addressed_workflow()
