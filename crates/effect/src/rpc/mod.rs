//! Typed unary and streaming RPC protocols.
//!
//! [`RpcOperation`] pairs a stable operation identity and version with separate
//! request, success, and domain-error codecs. Protocols register typed handlers;
//! framing and envelopes turn those calls into bounded encoded messages.
//! Malformed input, unknown operations, domain failures, and backend failures
//! remain distinguishable. Streaming requires acknowledgement before pulling
//! the next item. The transport and any runtime remain capabilities supplied
//! by the caller's environment.
//! For unary calls, select an operation and supply [`HasRpcChannel`] in `R`.
//! [`RpcClient::call`] returns an effect with the operation's success type and
//! a typed [`RpcClientError`]. `track_coffee_order` shows streaming dispatch.

/// Typed RPC calls over an injected session capability.
mod client;
/// Operation identities, codecs, and compatibility versions.
mod definition;
/// Bounded wire envelopes and correlation metadata.
mod envelope;
/// Typed in-process RPC invocation.
mod in_process;
/// Service-aware client and handler middleware.
mod middleware;
/// Unary calls which preadmit both transport and codec storage.
mod prepared_client;
/// An in-process channel using the same prepared wire as external transports.
mod prepared_in_process;
/// Prepared ownership of an admitted unary RPC exchange.
mod prepared_memory;
/// Prepared JSON envelope owners over the existing versioned framing format.
mod prepared_wire;
/// Checked registration and dispatch of unary handlers.
mod protocol;
/// Transport-neutral unary handler execution.
mod server;
/// Checked registration of typed streaming handlers.
mod stream_protocol;
/// Acknowledged RPC stream clients and sessions.
mod streaming;
/// Acknowledged RPC stream server execution.
mod streaming_server;

pub use client::{HasRpcChannel, RpcChannel, RpcClient, RpcClientError};
pub use definition::{
    OperationId, OperationIdError, RpcHandler, RpcOperation, RpcOperationKind, RpcOperationSpec,
    RpcRegistry, RpcRegistryError, RpcVersion,
};
pub use envelope::{
    RpcCallId, RpcCallIdError, RpcEnvelope, RpcEnvelopeDecoder, RpcEnvelopeKind, RpcEnvelopePolicy,
    RpcWireError, RpcWireFailure,
};
pub use in_process::InProcessRpcChannel;
pub use middleware::{
    RpcClientMiddleware, RpcClientMiddlewareError, RpcClientMiddlewareMemory, RpcServerMiddleware,
    RpcServerMiddlewareError, RpcStreamMiddleware, RpcStreamMiddlewareError,
};
pub(crate) use prepared_client::check_frame_storage;
pub use prepared_client::{
    PreparedRpcChannel, PreparedRpcClient, PreparedRpcClientError, PreparedRpcOperation,
    PreparedRpcPayloadCodec,
};
pub use prepared_in_process::{
    PreparedInProcessAdmission, PreparedInProcessRpcChannel, PreparedRpcHandler,
    PreparedRpcServerError,
};
pub use prepared_memory::{PreparedRpcCapacity, PreparedRpcExchange, PreparedRpcMemory};
pub use prepared_wire::{
    PreparedRpcDecoder, PreparedRpcEncoder, PreparedRpcEnvelope, PreparedRpcHeader,
    PreparedRpcWire, PreparedRpcWireError,
};
pub use protocol::{InProcessRpcProtocolChannel, RpcProtocol, RpcProtocolError};
pub use server::{RpcServerError, RpcUnaryServer};
pub use stream_protocol::{RpcStreamProtocol, RpcStreamProtocolError};
pub use streaming::{
    HasRpcStreamConnector, RpcStreamClient, RpcStreamConnector, RpcStreamError, RpcStreamItem,
    RpcStreamOperation, RpcStreamReader, RpcStreamSession,
};
pub use streaming_server::{
    RpcProduced, RpcStreamContext, RpcStreamHandler, RpcStreamProducer, RpcStreamServer,
    RpcStreamServerError,
};

/// Scoped service acquisition and explicit protocol grouping.
mod service_middleware;
pub use service_middleware::{
    RpcProtocolGroup, RpcServiceMiddleware, RpcServiceMiddlewareError,
    RpcServiceMiddlewareExecution, RpcServiceMiddlewareStreamOptions,
};
