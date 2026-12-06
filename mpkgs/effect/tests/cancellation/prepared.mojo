from std.testing import assert_equal, assert_true, assert_false
from effect.runtime.cancellation import (
    Cancellation,
    PreparedCancellationPool,
    PreparedCancellationBank,
)
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError


def main() raises:
    var plan = MemoryPlan(65536)
    var before_storage = plan.assigned()
    var pool = PreparedCancellationPool.prepare(plan, 2, 1)
    assert_equal(
        plan.assigned() - before_storage,
        PreparedCancellationPool.storage_bytes(2, 1),
    )
    var one = pool.reserve()
    var two = pool.reserve()
    var full = False
    try:
        _ = pool.reserve()
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        full = True
    assert_true(full)
    var observer = one.reserve_prepared_wait_owned()
    var listeners_full = False
    try:
        _ = one.reserve_prepared_wait_owned()
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        listeners_full = True
    assert_true(listeners_full)
    assert_false(observer.is_ready())
    assert_true(one.request())
    assert_true(observer.is_ready())
    assert_false(two.is_requested())
    _ = one^
    assert_equal(pool.usage().active, 2)
    _ = observer^
    assert_equal(pool.usage().active, 1)
    var reuse = pool.reserve()
    assert_false(reuse.is_requested())
    _ = reuse^
    _ = two^
    assert_equal(pool.usage().active, 0)

    before_storage = plan.assigned()
    var bank = PreparedCancellationBank.prepare_groups(plan, 4, 1, 2, 2)
    assert_equal(
        plan.assigned() - before_storage,
        PreparedCancellationBank.group_storage_bytes(4, 1, 2, 2),
    )
    var roots = PreparedMemory(12, 2048)
    var root = Cancellation.prepare(roots)
    var child = bank.reserve_linked(root)
    var sibling = bank.reserve_linked(root)
    var refusal = False
    try:
        _ = bank.reserve_linked(root)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refusal = True
    assert_true(refusal)
    assert_equal(bank.usage().active, 2)
    var grandchild = bank.reserve_linked(child)
    var wait = grandchild.reserve_prepared_wait_owned()
    var before = bank.usage().attempts
    assert_true(root.request())
    assert_true(child.is_requested())
    assert_true(sibling.is_requested())
    assert_true(wait.is_ready())
    assert_equal(bank.usage().attempts, before)
    _ = wait^
    _ = grandchild^
    _ = child^
    _ = sibling^
    assert_equal(bank.usage().active, 0)
    var tree = bank.bind(root, roots)
    var escaped = tree.child()
    assert_true(escaped.is_requested())
    _ = tree^
    _ = root^
    _ = escaped^
    assert_equal(bank.usage().active, 0)
    assert_equal(roots.usage().active, 0)
    var quiet_root = Cancellation.prepare(roots)
    var quiet_tree = bank.bind(quiet_root, roots)
    var quiet_escape = quiet_tree.child()
    _ = quiet_tree^
    assert_false(quiet_escape.is_requested())
    _ = quiet_root.request()
    assert_true(quiet_escape.is_requested())
    _ = quiet_root^
    _ = quiet_escape^
    assert_equal(bank.usage().active, 0)
    assert_equal(roots.usage().active, 0)
    print(
        "Prepared cancellation: independent generations, listener"
        " exhaustion/custody, link bounds, subtree propagation, no request"
        " admission and escaped tree retirement passed"
    )
