"""Public contextual boundaries over genuine native raw callbacks."""
from ..effect import RawCodec
from .boxed_effect import BoxedCodec
from .directions import CallbackCodec
from .provision import _Decode, _Encode, _Validation, _Write
from ...memory.storage import PreparedMemory, MemoryError


def from_raw_codec[
    C: RawCodec
](var source: C, memory: PreparedMemory) raises MemoryError -> CallbackCodec[
    C.A,
    C.Encoded,
    C.DecodeEnv,
    C.EncodeEnv,
    _Decode[BoxedCodec[C.A, C.Encoded, C.DecodeEnv, C.EncodeEnv]],
    _Encode[BoxedCodec[C.A, C.Encoded, C.DecodeEnv, C.EncodeEnv]],
]:
    # Box only the owned descriptor, never A/Encoded or R. Both callbacks below
    # dispatch its raw thunks, so an originating C.public method cannot recur.
    comptime Box = BoxedCodec[C.A, C.Encoded, C.DecodeEnv, C.EncodeEnv]
    var boxed = Box.from_codec(source^, memory)
    var metadata = boxed.ast().try_clone()
    var owner = memory.reserve[Box]().initialize(boxed^).share()
    var decode = _Decode[Box](owner.try_clone(), memory.try_clone())
    var encode = _Encode[Box](owner.try_clone(), memory.try_clone())
    var result = CallbackCodec[
        C.A, C.Encoded, C.DecodeEnv, C.EncodeEnv, _Decode[Box], _Encode[Box]
    ].with_context(metadata^, decode^, encode^, memory)
    if owner.value().has_validator():
        result = result^.with_context_validator(
            _Validation[Box](owner.try_clone(), memory.try_clone()), memory
        )
    if owner.value().has_writer():
        result = result^.with_writer(
            _Write[Box](owner.try_clone(), memory.try_clone()), memory
        )
    return result^.with_default_witness(owner.value().try_clone(), memory)
