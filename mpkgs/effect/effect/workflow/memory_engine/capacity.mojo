"""Independent prepared Workflow working-set and encoded-byte bounds."""
from ...core.encoded import EncodedValue
from ...memory.storage import MemoryError, _checked_mul


@fieldwise_init
struct PreparedWorkflowCapacity(Copyable, Movable):
    var definitions: Int
    var runs: Int
    var activities_per_run: Int
    var children_per_run: Int
    var signals_per_run: Int
    var compensations_per_run: Int
    var races_per_run: Int
    var pages: Int
    var records_per_page: Int
    var bytes_per_identity: Int
    var bytes_per_payload: Int
    var bytes_per_run: Int

    def validate(self) raises MemoryError:
        if (
            self.definitions <= 0
            or self.runs <= 0
            or self.activities_per_run <= 0
            or self.children_per_run <= 0
            or self.signals_per_run <= 0
            or self.compensations_per_run <= 0
            or self.races_per_run <= 0
            or self.pages <= 0
            or self.records_per_page <= 0
            or self.bytes_per_identity < 0
            or self.bytes_per_payload < 0
            or self.bytes_per_run < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        _ = self.descendant_capacity()

    def descendant_capacity(self) raises MemoryError -> Int:
        return _checked_mul(self.runs, self.children_per_run)

    def storage_bytes[
        K: EncodedValue, B: EncodedValue
    ](self) raises MemoryError -> Int:
        from .prepared_storage import PreparedWorkflowStorage

        return PreparedWorkflowStorage[K, B].storage_bytes(self)
