//! Zero-allocation structured logging, tracing, redaction, diagnostic sinks,
//! and fixed-slot metric recording.
//!
//! `MetricRecorder` reserves all counter, gauge, and histogram slots plus
//! histogram bucket arrays in a single contiguous slab during preparation.
//! Hot-path recording uses lock-free atomics with zero per-event heap allocation.

const std = @import("std");
const mem_types = @import("../memory/types.zig");

/// Discrete severity level for structured log records.
pub const LogLevel = enum(u8) {
    debug = 0,
    info = 1,
    warning = 2,
    err = 3,

    /// Return `true` when a record at `self` meets or exceeds `minimum`.
    pub fn enabled(self: LogLevel, minimum: LogLevel) bool {
        return @backingInt(self) >= @backingInt(minimum);
    }
};

/// Single borrowed structured key-value annotation.
pub const Annotation = struct {
    key: []const u8,
    value: []const u8,
};

/// Borrowed slice of structured annotations with zero heap allocation.
pub const Annotations = struct {
    items: []const Annotation,

    pub const empty: Annotations = .{ .items = &.{} };

    pub fn fromSlice(items: []const Annotation) Annotations {
        return .{ .items = items };
    }

    pub fn len(self: Annotations) usize {
        return self.items.len;
    }

    pub fn get(self: Annotations, key: []const u8) ?[]const u8 {
        for (self.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }
};

/// Policy callback redacting sensitive annotation or log field values in place
/// (typically returning a static marker slice or the original borrowed value).
pub const Redactor = struct {
    userdata: ?*anyopaque,
    redact_fn: *const fn (?*anyopaque, []const u8, []const u8) []const u8,

    /// Wrap a caller-supplied redaction provider.
    pub fn fromProvider(
        data: ?*anyopaque,
        redact_fn: *const fn (?*anyopaque, []const u8, []const u8) []const u8,
    ) Redactor {
        return .{
            .userdata = data,
            .redact_fn = redact_fn,
        };
    }

    /// Apply this redaction policy to `(key, value)`.
    pub fn redact(self: Redactor, key: []const u8, value: []const u8) []const u8 {
        return self.redact_fn(self.userdata, key, value);
    }
};

/// Lightweight sink for discrete runtime/diagnostic messages (zero allocation).
pub const DiagnosticSink = struct {
    userdata: ?*anyopaque,
    emit_fn: *const fn (?*anyopaque, []const u8) void,

    pub fn fromProvider(
        data: ?*anyopaque,
        emit_fn: *const fn (?*anyopaque, []const u8) void,
    ) DiagnosticSink {
        return .{
            .userdata = data,
            .emit_fn = emit_fn,
        };
    }

    pub fn emit(self: DiagnosticSink, message: []const u8) void {
        self.emit_fn(self.userdata, message);
    }
};

/// Opaque 64-bit trace span identifier.
pub const SpanId = struct {
    value: u64,
};

/// Terminal outcome recorded when closing a trace span.
pub const SpanOutcome = enum(u8) {
    ok,
    err,
    defect,
    interrupted,
};

/// Borrowed descriptor passed to `Tracer.startSpan`.
pub const SpanStart = struct {
    name: []const u8,
    parent: ?SpanId = null,
    annotations: Annotations = .empty,
};

/// Borrowed descriptor passed to `Tracer.finishSpan`.
pub const SpanFinish = struct {
    id: SpanId,
    outcome: SpanOutcome,
    duration: std.Io.Duration,
    annotations: Annotations = .empty,
};

/// Injected distributed tracing capability.
pub const Tracer = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        start_span: *const fn (?*anyopaque, SpanStart) SpanId,
        finish_span: *const fn (?*anyopaque, SpanFinish) void,
    };

    pub fn fromProvider(data: ?*anyopaque, vtable: *const VTable) Tracer {
        return .{
            .userdata = data,
            .vtable = vtable,
        };
    }

    pub fn startSpan(self: Tracer, start: SpanStart) SpanId {
        return self.vtable.start_span(self.userdata, start);
    }

    pub fn finishSpan(self: Tracer, finish: SpanFinish) void {
        self.vtable.finish_span(self.userdata, finish);
    }
};

/// Structured log event referencing borrowed strings and annotations.
pub const LogRecord = struct {
    level: LogLevel,
    target: []const u8,
    message: []const u8,
    span: ?SpanId = null,
    annotations: Annotations = .empty,
    timestamp: ?std.Io.Timestamp = null,
};

/// Injected structured logger capability honoring `min_level` before dispatch.
pub const Logger = struct {
    userdata: ?*anyopaque,
    min_level: LogLevel = .info,
    emit_fn: *const fn (?*anyopaque, LogRecord) void,

    pub fn fromProvider(
        data: ?*anyopaque,
        min_level: LogLevel,
        emit_fn: *const fn (?*anyopaque, LogRecord) void,
    ) Logger {
        return .{
            .userdata = data,
            .min_level = min_level,
            .emit_fn = emit_fn,
        };
    }

    /// Emit `record` only when `record.level` meets or exceeds `self.min_level`.
    pub fn log(self: Logger, record: LogRecord) void {
        if (!record.level.enabled(self.min_level)) return;
        self.emit_fn(self.userdata, record);
    }
};

/// Errors returned by fixed-slot metric registration and recording.
pub const MetricError = error{
    CapacityExceeded,
    InvalidSlot,
    InvalidValue,
    InvalidBucketConfig,
};

/// Fixed-slot metric definitions and lock-free `MetricRecorder`.
pub const Metric = struct {
    /// Handle identifying a pre-allocated counter slot.
    pub const Counter = struct {
        slot: usize,
    };

    /// Handle identifying a pre-allocated gauge slot.
    pub const Gauge = struct {
        slot: usize,
    };

    /// Handle identifying a pre-allocated histogram slot.
    pub const Histogram = struct {
        slot: usize,
    };

    /// Exact configuration passed to `MetricRecorder.prepare` / `storageSpec`.
    pub const Plan = struct {
        max_counters: usize,
        max_gauges: usize,
        max_histograms: usize,
        buckets_per_histogram: usize,
    };

    /// Immutable snapshot of a histogram's count, sum, and caller-provided bucket copy.
    pub const HistogramSnapshot = struct {
        count: u64,
        sum: f64,
    };

    const CounterSlot = struct {
        name: []const u8,
        value: std.atomic.Value(u64),
    };

    const GaugeSlot = struct {
        name: []const u8,
        bits: std.atomic.Value(u64),
    };

    const HistogramSlot = struct {
        name: []const u8,
        boundaries_offset: usize,
        counts_offset: usize,
        bucket_count: usize,
        count: std.atomic.Value(u64),
        sum_bits: std.atomic.Value(u64),
    };

    const SlabLayout = struct {
        counters_offset: usize,
        gauges_offset: usize,
        histograms_offset: usize,
        boundaries_offset: usize,
        counts_offset: usize,
        total_bytes: usize,
        slab_align: usize,
    };

    fn checkedAlignForward(offset: usize, alignment: usize) mem_types.MemoryError!usize {
        if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return error.InvalidLayout;
        const mask = alignment - 1;
        const bumped = std.math.add(usize, offset, mask) catch return error.ArithmeticOverflow;
        return bumped & ~mask;
    }

    fn computeLayout(comptime InnerLayoutType: type, plan: Plan) mem_types.MemoryError!SlabLayout {
        const slab_align = @max(
            @alignOf(InnerLayoutType),
            @max(
                @alignOf(CounterSlot),
                @max(
                    @alignOf(GaugeSlot),
                    @max(@alignOf(HistogramSlot), @max(@alignOf(f64), @alignOf(std.atomic.Value(u64)))),
                ),
            ),
        );

        const counters_offset = try checkedAlignForward(@sizeOf(InnerLayoutType), @alignOf(CounterSlot));
        const counters_bytes = std.math.mul(usize, plan.max_counters, @sizeOf(CounterSlot)) catch
            return error.ArithmeticOverflow;
        const after_counters = std.math.add(usize, counters_offset, counters_bytes) catch
            return error.ArithmeticOverflow;

        const gauges_offset = try checkedAlignForward(after_counters, @alignOf(GaugeSlot));
        const gauges_bytes = std.math.mul(usize, plan.max_gauges, @sizeOf(GaugeSlot)) catch
            return error.ArithmeticOverflow;
        const after_gauges = std.math.add(usize, gauges_offset, gauges_bytes) catch
            return error.ArithmeticOverflow;

        const histograms_offset = try checkedAlignForward(after_gauges, @alignOf(HistogramSlot));
        const histograms_bytes = std.math.mul(usize, plan.max_histograms, @sizeOf(HistogramSlot)) catch
            return error.ArithmeticOverflow;
        const after_histograms = std.math.add(usize, histograms_offset, histograms_bytes) catch
            return error.ArithmeticOverflow;

        const total_buckets = std.math.mul(usize, plan.max_histograms, plan.buckets_per_histogram) catch
            return error.ArithmeticOverflow;
        const boundaries_offset = try checkedAlignForward(after_histograms, @alignOf(f64));
        const boundaries_bytes = std.math.mul(usize, total_buckets, @sizeOf(f64)) catch
            return error.ArithmeticOverflow;
        const after_boundaries = std.math.add(usize, boundaries_offset, boundaries_bytes) catch
            return error.ArithmeticOverflow;

        const counts_per_hist = if (plan.max_histograms > 0)
            std.math.add(usize, plan.buckets_per_histogram, 1) catch return error.ArithmeticOverflow
        else
            0;
        const total_count_slots = std.math.mul(usize, plan.max_histograms, counts_per_hist) catch
            return error.ArithmeticOverflow;
        const counts_offset = try checkedAlignForward(after_boundaries, @alignOf(std.atomic.Value(u64)));
        const counts_bytes = std.math.mul(usize, total_count_slots, @sizeOf(std.atomic.Value(u64))) catch
            return error.ArithmeticOverflow;
        const total_bytes = std.math.add(usize, counts_offset, counts_bytes) catch
            return error.ArithmeticOverflow;

        return .{
            .counters_offset = counters_offset,
            .gauges_offset = gauges_offset,
            .histograms_offset = histograms_offset,
            .boundaries_offset = boundaries_offset,
            .counts_offset = counts_offset,
            .total_bytes = total_bytes,
            .slab_align = slab_align,
        };
    }

    fn atomicAddFloat(target: *std.atomic.Value(u64), delta: f64) void {
        var expected = target.load(.monotonic);
        while (true) {
            const current: f64 = @bitCast(expected);
            const desired: u64 = @bitCast(current + delta);
            if (target.cmpxchgWeak(expected, desired, .acq_rel, .monotonic)) |actual| {
                expected = actual;
            } else {
                return;
            }
        }
    }

    /// Fixed-capacity metric recorder storing all slots and histogram buckets in
    /// one contiguous slab behind a private opaque handle.
    pub const MetricRecorder = struct {
        const Inner = opaque {};

        const InnerLayout = struct {
            alloc_owner: std.mem.Allocator,
            reg_gate: std.atomic.Value(bool),
            plan: Plan,
            counter_len: usize,
            gauge_len: usize,
            histogram_len: usize,
            layout: SlabLayout,

            fn lockReg(self: *InnerLayout) void {
                while (self.reg_gate.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                    std.atomic.spinLoopHint();
                }
            }

            fn unlockReg(self: *InnerLayout) void {
                self.reg_gate.store(false, .release);
            }

            fn basePtr(self: *InnerLayout) [*]u8 {
                return @ptrCast(self);
            }

            fn counters(self: *InnerLayout) []CounterSlot {
                if (self.plan.max_counters == 0) return &.{};
                const raw = self.basePtr() + self.layout.counters_offset;
                const ptr: [*]CounterSlot = @ptrCast(@alignCast(raw));
                return ptr[0..self.plan.max_counters];
            }

            fn gauges(self: *InnerLayout) []GaugeSlot {
                if (self.plan.max_gauges == 0) return &.{};
                const raw = self.basePtr() + self.layout.gauges_offset;
                const ptr: [*]GaugeSlot = @ptrCast(@alignCast(raw));
                return ptr[0..self.plan.max_gauges];
            }

            fn histograms(self: *InnerLayout) []HistogramSlot {
                if (self.plan.max_histograms == 0) return &.{};
                const raw = self.basePtr() + self.layout.histograms_offset;
                const ptr: [*]HistogramSlot = @ptrCast(@alignCast(raw));
                return ptr[0..self.plan.max_histograms];
            }

            fn boundaries(self: *InnerLayout, slot: *const HistogramSlot) []f64 {
                if (slot.bucket_count == 0) return &.{};
                const raw = self.basePtr() + self.layout.boundaries_offset + slot.boundaries_offset;
                const ptr: [*]f64 = @ptrCast(@alignCast(raw));
                return ptr[0..slot.bucket_count];
            }

            fn counts(self: *InnerLayout, slot: *const HistogramSlot) []std.atomic.Value(u64) {
                const raw = self.basePtr() + self.layout.counts_offset + slot.counts_offset;
                const ptr: [*]std.atomic.Value(u64) = @ptrCast(@alignCast(raw));
                return ptr[0 .. slot.bucket_count + 1];
            }
        };

        handle: *Inner,

        fn layoutPtr(self: MetricRecorder) *InnerLayout {
            return @ptrCast(@alignCast(self.handle));
        }

        /// Exact single-allocation slab specification for `plan`.
        pub fn storageSpec(plan: Plan) mem_types.MemoryError!mem_types.AllocationSpec {
            const layout = try computeLayout(InnerLayout, plan);
            return .{
                .size = layout.total_bytes,
                .alignment = layout.slab_align,
                .count = 1,
            };
        }

        /// Prepare a fixed-capacity `MetricRecorder` inside `alloc`.
        pub fn prepare(alloc: std.mem.Allocator, plan: Plan) mem_types.MemoryError!MetricRecorder {
            const layout = try computeLayout(InnerLayout, plan);
            const alignment = std.mem.Alignment.fromByteUnits(layout.slab_align);
            const raw = alloc.rawAlloc(layout.total_bytes, alignment, @returnAddress()) orelse
                return error.CollectionReservationFailed;
            @memset(raw[0..layout.total_bytes], 0);

            const inner: *InnerLayout = @ptrCast(@alignCast(raw));
            inner.* = .{
                .alloc_owner = alloc,
                .reg_gate = .init(false),
                .plan = plan,
                .counter_len = 0,
                .gauge_len = 0,
                .histogram_len = 0,
                .layout = layout,
            };

            return .{ .handle = @ptrCast(inner) };
        }

        /// Reserve a counter slot borrowing `name` (must remain valid while recorder lives).
        pub fn registerCounter(self: MetricRecorder, name: []const u8) MetricError!Counter {
            const inner = self.layoutPtr();
            inner.lockReg();
            defer inner.unlockReg();

            if (inner.counter_len >= inner.plan.max_counters) return error.CapacityExceeded;
            const slot = inner.counter_len;
            inner.counters()[slot] = .{
                .name = name,
                .value = .init(0),
            };
            inner.counter_len += 1;
            return .{ .slot = slot };
        }

        /// Reserve a gauge slot borrowing `name` initialized to `0.0`.
        pub fn registerGauge(self: MetricRecorder, name: []const u8) MetricError!Gauge {
            const inner = self.layoutPtr();
            inner.lockReg();
            defer inner.unlockReg();

            if (inner.gauge_len >= inner.plan.max_gauges) return error.CapacityExceeded;
            const slot = inner.gauge_len;
            inner.gauges()[slot] = .{
                .name = name,
                .bits = .init(@bitCast(@as(f64, 0.0))),
            };
            inner.gauge_len += 1;
            return .{ .slot = slot };
        }

        /// Reserve a histogram slot with strictly ascending finite upper bucket boundaries.
        pub fn registerHistogram(
            self: MetricRecorder,
            name: []const u8,
            upper_bounds: []const f64,
        ) MetricError!Histogram {
            const inner = self.layoutPtr();
            if (upper_bounds.len > inner.plan.buckets_per_histogram) return error.InvalidBucketConfig;
            for (upper_bounds, 0..) |bound, idx| {
                if (!std.math.isFinite(bound)) return error.InvalidBucketConfig;
                if (idx > 0 and bound <= upper_bounds[idx - 1]) return error.InvalidBucketConfig;
            }

            inner.lockReg();
            defer inner.unlockReg();

            if (inner.histogram_len >= inner.plan.max_histograms) return error.CapacityExceeded;
            const slot_idx = inner.histogram_len;
            const b_off = slot_idx * inner.plan.buckets_per_histogram * @sizeOf(f64);
            const c_off = slot_idx * (inner.plan.buckets_per_histogram + 1) * @sizeOf(std.atomic.Value(u64));

            const slot = &inner.histograms()[slot_idx];
            slot.* = .{
                .name = name,
                .boundaries_offset = b_off,
                .counts_offset = c_off,
                .bucket_count = upper_bounds.len,
                .count = .init(0),
                .sum_bits = .init(@bitCast(@as(f64, 0.0))),
            };

            const dst_bounds = inner.boundaries(slot);
            @memcpy(dst_bounds, upper_bounds);
            for (inner.counts(slot)) |*c| {
                c.* = .init(0);
            }

            inner.histogram_len += 1;
            return .{ .slot = slot_idx };
        }

        /// Increment counter `handle` by `delta` without allocating or locking.
        pub fn increment(self: MetricRecorder, handle: Counter, delta: u64) MetricError!void {
            const inner = self.layoutPtr();
            if (handle.slot >= inner.counter_len) return error.InvalidSlot;
            _ = inner.counters()[handle.slot].value.fetchAdd(delta, .monotonic);
        }

        /// Read the current value of counter `handle`.
        pub fn counterValue(self: MetricRecorder, handle: Counter) MetricError!u64 {
            const inner = self.layoutPtr();
            if (handle.slot >= inner.counter_len) return error.InvalidSlot;
            return inner.counters()[handle.slot].value.load(.monotonic);
        }

        /// Set gauge `handle` to a finite `value` without allocating or locking.
        pub fn setGauge(self: MetricRecorder, handle: Gauge, value: f64) MetricError!void {
            if (!std.math.isFinite(value)) return error.InvalidValue;
            const inner = self.layoutPtr();
            if (handle.slot >= inner.gauge_len) return error.InvalidSlot;
            inner.gauges()[handle.slot].bits.store(@bitCast(value), .monotonic);
        }

        /// Read the current value of gauge `handle`.
        pub fn gaugeValue(self: MetricRecorder, handle: Gauge) MetricError!f64 {
            const inner = self.layoutPtr();
            if (handle.slot >= inner.gauge_len) return error.InvalidSlot;
            return @bitCast(inner.gauges()[handle.slot].bits.load(.monotonic));
        }

        /// Record a finite observation into histogram `handle` without allocating or locking.
        pub fn observe(self: MetricRecorder, handle: Histogram, value: f64) MetricError!void {
            if (!std.math.isFinite(value)) return error.InvalidValue;
            const inner = self.layoutPtr();
            if (handle.slot >= inner.histogram_len) return error.InvalidSlot;
            const slot = &inner.histograms()[handle.slot];
            const bounds = inner.boundaries(slot);
            var bucket_idx: usize = bounds.len;
            for (bounds, 0..) |bound, idx| {
                if (value <= bound) {
                    bucket_idx = idx;
                    break;
                }
            }
            _ = inner.counts(slot)[bucket_idx].fetchAdd(1, .monotonic);
            _ = slot.count.fetchAdd(1, .monotonic);
            atomicAddFloat(&slot.sum_bits, value);
        }

        /// Read total observation count and sum for histogram `handle`.
        pub fn histogramSnapshot(self: MetricRecorder, handle: Histogram) MetricError!HistogramSnapshot {
            const inner = self.layoutPtr();
            if (handle.slot >= inner.histogram_len) return error.InvalidSlot;
            const slot = &inner.histograms()[handle.slot];
            return .{
                .count = slot.count.load(.monotonic),
                .sum = @bitCast(slot.sum_bits.load(.monotonic)),
            };
        }

        /// Read the raw count for bucket `bucket_index` (where `bucket_count` is the `+Inf` overflow bucket).
        pub fn histogramBucketCount(
            self: MetricRecorder,
            handle: Histogram,
            bucket_index: usize,
        ) MetricError!u64 {
            const inner = self.layoutPtr();
            if (handle.slot >= inner.histogram_len) return error.InvalidSlot;
            const slot = &inner.histograms()[handle.slot];
            if (bucket_index > slot.bucket_count) return error.InvalidBucketConfig;
            return inner.counts(slot)[bucket_index].load(.monotonic);
        }

        /// Free the single backing slab for this `MetricRecorder`.
        pub fn deinit(self: *MetricRecorder) void {
            const inner = self.layoutPtr();
            const alloc = inner.alloc_owner;
            const total_bytes = inner.layout.total_bytes;
            const alignment = std.mem.Alignment.fromByteUnits(inner.layout.slab_align);
            const raw: [*]u8 = @ptrCast(inner);
            alloc.rawFree(raw[0..total_bytes], alignment, @returnAddress());
            self.handle = undefined;
        }
    };
};
