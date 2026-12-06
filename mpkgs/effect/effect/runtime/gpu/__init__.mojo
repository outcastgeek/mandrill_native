"""Cold typed GPU Effects using R-selected MAX contexts and storage."""

from .provider import GPUError, GPUProvider, HasGPU
from .work import GPUWork
from .operation import submit
from .binary import BinaryInputs, submit_binary
