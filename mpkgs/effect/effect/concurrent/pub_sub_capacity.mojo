"""Independent physical inventories for the existing broadcast engine."""
from ..memory.storage import MemoryError


@fieldwise_init
struct PubSubMemoryCapacity(ImplicitlyCopyable):
    var subscriptions: UInt
    var publication_waiters: UInt
    var take_waiters_per_subscription: UInt


@fieldwise_init
struct PubSubPublicationCapacity(ImplicitlyCopyable):
    var publishers: UInt
    var subscribers: UInt
    var retained_values: UInt


@fieldwise_init
struct PubSubShutdownCapacity(ImplicitlyCopyable):
    var operations: UInt
    var subscribers: UInt
    var retired_values: UInt


@fieldwise_init
struct PreparedPubSubCapacity(ImplicitlyCopyable):
    var payloads: UInt
    var publishers: UInt
    var subscribers: UInt
    var takers_per_subscriber: UInt


@fieldwise_init
struct PreparedPubSubDemand(ImplicitlyCopyable):
    """Actual regional bytes plus publication/shutdown ownership bounds.

    System Arc fields describe only explicit startup controls of that kind;
    Mojo's regional SharedSlot representation reports zero for both fields.
    """

    var region_bytes: Int
    var links_per_publication: Int
    var shutdown_notifications: Int
    var shutdown_retired_views: Int
    var startup_system_arc_controls: Int
    var startup_system_arc_payload_bytes: Int


def native_count(value: UInt) raises MemoryError -> Int:
    if value > UInt(Int.max):
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return Int(value)
