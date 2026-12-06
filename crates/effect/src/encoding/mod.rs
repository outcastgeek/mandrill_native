//! Shared payload encoding and framing interfaces.

/// Versioned length-prefixed envelopes and incremental decoders.
mod frame;
/// Line-oriented JSON policies, encoding, and incremental decoding.
mod ndjson;
/// Region-backed byte buffers retained by decoded payloads.
mod prepared_bytes;
/// Schema-directed binary representation and prepared traversal resources.
mod schema_binary;

pub(crate) use frame::{CompleteFrames, complete_frames};
pub use frame::{
    FRAME_HEADER_LENGTH, FrameDecodeFailure, FrameDecoder, FrameError, FrameParts, FramePolicy,
    PreparedFrameDecodeFailure, PreparedFrameDecoder, PreparedFrameError, encode_frame_into,
};
pub use ndjson::{
    BlankLinePolicy, FinalLinePolicy, NdjsonDecodeFailure, NdjsonDecoder, NdjsonEncodeError,
    NdjsonError, NdjsonPolicy, NewlinePolicy, PreparedNdjsonDecodeFailure, PreparedNdjsonDecoder,
    PreparedNdjsonEncodeError, PreparedNdjsonError, encode_ndjson, encode_prepared_ndjson_into,
};
pub use prepared_bytes::{PreparedByteCapacity, PreparedBytePool, PreparedBytes};
pub use schema_binary::{
    BinaryError, BinaryIdentity, BinaryLimits, PreparedBinaryCodec, PreparedBinaryCodecResources,
    PreparedBinaryTraversalCapacity, PreparedBinaryTraversalPool, PreparedBinaryUnionCapacity,
    PreparedBinaryUnionPool, SCHEMA_BINARY_FORMAT_VERSION, SchemaBinary,
};
