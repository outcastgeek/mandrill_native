//! Regional `effect::rpc` engine (`PreparedRpcMemory`, `PreparedRpcWire`,
//! `PreparedInProcessRpcChannel`, `PreparedRpcClient`, and `rpc_operation!` macro).

use crate::abi::MandrillStatus;
use crate::engines_b::{decode_hex, encode_hex, exact_region_demand, prepare_engine_region};
use crate::engines_b_abi::{
    MANDRILL_RPC_META_BUF_LEN, MandrillRpcEnvelopeKind, MandrillRpcEnvelopeMeta,
};
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, RegionalMap, map_memory_status};
use crate::memory::BASE_ALIGNMENT;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, status_name};
use core::fmt::Write as _;
use effect::encoding::{FRAME_HEADER_LENGTH, FramePolicy};
use effect::memory::{Buffer, Bytes, Memory, RegionAllocator, RegionId, SlotPool};
use effect::rpc::{
    OperationId, PreparedInProcessRpcChannel, PreparedRpcCapacity, PreparedRpcClient,
    PreparedRpcClientError, PreparedRpcEnvelope, PreparedRpcHandler, PreparedRpcHeader,
    PreparedRpcMemory, PreparedRpcPayloadCodec, PreparedRpcServerError, PreparedRpcWire,
    PreparedRpcWireError, RpcCallId, RpcClientError, RpcEnvelopeKind, RpcEnvelopePolicy,
    RpcVersion,
};
use effect::{
    Effect, JsonWriter, LogLevel, ParseLimits, PreparedJsonParserCapacity, PreparedJsonParserPool,
    PreparedJsonValidationCapacity, PreparedJsonValidationPool, PreparedJsonValue,
    PreparedJsonWriterCapacity, PreparedJsonWriterPool, SchemaIssue, SchemaIssueKind,
    effect_try_future, rpc_operation,
};
use effect_tracing::SinkFieldValue;
use effect_server::partition_demand::frame_pool_demand;
use std::alloc::Layout;
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

const RPC_REGION: RegionId = RegionId::named("mandrill.engines_b.rpc");
const MAX_PAYLOAD_CAP: usize = 65_536;
const MAX_INFLIGHT_CAP: usize = 1_024;
const ENVELOPE_OVERHEAD: usize = 512;
const JSON_DEPTH: usize = 16;
const JSON_NODES: usize = 64;
const WRITER_SLOTS: usize = 12;
const PARSER_DOCS: usize = 8;
const VALIDATION_CHECKS: usize = 4;
const WIRE_FRAME_COUNT: usize = 8;
const WIRE_FRAME_BYTES: usize = 4_096;
const HEX_META: &[(&str, &str)] = &[("enc", "hex")];
const EMPTY_META: &[(&str, &str)] = &[];

const fn to_effect_kind(kind: MandrillRpcEnvelopeKind) -> RpcEnvelopeKind {
    match kind {
        MandrillRpcEnvelopeKind::Request => RpcEnvelopeKind::Request,
        MandrillRpcEnvelopeKind::Success => RpcEnvelopeKind::Success,
        MandrillRpcEnvelopeKind::DomainError => RpcEnvelopeKind::DomainError,
        MandrillRpcEnvelopeKind::StreamChunk => RpcEnvelopeKind::StreamChunk,
        MandrillRpcEnvelopeKind::StreamEnd => RpcEnvelopeKind::StreamEnd,
        MandrillRpcEnvelopeKind::Acknowledge => RpcEnvelopeKind::Acknowledge,
        MandrillRpcEnvelopeKind::Cancel => RpcEnvelopeKind::Cancel,
    }
}

const fn from_effect_kind(kind: RpcEnvelopeKind) -> MandrillRpcEnvelopeKind {
    match kind {
        RpcEnvelopeKind::Request => MandrillRpcEnvelopeKind::Request,
        RpcEnvelopeKind::Success => MandrillRpcEnvelopeKind::Success,
        RpcEnvelopeKind::DomainError => MandrillRpcEnvelopeKind::DomainError,
        RpcEnvelopeKind::StreamChunk => MandrillRpcEnvelopeKind::StreamChunk,
        RpcEnvelopeKind::StreamEnd => MandrillRpcEnvelopeKind::StreamEnd,
        RpcEnvelopeKind::Acknowledge => MandrillRpcEnvelopeKind::Acknowledge,
        RpcEnvelopeKind::Cancel => MandrillRpcEnvelopeKind::Cancel,
    }
}

const fn default_sequence_for(kind: RpcEnvelopeKind) -> Option<NonZeroU64> {
    match kind {
        RpcEnvelopeKind::StreamChunk | RpcEnvelopeKind::Acknowledge => Some(NonZeroU64::MIN),
        RpcEnvelopeKind::Request
        | RpcEnvelopeKind::Success
        | RpcEnvelopeKind::DomainError
        | RpcEnvelopeKind::StreamEnd
        | RpcEnvelopeKind::Cancel => None,
    }
}

const fn map_wire_error(err: &PreparedRpcWireError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedRpcWireError::Memory(m) => (map_memory_status(*m), "rpc wire memory refusal"),
        PreparedRpcWireError::Wire(_) => (MandrillStatus::ProtocolError, "rpc wire frame error"),
        PreparedRpcWireError::Payload(_) => (MandrillStatus::InvalidArg, "rpc payload schema error"),
        PreparedRpcWireError::MissingFrame => {
            (MandrillStatus::ProtocolError, "rpc wire input missing complete frame")
        }
        PreparedRpcWireError::ExtraFrames => {
            (MandrillStatus::ProtocolError, "rpc wire input has extra frames")
        }
    }
}

const fn map_client_error(
    err: &PreparedRpcClientError<String, PreparedRpcServerError>,
) -> MandrillStatus {
    match err {
        PreparedRpcClientError::Memory(m)
        | PreparedRpcClientError::ResponseMemory { error: m, .. } => map_memory_status(*m),
        PreparedRpcClientError::Call(call_err) => match call_err {
            RpcClientError::Domain(_) => MandrillStatus::Conflict,
            RpcClientError::RequestSchema(_) | RpcClientError::ResponseSchema(_) => {
                MandrillStatus::InvalidArg
            }
            RpcClientError::Wire(_)
            | RpcClientError::MissingResponse
            | RpcClientError::ExtraResponses
            | RpcClientError::CorrelationMismatch
            | RpcClientError::OperationMismatch
            | RpcClientError::UnexpectedResponseKind(_) => MandrillStatus::ProtocolError,
            RpcClientError::Admission(_) => MandrillStatus::NoSlot,
            RpcClientError::UncertainTransport { source, .. } => match source {
                PreparedRpcServerError::Memory(m) => map_memory_status(*m),
                PreparedRpcServerError::Server(_) | PreparedRpcServerError::CorrelationMismatch => {
                    MandrillStatus::ProtocolError
                }
            },
            RpcClientError::InputConsumed => MandrillStatus::InternalDefect,
        },
    }
}

/// Typed `PreparedRpcPayloadCodec` encoding string payloads directly through `PreparedRpcWire`.
struct StringRpcCodec;

impl PreparedRpcPayloadCodec for StringRpcCodec {
    type Request = String;
    type Success = String;
    type DomainError = String;

    fn write_request(&self, value: &String, to: &mut JsonWriter) -> Result<(), SchemaIssue> {
        to.string(value)
    }

    fn read_request(&self, from: PreparedJsonValue<'_>) -> Result<String, SchemaIssue> {
        from.as_str()
            .map(str::to_owned)
            .ok_or_else(|| SchemaIssue::new(SchemaIssueKind::LiteralMismatch))
    }

    fn write_success(&self, value: &String, to: &mut JsonWriter) -> Result<(), SchemaIssue> {
        to.string(value)
    }

    fn read_success(&self, from: PreparedJsonValue<'_>) -> Result<String, SchemaIssue> {
        from.as_str()
            .map(str::to_owned)
            .ok_or_else(|| SchemaIssue::new(SchemaIssueKind::LiteralMismatch))
    }

    fn write_error(&self, value: &String, to: &mut JsonWriter) -> Result<(), SchemaIssue> {
        to.string(value)
    }

    fn read_error(&self, from: PreparedJsonValue<'_>) -> Result<String, SchemaIssue> {
        from.as_str()
            .map(str::to_owned)
            .ok_or_else(|| SchemaIssue::new(SchemaIssueKind::LiteralMismatch))
    }
}

/// In-process `PreparedRpcHandler` running over `PreparedInProcessRpcChannel`.
struct EchoRpcHandler;

impl PreparedRpcHandler<String, String, String> for EchoRpcHandler {
    fn handle(
        &self,
        request: String,
        envelope: &PreparedRpcEnvelope,
    ) -> impl core::future::Future<Output = Result<String, String>> + Send {
        let res = if envelope.header().operation == "__domain_error" {
            Err(request)
        } else {
            Ok(request)
        };
        core::future::ready(res)
    }
}

/// Lock-free cloned snapshot used to execute `PreparedRpcClient::call` outside the handle table lock.
pub struct RpcCallSnapshot {
    writers: Arc<PreparedJsonWriterPool>,
    parser: Arc<PreparedJsonParserPool>,
    validation: Arc<PreparedJsonValidationPool>,
    rpc_memory: PreparedRpcMemory,
    policy: RpcEnvelopePolicy,
    payload_limits: ParseLimits,
    max_payload_bytes: usize,
    call_id: RpcCallId,
}

impl RpcCallSnapshot {
    fn wire(&self) -> PreparedRpcWire {
        PreparedRpcWire::new(
            Arc::clone(&self.writers),
            Arc::clone(&self.parser),
            Arc::clone(&self.validation),
        )
    }

    /// Execute a bounded in-process unary RPC via `rpc_operation!` + `PreparedInProcessRpcChannel`.
    pub fn call_inprocess(
        self,
        rt: &MandrillRuntimeInner,
        op_name: &str,
        payload: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        if payload.len() > self.max_payload_bytes {
            return Err((MandrillStatus::InvalidArg, "rpc payload exceeds max_payload_bytes"));
        }
        let op_id = OperationId::new(op_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid rpc operation name"))?;
        let (encoded_req, is_hex) = core::str::from_utf8(payload)
            .map_or_else(|_| (encode_hex(payload), true), |s| (s.to_owned(), false));
        let operation = Arc::new(
            rpc_operation! {
                id: op_id,
                version: RpcVersion::new(NonZeroU32::MIN),
                limits: self.payload_limits,
                prepared_codec: StringRpcCodec,
            }
            .map_err(|e| (map_memory_status(e), "rpc_operation construction failed"))?,
        );
        let channel = PreparedInProcessRpcChannel::new(
            Arc::clone(&operation),
            EchoRpcHandler,
            self.policy,
            self.wire(),
        );
        let client = PreparedRpcClient::new(operation, self.policy, self.wire(), self.rpc_memory);
        let call_id = self.call_id;
        let eff: Effect<String, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
            once;
            body: move |_cancel| async move {
                client.call(&channel, &encoded_req, &call_id, &[]).await
            },
            on_error: |err| map_client_error(&err),
        };
        let reply = match rt.run_sync_effect(&eff, "rpc call_inprocess") {
            Ok(val) => val,
            Err(err) => {
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect::rpc",
                    "rpc.call.failed",
                    &[
                        ("op", SinkFieldValue::Str(op_name)),
                        ("status", SinkFieldValue::Str(status_name(err.0))),
                    ],
                );
                return Err(err);
            }
        };
        if is_hex {
            decode_hex(&reply).map_err(|st| (st, "rpc reply hex decode failed"))
        } else {
            Ok(reply.into_bytes())
        }
    }
}

/// Live per-handle RPC engine funded inside a sealed regional `Memory<'static>`.
pub struct LiveRpc {
    writers: Arc<PreparedJsonWriterPool>,
    parser: Arc<PreparedJsonParserPool>,
    validation: Arc<PreparedJsonValidationPool>,
    rpc_memory: PreparedRpcMemory,
    encode_buffers: SlotPool<'static, Buffer<'static>>,
    policy: RpcEnvelopePolicy,
    payload_limits: ParseLimits,
    max_payload_bytes: usize,
    max_inflight: usize,
    next_call_seq: AtomicU64,
    cancel_alloc: RegionAllocator<'static>,
    cancelled_calls: RegionalMap<String, ()>,
    reserved_bytes: u64,
    memory: Memory<'static>,
}

struct RpcCapacities {
    writer: PreparedJsonWriterCapacity,
    parser: PreparedJsonParserCapacity,
    validation: PreparedJsonValidationCapacity,
    rpc: PreparedRpcCapacity,
    frame_bytes: Bytes,
    frame_layout: Layout,
    op_json_bytes: usize,
    env_json_bytes: usize,
    allocs: usize,
}

fn build_rpc_capacities(
    max_payload_bytes: usize,
    max_inflight: usize,
) -> BridgeResult<RpcCapacities> {
    if max_payload_bytes == 0 || max_payload_bytes > MAX_PAYLOAD_CAP {
        return Err((MandrillStatus::InvalidArg, "max_payload_bytes must be in 1..=65536"));
    }
    let Some(inflight_nz) = NonZeroUsize::new(max_inflight) else {
        return Err((MandrillStatus::InvalidArg, "max_inflight must be >= 1"));
    };
    if max_inflight > MAX_INFLIGHT_CAP {
        return Err((MandrillStatus::InvalidConfig, "max_inflight exceeds 1024"));
    }
    let op_json_bytes = max_payload_bytes.saturating_mul(2).saturating_add(32);
    let env_json_bytes = op_json_bytes.saturating_add(ENVELOPE_OVERHEAD);
    let frame_bytes = Bytes::new(
        env_json_bytes
            .saturating_add(FRAME_HEADER_LENGTH)
            .saturating_add(64),
    );
    let frame_layout = Layout::from_size_align(WIRE_FRAME_BYTES, BASE_ALIGNMENT)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid rpc wire frame layout"))?;
    Ok(RpcCapacities {
        writer: PreparedJsonWriterCapacity {
            writers: WRITER_SLOTS,
            output_bytes: env_json_bytes,
            name_bytes: env_json_bytes,
            names: 32,
            depth: JSON_DEPTH,
            tree_frames: JSON_DEPTH,
            boundaries: 8,
        },
        parser: PreparedJsonParserCapacity {
            documents: PARSER_DOCS,
            nodes_per_document: JSON_NODES,
            text_bytes_per_document: env_json_bytes,
            depth_per_document: JSON_DEPTH,
        },
        validation: PreparedJsonValidationCapacity {
            checks: VALIDATION_CHECKS,
            depth: JSON_DEPTH,
        },
        rpc: PreparedRpcCapacity {
            exchanges: inflight_nz,
            request: frame_bytes,
            response: frame_bytes,
        },
        frame_bytes,
        frame_layout,
        op_json_bytes,
        env_json_bytes,
        allocs: 140_usize.saturating_add(max_inflight.saturating_mul(3)),
    })
}

impl LiveRpc {
    /// Allocate and seal a dedicated regional `PreparedMemory` for bounded RPC wire + exchanges.
    pub fn create(
        alloc: effect::memory::RegionAllocator<'static>,
        max_payload_bytes: usize,
        max_inflight: usize,
    ) -> BridgeResult<Self> {
        let caps = build_rpc_capacities(max_payload_bytes, max_inflight)?;
        let cancel_alloc = crate::memory::clone_region_alloc(
            &alloc,
            "rpc cancelled_calls allocator clone refused",
        )?;
        let map_mem = |e| (map_memory_status(e), "rpc regional demand failed");
        let raw_payload = caps
            .writer
            .storage_bytes()
            .and_then(|b| b.checked_add(caps.parser.storage_bytes()?))
            .and_then(|b| b.checked_add(caps.validation.storage_bytes()?))
            .and_then(|b| b.checked_add(PreparedRpcMemory::storage_bytes(caps.rpc)?))
            .and_then(|b| b.checked_add(SlotPool::<Buffer<'static>>::storage_bytes(2)?))
            .and_then(|b| b.checked_add(caps.frame_bytes.checked_mul(2)?))
            .map_err(map_mem)?;
        let total_demand = exact_region_demand(raw_payload, caps.allocs, BASE_ALIGNMENT)
            .and_then(|d| d.checked_add(frame_pool_demand(WIRE_FRAME_COUNT, caps.frame_layout)?))
            .map_err(map_mem)?;
        let prepared = prepare_engine_region(alloc, RPC_REGION, total_demand)?;
        let frames = prepared
            .frames(RPC_REGION, WIRE_FRAME_COUNT, caps.frame_layout)
            .map_err(map_mem)?;
        let writers = Arc::new(
            PreparedJsonWriterPool::prepare(&prepared, RPC_REGION, caps.writer, frames)
                .map_err(map_mem)?,
        );
        let parser = Arc::new(
            PreparedJsonParserPool::prepare(&prepared, RPC_REGION, caps.parser, Arc::clone(&writers))
                .map_err(map_mem)?,
        );
        let validation = Arc::new(
            PreparedJsonValidationPool::prepare(
                &prepared,
                RPC_REGION,
                caps.validation,
                Arc::clone(&writers),
            )
            .map_err(map_mem)?,
        );
        let rpc_memory =
            PreparedRpcMemory::prepare(&prepared, RPC_REGION, caps.rpc).map_err(map_mem)?;
        let encode_buffers = prepared
            .buffers(RPC_REGION, 2, caps.frame_bytes)
            .map_err(map_mem)?;
        let memory = prepared.seal();
        let reserved_bytes = u64::try_from(memory.report().committed.get()).unwrap_or(u64::MAX);
        let (policy, payload_limits) = build_rpc_policies(caps.op_json_bytes, caps.env_json_bytes)?;
        Ok(Self {
            writers,
            parser,
            validation,
            rpc_memory,
            encode_buffers,
            policy,
            payload_limits,
            max_payload_bytes,
            max_inflight,
            next_call_seq: AtomicU64::new(1),
            cancel_alloc,
            cancelled_calls: RegionalMap::new(),
            reserved_bytes,
            memory,
        })
    }

    #[must_use]
    pub const fn reserved_bytes(&self) -> u64 {
        self.reserved_bytes
    }

    fn wire(&self) -> PreparedRpcWire {
        PreparedRpcWire::new(
            Arc::clone(&self.writers),
            Arc::clone(&self.parser),
            Arc::clone(&self.validation),
        )
    }

    /// Release all prepared RPC storage before closing the sealed regional memory (0 leaked bytes).
    pub fn close(self) {
        let Self {
            writers,
            parser,
            validation,
            rpc_memory,
            encode_buffers,
            cancel_alloc,
            cancelled_calls,
            memory,
            ..
        } = self;
        cancelled_calls.clear_and_release();
        drop(cancelled_calls);
        drop(cancel_alloc);
        drop(encode_buffers);
        drop(rpc_memory);
        drop(validation);
        drop(parser);
        drop(writers);
        memory.close();
    }

    /// Encode a bounded framed RPC envelope through `PreparedRpcWire`.
    pub fn encode_envelope(
        &self,
        kind: MandrillRpcEnvelopeKind,
        version: u32,
        call_id: &str,
        op_name: &str,
        payload: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        if payload.len() > self.max_payload_bytes {
            return Err((MandrillStatus::InvalidArg, "rpc payload exceeds max_payload_bytes"));
        }
        let ver_nz = NonZeroU32::new(version)
            .ok_or((MandrillStatus::InvalidArg, "rpc version must be >= 1"))?;
        let eff_kind = to_effect_kind(kind);
        let header = PreparedRpcHeader {
            operation: op_name,
            version: RpcVersion::new(ver_nz),
            call: call_id,
            kind: eff_kind,
            sequence: default_sequence_for(eff_kind),
        };
        let encoder = self
            .wire()
            .reserve_encode(self.policy, self.payload_limits)
            .map_err(|e| (map_memory_status(e), "rpc encoder reservation refused"))?;
        let mut buf = self
            .encode_buffers
            .try_checkout()
            .map_err(|e| (map_memory_status(e), "rpc encode buffer exhausted"))?;
        buf.clear();
        let (text_payload, meta_slice) = core::str::from_utf8(payload)
            .map_or_else(|_| (encode_hex(payload), HEX_META), |s| (s.to_owned(), EMPTY_META));
        encoder
            .encode(header, meta_slice.iter().copied(), &mut buf, |w| {
                w.string(&text_payload)
            })
            .map_err(|e| map_wire_error(&e))?;
        Ok(buf.as_slice().to_vec())
    }

    /// Decode a framed RPC envelope through `PreparedRpcWire` into metadata and payload bytes.
    pub fn decode_envelope(
        &self,
        wire_bytes: &[u8],
    ) -> BridgeResult<(MandrillRpcEnvelopeMeta, Vec<u8>)> {
        let decoder = self
            .wire()
            .reserve_decode(self.policy, self.payload_limits)
            .map_err(|e| (map_memory_status(e), "rpc decoder reservation refused"))?;
        let mut envelope = decoder
            .decode(wire_bytes)
            .map_err(|e| map_wire_error(&e))?;
        envelope
            .check_payload()
            .map_err(|_| (MandrillStatus::InvalidArg, "rpc decoded payload exceeds limits"))?;
        let is_hex = envelope.metadata().any(|(k, v)| k == "enc" && v == "hex");
        let raw_str = envelope
            .payload()
            .as_str()
            .ok_or((MandrillStatus::ProtocolError, "rpc payload is not a JSON string"))?;
        let payload = if is_hex {
            decode_hex(raw_str).map_err(|st| (st, "rpc payload hex decode failed"))?
        } else {
            raw_str.as_bytes().to_vec()
        };
        if payload.len() > self.max_payload_bytes {
            return Err((MandrillStatus::InvalidArg, "decoded rpc payload exceeds max_payload_bytes"));
        }
        let meta = pack_envelope_meta(envelope.header(), payload.len())?;
        Ok((meta, payload))
    }

    /// Clone lock-free handles to execute `PreparedRpcClient::call` outside the handle table lock.
    pub fn snapshot_for_call(&self) -> BridgeResult<RpcCallSnapshot> {
        let seq = self.next_call_seq.fetch_add(1, Ordering::Relaxed);
        let mut id_buf = StackFmt::<32>::new();
        let _ = write!(id_buf, "call-{seq}");
        let call_id = RpcCallId::new(id_buf.as_str())
            .map_err(|_| (MandrillStatus::InternalDefect, "generated invalid call_id"))?;
        let rpc_memory = self
            .rpc_memory
            .try_clone()
            .map_err(|e| (map_memory_status(e), "rpc memory clone refused"))?;
        Ok(RpcCallSnapshot {
            writers: Arc::clone(&self.writers),
            parser: Arc::clone(&self.parser),
            validation: Arc::clone(&self.validation),
            rpc_memory,
            policy: self.policy,
            payload_limits: self.payload_limits,
            max_payload_bytes: self.max_payload_bytes,
            call_id,
        })
    }

    /// Enforce linear stream cancellation: validates and frames `RpcEnvelopeKind::Cancel` once per `call_id`.
    pub fn stream_cancel(&self, call_id: &str) -> BridgeResult<bool> {
        let validated = RpcCallId::new(call_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid rpc call_id"))?;
        let already = self.cancelled_calls.with_entries(|entries| {
            entries.iter().any(|(k, ())| k.as_str() == validated.as_str())
        });
        if already {
            return Ok(false);
        }
        let _cancel_frame = self.encode_envelope(
            MandrillRpcEnvelopeKind::Cancel,
            1,
            validated.as_str(),
            "stream.cancel",
            b"",
        )?;
        let prev = self.cancelled_calls.insert_in(
            &self.cancel_alloc,
            self.max_inflight,
            validated.as_str().to_owned(),
            (),
            "rpc cancelled_calls table refused",
        )?;
        Ok(prev.is_none())
    }
}

fn build_rpc_policies(
    op_json_bytes: usize,
    env_json_bytes: usize,
) -> BridgeResult<(RpcEnvelopePolicy, ParseLimits)> {
    let op_nz = NonZeroUsize::new(op_json_bytes)
        .ok_or((MandrillStatus::InvalidConfig, "invalid rpc payload limit"))?;
    let env_nz = NonZeroUsize::new(env_json_bytes)
        .ok_or((MandrillStatus::InvalidConfig, "invalid rpc envelope limit"))?;
    let depth_nz = NonZeroUsize::MIN.saturating_add(JSON_DEPTH - 1);
    let nodes_nz = NonZeroUsize::MIN.saturating_add(JSON_NODES - 1);
    let coll_nz = NonZeroUsize::MIN.saturating_add(31);
    let payload_limits = ParseLimits {
        bytes: op_nz,
        depth: depth_nz,
        nodes: nodes_nz,
        collection: coll_nz,
        issues: NonZeroUsize::MIN,
    };
    let policy = RpcEnvelopePolicy {
        frame: FramePolicy {
            maximum_payload: env_nz,
        },
        json: ParseLimits {
            bytes: env_nz,
            depth: depth_nz,
            nodes: nodes_nz,
            collection: coll_nz,
            issues: NonZeroUsize::MIN,
        },
    };
    Ok((policy, payload_limits))
}

fn pack_envelope_meta(
    header: PreparedRpcHeader<'_>,
    payload_len: usize,
) -> BridgeResult<MandrillRpcEnvelopeMeta> {
    let call_bytes = header.call.as_bytes();
    let op_bytes = header.operation.as_bytes();
    if call_bytes.len() > MANDRILL_RPC_META_BUF_LEN || op_bytes.len() > MANDRILL_RPC_META_BUF_LEN {
        return Err((
            MandrillStatus::InvalidArg,
            "rpc call_id or op_name exceeds 64-byte metadata buffer",
        ));
    }
    let mut meta = MandrillRpcEnvelopeMeta {
        kind: from_effect_kind(header.kind) as u32,
        version: header.version.value().get(),
        sequence: header.sequence.map_or(0, NonZeroU64::get),
        call_id_len: u32::try_from(call_bytes.len()).unwrap_or(0),
        op_name_len: u32::try_from(op_bytes.len()).unwrap_or(0),
        payload_len: u32::try_from(payload_len)
            .map_err(|_| (MandrillStatus::InvalidArg, "rpc payload_len overflow"))?,
        pad: 0,
        call_id_buf: [0; MANDRILL_RPC_META_BUF_LEN],
        op_name_buf: [0; MANDRILL_RPC_META_BUF_LEN],
    };
    if let Some(dst) = meta.call_id_buf.get_mut(..call_bytes.len()) {
        dst.copy_from_slice(call_bytes);
    }
    if let Some(dst) = meta.op_name_buf.get_mut(..op_bytes.len()) {
        dst.copy_from_slice(op_bytes);
    }
    Ok(meta)
}
