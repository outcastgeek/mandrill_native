"""Checked byte sink shared by fixed and growing encoding destinations."""
from ..memory.storage import MemoryError


trait JsonOutput(Sized):
    def append(mut self, byte: UInt8) raises MemoryError:
        ...

    def extend(mut self, bytes: Span[mut=False, UInt8, _]) raises MemoryError:
        ...

    def truncate(mut self, length: Int) raises MemoryError:
        ...
