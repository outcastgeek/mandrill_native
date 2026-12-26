//! Managed CL-usable regional memory scopes (`BoundedAllocation` / `PreparedReuse`),
//! `Buffer` / `SharedBuffer` / `Text` leases, `SlotPool<Buffer>`, `FramePool`,
//! and `NativeAllocationDomain` standing strictly on `crates/effect::memory`.

use crate::abi::{
    MandrillMemoryReportFull, MandrillRegionUsage, MandrillSlotPoolUsage, MandrillStatus,
};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{
    BASE_ALIGNMENT, align_up_usize, memory_report_to_abi, memory_usage_to_abi, root_control_bytes,
    slot_pool_usage_to_abi,
};
use effect::memory::{
    Buffer, BufferLease, Bytes, FramePool, Memory, MemoryPlan, MemoryPolicy, MetadataLock,
    NativeAllocation, NativeAllocationClass, NativeAllocationDomain, NativeDomain as _,
    NativeRefusal, Partition, PinnedValue, PreparedMemory, RegionId, SharedBuffer, SlotPool, Text,
};
use effect_server::partition_demand::layout_envelope;
use std::alloc::{Layout, System};
use std::collections::BTreeMap;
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

    fn usage(&self, region_idx: u32) -> BridgeResult<MandrillRegionUsage> {
        if region_idx != 0 {
            return Err((MandrillStatus::NotFound, "unknown scope region index"));
        }
        let usage = match self.phase.as_ref() {
            Some(ScopePhase::Prepared(pm)) => pm.usage(self.region),
            Some(ScopePhase::Sealed(m)) => m.usage(self.region),
            None => return Err((MandrillStatus::Closed, "memory scope unavailable")),
        };
        usage
            .map(memory_usage_to_abi)
            .map_err(|e| (map_memory_status(e), "scope region usage query failed"))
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
    next_id: AtomicU64,
    scopes: MetadataLock<BTreeMap<u64, ManagedScope>>,
    buffers: MetadataLock<BTreeMap<u64, BufferHandle>>,
    texts: MetadataLock<BTreeMap<u64, Text<'static>>>,
    slot_pools: MetadataLock<BTreeMap<u64, SlotPool<'static, Buffer<'static>>>>,
    frame_pools: MetadataLock<BTreeMap<u64, ManagedFramePool>>,
    frames: MetadataLock<BTreeMap<u64, ManagedFrameEntry>>,
    native_domains: MetadataLock<BTreeMap<u64, NativeAllocationDomain>>,
    native_allocs: MetadataLock<BTreeMap<u64, NativeAllocation>>,
}

impl MemoryPoolsState {
    #[must_use]
    pub const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            scopes: MetadataLock::new(BTreeMap::new()),
            buffers: MetadataLock::new(BTreeMap::new()),
            texts: MetadataLock::new(BTreeMap::new()),
            slot_pools: MetadataLock::new(BTreeMap::new()),
            frame_pools: MetadataLock::new(BTreeMap::new()),
            frames: MetadataLock::new(BTreeMap::new()),
            native_domains: MetadataLock::new(BTreeMap::new()),
            native_allocs: MetadataLock::new(BTreeMap::new()),
        }
    }

    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// Release every managed allocation, pool, domain, and scope in leaf-to-root order.
    pub fn shutdown(&self) {
        self.native_allocs.with(BTreeMap::clear);
        self.frames.with(BTreeMap::clear);
        self.buffers.with(BTreeMap::clear);
        self.texts.with(BTreeMap::clear);
        self.native_domains.with(|m| {
            for domain in m.values() {
                domain.close();
            }
            m.clear();
        });
        self.frame_pools.with(|m| {
            for pool in m.values() {
                pool.pool.close();
            }
            m.clear();
        });
        self.slot_pools.with(|m| {
            for pool in m.values() {
                pool.close();
            }
            m.clear();
        });
        self.scopes.with(|m| {
            for scope in m.values_mut() {
                let _ = scope.close();
            }
            m.clear();
        });
    }

    // -----------------------------------------------------------------------
    // Managed MemoryScope
    // -----------------------------------------------------------------------

    pub fn scope_create(
        &self,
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
        let map_mem = |e| (map_memory_status(e), "MemoryScope preparation refused");
        let part_cap = align_up_usize(requested, align).map_err(map_mem)?;
        let ctrl = root_control_bytes(1, align).map_err(map_mem)?;
        let total = ctrl
            .checked_add(part_cap)
            .and_then(|n| align_up_usize(n, align).ok())
            .ok_or((MandrillStatus::InvalidConfig, "scope total bytes overflow"))?;
        let partitions = [Partition {
            id: SCOPE_REGION_0,
            capacity: Bytes::new(part_cap),
        }];
        let prepared = MemoryPlan::new(Bytes::new(total), &partitions)
            .and_then(|p| p.policy(policy).alignment(align))
            .and_then(|p| p.prepare_in(System))
            .map_err(map_mem)?;
        let id = self.alloc_id();
        self.scopes.with(|m| {
            let _ = m.insert(
                id,
                ManagedScope {
                    phase: Some(ScopePhase::Prepared(prepared)),
                    region: SCOPE_REGION_0,
                },
            );
        });
        Ok(id)
    }

    pub fn scope_seal(&self, scope_id: u64) -> BridgeResult<()> {
        self.scopes.with(|m| {
            let scope = m
                .get_mut(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            scope.seal()
        })
    }

    pub fn scope_report(&self, scope_id: u64) -> BridgeResult<MandrillMemoryReportFull> {
        self.scopes.with(|m| {
            let scope = m
                .get(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            scope.report()
        })
    }

    pub fn scope_usage(&self, scope_id: u64, region_idx: u32) -> BridgeResult<MandrillRegionUsage> {
        self.scopes.with(|m| {
            let scope = m
                .get(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            scope.usage(region_idx)
        })
    }

    pub fn scope_close(&self, scope_id: u64) -> BridgeResult<()> {
        self.scopes.with(|m| {
            let scope = m
                .get_mut(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            scope.close()
        })
    }

    pub fn scope_destroy(&self, scope_id: u64) -> BridgeResult<()> {
        let removed = self.scopes.with(|m| m.remove(&scope_id));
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
        let buf = self.scopes.with(|m| {
            let scope = m
                .get(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            scope.alloc_buffer(capacity)
        })?;
        let id = self.alloc_id();
        self.buffers.with(|m| {
            let _ = m.insert(id, BufferHandle::Unique(buf));
        });
        Ok(id)
    }

    pub fn buffer_write(&self, buf_id: u64, bytes: &[u8]) -> BridgeResult<()> {
        self.buffers.with(|m| {
            let handle = m
                .get_mut(&buf_id)
                .ok_or((MandrillStatus::NotFound, "buffer handle not found"))?;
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
    }

    pub fn buffer_read<R>(&self, buf_id: u64, f: impl FnOnce(&[u8]) -> R) -> BridgeResult<R> {
        self.buffers.with(|m| {
            let handle = m
                .get(&buf_id)
                .ok_or((MandrillStatus::NotFound, "buffer handle not found"))?;
            let slice = match handle {
                BufferHandle::Unique(b) => b.as_slice(),
                BufferHandle::PooledLease(lease) => lease.as_slice(),
                BufferHandle::Shared(shared) => shared.as_slice(),
            };
            Ok(f(slice))
        })
    }

    pub fn buffer_share(&self, buf_id: u64) -> BridgeResult<u64> {
        let shared = self.buffers.with(|m| {
            let is_pooled = matches!(m.get(&buf_id), Some(BufferHandle::PooledLease(_)));
            if !is_pooled {
                return if m.contains_key(&buf_id) {
                    Err((
                        MandrillStatus::InvalidArg,
                        "only a SlotPool BufferLease can be converted to SharedBuffer",
                    ))
                } else {
                    Err((MandrillStatus::NotFound, "buffer handle not found"))
                };
            }
            let Some(BufferHandle::PooledLease(lease)) = m.remove(&buf_id) else {
                return Err((MandrillStatus::NotFound, "buffer handle not found"));
            };
            Ok(lease.share())
        })?;
        let new_id = self.alloc_id();
        self.buffers.with(|m| {
            let _ = m.insert(new_id, BufferHandle::Shared(shared));
        });
        Ok(new_id)
    }

    pub fn buffer_share_clone(&self, shared_id: u64) -> BridgeResult<u64> {
        let cloned = self.buffers.with(|m| {
            let handle = m
                .get(&shared_id)
                .ok_or((MandrillStatus::NotFound, "shared buffer handle not found"))?;
            match handle {
                BufferHandle::Shared(shared) => shared
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "SharedBuffer clone refused")),
                BufferHandle::Unique(_) | BufferHandle::PooledLease(_) => Err((
                    MandrillStatus::InvalidArg,
                    "handle is not a SharedBuffer",
                )),
            }
        })?;
        let new_id = self.alloc_id();
        self.buffers.with(|m| {
            let _ = m.insert(new_id, BufferHandle::Shared(cloned));
        });
        Ok(new_id)
    }

    pub fn buffer_release(&self, buf_id: u64) -> BridgeResult<()> {
        let existed = self.buffers.with(|m| m.remove(&buf_id).is_some());
        if existed {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "buffer handle not found"))
        }
    }

    pub fn text_alloc(&self, scope_id: u64, capacity: usize) -> BridgeResult<u64> {
        if capacity == 0 {
            return Err((MandrillStatus::InvalidArg, "text capacity must be > 0"));
        }
        let text = self.scopes.with(|m| {
            let scope = m
                .get(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            scope.alloc_text(capacity)
        })?;
        let id = self.alloc_id();
        self.texts.with(|m| {
            let _ = m.insert(id, text);
        });
        Ok(id)
    }

    pub fn text_push(&self, text_id: u64, s: &str) -> BridgeResult<()> {
        self.texts.with(|m| {
            let text = m
                .get_mut(&text_id)
                .ok_or((MandrillStatus::NotFound, "text handle not found"))?;
            text.try_push_str(s)
                .map_err(|e| (map_memory_status(e), "text append exceeds capacity"))
        })
    }

    pub fn text_read<R>(&self, text_id: u64, f: impl FnOnce(&str) -> R) -> BridgeResult<R> {
        self.texts.with(|m| {
            let text = m
                .get(&text_id)
                .ok_or((MandrillStatus::NotFound, "text handle not found"))?;
            Ok(f(text.as_str()))
        })
    }

    pub fn text_release(&self, text_id: u64) -> BridgeResult<()> {
        let existed = self.texts.with(|m| m.remove(&text_id).is_some());
        if existed {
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
        let pool = self.scopes.with(|m| {
            let scope = m
                .get(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            scope
                .prepared()?
                .buffers(scope.region, count, Bytes::new(buf_bytes))
                .map_err(|e| (map_memory_status(e), "SlotPool<Buffer> preparation refused"))
        })?;
        let id = self.alloc_id();
        self.slot_pools.with(|m| {
            let _ = m.insert(id, pool);
        });
        Ok(id)
    }

    pub fn slot_pool_checkout(&self, pool_id: u64) -> BridgeResult<u64> {
        let lease = self.slot_pools.with(|m| {
            let pool = m
                .get(&pool_id)
                .ok_or((MandrillStatus::NotFound, "slot pool not found"))?;
            pool.try_checkout()
                .map_err(|e| (map_memory_status(e), "SlotPool checkout refused"))
        })?;
        let buf_id = self.alloc_id();
        self.buffers.with(|m| {
            let _ = m.insert(buf_id, BufferHandle::PooledLease(lease));
        });
        Ok(buf_id)
    }

    pub fn slot_pool_usage(&self, pool_id: u64) -> BridgeResult<MandrillSlotPoolUsage> {
        self.slot_pools.with(|m| {
            let pool = m
                .get(&pool_id)
                .ok_or((MandrillStatus::NotFound, "slot pool not found"))?;
            Ok(slot_pool_usage_to_abi(pool.usage()))
        })
    }

    pub fn slot_pool_close(&self, pool_id: u64) -> BridgeResult<()> {
        self.slot_pools.with(|m| {
            let pool = m
                .get(&pool_id)
                .ok_or((MandrillStatus::NotFound, "slot pool not found"))?;
            pool.close();
            Ok(())
        })
    }

    pub fn slot_pool_destroy(&self, pool_id: u64) -> BridgeResult<()> {
        let removed = self.slot_pools.with(|m| m.remove(&pool_id));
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
        let pool = self.scopes.with(|m| {
            let scope = m
                .get(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            scope
                .prepared()?
                .frames(scope.region, count, layout)
                .map_err(|e| (map_memory_status(e), "FramePool preparation refused"))
        })?;
        let id = self.alloc_id();
        self.frame_pools.with(|m| {
            let _ = m.insert(
                id,
                ManagedFramePool {
                    tier,
                    max_payload: frame_bytes,
                    pool,
                },
            );
        });
        Ok(id)
    }

    pub fn frame_pool_reserve(&self, pool_id: u64) -> BridgeResult<u64> {
        let entry = self.frame_pools.with(|m| {
            let pool = m
                .get(&pool_id)
                .ok_or((MandrillStatus::NotFound, "frame pool not found"))?;
            let frame = pool.tier.reserve(&pool.pool)?;
            Ok(ManagedFrameEntry {
                max_payload: pool.max_payload,
                frame,
            })
        })?;
        let frame_id = self.alloc_id();
        self.frames.with(|m| {
            let _ = m.insert(frame_id, entry);
        });
        Ok(frame_id)
    }

    pub fn frame_write(&self, frame_id: u64, bytes: &[u8]) -> BridgeResult<()> {
        self.frames.with(|m| {
            let entry = m
                .get_mut(&frame_id)
                .ok_or((MandrillStatus::NotFound, "frame handle not found"))?;
            entry.write(bytes)
        })
    }

    pub fn frame_read<R>(&self, frame_id: u64, f: impl FnOnce(&[u8]) -> R) -> BridgeResult<R> {
        self.frames.with(|m| {
            let entry = m
                .get(&frame_id)
                .ok_or((MandrillStatus::NotFound, "frame handle not found"))?;
            Ok(f(entry.as_slice()))
        })
    }

    pub fn frame_release(&self, frame_id: u64) -> BridgeResult<()> {
        let existed = self.frames.with(|m| m.remove(&frame_id).is_some());
        if existed {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "frame handle not found"))
        }
    }

    pub fn frame_pool_usage(&self, pool_id: u64) -> BridgeResult<MandrillSlotPoolUsage> {
        self.frame_pools.with(|m| {
            let pool = m
                .get(&pool_id)
                .ok_or((MandrillStatus::NotFound, "frame pool not found"))?;
            Ok(slot_pool_usage_to_abi(pool.pool.usage()))
        })
    }

    pub fn frame_pool_close(&self, pool_id: u64) -> BridgeResult<()> {
        self.frame_pools.with(|m| {
            let pool = m
                .get(&pool_id)
                .ok_or((MandrillStatus::NotFound, "frame pool not found"))?;
            pool.pool.close();
            Ok(())
        })
    }

    pub fn frame_pool_destroy(&self, pool_id: u64) -> BridgeResult<()> {
        let removed = self.frame_pools.with(|m| m.remove(&pool_id));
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
        let domain = self.scopes.with(|m| {
            let scope = m
                .get(&scope_id)
                .ok_or((MandrillStatus::NotFound, "memory scope not found"))?;
            let classes = [NativeAllocationClass {
                region: scope.region,
                layout,
                slots,
            }];
            NativeAllocationDomain::prepare(scope.prepared()?, scope.region, &classes)
                .map_err(|e| (map_memory_status(e), "NativeAllocationDomain preparation refused"))
        })?;
        let id = self.alloc_id();
        self.native_domains.with(|m| {
            let _ = m.insert(id, domain);
        });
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
        let alloc = self.native_domains.with(|m| {
            let domain = m
                .get(&domain_id)
                .ok_or((MandrillStatus::NotFound, "native allocation domain not found"))?;
            domain.try_allocate(layout).map_err(map_native_refusal)
        })?;
        let id = self.alloc_id();
        self.native_allocs.with(|m| {
            let _ = m.insert(id, alloc);
        });
        Ok(id)
    }

    pub fn native_alloc_write(&self, alloc_id: u64, bytes: &[u8]) -> BridgeResult<()> {
        self.native_allocs.with(|m| {
            let alloc = m
                .get_mut(&alloc_id)
                .ok_or((MandrillStatus::NotFound, "native allocation handle not found"))?;
            let dst = alloc.as_mut_slice();
            let target = dst.get_mut(..bytes.len()).ok_or((
                MandrillStatus::MemoryUnderbudget,
                "native allocation write exceeds layout size",
            ))?;
            target.copy_from_slice(bytes);
            Ok(())
        })
    }

    pub fn native_alloc_read<R>(&self, alloc_id: u64, f: impl FnOnce(&[u8]) -> R) -> BridgeResult<R> {
        self.native_allocs.with(|m| {
            let alloc = m
                .get(&alloc_id)
                .ok_or((MandrillStatus::NotFound, "native allocation handle not found"))?;
            Ok(f(alloc.as_slice()))
        })
    }

    pub fn native_alloc_release(&self, alloc_id: u64) -> BridgeResult<()> {
        let existed = self.native_allocs.with(|m| m.remove(&alloc_id).is_some());
        if existed {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "native allocation handle not found"))
        }
    }

    pub fn native_domain_close(&self, domain_id: u64) -> BridgeResult<()> {
        self.native_domains.with(|m| {
            let domain = m
                .get(&domain_id)
                .ok_or((MandrillStatus::NotFound, "native allocation domain not found"))?;
            domain.close();
            Ok(())
        })
    }

    pub fn native_domain_destroy(&self, domain_id: u64) -> BridgeResult<()> {
        let removed = self.native_domains.with(|m| m.remove(&domain_id));
        removed.map_or(
            Err((MandrillStatus::NotFound, "native allocation domain not found")),
            |domain| {
                domain.close();
                drop(domain);
                Ok(())
            },
        )
    }
}
