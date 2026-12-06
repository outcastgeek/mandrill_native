"""Owned stream-source polling contract shared by pull and retirement."""
from ..core.computation import Exit
from ..runtime.poll import RunContext
from ..core.capture import require_owned_capture


trait PreparedStreamPull(Deinitable, Movable):
    """Own source state and selected service handles; no borrowed R escapes.

    None means pending; successful None means end. Close must settle all work
    accepted by this source before returning. It may suspend across polls.
    """

    comptime Item: Movable & Deinitable
    comptime Error: Movable & Deinitable

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Self.Error]]:
        ...

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        ...

    def request_interrupt(mut self):
        """Notify accepted source work before protected close settlement."""
        pass


def _require_owned_pull[P: PreparedStreamPull]():
    require_owned_capture[P]()
    require_owned_capture[P.Item]()
    require_owned_capture[P.Error]()
