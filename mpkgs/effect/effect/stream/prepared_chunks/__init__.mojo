"""Prepared affine batches and adapters for the existing stream runtime."""
from .storage import (
    PreparedChunkPool,
    PreparedChunkValues,
    PreparedChunkIntoIter,
    PreparedChunkDrain,
)
from .protocol import PreparedChunk, PreparedBatchPull
from .iterator import PreparedBatchIterator
from .rechunk import RechunkPreparedBatches
from .flatten import FlattenPreparedBatches
from .transform import PreparedBatchTransform, NativeBatchTransform
from .effect_transform import EffectBatchTransform
from .map import MapPreparedBatches
from .context import ContextualPreparedBatches, with_prepared_context
