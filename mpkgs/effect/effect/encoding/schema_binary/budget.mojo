"""Format traversal accounting shared by encoding and decoding."""
from .types import BinaryLimits, BinaryError
from ...schema.issue import SchemaResource as BinaryResource


struct Budget(Movable):
    var limits: BinaryLimits
    var nodes: Int
    var steps: Int

    def __init__(out self, limits: BinaryLimits):
        self.limits = limits
        self.nodes = 0
        self.steps = 0

    def value(mut self, depth: Int) raises BinaryError:
        if depth > self.limits.depth:
            raise BinaryError.limited(BinaryResource.Depth)
        if self.nodes == Int.max:
            raise BinaryError(BinaryError.length_overflow)
        self.nodes += 1
        if self.nodes > self.limits.nodes:
            # This is the current Rust Budget::value contract: the node limit
            # reports the Steps resource, independently of the step counter.
            raise BinaryError.limited(BinaryResource.Steps)

    def step(mut self) raises BinaryError:
        if self.steps == Int.max:
            raise BinaryError(BinaryError.length_overflow)
        self.steps += 1
        if self.steps > self.limits.steps:
            raise BinaryError.limited(BinaryResource.Steps)

    def collection(self, count: Int) raises BinaryError:
        if count > self.limits.collection:
            raise BinaryError.limited(BinaryResource.Width)
