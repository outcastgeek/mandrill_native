"""OpenTelemetry 0.32 comptime metric validation and `effect.MetricRecorder` implementation.

Implements:
- Exact OTel 0.32 `comptime` validation (`StaticMetricSpec[Name, Kind, Unit, LatencyUnitCode]`)
  rejecting invalid instrument names, oversized units (>63 ASCII bytes), and `LatencyUnit`
  kind/UCUM spelling mismatches at compile time.
- All 9 `NativeInstrumentKind` variants (`CounterU64`, `CounterF64`, `UpDownCounterI64`,
  `UpDownCounterF64`, `GaugeU64`, `GaugeI64`, `GaugeF64`, `HistogramU64`, `HistogramF64`).
- `OtelMetricRecorder` conforming directly to `mpkgs/effect`'s `MetricRecorder` trait!
"""

from std.collections import List
from std.ffi import c_size_t
from std.sys import size_of
from effect import (
    BufferLease,
    MemoryError,
    MetricKind as EffectMetricKind,
    MetricLabels,
    MetricRecorder,
    MetricSample,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from .context import (
    HeaderPair,
    _OtelBridgeOwner,
    _encoded_header_pairs_bytes,
    _pack_header_pairs_into,
    _write_ne_word,
    _write_span_bytes,
)
from .errors import OtelError
from .ffi import (
    COtelSlice,
    OTEL_OK,
    ffi_otel_metric_record_native,
    ffi_otel_metric_record_portable,
    ffi_otel_metric_register,
)

# All 9 `effect_otel::NativeInstrumentKind` variants (exact match to `rust/src/abi.rs::OTEL_INSTRUMENT_*`)
comptime NATIVE_COUNTER_U64 = 0
comptime NATIVE_COUNTER_F64 = 1
comptime NATIVE_UP_DOWN_COUNTER_I64 = 2
comptime NATIVE_UP_DOWN_COUNTER_F64 = 3
comptime NATIVE_GAUGE_I64 = 4
comptime NATIVE_GAUGE_U64 = 5
comptime NATIVE_GAUGE_F64 = 6
comptime NATIVE_HISTOGRAM_U64 = 7
comptime NATIVE_HISTOGRAM_F64 = 8


enum MetricKind(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 OpenTelemetry 0.32 native instrument kind (maps 1-for-1 to `OTEL_INSTRUMENT_*`)."""

    case counter_u64
    case counter_f64
    case up_down_counter_i64
    case up_down_counter_f64
    case gauge_i64
    case gauge_u64
    case gauge_f64
    case histogram_u64
    case histogram_f64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_wire(self) -> UInt8:
        """Encode to the authoritative C-ABI `OTEL_INSTRUMENT_*` wire code (`0..=8`)."""
        match self:
            case .counter_u64:
                return UInt8(NATIVE_COUNTER_U64)
            case .counter_f64:
                return UInt8(NATIVE_COUNTER_F64)
            case .up_down_counter_i64:
                return UInt8(NATIVE_UP_DOWN_COUNTER_I64)
            case .up_down_counter_f64:
                return UInt8(NATIVE_UP_DOWN_COUNTER_F64)
            case .gauge_i64:
                return UInt8(NATIVE_GAUGE_I64)
            case .gauge_u64:
                return UInt8(NATIVE_GAUGE_U64)
            case .gauge_f64:
                return UInt8(NATIVE_GAUGE_F64)
            case .histogram_u64:
                return UInt8(NATIVE_HISTOGRAM_U64)
            case .histogram_f64:
                return UInt8(NATIVE_HISTOGRAM_F64)

    @staticmethod
    def from_wire(code: UInt8) -> Optional[Self]:
        """Decode a C-ABI `OTEL_INSTRUMENT_*` wire byte (`0..=8`)."""
        match code:
            case 0:
                return Self.counter_u64
            case 1:
                return Self.counter_f64
            case 2:
                return Self.up_down_counter_i64
            case 3:
                return Self.up_down_counter_f64
            case 4:
                return Self.gauge_i64
            case 5:
                return Self.gauge_u64
            case 6:
                return Self.gauge_f64
            case 7:
                return Self.histogram_u64
            case 8:
                return Self.histogram_f64
            case _:
                return None

    def is_counter(self) -> Bool:
        match self:
            case .counter_u64 | .counter_f64 | .up_down_counter_i64 | .up_down_counter_f64:
                return True
            case .gauge_i64 | .gauge_u64 | .gauge_f64 | .histogram_u64 | .histogram_f64:
                return False

    def is_gauge(self) -> Bool:
        match self:
            case .gauge_i64 | .gauge_u64 | .gauge_f64:
                return True
            case .counter_u64 | .counter_f64 | .up_down_counter_i64 | .up_down_counter_f64 | .histogram_u64 | .histogram_f64:
                return False

    def is_histogram(self) -> Bool:
        match self:
            case .histogram_u64 | .histogram_f64:
                return True
            case .counter_u64 | .counter_f64 | .up_down_counter_i64 | .up_down_counter_f64 | .gauge_i64 | .gauge_u64 | .gauge_f64:
                return False

    def __eq__(self, other: Self) -> Bool:
        return self.to_wire() == other.to_wire()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .counter_u64:
                writer.write("MetricKind.counter_u64")
            case .counter_f64:
                writer.write("MetricKind.counter_f64")
            case .up_down_counter_i64:
                writer.write("MetricKind.up_down_counter_i64")
            case .up_down_counter_f64:
                writer.write("MetricKind.up_down_counter_f64")
            case .gauge_i64:
                writer.write("MetricKind.gauge_i64")
            case .gauge_u64:
                writer.write("MetricKind.gauge_u64")
            case .gauge_f64:
                writer.write("MetricKind.gauge_f64")
            case .histogram_u64:
                writer.write("MetricKind.histogram_u64")
            case .histogram_f64:
                writer.write("MetricKind.histogram_f64")

# `effect_otel::LatencyUnit` codes
comptime LATENCY_UNIT_NONE = 0
comptime LATENCY_UNIT_NANOSECONDS = 1
comptime LATENCY_UNIT_MICROSECONDS = 2
comptime LATENCY_UNIT_MILLISECONDS = 3
comptime LATENCY_UNIT_SECONDS = 4


# OpenTelemetry 0.32 specification limits for instrument names and UCUM units
comptime OTEL_MAX_METRIC_NAME_BYTES = 255
comptime OTEL_MAX_METRIC_UNIT_BYTES = 63


def _is_valid_otel_metric_name(name: StaticString) -> Bool:
    """Validate OTel 0.32 instrument name rule at `comptime` or runtime.

    Rule: 1..=255 bytes, starts with ASCII alpha `[A-Za-z]`, remaining characters
    in `[A-Za-z0-9_.-/]`.
    """
    var b = name.as_bytes()
    var n = len(b)
    if n == 0 or n > OTEL_MAX_METRIC_NAME_BYTES:
        return False
    var c0 = b[0]
    if not (
        (c0 >= UInt8(65) and c0 <= UInt8(90))
        or (c0 >= UInt8(97) and c0 <= UInt8(122))
    ):
        return False
    for i in range(1, n):
        var c = b[i]
        var ok = (
            (c >= UInt8(65) and c <= UInt8(90))
            or (c >= UInt8(97) and c <= UInt8(122))
            or (c >= UInt8(48) and c <= UInt8(57))
            or c == UInt8(95)
            or c == UInt8(46)
            or c == UInt8(45)
            or c == UInt8(47)
        )
        if not ok:
            return False
    return True


def _is_valid_otel_unit(unit: StaticString) -> Bool:
    """Validate OTel 0.32 unit rule: `<= 63` printable ASCII bytes."""
    var b = unit.as_bytes()
    if len(b) > OTEL_MAX_METRIC_UNIT_BYTES:
        return False
    for i in range(len(b)):
        var c = b[i]
        if c < UInt8(32) or c > UInt8(126):
            return False
    return True


struct StaticMetricSpec[
    Name: StaticString,
    Kind: Int,
    Unit: StaticString = "",
    LatencyUnitCode: Int = LATENCY_UNIT_NONE,
](Copyable, ImplicitlyCopyable, Movable):
    """Compile-time validated OpenTelemetry 0.32 metric definition (Pit of Success).

    Invalid metric names, oversized units, unsupported kinds, or mismatched `LatencyUnit`
    UCUM spellings fail at compile time via `comptime assert`.
    """

    comptime MetricName = Self.Name
    comptime InstrumentKind = Self.Kind
    comptime MetricUnit = Self.Unit
    comptime LatencyCode = Self.LatencyUnitCode

    def __init__(out self):
        comptime assert _is_valid_otel_metric_name(Self.Name), (
            "Invalid OTel 0.32 metric name (1..=255 bytes, ASCII alpha start,"
            " [A-Za-z0-9_.-/])"
        )
        comptime assert (
            Self.Kind >= NATIVE_COUNTER_U64
            and Self.Kind <= NATIVE_HISTOGRAM_F64
        ), "Invalid OTel NativeInstrumentKind (must be 0..=8)"
        comptime assert _is_valid_otel_unit(
            Self.Unit
        ), "OTel metric unit must be <= 63 printable ASCII bytes"
        comptime assert (
            Self.LatencyUnitCode >= LATENCY_UNIT_NONE
            and Self.LatencyUnitCode <= LATENCY_UNIT_SECONDS
        ), "Invalid OTel LatencyUnitCode (must be 0..=4)"
        comptime if Self.LatencyUnitCode != LATENCY_UNIT_NONE:
            comptime assert (
                Self.Kind == NATIVE_HISTOGRAM_U64
            ), "LatencyUnit requires NATIVE_HISTOGRAM_U64 instrument kind"
            comptime assert (
                (
                    Self.LatencyUnitCode == LATENCY_UNIT_NANOSECONDS
                    and Self.Unit == "ns"
                )
                or (
                    Self.LatencyUnitCode == LATENCY_UNIT_MICROSECONDS
                    and Self.Unit == "us"
                )
                or (
                    Self.LatencyUnitCode == LATENCY_UNIT_MILLISECONDS
                    and Self.Unit == "ms"
                )
                or (
                    Self.LatencyUnitCode == LATENCY_UNIT_SECONDS
                    and Self.Unit == "s"
                )
            ), (
                "LatencyUnit requires exact matching UCUM unit spelling (ns,"
                " us, ms, s)"
            )

    def to_spec(self) -> MetricDefinitionSpec:
        return MetricDefinitionSpec(
            Self.Name,
            UInt8(Self.Kind),
            Self.Unit,
            UInt8(Self.LatencyUnitCode),
        )


@fieldwise_init
struct MetricDefinitionSpec(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Runtime metric definition for `OtelMetricRecorder.register_spec()`."""

    var name: StaticString
    var instrument_kind: UInt8
    var unit: StaticString
    var latency_unit_code: UInt8

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_kind(
        name: StaticString,
        kind: MetricKind,
        unit: StaticString = "",
        latency_unit_code: UInt8 = UInt8(LATENCY_UNIT_NONE),
    ) -> Self:
        return Self(name, kind.to_wire(), unit, latency_unit_code)

    def metric_kind(self) -> Optional[MetricKind]:
        return MetricKind.from_wire(self.instrument_kind)

    def validate(self) raises OtelError:
        if not _is_valid_otel_metric_name(self.name):
            raise OtelError.from_status(OtelError.InvalidMetricDef)
        if Int(self.instrument_kind) > NATIVE_HISTOGRAM_F64:
            raise OtelError.from_status(OtelError.InvalidMetricDef)
        if not _is_valid_otel_unit(self.unit):
            raise OtelError.from_status(OtelError.InvalidMetricDef)
        if Int(self.latency_unit_code) > LATENCY_UNIT_SECONDS:
            raise OtelError.from_status(OtelError.InvalidMetricDef)
        if self.latency_unit_code != UInt8(LATENCY_UNIT_NONE):
            if Int(self.instrument_kind) != NATIVE_HISTOGRAM_U64:
                raise OtelError.from_status(OtelError.InvalidMetricDef)
            var u = self.unit
            var code = Int(self.latency_unit_code)
            var ok = (
                (code == LATENCY_UNIT_NANOSECONDS and u == "ns")
                or (code == LATENCY_UNIT_MICROSECONDS and u == "us")
                or (code == LATENCY_UNIT_MILLISECONDS and u == "ms")
                or (code == LATENCY_UNIT_SECONDS and u == "s")
            )
            if not ok:
                raise OtelError.from_status(OtelError.InvalidMetricDef)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.instrument_kind == other.instrument_kind
            and self.unit == other.unit
            and self.latency_unit_code == other.latency_unit_code
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MetricDefinitionSpec(name=",
            self.name,
            ", kind=",
            Int(self.instrument_kind),
            ", unit=",
            self.unit,
            ")",
        )


def _encoded_metric_labels_bytes(labels: MetricLabels) -> Int:
    comptime WORD = size_of[c_size_t]()
    var total = 0
    for entry in labels.as_map().items():
        total += (
            2 * WORD + len(entry.key.as_bytes()) + len(entry.value.as_bytes())
        )
    return total


def _pack_metric_labels_into(
    labels: MetricLabels, dst: Span[mut=True, UInt8, _]
) raises OtelError -> Int:
    comptime WORD = size_of[c_size_t]()
    var cap = len(dst)
    var offset = 0
    for entry in labels.as_map().items():
        var kb = entry.key.as_bytes()
        var vb = entry.value.as_bytes()
        var needed = 2 * WORD + len(kb) + len(vb)
        if needed > cap - offset:
            raise OtelError.from_memory(
                MemoryError(MemoryError.ValueTooLarge, offset + needed, cap)
            )
        offset = _write_ne_word(dst, offset, len(kb))
        offset = _write_span_bytes(dst, offset, kb)
        offset = _write_ne_word(dst, offset, len(vb))
        offset = _write_span_bytes(dst, offset, vb)
    return offset


struct OtelMetricRecorder(MetricRecorder, UnsafeAuditedCapture):
    """OpenTelemetry metric recorder conforming directly to `mpkgs/effect`'s `MetricRecorder` trait.

    Backed by untouched `crates/effect_otel::OtelMetricRecorder::new_prepared` inside
    `Region[OtelSeg]`'s `otel.metrics` sub-partition.
    """

    comptime Error = OtelError
    var _owner: SharedSlot[_OtelBridgeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_OtelBridgeOwner]):
        self._owner = owner^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def register_spec(self, spec: MetricDefinitionSpec) raises OtelError:
        """Register an explicit OTel metric definition (instrument kind, UCUM unit, latency unit).
        """
        spec.validate()
        var status = ffi_otel_metric_register(
            self._owner.value().ptr,
            COtelSlice.from_static(spec.name),
            spec.instrument_kind,
            COtelSlice.from_static(spec.unit),
            spec.latency_unit_code,
        )
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def register_static[
        Name: StaticString,
        Kind: Int,
        Unit: StaticString = "",
        LatencyUnitCode: Int = LATENCY_UNIT_NONE,
    ](
        self, spec: StaticMetricSpec[Name, Kind, Unit, LatencyUnitCode]
    ) raises OtelError:
        """Register a compile-time validated `StaticMetricSpec`."""
        self.register_spec(spec.to_spec())

    def _record_portable_with_slice[
        lbl_mut: Bool, //, lbl_origin: Origin[mut=lbl_mut]
    ](
        self, sample: MetricSample, labels_slice: COtelSlice[lbl_origin]
    ) raises Self.Error:
        var name_str = sample.descriptor.name.as_str()
        var name_slice = COtelSlice.from_span(name_str.as_bytes())
        var kind_code = UInt8(sample.descriptor.kind.code)
        var domain_code = UInt8(sample.descriptor.domain.code)
        var gauge_is_float = False
        var counter_u64 = UInt64(0)
        var gauge_i64 = Int64(0)
        var gauge_f64 = Float64(0.0)
        var latency_secs = UInt64(0)
        var latency_subsec_nanos = UInt32(0)

        if sample.value.kind == EffectMetricKind.counter:
            counter_u64 = sample.value.delta
        elif sample.value.kind == EffectMetricKind.gauge:
            gauge_is_float = sample.value.gauge_value.is_float
            if gauge_is_float:
                gauge_f64 = sample.value.gauge_value.number
            else:
                var raw_i128 = sample.value.gauge_value.integer
                if raw_i128 < Int128(Int64.min) or raw_i128 > Int128(Int64.max):
                    raise OtelError.from_status(OtelError.MetricPrecisionLoss)
                gauge_i64 = Int64(raw_i128)
        else:
            latency_secs = sample.value.duration.seconds()
            latency_subsec_nanos = sample.value.duration.subsec_nanoseconds()

        var status = ffi_otel_metric_record_portable(
            self._owner.value().ptr,
            name_slice,
            kind_code,
            domain_code,
            labels_slice,
            gauge_is_float,
            counter_u64,
            gauge_i64,
            gauge_f64,
            latency_secs,
            latency_subsec_nanos,
        )
        _ = name_str
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def record(self, sample: MetricSample) raises Self.Error:
        """Conform directly to `mpkgs/effect`'s `MetricRecorder` trait."""
        var needed = _encoded_metric_labels_bytes(sample.labels)
        if needed == 0:
            self._record_portable_with_slice(sample, COtelSlice.empty())
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_metric_labels_into(sample.labels, scratch_span)
        var packed_span = scratch_span[0:packed_len]
        self._record_portable_with_slice(
            sample, COtelSlice.from_span(packed_span)
        )
        _ = scratch^

    def _record_native_with_slice[
        lbl_mut: Bool, //, lbl_origin: Origin[mut=lbl_mut]
    ](
        self,
        spec: MetricDefinitionSpec,
        labels_slice: COtelSlice[lbl_origin],
        u64_val: UInt64,
        i64_val: Int64,
        f64_val: Float64,
    ) raises OtelError:
        var status = ffi_otel_metric_record_native(
            self._owner.value().ptr,
            COtelSlice.from_static(spec.name),
            spec.instrument_kind,
            COtelSlice.from_static(spec.unit),
            spec.latency_unit_code,
            labels_slice,
            u64_val,
            i64_val,
            f64_val,
        )
        _ = self._owner
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def _record_native_packed(
        self,
        spec: MetricDefinitionSpec,
        labels: List[HeaderPair],
        u64_val: UInt64,
        i64_val: Int64,
        f64_val: Float64,
    ) raises OtelError:
        var needed = _encoded_header_pairs_bytes(labels)
        if needed == 0:
            self._record_native_with_slice(
                spec, COtelSlice.empty(), u64_val, i64_val, f64_val
            )
            return
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_header_pairs_into(labels, scratch_span)
        var packed_span = scratch_span[0:packed_len]
        self._record_native_with_slice(
            spec,
            COtelSlice.from_span(packed_span),
            u64_val,
            i64_val,
            f64_val,
        )
        _ = scratch^

    def record_native_u64(
        self,
        spec: MetricDefinitionSpec,
        value: UInt64,
        labels: List[HeaderPair] = List[HeaderPair](),
    ) raises OtelError:
        """Record a `UInt64` sample on `CounterU64`, `GaugeU64`, or `HistogramU64`.
        """
        self._record_native_packed(spec, labels, value, Int64(0), Float64(0.0))

    def record_native_i64(
        self,
        spec: MetricDefinitionSpec,
        value: Int64,
        labels: List[HeaderPair] = List[HeaderPair](),
    ) raises OtelError:
        """Record an `Int64` sample on `UpDownCounterI64` or `GaugeI64`."""
        self._record_native_packed(spec, labels, UInt64(0), value, Float64(0.0))

    def record_native_f64(
        self,
        spec: MetricDefinitionSpec,
        value: Float64,
        labels: List[HeaderPair] = List[HeaderPair](),
    ) raises OtelError:
        """Record a `Float64` sample on `CounterF64`, `UpDownCounterF64`, `GaugeF64`, or `HistogramF64`.
        """
        self._record_native_packed(spec, labels, UInt64(0), Int64(0), value)
