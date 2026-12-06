"""An event view borrows its authoritative typed definition."""
from .event_builder import EventDefinition


trait EventDefinitionView(Movable):
    comptime Payload: Movable & Deinitable
    comptime Success: Movable & Deinitable
    comptime Error: Movable & Deinitable

    def definition(
        ref self,
    ) -> ref[self] EventDefinition[Self.Payload, Self.Success, Self.Error]:
        ...
