# GPU effects

`effect.runtime.gpu.submit` constructs an ordinary cold `Effect[W.A,W.E,R]`.
`R: HasGPU` selects an application-created stock MAX `DeviceContext`, a shared
device-byte admission budget, and prepared host-result memory. Construction does
not invoke the work factory or enqueue device work. Kernel and typed argument
layout are compile-time choices; MAX selects the device backend.

```mojo
from effect.runtime.gpu import GPUWork, submit

var recipe = submit[
    Capture, Work, AppEnv, make_work, gpu_error, memory_error
](capture^, declared_device_bytes, recipe_memory)
```

The factory role is
`def(Capture, mut AppEnv) raises MemoryError thin -> Outcome[Work,Work.E]`.
The adapter admits the declared device demand and physically reserves work
custody and native cleanup records before calling it. A physical reservation
refusal retains its MemoryError channel; an expected factory error retains E.
`GPUWork.enqueue(mut self, context)` submits typed kernels/transfers and must
retain every buffer and host transfer endpoint in its work value until accepted
work retires. `finish(mut self)` transfers `Outcome[Work.A,Work.E]` after successful
completion. Capture/work/output/error ownership checks apply without a Copyable
requirement; an explicit unsafe capture audit remains a caller proof obligation.

`GPUProvider` clones share aggregate active-count and byte accounting. Admission
retains its state before changing counters, then atomically checks closed state,
negative demand, remaining bytes and count overflow. Multiple claims may coexist
when their total declared bytes fit. `active_count()` and `in_flight_bytes()`
observe those charges; `is_busy()` means some claim exists, rather than a
single-submission admission gate. Closing admission does not itself settle work.
The shared metadata owns no submitted work or claim, avoiding the previous
provider-metadata/custody ownership cycle. Each affine claim returns its count
and bytes once; the operation must retain it until accepted work settles.

`submit_binary` specializes a caller kernel and two owning prepared input arrays.
Its checked positive length fits Int32 and its three-buffer byte calculation
cannot overflow Int. The work retains both host inputs, all three MAX device
buffers and its output destination through completion. Its public result remains
an owned **mutable** `SlotLease[Array[Scalar[dtype],count]]`, transferred only after
completion; a subsequent host Effect can consume it. Kernel bounds and a generic
work implementation's declared transitive device demand remain author contracts.

Cancellation before acceptance can prevent launch. After acceptance it suppresses
normal result delivery while custody must remain alive through retirement; it
does not forcibly stop a kernel. Native launch/completion failures belong to the
provider channel until the caller's failure policy classifies the completed
boundary. Driver loss and interruption must preserve their primary reason and
any native cleanup reason, with one delivered outcome. A failed native query or
wait alone is not proof that buffers or host transfer destinations can be freed.

The completion receipt reserves its R-owned state and existing `_ServiceDriver`
retirement worker before the business factory. The worker's coroutine is cold
until submission; discarding an unsubmitted receipt neither dispatches it nor
waits for it. Preparation also creates owning stock MAX event and CPU-context
handles. After enqueue, including a partially accepted enqueue that
throws, it records an event on the selected GPU stream, queues a GPU-context
dependency on the CPU context, then queues a CPU callback. The callback performs
stock event synchronization after that dependency, stores any reported failure,
and release-publishes data completion with its final access to Effect state.
That publication alone does not permit receipt retirement.

Every submission starts the already-admitted retirement worker. It joins the
CPU queue, including the callback tail. If submission or queue failure prevented
data completion, it makes one stock event wait, or GPU-context wait if no event
was recorded. These native waits occur in the retirement worker, outside the
Effect poll. There is no retry loop or quarantine. After the worker returns, its
native completion callback release-publishes worker completion, retires its
owning payload alias, then completes the AsyncRT chain using a local handle.
Receipt readiness acquire-loads worker completion and checks that the callback's
Effect control owner has retired, rather than trusting device-data completion.

Normal pending polls remain pending until the worker and its Effect-owned
callback custody have retired;
they leave wake unarmed for the existing cooperative driver resumption. Normal
terminal destruction retires an already-ready receipt without a direct CPU/GPU
wait, and the operation skips repeated settlement after its terminal poll. It
still crosses the standard native-chain join for the callback's final handoff;
the worker has already returned and released its Effect-owned callback custody.
This is not a claim that every upstream native operation is wait-free.
Explicit abandonment or driver loss still joins an outstanding native receipt
before dropping work, contexts and the device-byte claim. That explicit join may
block the caller while accepted work settles; it cannot release accepted transfer
endpoints merely because observation was abandoned.

Reported standard SDK errors become provider failures, without claiming
arbitrary third-party internal failures are impossible. Aggregate admission
permits multiple live claims; it does not guarantee concurrent native kernels,
queue overlap, scheduler fairness or performance. The bounded source record is in
[GPU completion source evidence](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/gpu-completion-source.md).

PreparedMemory supplies Effect recipe/control/custody/cleanup records and the
binary host output. The device-byte budget tracks declared admitted demand; MAX
owns actual device allocation, kernel compilation, transfer staging and native
context/event bookkeeping. Compiler coroutine frames and native AsyncRT chain
internals also retain their upstream allocation boundary. Those allocations are
not physically routed through the Effect host bank merely because R selects the
provider.

The implementation reuses MAX's stock
[context dependency and CPU dispatch APIs](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/max/mojo/max/_driver/max_license/device_context_dispatch/device_context.mojo)
and [event recording/synchronization](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/max/mojo/max/_driver/max_license/device_context_dispatch/host_types.mojo),
pinned at `ef5ce7a4dd1523b7e3beaac244717a7fe64527dd`. It does not change the
backend default, use a facade event query, introduce custom FFI or create a new
executor.

The linked source record documents an earlier completion checkpoint where
`build-gpu-completion` and three intended ownership/type/capability rejections
passed. Its commands and package hash identify that artifact; they do not by
themselves qualify the revised native-retirement acknowledgment path.

Runtime execution of the revised adapter remains deferred under the whole-plan
gate. Earlier Apple Metal observations describe an earlier implementation.
Historical NVIDIA `sm_80` and AMD `gfx942` LLVM sidecars describe earlier source;
they establish neither current-adapter compilation nor device execution.
Source or compiler evidence does not close U13
or establish current hardware results. No SDK or third-party qualification is
claimed here.
