//! Consume three order-status messages over a checked, scope-owned phone socket.
//!
//! Run: `cargo +1.100.0 run -p effect --example phone_order_status`.
//! Use `-- --accepted` to consume the same customer feed on an already accepted socket.
//! Each run follows only one connection: accepted, preparing, ready, then one
//! graceful close and native disposal. The in-process transport supplies the feed;
//! the recipe owns customer messages, bounds and cleanup, without a network service.

#[path = "support/program_memory.rs"]
mod program_memory;

use effect::{effect_die, effect_from_result};
pub mod cafe_support;
use cafe_support::Cafe;
use cafe_support::transport::{PhoneSocket, PhoneTransport};
use effect::websocket::{
    WebSocketConnectOptions, WebSocketConnection, WebSocketError, WebSocketLimits,
    WebSocketMessage, WebSocketReceive,
};
use effect::{
    Effect, Exit, ResourceValue, Stream, effect, effect_socket, effect_stream_for_each, stream,
};
use std::num::NonZeroUsize;
use std::{sync::Arc, time::Duration};

type PhoneStorage = effect::EffectConstruction<Phone, WebSocketError>;

/// Await the customer's feed, then finish its close handshake before releasing ownership.
fn read_phone(
    connection: ResourceValue<WebSocketConnection>,
    storage: Arc<PhoneStorage>,
    owner: Arc<Phone>,
) -> Effect<(), WebSocketError, Phone> {
    let run_storage = Arc::clone(&storage);
    effect! {
        storage: &storage;
        let storage = Arc::clone(&run_storage);
        let owner=owner.clone();
        let connection=connection.try_clone();
        let connection=effect_from_result! {once;result: connection.map_err(WebSocketError::Memory),}?;
        let feed=effect_from_result! {once;result: connection.try_clone().map_err(WebSocketError::Memory),}?;
        effect_stream_for_each! {
            storage: &storage,
            execution: &owner.execution,
            stream: messages(feed, storage.clone(), owner.clone()),
            body: |message: effect::WebSocketText| {
                let write = effect::effect_sync! {
                    once; body: move || {
                        use std::io::Write;
                        writeln!(std::io::stdout().lock(), "Ticket 104: {message}.")
                    },
                };
                effect! {
                    bind; program: write,
                    body: |written| match written {
                        Ok(()) => effect::effect_sync! { body: || (), },
                        Err(error) => effect_die! { defect: effect::Defect::from_io(error), },
                    },
                }
            },
        }?;
        let close=match connection.with(|socket|socket.close::<Phone>()) {
            Ok(close)=>close,
            Err(defect)=>effect_die! {defect: defect,}?,
        };
        close?;
    }
}
/// Read complete text messages until the native peer closes its finite feed.
fn messages(
    connection: ResourceValue<WebSocketConnection>,
    storage: Arc<PhoneStorage>,
    owner: Arc<Phone>,
) -> Stream<effect::WebSocketText, WebSocketError, Phone> {
    let body_storage = storage.clone();
    stream! {
        body;storage: &*storage,memory: &owner.stream_memory,body: {
        let storage=body_storage.clone();
        let connection=connection.try_clone();
        let connection=effect_from_result! {once;storage: &*storage,result: connection.map_err(WebSocketError::Memory),}?;
        loop {
            let receive=match connection.with(|socket|socket.receive::<Phone>()) {
                Ok(receive)=>receive,
                Err(defect)=>effect_die! {defect: defect,}?,
            };
            match receive? {
                WebSocketReceive::Message(WebSocketMessage::Text(message)) => yield message,
                WebSocketReceive::Message(WebSocketMessage::Binary(_)) => effect_die! { defect: effect::Defect::new("unexpected binary status"), }?,
                WebSocketReceive::Closed(_) => break,
            }
        }
    }}
}
/// Caller-owned transport construction, execution and cleanup descriptors.
struct Phone {
    cafe: Arc<Cafe<PhoneTransport>>,
    recipes: effect::memory::FramePool<'static>,
    frames: effect::memory::RunFrames,
    cleanup: effect::PreparedCleanupConfig<WebSocketError>,
    memory: effect::WebSocketMemory,
    metadata: effect::WebSocketMetadataMemory,
    stream_memory: effect::StreamBodyMemory<effect::WebSocketText, WebSocketError>,
    execution: effect::PreparedScopedExecution<WebSocketError>,
}
impl std::ops::Deref for Phone {
    type Target = Cafe<PhoneTransport>;
    fn deref(&self) -> &Self::Target {
        &self.cafe
    }
}
impl effect::HasClock for Phone {
    type Clock = effect::TestClock;
    fn clock(&self) -> &Self::Clock {
        effect::HasClock::clock(&*self.cafe)
    }
}
impl effect::websocket::HasWebSocketTransport for Phone {
    type Transport = PhoneTransport;
    fn websocket_transport(&self) -> &PhoneTransport {
        &self.cafe.services
    }
}
impl Phone {
    fn open(
        cafe: Arc<Cafe<PhoneTransport>>,
        memory: effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
    ) -> Result<Arc<Self>, effect::memory::MemoryError> {
        use effect::memory::{MemoryError, RunFrames};
        let layout = std::alloc::Layout::from_size_align(8192, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let frames = RunFrames::new(
            memory.frames(region, 192, layout)?,
            memory.frames(region, 128, layout)?,
        )?
        .with_cancellation(&memory, region, 24, 16)?;
        let cleanup = effect::PreparedCleanupConfig::new(
            effect::PreparedCleanupPool::<WebSocketError>::prepare(&memory, region, 32, 8)?,
            memory.frames(
                region,
                32,
                effect::PreparedCleanupPool::<WebSocketError>::frame_layout(),
            )?,
        );
        let recipes = memory.frames(region, 64, layout)?;
        let metadata = effect::WebSocketMetadataMemory::prepare(
            &memory,
            region,
            effect::WebSocketMetadataCapacity {
                uris: 1,
                uri_bytes: 128,
                protocol_sets: 1,
                protocols_per_set: 1,
                protocol_bytes: 32,
                close_descriptions: 1,
                close_description_bytes: 128,
            },
        )?;
        let socket_memory = effect::WebSocketMemory::prepare(
            &memory,
            region,
            effect::WebSocketMemoryCapacity {
                connections: 1,
                operations: NonZeroUsize::MIN.saturating_add(3),
                send_waiters: 4,
                receive_waiters: 4,
                close_waiters: 4,
                drain_listeners: 2,
                retained_messages: 4,
                message_bytes: 256,
            },
            &recipes,
            &cleanup,
            &metadata,
        )?;
        let scopes = effect::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:2,limits:effect::PreparedScopeLimits {finalizers:4,segments:4},callbacks:memory.frames(region,24,layout)?,cleanup:cleanup.try_clone()?,}?;
        let panics = effect::PreparedPanicPool::prepare(
            &memory,
            region,
            effect::PreparedPanicConfig {
                slots: 16,
                bytes_per_message: effect::memory::Bytes::new(256),
                overflow: effect::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let body_layout = std::alloc::Layout::from_size_align(32768, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let stream_memory = effect::StreamBodyMemory::prepare(
            &memory,
            region,
            NonZeroUsize::MIN,
            body_layout,
            &cleanup,
            &scopes,
            &panics,
        )?;
        let execution = effect::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
        let phone = Arc::new(Self {
            cafe,
            recipes,
            memory: socket_memory,
            metadata,
            stream_memory,
            execution,
            frames,
            cleanup,
        });
        let _sealed = memory.seal();
        Ok(phone)
    }
}
/// Choose the customer's connection boundary; both forms retain identical cleanup.
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let backing = program_memory::initialize(64 * 1024 * 1024)?;
    let statuses = vec![
        Arc::from("accepted"),
        Arc::from("preparing"),
        Arc::from("ready"),
    ];
    use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
    let region = RegionId::named("phone-status-storage");
    let capacity = Bytes::new(8 * 1024 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare_in(backing)?;
    let activation = Arc::new(effect::cluster! {
        memory: &memory,
        region: region,
        store_capacity: cafe_support::activation_capacity(),
    }?);
    let cafe = Cafe::open(
        PhoneTransport::new(statuses.clone()),
        NonZeroUsize::MIN.saturating_add(15),
        NonZeroUsize::MIN.saturating_add(3),
        activation,
    )?;
    let env = Phone::open(cafe, memory, region)?;
    let storage = Arc::new(
        effect! {construction;environment: &*env,select: |phone|&phone.recipes,on_capacity: WebSocketError::Memory,}?,
    );
    let body_storage = storage.clone();
    let bounds = WebSocketLimits {
        max_message_bytes: NonZeroUsize::MIN.saturating_add(255),
        receive_buffer_bytes: NonZeroUsize::MIN.saturating_add(127),
        close_timeout: Duration::from_secs(1),
    };
    let accepted = PhoneSocket::new(statuses, None);
    let observe = accepted.clone();
    let accepted_mode = std::env::args().any(|arg| arg == "--accepted");
    let scope_owner = Arc::clone(&env);
    let program = if accepted_mode {
        effect_socket! {
            socket;storage: &*storage,cleanup: &env.cleanup,memory:&env.memory,execution:&env.execution, limits: bounds,
            acquire:effect_from_result! {once;storage:&*storage,result:PhoneSocket::owned(accepted.clone(),&env.recipes).map_err(WebSocketError::Memory),},
            body: move |connection|read_phone(connection,body_storage.clone(),scope_owner.clone()),
        }
    } else {
        effect_socket! {
            connection;storage: &*storage,cleanup: &env.cleanup,memory:&env.memory,execution:&env.execution, options: WebSocketConnectOptions {
                uri: env.metadata.uri("ws://cafe.local/orders/104")?, headers: Default::default(),
                subprotocols: env.metadata.protocols(["cafe.status"])?, limits: bounds,
            },
            body: move |connection|read_phone(connection,body_storage.clone(),scope_owner.clone()),
        }
    };
    let result =
        futures_executor::block_on(program.run_with_frames(env.clone(), env.frames.try_clone()?));
    env.base
        .finish()
        .map_err(|error| error.message().to_owned())?;
    match result {
        Exit::Success(()) => (),
        other
        @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("phone status feed failed: {other:?}").into());
        }
    }
    assert!(if accepted_mode {
        observe.is_released()
    } else {
        env.services
            .all_released()
            .map_err(|error| error.message().to_owned())?
    });
    {
        use std::io::Write;
        writeln!(
            std::io::stdout().lock(),
            "Customer feed closed and released."
        )?;
    };
    Ok(())
}
