"""Consolidated test suite: tests/memory (1/2)."""

from memory import main as _run_memory
from memory_plan import main as _run_memory_plan
from memory_threads import main as _run_memory_threads
from prepared_payload import main as _run_prepared_payload
from process_routing_contract import main as _run_process_routing_contract
from program_allocator import main as _run_program_allocator
from region_allocator import main as _run_region_allocator


def main() raises:
    _run_memory()
    _run_memory_plan()
    _run_memory_threads()
    _run_prepared_payload()
    _run_process_routing_contract()
    _run_program_allocator()
    _run_region_allocator()
