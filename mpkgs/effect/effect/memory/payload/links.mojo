"""Exclusively borrowed proof for one published payload-link prefix."""
from ..buffer import PreparedValues
from ..storage import MemoryError
from .handles import PreparedPayloadLink, PreparedPayloadView


struct PublishedLinks[T: Movable & Deinitable, origin: MutOrigin](
    Movable, Sized
):
    """Transfer validated owners; dropping the proof leaves unread links intact.
    """

    var _links: Pointer[
        PreparedValues[PreparedPayloadLink[Self.T]], Self.origin
    ]
    var _remaining: Int

    def __init__(
        out self,
        *,
        unsafe_validated_links: Pointer[
            PreparedValues[PreparedPayloadLink[Self.T]], Self.origin
        ],
        unsafe_count: Int,
    ):
        """Unsafe: the complete prefix must retain one published cell/generation.

        The pointer must exclusively borrow that exact vector for this proof's
        origin; unsafe_count must be within its initialized prefix. Checked
        callers use validate_payload_links before any link can be removed.
        """
        self._links = unsafe_validated_links
        self._remaining = unsafe_count

    def __len__(self) -> Int:
        return self._remaining

    def next(mut self) -> Optional[PreparedPayloadView[Self.T]]:
        if self._remaining == 0:
            return None
        # Exclusive vector custody preserves the validated initialized prefix.
        var link = self._links[].pop_front()
        self._remaining -= 1
        return link.take()._unsafe_into_view()


def validate_payload_links[
    T: Movable & Deinitable
](
    view: PreparedPayloadView[T],
    mut links: PreparedValues[PreparedPayloadLink[T]],
    count: Int,
) raises MemoryError -> PublishedLinks[T, origin_of(links)]:
    """Check the whole prefix without mutation, allocation or owner retention.
    """
    if count < 0 or count > len(links):
        raise MemoryError(MemoryError.UnsupportedRunContract)
    for index in range(count):
        if not view._matches_link(links.get(index)):
            raise MemoryError(MemoryError.UnsupportedRunContract)
    return PublishedLinks[T, origin_of(links)](
        unsafe_validated_links=Pointer(to=links), unsafe_count=count
    )
