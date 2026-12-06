"""Synchronous cache joins retain the receipt across the native task boundary."""
from std.builtin._coroutine import _suspend_async
from std.runtime._asyncrt import create_raising_task
from std.utils.lock import BlockingScopedLock
from std.testing import assert_true, assert_false
from effect.core.computation import Effect, _GraphState
from effect.core.outcome import PrimaryOutcome
from effect.memory.storage import MemoryPlan, PreparedMemory
from effect.cache.entry import IndexEntry
from effect.cache.runtime import Cache, Entry, _join_entry
from effect.cache.shared import SharedValue
from effect.cache.notice import NoticeDrainer
from effect.runtime.poll import RunContext
from effect.runtime.wake import _schedule_resume
from effect.scope.owner import ScopeFinalization
from independent import independent_cache
from support import Environment, make_environment


def notice_barrier(memory: PreparedMemory) raises:
    var drainer = NoticeDrainer(memory)
    var ticket = drainer.queue.reserve(memory)
    assert_false(drainer.poll_close())
    _ = ticket^
    drainer.close()
    assert_true(drainer.poll_close())


__async def start_lookup(
    cache: Cache[Int, Int, Int],
    recipe: Effect[SharedValue[Int], SharedValue[Int], Environment],
    mut cursor: _GraphState[SharedValue[Int], SharedValue[Int], Environment],
    mut environment: Environment,
    mut accepted: Optional[IndexEntry[Entry[Int, Int, Int]]],
) raises -> NoneType:
    var context = RunContext()
    while not accepted:
        var pending = cursor._unsafe_poll(recipe, environment, context)
        assert_true(not pending)
        var inner = cache._unsafe_inner._unsafe_mut_pointer()
        with BlockingScopedLock(inner[].gate):
            if len(inner[].state.active):
                accepted = inner[].state.active.get(0).try_clone()
        if not accepted:
            _suspend_async(_schedule_resume)
    return None


def main() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    notice_barrier(environment.service)
    var construction = environment.recipes.try_clone()
    var cache = independent_cache(plan, environment)
    var key = cache.prepare_key(3)
    var recipe = cache.get_prepared[Environment](key^, construction)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var cursor = _GraphState[SharedValue[Int], SharedValue[Int], Environment]()
    var accepted: Optional[IndexEntry[Entry[Int, Int, Int]]] = None
    var starting = create_raising_task(
        start_lookup(cache, recipe, cursor, environment, accepted)
    )
    _ = starting^.wait()
    var entry = accepted.take()
    _join_entry(entry)
    assert_true(entry.value().cancellation.is_requested())
    var cell = entry._unsafe_mut_pointer()
    with BlockingScopedLock(cell[].gate):
        assert_true(Bool(cell[].state.outcome))
        assert_true(cell[].load_terminal)
        assert_false(cell[].load_checked_out)
        assert_false(Bool(cell[].load))
    # Rejoining a terminal receipt neither recreates nor consumes native work.
    _join_entry(entry)
    _ = cursor^
    var report = ScopeFinalization[SharedValue[Int]](
        PrimaryOutcome[SharedValue[Int]].succeeded()
    )
    cache._unsafe_inner._unsafe_mut_pointer()[].driver.join_shutdown(report)
    # Keep the cache owner alive past the raw-pointer call (ASAP destruction).
    _ = cache^
    _ = report^
