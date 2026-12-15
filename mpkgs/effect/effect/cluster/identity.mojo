"""Role-distinct Cluster addresses preserve validated stable encoded identity."""
from ..core.identity import StableIdentity, TextIdentity


struct _EntityType:
    comptime ROLE_TAG: Int = 21


struct _Entity:
    comptime ROLE_TAG: Int = 22


struct _Shard:
    comptime ROLE_TAG: Int = 23


struct _Request:
    comptime ROLE_TAG: Int = 24


struct _Observer:
    comptime ROLE_TAG: Int = 25


struct _Activation:
    comptime ROLE_TAG: Int = 26


comptime ClusterEntityType = TextIdentity[_EntityType]
comptime ClusterEntityId = StableIdentity[_Entity]
comptime ClusterShardId = StableIdentity[_Shard]
comptime ClusterRequestId = StableIdentity[_Request]
comptime ClusterObserverId = StableIdentity[_Observer]
comptime ActivationId = StableIdentity[_Activation]
