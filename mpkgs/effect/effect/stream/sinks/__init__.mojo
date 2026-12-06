"""Typed scoped stream consumers and prepared accumulator ownership."""
from .core import Sink
from .consumers import fold_sink, collect_sink, for_each_sink
from .prepared import PreparedFoldPool, PreparedFoldValue, fold_prepared_stream
