"""Explicit independent physical authorities for execution and cleanup frames."""
from .storage import (
    PreparedMemory,
    MemoryError,
    MemoryUsage,
    MemoryPlan,
    HasMemory,
)
from ..core.capture import UnsafeAuditedCapture
from ..runtime.poll import RunContext
from ..runtime.cancellation import (
    Cancellation,
    PreparedCancellationBank,
    PreparedCancellationTree,
)


@fieldwise_init
struct RunFramesUsage(Copyable, Movable):
    var work: MemoryUsage
    var cleanup: MemoryUsage
    var cancellations: Optional[MemoryUsage]
    var child_cancellations: Optional[MemoryUsage]


struct RunFrames(HasMemory, Movable, UnsafeAuditedCapture):
    """Retained work and cleanup pools; saturation never borrows the other pool.
    """

    var _work: PreparedMemory
    var _cleanup: PreparedMemory
    var _cancellations: Optional[PreparedCancellationBank]
    var _child_cancellations: Optional[PreparedCancellationBank]

    def __init__(
        out self, var work: PreparedMemory, var cleanup: PreparedMemory
    ) raises MemoryError:
        if work.same_backing(cleanup):
            raise MemoryError(MemoryError.ControlPoolAlias)
        self._work = work^
        self._cleanup = cleanup^
        self._cancellations = None
        self._child_cancellations = None

    @staticmethod
    def new(
        var work: PreparedMemory, var cleanup: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(work^, cleanup^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: both fields own checked physical regions, never payload views.
        pass

    def memory(ref self) -> ref[self] PreparedMemory:
        return self._work

    def work(ref self) -> ref[self] PreparedMemory:
        return self._work

    def cleanup(ref self) -> ref[self] PreparedMemory:
        return self._cleanup

    def try_clone(self) raises MemoryError -> Self:
        var result = Self(self._work.try_clone(), self._cleanup.try_clone())
        if self._cancellations:
            result._cancellations = self._cancellations.value().try_clone()
        if self._child_cancellations:
            result._child_cancellations = (
                self._child_cancellations.value().try_clone()
            )
        return result^

    def usage(self) -> RunFramesUsage:
        var roots: Optional[MemoryUsage] = None
        var children: Optional[MemoryUsage] = None
        if self._cancellations:
            roots = self._cancellations.value().usage()
        if self._child_cancellations:
            children = self._child_cancellations.value().usage()
        return RunFramesUsage(
            self._work.usage(), self._cleanup.usage(), roots^, children^
        )

    def _configure_context(self, mut context: RunContext) raises MemoryError:
        # Clone both before changing a live context; refusal retains its policy.
        var work = self._work.try_clone()
        var cleanup = self._cleanup.try_clone()
        var roots: Optional[PreparedCancellationBank] = None
        var children: Optional[PreparedCancellationBank] = None
        var cancellation: Optional[Cancellation] = None
        if self._cancellations:
            roots = self._cancellations.value().try_clone()
            cancellation = roots.value().reserve_detached()
        if self._child_cancellations:
            children = self._child_cancellations.value().try_clone()
            if not cancellation:
                cancellation = Cancellation.prepare(work)
        context._cancellation = cancellation^
        context._root_cancellations = roots^
        context._child_cancellations = children^
        context._work_frames = work^
        context._cleanup_frames = cleanup^

    def _into_context(deinit self, mut context: RunContext) raises MemoryError:
        """Transfer retained authorities directly without clone+drop locks."""
        var cancellation: Optional[Cancellation] = None
        if self._cancellations:
            cancellation = self._cancellations.value().reserve_detached()
        if self._child_cancellations:
            if not cancellation:
                cancellation = Cancellation.prepare(self._work)
        context._cancellation = cancellation^
        context._root_cancellations = self._cancellations^
        context._child_cancellations = self._child_cancellations^
        context._work_frames = self._work^
        context._cleanup_frames = self._cleanup^

    def with_cancellation(
        deinit self, plan: MemoryPlan, runs: Int, listeners_per_run: Int
    ) raises MemoryError -> Self:
        self._cancellations = PreparedCancellationBank.prepare_detached(
            plan, runs, listeners_per_run
        )
        return self^

    def with_child_cancellation(
        deinit self, plan: MemoryPlan, children: Int, listeners_per_child: Int
    ) raises MemoryError -> Self:
        self._child_cancellations = PreparedCancellationBank.prepare(
            plan, children, listeners_per_child
        )
        return self^

    def with_child_cancellation_groups(
        deinit self,
        plan: MemoryPlan,
        states: Int,
        listeners_per_child: Int,
        parent_groups: Int,
        links_per_parent: Int,
    ) raises MemoryError -> Self:
        self._child_cancellations = PreparedCancellationBank.prepare_groups(
            plan, states, listeners_per_child, parent_groups, links_per_parent
        )
        return self^

    def reserve_cancellation(self) raises MemoryError -> Cancellation:
        if not self._cancellations:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        return self._cancellations.value().reserve_detached()

    def reserve_linked_cancellation(
        self, parent: Cancellation
    ) raises MemoryError -> Cancellation:
        if not self._child_cancellations:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        return self._child_cancellations.value().reserve_linked_ordinary(parent)

    def reserve_cancellation_tree(
        self, parent: Cancellation
    ) raises MemoryError -> PreparedCancellationTree:
        if not self._child_cancellations:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        return self._child_cancellations.value().bind(parent, self._work)
