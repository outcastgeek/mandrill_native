"""Role-distinct Cluster addresses preserve validated stable encoded identity."""
from ..core.identity import StableIdentity, TextIdentity


struct _EntityType:
    pass


struct _Entity:
    pass


struct _Shard:
    pass


struct _Request:
    pass


struct _Observer:
    pass


struct _Activation:
    pass


comptime ClusterEntityType = TextIdentity[_EntityType]
comptime ClusterEntityId = StableIdentity[_Entity]
comptime ClusterShardId = StableIdentity[_Shard]
comptime ClusterRequestId = StableIdentity[_Request]
comptime ClusterObserverId = StableIdentity[_Observer]
comptime ActivationId = StableIdentity[_Activation]
