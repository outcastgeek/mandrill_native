//! Managed CL-usable regional memory scopes (`BoundedAllocation` / `PreparedReuse`),
//! `Buffer` / `SharedBuffer` / `Text` leases, `SlotPool<Buffer>`, `FramePool`,
//! and `NativeAllocationDomain` standing strictly on `crates/effect::memory`.

use crate::abi::{
    MandrillMemoryReportFull, MandrillRegionUsage, MandrillSlotPoolUsage, MandrillStatus,
};
use crate::ffi::{BridgeResult, RegionalHandleTable, map_memory_status};
use crate::memory::{
    BASE_ALIGNMENT, REGION_EVENT_RING, memory_report_to_abi, memory_usage_to_abi,
    observe_partition_exhausted, observe_region_usage, prepare_subregion_exact_bytes,
    slot_pool_usage_to_abi,
};
use crate::runtime::MandrillRuntimeEnv;
use effect::memory::{
    Buffer, BufferLease, Bytes, FramePool, Memory, MemoryPolicy, NativeAllocation,
    NativeAllocationClass, NativeAllocationDomain, NativeDomain as _, NativeRefusal, PinnedValue,
    PreparedMemory, RegionAllocator, RegionId, SharedBuffer, SlotPool, Text,
};
use effect_server::partition_demand::layout_envelope;
use std::alloc::Layout;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

const SCOPE_REGION_0: RegionId = RegionId::named("mandrill.scope.0");
const MAX_MANAGED_FRAME_BYTES: usize = 4096;

enum ScopePhase {
    Prepared(PreparedMemory<'static>),
    Sealed(Memory<'static>),
}

struct ManagedScope {
    phase: Option<ScopePhase>,
    region: RegionId,
}

impl ManagedScope {
    fn seal(&mut self) -> BridgeResult<()> {
        match self.phase.take() {
            Some(ScopePhase::Prepared(pm)) => {
                self.phase = Some(ScopePhase::Sealed(pm.seal()));
                Ok(())
            }
            Some(ScopePhase::Sealed(m)) => {
                self.phase = Some(ScopePhase::Sealed(m));
                Err((MandrillStatus::Closed, "memory scope already sealed"))
            }
            None => Err((MandrillStatus::Closed, "memory scope unavailable")),
        }
    }

    fn close(&mut self) -> BridgeResult<()> {
        match self.phase.take() {
            Some(ScopePhase::Prepared(pm)) => {
                let sealed = pm.seal();
                sealed.close();
                self.phase = Some(ScopePhase::Sealed(sealed));
                Ok(())
            }
            Some(ScopePhase::Sealed(m)) => {
                m.close();
                self.phase = Some(ScopePhase::Sealed(m));
                Ok(())
            }
            None => Err((MandrillStatus::Closed, "memory scope unavailable")),
        }
    }

    const fn report(&self) -> BridgeResult<MandrillMemoryReportFull> {
        match self.phase.as_ref() {
            Some(ScopePhase::Prepared(pm)) => Ok(memory_report_to_abi(pm.report())),
            Some(ScopePhase::Sealed(m)) => Ok(memory_report_to_abi(m.report())),
            None => Err((MandrillStatus::Closed, "memory scope unavailable")),
        }
    }

    fn raw_usage(&self, region_idx: u32) -> BridgeResult<effect::memory::MemoryUsage> {
        if region_idx != 0 {
            return Err((MandrillStatus::NotFound, "unknown scope region index"));
        }
        let usage = match self.phase.as_ref() {
            Some(ScopePhase::Prepared(pm)) => pm.usage(self.region),
            Some(ScopePhase::Sealed(m)) => m.usage(self.region),
            None => return Err((MandrillStatus::Closed, "memory scope unavailable")),
        };
        usage.map_err(|e| (map_memory_status(e), "scope region usage query failed"))
    }

    fn alloc_buffer(&self, capacity: usize) -> BridgeResult<Buffer<'static>> {
        let res = match self.phase.as_ref() {
            Some(ScopePhase::Prepared(pm)) => pm.buffer(self.region, Bytes::new(capacity)),
            Some(ScopePhase::Sealed(m)) => m.buffer(self.region, Bytes::new(capacity)),
            None => return Err((MandrillStatus::Closed, "memory scope unavailable")),
        };
        res.map_err(|e| (map_memory_status(e), "scope buffer allocation refused"))
    }

    fn alloc_text(&self, capacity: usize) -> BridgeResult<Text<'static>> {
        let res = match self.phase.as_ref() {
            Some(ScopePhase::Prepared(pm)) => pm.text(self.region, Bytes::new(capacity)),
            Some(ScopePhase::Sealed(m)) => m.text(self.region, Bytes::new(capacity)),
            None => return Err((MandrillStatus::Closed, "memory scope unavailable")),
        };
        res.map_err(|e| (map_memory_status(e), "scope text allocation refused"))
    }

    const fn prepared(&self) -> BridgeResult<&PreparedMemory<'static>> {
        match self.phase.as_ref() {
            Some(ScopePhase::Prepared(pm)) => Ok(pm),
            Some(ScopePhase::Sealed(_)) | None => {
                Err((MandrillStatus::Closed, "scope already sealed; preparation refused"))
            }
        }
    }
}

enum BufferHandle {
    Unique(Buffer<'static>),
    PooledLease(BufferLease<'static>),
    Shared(SharedBuffer<'static>),
}

struct FramePayload<const N: usize> {
    len: usize,
    data: [u8; N],
}

#[derive(Clone, Copy)]
enum FrameTier {
    B64,
    B256,
    B1024,
    B4096,
}

impl FrameTier {
    fn select(frame_bytes: usize, frame_align: usize) -> BridgeResult<(Self, Layout)> {
        if frame_bytes == 0 || frame_bytes > MAX_MANAGED_FRAME_BYTES {
            return Err((
                MandrillStatus::InvalidConfig,
                "frame_bytes must be in 1..=4096",
            ));
        }
        let align = if frame_align == 0 {
            core::mem::align_of::<usize>()
        } else {
            frame_align
        };
        let requested = Layout::from_size_align(frame_bytes, align)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid frame layout"))?;
        let (tier, tier_layout) = if frame_bytes <= 64 {
            (Self::B64, Layout::new::<FramePayload<64>>())
        } else if frame_bytes <= 256 {
            (Self::B256, Layout::new::<FramePayload<256>>())
        } else if frame_bytes <= 1024 {
            (Self::B1024, Layout::new::<FramePayload<1024>>())
        } else {
            (Self::B4096, Layout::new::<FramePayload<4096>>())
        };
        let env = layout_envelope(&[tier_layout, requested])
            .map_err(|e| (map_memory_status(e), "frame layout envelope overflow"))?;
        Ok((tier, env))
    }

    fn reserve(self, pool: &FramePool<'static>) -> BridgeResult<ManagedFrame> {
        let map = |e| (map_memory_status(e), "FramePool reserve refused");
        match self {
            Self::B64 => pool
                .reserve::<FramePayload<64>>()
                .map(|r| ManagedFrame::B64(r.initialize(FramePayload { len: 0, data: [0; 64] })))
                .map_err(map),
            Self::B256 => pool
                .reserve::<FramePayload<256>>()
                .map(|r| ManagedFrame::B256(r.initialize(FramePayload { len: 0, data: [0; 256] })))
                .map_err(map),
            Self::B1024 => pool
                .reserve::<FramePayload<1024>>()
                .map(|r| {
                    ManagedFrame::B1024(r.initialize(FramePayload {
                        len: 0,
                        data: [0; 1024],
                    }))
                })
                .map_err(map),
            Self::B4096 => pool
                .reserve::<FramePayload<4096>>()
                .map(|r| {
                    ManagedFrame::B4096(r.initialize(FramePayload {
                        len: 0,
                        data: [0; 4096],
                    }))
                })
                .map_err(map),
        }
    }
}

enum ManagedFrame {
    B64(PinnedValue<'static, FramePayload<64>>),
    B256(PinnedValue<'static, FramePayload<256>>),
    B1024(PinnedValue<'static, FramePayload<1024>>),
    B4096(PinnedValue<'static, FramePayload<4096>>),
}

struct ManagedFrameEntry {
    max_payload: usize,
    frame: ManagedFrame,
}

impl ManagedFrameEntry {
    fn write(&mut self, bytes: &[u8]) -> BridgeResult<()> {
        if bytes.len() > self.max_payload {
            return Err((
                MandrillStatus::MemoryUnderbudget,
                "frame write exceeds configured frame_bytes",
            ));
        }
        let write_into = |len: &mut usize, dst: &mut [u8]| -> BridgeResult<()> {
            let target = dst
                .get_mut(..bytes.len())
                .ok_or((MandrillStatus::MemoryUnderbudget, "frame buffer too small"))?;
            target.copy_from_slice(bytes);
            *len = bytes.len();
            Ok(())
        };
        match &mut self.frame {
            ManagedFrame::B64(p) => {
                let inner = p.as_pin_mut().get_mut();
                write_into(&mut inner.len, &mut inner.data)
            }
            ManagedFrame::B256(p) => {
                let inner = p.as_pin_mut().get_mut();
                write_into(&mut inner.len, &mut inner.data)
            }
            ManagedFrame::B1024(p) => {
                let inner = p.as_pin_mut().get_mut();
                write_into(&mut inner.len, &mut inner.data)
            }
            ManagedFrame::B4096(p) => {
                let inner = p.as_pin_mut().get_mut();
                write_into(&mut inner.len, &mut inner.data)
            }
        }
    }

    fn as_slice(&self) -> &[u8] {
        match &self.frame {
            ManagedFrame::B64(p) => {
                let inner = p.as_pin_ref().get_ref();
                inner.data.get(..inner.len).unwrap_or(&[])
            }
            ManagedFrame::B256(p) => {
                let inner = p.as_pin_ref().get_ref();
                inner.data.get(..inner.len).unwrap_or(&[])
            }
            ManagedFrame::B1024(p) => {
                let inner = p.as_pin_ref().get_ref();
                inner.data.get(..inner.len).unwrap_or(&[])
            }
            ManagedFrame::B4096(p) => {
                let inner = p.as_pin_ref().get_ref();
                inner.data.get(..inner.len).unwrap_or(&[])
            }
        }
    }
}

struct ManagedFramePool {
    tier: FrameTier,
    max_payload: usize,
    pool: FramePool<'static>,
}

const fn map_native_refusal(refusal: NativeRefusal) -> (MandrillStatus, &'static str) {
    match refusal {
        NativeRefusal::Closed => (MandrillStatus::Closed, "NativeAllocationDomain closed"),
        NativeRefusal::Capacity | NativeRefusal::OwnerLimit => {
            (MandrillStatus::NoSlot, "NativeAllocationDomain slot exhausted")
        }
        NativeRefusal::Layout | NativeRefusal::Unsupported => {
            (MandrillStatus::InvalidConfig, "NativeAllocationDomain unsupported layout")
        }
        NativeRefusal::Busy => (MandrillStatus::Conflict, "NativeAllocationDomain busy"),
        NativeRefusal::Backing => (
            MandrillStatus::MemoryUnderbudget,
            "NativeAllocationDomain backing refused",
        ),
    }
}

/// Owned regional memory scopes, typed buffer/text/frame pools, and native domains.
pub struct MemoryPoolsState {
    env: Arc<MandrillRuntimeEnv>,
    alloc: RegionAllocator<'static>,
    cap: usize,
    next_id: AtomicU64,
    scopes: RegionalHandleTable<ManagedScope>,
    buffers: RegionalHandleTable<BufferHandle>,
    texts: RegionalHandleTable<Text<'static>>,
    slot_pools: RegionalHandleTable<SlotPool<'static, Buffer<'static>>>,
    frame_pools: RegionalHandleTable<ManagedFramePool>,
    frames: RegionalHandleTable<ManagedFrameEntry>,
    native_domains: RegionalHandleTable<NativeAllocationDomain>,
    native_allocs: RegionalHandleTable<NativeAllocation>,
}

impl MemoryPoolsState {
    #[must_use]
    pub const fn new(
        env: Arc<MandrillRuntimeEnv>,
        alloc: RegionAllocator<'static>,
        cap: usize,
    ) -> Self {
        Self {
            env,
            alloc,
            cap,
            next_id: AtomicU64::new(1),
            scopes: RegionalHandleTable::new(),
            buffers: RegionalHandleTable::new(),
            texts: RegionalHandleTable::new(),
            slot_pools: RegionalHandleTable::new(),
            frame_pools: RegionalHandleTable::new(),
            frames: RegionalHandleTable::new(),
            native_domains: RegionalHandleTable::new(),
            native_allocs: RegionalHandleTable::new(),
        }
    }

    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    fn insert_handle<V: 'static>(
        &self,
        table: &RegionalHandleTable<V>,
        id: u64,
        value: V,
        label: &'static str,
        on_reject: impl FnOnce(V),
    ) -> BridgeResult<()> {
        table
            .try_insert_in(&self.alloc, self.cap, id, value, label)
            .map(|_| ())
            .map_err(|(st, msg, rejected)| {
                on_reject(rejected);
                (st, msg)
            })
    }

    /// Release every managed allocation, pool, domain, and scope in leaf-to-root order.
    pub fn shutdown(&self) {
        self.native_allocs.clear_and_release();
        self.frames.clear_and_release();
        self.buffers.clear_and_release();
        self.texts.clear_and_release();
        self.native_domains.drain_each(|_, domain| {
            domain.close();
            drop(domain);
        });
        self.frame_pools.drain_each(|_, pool| {
            pool.pool.close();
            drop(pool);
        });
        self.slot_pools.drain_each(|_, pool| {
            pool.close();
            drop(pool);
        });
        self.scopes.drain_each(|_, mut scope| {
            let _ = scope.close();
            drop(scope);
        });
    }

    // -----------------------------------------------------------------------
    // Managed MemoryScope
    // -----------------------------------------------------------------------

    pub fn scope_create(
        &self,
        memory: &PreparedMemory<'static>,
        bytes: u64,
        memory_policy_raw: u32,
        alignment_raw: u64,
    ) -> BridgeResult<u64> {
        let policy = match memory_policy_raw {
            0 => MemoryPolicy::BoundedAllocation,
            1 => MemoryPolicy::PreparedReuse,
            _ => return Err((MandrillStatus::InvalidConfig, "invalid scope memory_policy")),
        };
        let align = if alignment_raw == 0 {
            BASE_ALIGNMENT
        } else {
            let a = usize::try_from(alignment_raw)
                .map_err(|_| (MandrillStatus::InvalidConfig, "scope alignment overflow"))?;
            if !a.is_power_of_two() || a < core::mem::align_of::<usize>() {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "scope alignment must be power-of-two",
                ));
            }
            a
        };
        let requested = usize::try_from(bytes)
            .map_err(|_| (MandrillStatus::InvalidConfig, "scope bytes overflow"))?;
        if requested == 0 {
            return Err((MandrillStatus::InvalidConfig, "scope bytes must be > 0"));
        }
        let prepared = match prepare_subregion_exact_bytes(
            memory,
            REGION_EVENT_RING,
            SCOPE_REGION_0,
            requested,
            align,
            policy,
            "MemoryScope preparation refused",
        ) {
            Ok(pm) => pm,
            Err(err) => {
                if matches!(err.0, MandrillStatus::MemoryUnderbudget | MandrillStatus::NoSlot) {
                    observe_partition_exhausted(
                        &self.env,
                        "event_ring",
                        requested,
                        memory.usage(REGION_EVENT_RING).ok(),
                    );
                }
                return Err(err);
            }
        };
        let id = self.alloc_id();
        let scope = ManagedScope {
            phase: Some(ScopePhase::Prepared(prepared)),
            region: SCOPE_REGION_0,
        };
        self.insert_handle(
            &self.scopes,
            id,
            scope,
            "memory scope table insert refused",
            |mut rejected| {
                let _ = rejected.close();
                drop(rejected);
            },
        )?;
        Ok(id)
    }

    pub fn scope_seal(&self, scope_id: u64) -> BridgeResult<()> {
        self.scopes
            .get_mut_with(&scope_id, ManagedScope::seal)
            .unwrap_or(Err((MandrillStatus::NotFound, "memory scope not found")))
    }

    pub fn scope_report(&self, scope_id: u64) -> BridgeResult<MandrillMemoryReportFull> {
        self.scopes
            .get_with(&scope_id, ManagedScope::report)
            .unwrap_or(Err((MandrillStatus::NotFound, "memory scope not found")))
    }

    pub fn scope_usage(&self, scope_id: u64, region_idx: u32) -> BridgeResult<MandrillRegionUsage> {
        let raw = self
            .scopes
            .get_with(&scope_id, |scope| scope.raw_usage(region_idx))
            .unwrap_or(Err((MandrillStatus::NotFound, "memory scope not found")))?;
        observe_region_usage(&self.env, "memory_scope", raw);
        Ok(memory_usage_to_abi(raw))
    }

    pub fn scope_close(&self, scope_id: u64) -> BridgeResult<()> {
        self.scopes
            .get_mut_with(&scope_id, ManagedScope::close)
            .unwrap_or(Err((MandrillStatus::NotFound, "memory scope not found")))
    }

    pub fn scope_destroy(&self, scope_id: u64) -> BridgeResult<()> {
        let removed = self.scopes.remove(&scope_id);
        removed.map_or(
            Err((MandrillStatus::NotFound, "memory scope not found")),
            |mut scope| {
                let _ = scope.close();
                drop(scope);
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // Regional Buffer / SharedBuffer / Text
    // -----------------------------------------------------------------------

    pub fn buffer_alloc(&self, scope_id: u64, capacity: usize) -> BridgeResult<u64> {
        if capacity == 0 {
            return Err((MandrillStatus::InvalidArg, "buffer capacity must be > 0"));
        }
        let buf = match self
            .scopes
            .get_with(&scope_id, |scope| {
                let res = scope.alloc_buffer(capacity);
                let usage = res.is_err().then(|| scope.raw_usage(0).ok()).flatten();
                (res, usage)
            }) {
            Some((Ok(b), _)) => b,
            Some((Err(err), usage)) => {
                if matches!(err.0, MandrillStatus::MemoryUnderbudget | MandrillStatus::NoSlot) {
                    observe_partition_exhausted(&self.env, "memory_scope", capacity, usage);
                }
                return Err(err);
            }
            None => return Err((MandrillStatus::NotFound, "memory scope not found")),
        };
        let id = self.alloc_id();
        self.insert_handle(
            &self.buffers,
            id,
            BufferHandle::Unique(buf),
            "buffer handle table insert refused",
            drop,
        )?;
        Ok(id)
    }

    pub fn buffer_write(&self, buf_id: u64, bytes: &[u8]) -> BridgeResult<()> {
        self.buffers
            .get_mut_with(&buf_id, |handle| {
                let target = match handle {
                    BufferHandle::Unique(b) => b,
                    BufferHandle::PooledLease(lease) => &mut **lease,
                    BufferHandle::Shared(_) => {
                        return Err((MandrillStatus::InvalidArg, "SharedBuffer is immutable"));
                    }
                };
                target.clear();
                target
                    .extend_from_slice(bytes)
                    .map_err(|e| (map_memory_status(e), "buffer write exceeds capacity"))
            })
            .unwrap_or(Err((MandrillStatus::NotFound, "buffer handle not found")))
    }

    pub fn buffer_read<R>(&self, buf_id: u64, f: impl FnOnce(&[u8]) -> R) -> BridgeResult<R> {
        self.buffers
            .get_with(&buf_id, |handle| {
                let slice = match handle {
                    BufferHandle::Unique(b) => b.as_slice(),
                    BufferHandle::PooledLease(lease) => lease.as_slice(),
                    BufferHandle::Shared(shared) => shared.as_slice(),
                };
                f(slice)
            })
            .ok_or((MandrillStatus::NotFound, "buffer handle not found"))
    }

    pub fn buffer_share(&self, buf_id: u64) -> BridgeResult<u64> {
        let is_pooled = self
            .buffers
            .get_with(&buf_id, |h| matches!(h, BufferHandle::PooledLease(_)))
            .ok_or((MandrillStatus::NotFound, "buffer handle not found"))?;
        if !is_pooled {
            return Err((
                MandrillStatus::InvalidArg,
                "only a SlotPool BufferLease can be converted to SharedBuffer",
            ));
        }
        let Some(removed) = self.buffers.remove(&buf_id) else {
            return Err((MandrillStatus::NotFound, "buffer handle not found"));
        };
        let BufferHandle::PooledLease(lease) = removed else {
            self.insert_handle(
                &self.buffers,
                buf_id,
                removed,
                "buffer handle table restore refused",
                drop,
            )?;
            return Err((
                MandrillStatus::InvalidArg,
                "only a SlotPool BufferLease can be converted to SharedBuffer",
            ));
        };
        let shared = lease.share();
        let new_id = self.alloc_id();
        self.insert_handle(
            &self.buffers,
            new_id,
            BufferHandle::Shared(shared),
            "buffer handle table insert refused",
            drop,
        )?;
        Ok(new_id)
    }

    pub fn buffer_share_clone(&self, shared_id: u64) -> BridgeResult<u64> {
        let cloned = self
            .buffers
            .get_with(&shared_id, |handle| match handle {
                BufferHandle::Shared(shared) => shared
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "SharedBuffer clone refused")),
                BufferHandle::Unique(_) | BufferHandle::PooledLease(_) => Err((
                    MandrillStatus::InvalidArg,
                    "handle is not a SharedBuffer",
                )),
            })
            .unwrap_or(Err((
                MandrillStatus::NotFound,
                "shared buffer handle not found",
            )))?;
        let new_id = self.alloc_id();
        self.insert_handle(
            &self.buffers,
            new_id,
            BufferHandle::Shared(cloned),
            "buffer handle table insert refused",
            drop,
        )?;
        Ok(new_id)
    }

    pub fn buffer_release(&self, buf_id: u64) -> BridgeResult<()> {
        if self.buffers.remove(&buf_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "buffer handle not found"))
        }
    }

    pub fn text_alloc(&self, scope_id: u64, capacity: usize) -> BridgeResult<u64> {
        if capacity == 0 {
            return Err((MandrillStatus::InvalidArg, "text capacity must be > 0"));
        }
        let text = match self
            .scopes
            .get_with(&scope_id, |scope| {
                let res = scope.alloc_text(capacity);
                let usage = res.is_err().then(|| scope.raw_usage(0).ok()).flatten();
                (res, usage)
            }) {
            Some((Ok(t), _)) => t,
            Some((Err(err), usage)) => {
                if matches!(err.0, MandrillStatus::MemoryUnderbudget | MandrillStatus::NoSlot) {
                    observe_partition_exhausted(&self.env, "memory_scope", capacity, usage);
                }
                return Err(err);
            }
            None => return Err((MandrillStatus::NotFound, "memory scope not found")),
        };
        let id = self.alloc_id();
        self.insert_handle(
            &self.texts,
            id,
            text,
            "text handle table insert refused",
            drop,
        )?;
        Ok(id)
    }

    pub fn text_push(&self, text_id: u64, s: &str) -> BridgeResult<()> {
        self.texts
            .get_mut_with(&text_id, |text| {
                text.try_push_str(s)
                    .map_err(|e| (map_memory_status(e), "text append exceeds capacity"))
            })
            .unwrap_or(Err((MandrillStatus::NotFound, "text handle not found")))
    }

    pub fn text_read<R>(&self, text_id: u64, f: impl FnOnce(&str) -> R) -> BridgeResult<R> {
        self.texts
            .get_with(&text_id, |text| f(text.as_str()))
            .ok_or((MandrillStatus::NotFound, "text handle not found"))
    }

    pub fn text_release(&self, text_id: u64) -> BridgeResult<()> {
        if self.texts.remove(&text_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "text handle not found"))
        }
    }

    // -----------------------------------------------------------------------
    // Regional SlotPool<Buffer<'static>>
    // -----------------------------------------------------------------------

    pub fn slot_pool_create(
        &self,
        scope_id: u64,
        count: usize,
        buf_bytes: usize,
    ) -> BridgeResult<u64> {
        if count == 0 || buf_bytes == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "slot_pool count and buf_bytes must be > 0",
            ));
        }
        let pool = self
            .scopes
            .get_with(&scope_id, |scope| {
                scope
                    .prepared()?
                    .buffers(scope.region, count, Bytes::new(buf_bytes))
                    .map_err(|e| (map_memory_status(e), "SlotPool<Buffer> preparation refused"))
            })
            .unwrap_or(Err((MandrillStatus::NotFound, "memory scope not found")))?;
        let id = self.alloc_id();
        self.insert_handle(
            &self.slot_pools,
            id,
            pool,
            "slot pool table insert refused",
            |rejected| {
                rejected.close();
                drop(rejected);
            },
        )?;
        Ok(id)
    }

    pub fn slot_pool_checkout(&self, pool_id: u64) -> BridgeResult<u64> {
        let lease = match self
            .slot_pools
            .get_with(&pool_id, |pool| {
                pool.try_checkout()
                    .map_err(|e| (map_memory_status(e), "SlotPool checkout refused"))
            })
            .unwrap_or(Err((MandrillStatus::NotFound, "slot pool not found"))) {
            Ok(l) => l,
            Err(err) => {
                if err.0 == MandrillStatus::NoSlot {
                    self.env.observe_run_frames_no_slot("slot_pool");
                }
                return Err(err);
            }
        };
        let buf_id = self.alloc_id();
        self.insert_handle(
            &self.buffers,
            buf_id,
            BufferHandle::PooledLease(lease),
            "buffer handle table insert refused",
            drop,
        )?;
        Ok(buf_id)
    }

    pub fn slot_pool_usage(&self, pool_id: u64) -> BridgeResult<MandrillSlotPoolUsage> {
        self.slot_pools
            .get_with(&pool_id, |pool| slot_pool_usage_to_abi(pool.usage()))
            .ok_or((MandrillStatus::NotFound, "slot pool not found"))
    }

    pub fn slot_pool_close(&self, pool_id: u64) -> BridgeResult<()> {
        self.slot_pools
            .get_with(&pool_id, SlotPool::close)
            .ok_or((MandrillStatus::NotFound, "slot pool not found"))
    }

    pub fn slot_pool_destroy(&self, pool_id: u64) -> BridgeResult<()> {
        let removed = self.slot_pools.remove(&pool_id);
        removed.map_or(
            Err((MandrillStatus::NotFound, "slot pool not found")),
            |pool| {
                pool.close();
                drop(pool);
                Ok(())
            },
        )
    }

    // -----------------------------------------------------------------------
    // Regional FramePool<'static>
    // -----------------------------------------------------------------------

    pub fn frame_pool_create(
        &self,
        scope_id: u64,
        count: usize,
        frame_bytes: usize,
        frame_align: usize,
    ) -> BridgeResult<u64> {
        if count == 0 {
            return Err((MandrillStatus::InvalidConfig, "frame_pool count must be > 0"));
        }
        let (tier, layout) = FrameTier::select(frame_bytes, frame_align)?;
        let pool = self
            .scopes
            .get_with(&scope_id, |scope| {
                scope
                    .prepared()?
                    .frames(scope.region, count, layout)
                    .map_err(|e| (map_memory_status(e), "FramePool preparation refused"))
            })
            .unwrap_or(Err((MandrillStatus::NotFound, "memory scope not found")))?;
        let id = self.alloc_id();
        self.insert_handle(
            &self.frame_pools,
            id,
            ManagedFramePool {
                tier,
                max_payload: frame_bytes,
                pool,
            },
            "frame pool table insert refused",
            |rejected| {
                rejected.pool.close();
                drop(rejected);
            },
        )?;
        Ok(id)
    }

    pub fn frame_pool_reserve(&self, pool_id: u64) -> BridgeResult<u64> {
        let entry = match self
            .frame_pools
            .get_with(&pool_id, |pool| {
                let frame = pool.tier.reserve(&pool.pool)?;
                Ok(ManagedFrameEntry {
                    max_payload: pool.max_payload,
                    frame,
                })
            })
            .unwrap_or(Err((MandrillStatus::NotFound, "frame pool not found"))) {
            Ok(e) => e,
            Err(err) => {
                if err.0 == MandrillStatus::NoSlot {
                    self.env.observe_run_frames_no_slot("frame_pool");
                }
                return Err(err);
            }
        };
        let frame_id = self.alloc_id();
        self.insert_handle(
            &self.frames,
            frame_id,
            entry,
            "frame handle table insert refused",
            drop,
        )?;
        Ok(frame_id)
    }

    pub fn frame_write(&self, frame_id: u64, bytes: &[u8]) -> BridgeResult<()> {
        self.frames
            .get_mut_with(&frame_id, |entry| entry.write(bytes))
            .unwrap_or(Err((MandrillStatus::NotFound, "frame handle not found")))
    }

    pub fn frame_read<R>(&self, frame_id: u64, f: impl FnOnce(&[u8]) -> R) -> BridgeResult<R> {
        self.frames
            .get_with(&frame_id, |entry| f(entry.as_slice()))
            .ok_or((MandrillStatus::NotFound, "frame handle not found"))
    }

    pub fn frame_release(&self, frame_id: u64) -> BridgeResult<()> {
        if self.frames.remove(&frame_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "frame handle not found"))
        }
    }

    pub fn frame_pool_usage(&self, pool_id: u64) -> BridgeResult<MandrillSlotPoolUsage> {
        self.frame_pools
            .get_with(&pool_id, |pool| slot_pool_usage_to_abi(pool.pool.usage()))
            .ok_or((MandrillStatus::NotFound, "frame pool not found"))
    }

    pub fn frame_pool_close(&self, pool_id: u64) -> BridgeResult<()> {
        self.frame_pools
            .get_with(&pool_id, |pool| pool.pool.close())
            .ok_or((MandrillStatus::NotFound, "frame pool not found"))
    }

    pub fn frame_pool_destroy(&self, pool_id: u64) -> BridgeResult<()> {
        let removed = self.frame_pools.remove(&pool_id);
        match removed {
            Some(pool) => {
                pool.pool.close();
                drop(pool);
                Ok(())
            }
            None => Err((MandrillStatus::NotFound, "frame pool not found")),
        }
    }

    // -----------------------------------------------------------------------
    // Regional NativeAllocationDomain
    // -----------------------------------------------------------------------

    pub fn native_domain_create(
        &self,
        scope_id: u64,
        class_bytes: usize,
        class_align: usize,
        slots: usize,
    ) -> BridgeResult<u64> {
        if class_bytes == 0 || slots == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "native domain class_bytes and slots must be > 0",
            ));
        }
        let align = if class_align == 0 {
            core::mem::align_of::<usize>()
        } else {
            class_align
        };
        let layout = Layout::from_size_align(class_bytes, align)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid native domain class layout"))?;
        let domain = self
            .scopes
            .get_with(&scope_id, |scope| {
                let classes = [NativeAllocationClass {
                    region: scope.region,
                    layout,
                    slots,
                }];
                NativeAllocationDomain::prepare(scope.prepared()?, scope.region, &classes)
                    .map_err(|e| (map_memory_status(e), "NativeAllocationDomain preparation refused"))
            })
            .unwrap_or(Err((MandrillStatus::NotFound, "memory scope not found")))?;
        let id = self.alloc_id();
        self.insert_handle(
            &self.native_domains,
            id,
            domain,
            "native domain table insert refused",
            |rejected| {
                rejected.close();
                drop(rejected);
            },
        )?;
        Ok(id)
    }

    pub fn native_domain_alloc(
        &self,
        domain_id: u64,
        bytes: usize,
        align: usize,
    ) -> BridgeResult<u64> {
        if bytes == 0 {
            return Err((MandrillStatus::InvalidArg, "native allocation bytes must be > 0"));
        }
        let eff_align = if align == 0 { 1 } else { align };
        let layout = Layout::from_size_align(bytes, eff_align)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid native allocation layout"))?;
        let alloc = match self
            .native_domains
            .get_with(&domain_id, |domain| {
                domain.try_allocate(layout).map_err(map_native_refusal)
            })
            .unwrap_or(Err((
                MandrillStatus::NotFound,
                "native allocation domain not found",
            ))) {
            Ok(a) => a,
            Err(err) => {
                if matches!(err.0, MandrillStatus::MemoryUnderbudget | MandrillStatus::NoSlot) {
                    observe_partition_exhausted(&self.env, "native_domain", bytes, None);
                }
                return Err(err);
            }
        };
        let id = self.alloc_id();
        self.insert_handle(
            &self.native_allocs,
            id,
            alloc,
            "native allocation table insert refused",
            drop,
        )?;
        Ok(id)
    }

    pub fn native_alloc_write(&self, alloc_id: u64, bytes: &[u8]) -> BridgeResult<()> {
        self.native_allocs
            .get_mut_with(&alloc_id, |alloc| {
                let dst = alloc.as_mut_slice();
                let target = dst.get_mut(..bytes.len()).ok_or((
                    MandrillStatus::MemoryUnderbudget,
                    "native allocation write exceeds layout size",
                ))?;
                target.copy_from_slice(bytes);
                Ok(())
            })
            .unwrap_or(Err((
                MandrillStatus::NotFound,
                "native allocation handle not found",
            )))
    }

    pub fn native_alloc_read<R>(&self, alloc_id: u64, f: impl FnOnce(&[u8]) -> R) -> BridgeResult<R> {
        self.native_allocs
            .get_with(&alloc_id, |alloc| f(alloc.as_slice()))
            .ok_or((
                MandrillStatus::NotFound,
                "native allocation handle not found",
            ))
    }

    pub fn native_alloc_release(&self, alloc_id: u64) -> BridgeResult<()> {
        if self.native_allocs.remove(&alloc_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "native allocation handle not found"))
        }
    }

    pub fn native_domain_close(&self, domain_id: u64) -> BridgeResult<()> {
        self.native_domains
            .get_with(&domain_id, NativeAllocationDomain::close)
            .ok_or((
                MandrillStatus::NotFound,
                "native allocation domain not found",
            ))
    }

    pub fn native_domain_destroy(&self, domain_id: u64) -> BridgeResult<()> {
        let removed = self.native_domains.remove(&domain_id);
        removed.map_or(
            Err((
                MandrillStatus::NotFound,
                "native allocation domain not found",
            )),
            |domain| {
                domain.close();
                drop(domain);
                Ok(())
            },
        )
    }
}
