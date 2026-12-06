"""Compile-only, read-only visibility checks against the package artifact.

Mojo underscores mark an internal/unsafe API convention, not enforced privacy.
These declarations neither manufacture owners nor mutate ownership state.
Successful compilation demonstrates visibility only, not a safe bypass.
"""

from effect.memory.storage import (
    PreparedMemory,
    Reservation,
    SlotLease,
    BorrowedLease,
    _Record,
    _HeaderPointer,
)
from effect.scope.owner import ScopeOwner, ResourceOwner
from effect.core.computation import Effect, HasMemory, _Node


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def header_is_visible(memory: PreparedMemory) -> _HeaderPointer:
    return memory._unsafe_header


def reservation_index_is_visible(reservation: Reservation[Int]) -> Int:
    return reservation._unsafe_index


def lease_index_is_visible(lease: SlotLease[Int]) -> Int:
    return lease._unsafe_index


def scope_state_is_visible(scope: ScopeOwner[Int]) -> Bool:
    return scope._closed


def resource_state_is_visible(resource: ResourceOwner[Int]) -> Bool:
    return Bool(resource._value)


def graph_state_is_visible(recipe: Effect[Int, Int, Environment]) -> Bool:
    return Bool(recipe._unsafe_head)


def borrowed_index_is_visible[
    origin: MutOrigin
](lease: BorrowedLease[Int, origin]) -> Int:
    return lease._unsafe_lease._unsafe_index


def main():
    # Checks are declarations only; no owner construction or audit execution.
    pass
