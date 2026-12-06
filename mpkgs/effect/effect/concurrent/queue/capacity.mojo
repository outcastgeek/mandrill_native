"""Checked physical queue limits and startup preparation inside the app plan."""
from ._core import (
    PreparedQueueCapacity,
    PreparedQueueDemand,
    _QueueStateRegion,
    _QueuePayloadRegion,
    _QueueProducerRegion,
    _QueueTakerRegion,
    _QueueNotificationRegion,
    _QueueControlRegion,
    _diagnostic_demand,
)
