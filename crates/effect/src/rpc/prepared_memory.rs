//! Prepared ownership of an admitted unary RPC exchange.

use super::RpcCallId;
use crate::memory::{
    Buffer, Bytes, MemoryError, PreparedMemory, RegionId, SlotId, SlotLease, SlotPool,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// Physical pending-call and contiguous frame limits for the selected transport.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PreparedRpcCapacity {
    /// Simultaneous admitted exchanges, including encoding, transport and decoding.
    pub exchanges: NonZeroUsize,
    /// Complete encoded request frame bytes per exchange, including its header.
    pub request: Bytes,
    /// Complete encoded response frame bytes per exchange, including its header.
    pub response: Bytes,
}

/// Request and response byte buffers reused together for one admitted exchange.
struct ExchangeSlot {
    /// Contiguous encoded request frame backing.
    request: Buffer<'static>,
    /// Contiguous encoded response frame backing.
    response: Buffer<'static>,
}

/// Startup storage for pending calls and their request and response frames.
/// Wire codec and transport reservations form separate parts of call admission.
pub struct PreparedRpcMemory {
    /// Pool admitting request and response ownership atomically.
    slots: SlotPool<'static, ExchangeSlot>,
}

impl PreparedRpcMemory {
    /// Slot records and actual frame payload bytes. Allocator metadata and
    /// alignment are additional. The caller supplies the call ID's text owner.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested backing cannot be represented.
    pub fn storage_bytes(capacity: PreparedRpcCapacity) -> Result<Bytes, MemoryError> {
        let exchanges = capacity.exchanges.get();
        let request =
            Layout::array::<u8>(capacity.request.get()).map_err(|_| MemoryError::InvalidLayout)?;
        let response =
            Layout::array::<u8>(capacity.response.get()).map_err(|_| MemoryError::InvalidLayout)?;
        let frames = Bytes::new(request.size())
            .checked_add(Bytes::new(response.size()))?
            .checked_mul(exchanges)?;
        SlotPool::<ExchangeSlot>::storage_bytes(exchanges)?.checked_add(frames)
    }

    /// Provision every pending record and its byte backing before execution.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, or allocation refusal while preparing the selected backing.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedRpcCapacity,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(capacity)?;
        Ok(Self {
            slots: memory.slots(region, capacity.exchanges.get(), |_| {
                Ok(ExchangeSlot {
                    request: memory.buffer(region, capacity.request)?,
                    response: memory.buffer(region, capacity.response)?,
                })
            })?,
        })
    }

    /// Share the same physical exchange budget.
    ///
    /// # Errors
    /// Returns the actual ownership refusal if the existing regional controls cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slots: self.slots.try_clone()?,
        })
    }

    /// Claim the pending record and both complete frame buffers together.
    /// Refusal creates no waiter and invokes no producer or transport.
    ///
    /// # Errors
    /// Returns actual closed, busy, exhausted exchange capacity, or ownership refusal before dispatch.
    pub fn try_admit(&self, call: RpcCallId) -> Result<PreparedRpcExchange, MemoryError> {
        let slot = self.slots.try_checkout()?;
        Ok(PreparedRpcExchange { call, slot })
    }

    /// Check pool provenance and the generation-aware identity of a returned exchange.
    pub(crate) fn matches_exchange(&self, id: SlotId, exchange: &PreparedRpcExchange) -> bool {
        exchange.slot.belongs_to(&self.slots) && exchange.id() == id
    }
}

/// The affine pending call and its two actual frame buffers. A channel can
/// move this owner into its admitted work and return it after settlement.
pub struct PreparedRpcExchange {
    call: RpcCallId,
    slot: SlotLease<'static, ExchangeSlot>,
}

impl PreparedRpcExchange {
    /// Read the generation-aware slot identity used for transport ownership checks.
    pub(crate) const fn id(&self) -> SlotId {
        self.slot.id()
    }

    /// Borrow the correlation identity retained with this exchange.
    #[must_use]
    pub const fn call(&self) -> &RpcCallId {
        &self.call
    }

    #[must_use]
    /// Borrow the encoded request bytes currently initialized in the exchange.
    pub fn request(&self) -> &[u8] {
        self.slot.request.as_slice()
    }

    /// The physical request frame bound, including its header.
    #[must_use]
    pub fn request_capacity(&self) -> Bytes {
        self.slot.request.capacity()
    }

    /// Borrow request backing for the admitted request encoder.
    pub(super) fn request_mut(&mut self) -> &mut Buffer<'static> {
        &mut self.slot.request
    }

    #[must_use]
    /// Borrow the response bytes initialized by the transport.
    pub fn response(&self) -> &[u8] {
        self.slot.response.as_slice()
    }

    /// Borrow response backing for transport or server encoding.
    pub(super) fn response_mut(&mut self) -> &mut Buffer<'static> {
        &mut self.slot.response
    }

    /// Append received bytes to the admitted response without moving its backing.
    ///
    /// # Errors
    /// Returns actual response byte-capacity or arithmetic refusal without partially appending input.
    pub fn append_response(&mut self, bytes: &[u8]) -> Result<(), MemoryError> {
        self.slot.response.extend_from_slice(bytes)
    }

    /// The physical response frame bound, including its header.
    #[must_use]
    pub fn response_capacity(&self) -> Bytes {
        self.slot.response.capacity()
    }
}

impl Drop for PreparedRpcExchange {
    fn drop(&mut self) {
        // Clear visible bytes before fields retire the call, then return the slot.
        self.slot.request.clear();
        self.slot.response.clear();
    }
}
