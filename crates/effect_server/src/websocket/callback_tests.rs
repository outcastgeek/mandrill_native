use super::*;
use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId};
use std::sync::atomic::{AtomicUsize, Ordering};

#[test]
fn upgrade_admission_is_bounded_and_reusable_without_global_allocation()
-> Result<(), Box<dyn std::error::Error>> {
    use futures_util::FutureExt;
    let region = RegionId::named("websocket-upgrade-channel");
    let bytes = Bytes::new(64 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let upgrades = WebSocketUpgradeMemory::prepare(&memory, region, 1, 4)?;
    let halves = memory.frames(region, 2, std::alloc::Layout::from_size_align(4096, 64)?)?;
    let _sealed = memory.seal();
    let mut checkpoints = [0; 5];
    let (result, allocations) = crate::prepared_native_bytes::tests::counted(|| {
        let (send, receive) = upgrades.channels.try_channel()?;
        let acknowledgement = upgrades.channels.try_channel()?;
        checkpoints[0] = crate::prepared_native_bytes::tests::allocation_count();
        assert!(matches!(
            upgrades.channels.try_channel(),
            Err(MemoryError::NoSlot)
        ));
        drop(acknowledgement);
        drop(send);
        assert!(matches!(
            receive.now_or_never(),
            Some(Err(effect::PreparedOneshotClosed))
        ));
        checkpoints[1] = crate::prepared_native_bytes::tests::allocation_count();
        let (send, receive) = upgrades.channels.try_channel()?;
        drop(receive);
        drop(send);
        // Both endpoint orders return the physical channel and listener slot.
        drop(upgrades.channels.try_channel()?);
        checkpoints[2] = crate::prepared_native_bytes::tests::allocation_count();
        let occupied = halves.reserve::<NativeSend>()?;
        let abort = upgrades.aborts.reserve()?;
        assert!(matches!(
            AxumSocketAdmission::reserve(&halves, abort),
            Err(MemoryError::NoSlot)
        ));
        drop(occupied);
        assert_eq!(
            halves.active(),
            0,
            "partial half admission retained a frame"
        );
        checkpoints[3] = crate::prepared_native_bytes::tests::allocation_count();
        let abort = upgrades.aborts.reserve()?;
        drop(AxumSocketAdmission::reserve(&halves, abort)?);
        assert_eq!(halves.active(), 0);
        assert!(
            upgrades.aborts.reserve().is_ok(),
            "unused admission retained abort state"
        );
        checkpoints[4] = crate::prepared_native_bytes::tests::allocation_count();
        Ok::<_, MemoryError>(())
    });
    result?;
    assert_eq!(
        allocations, 0,
        "channel admission/receive/reuse and half refusal/reuse: {checkpoints:?}"
    );
    Ok(())
}

#[test]
#[allow(clippy::too_many_lines)]
fn selected_policy_group_is_inert_checked_and_released_with_last_alias()
-> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId(0);
    let bytes = Bytes::new(1024 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let recipes = memory.frames(region, 1, std::alloc::Layout::from_size_align(4096, 64)?)?;
    let storage = effect::effect! {construction;pool:&recipes,on_capacity:ServerError::Memory,}?;
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::<ServerError>::prepare(&memory, region, 4, 4)?,
        memory.frames(
            region,
            4,
            effect::PreparedCleanupPool::<ServerError>::frame_layout(),
        )?,
    );
    let native_cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::<effect::WebSocketError>::prepare(&memory, region, 4, 4)?,
        memory.frames(
            region,
            4,
            effect::PreparedCleanupPool::<effect::WebSocketError>::frame_layout(),
        )?,
    );
    let frames = effect::memory::RunFrames::new(
        memory.frames(region, 8, std::alloc::Layout::from_size_align(4096, 64)?)?,
        memory.frames(region, 4, std::alloc::Layout::from_size_align(4096, 64)?)?,
    )?;
    let scopes = effect::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:1,limits:effect::PreparedScopeLimits {finalizers:1,segments:0},callbacks:memory.frames(region,8,std::alloc::Layout::from_size_align(4096,64)?)?,cleanup:cleanup.try_clone()?,}?;
    let execution = effect::effect_scope! {prepare_execution;scopes:&scopes,frames:&frames,}?;
    let metadata = effect::WebSocketMetadataMemory::prepare(
        &memory,
        region,
        effect::WebSocketMetadataCapacity {
            uris: 0,
            uri_bytes: 0,
            protocol_sets: 2,
            protocols_per_set: 2,
            protocol_bytes: 4,
            close_descriptions: 0,
            close_description_bytes: 0,
        },
    )?;
    let sockets = effect::WebSocketMemory::prepare(
        &memory,
        region,
        effect::WebSocketMemoryCapacity {
            connections: 0,
            operations: NonZeroUsize::MIN,
            send_waiters: 0,
            receive_waiters: 0,
            close_waiters: 0,
            drain_listeners: 0,
            retained_messages: 0,
            message_bytes: 0,
        },
        &recipes,
        &native_cleanup,
        &metadata,
    )?;
    let upgrades = WebSocketUpgradeMemory::prepare(&memory, region, 1, 4)?;
    let protocols = metadata.protocols(["p", "p"])?;
    let options = WebSocketOptions {
        read_buffer_bytes: NonZeroUsize::MIN,
        write_buffer_bytes: NonZeroUsize::MIN,
        max_write_buffer_bytes: NonZeroUsize::MIN.saturating_add(1),
        max_frame_bytes: NonZeroUsize::MIN,
        limits: WebSocketLimits {
            max_message_bytes: NonZeroUsize::MIN,
            receive_buffer_bytes: NonZeroUsize::MIN,
            close_timeout: std::time::Duration::from_secs(1),
        },
        protocols,
        accept_unmasked_frames: false,
    };
    let called = Arc::new(AtomicUsize::new(0));
    let callback_calls = called.clone();
    let authorization_storage = storage.try_clone()?;
    let refusal_storage = storage.try_clone()?;
    let _sealed = memory.seal();
    let (_, positive) =
        crate::prepared_native_bytes::tests::counted(|| std::hint::black_box(Box::new(2usize)));
    assert!(positive > 0);
    let (result, allocations) = crate::prepared_native_bytes::tests::counted(|| {
        let policy: WebSocketPolicy<ServerError, ()> = WebSocketPolicy::new(
            &effect::websocket::WebSocketResources {
                storage: &storage,
                cleanup: &cleanup,
                memory: &sockets,
                execution: &execution,
            },
            &upgrades,
            options.try_clone()?,
            move |_| effect::effect_sync! {storage:&authorization_storage,body:||(),},
            move |_| {
                callback_calls.fetch_add(1, Ordering::SeqCst);
                ServerError::Memory(MemoryError::NoSlot)
            },
            |_| ServerError::Memory(MemoryError::Busy),
        )
        .map_err(|_| MemoryError::UnsupportedRunContract)?;
        assert_eq!(
            called.load(Ordering::SeqCst),
            0,
            "construction invoked a callback"
        );
        assert!(matches!(
            WebSocketPolicy::new(
                &effect::websocket::WebSocketResources {
                    storage: &storage,
                    cleanup: &cleanup,
                    memory: &sockets,
                    execution: &execution,
                },
                &upgrades,
                options.try_clone()?,
                move |_| effect::effect_sync! {storage:&refusal_storage,body:||(),},
                |_| ServerError::Memory(MemoryError::NoSlot),
                |_| ServerError::Memory(MemoryError::Busy)
            ),
            Err(ServerError::Memory(MemoryError::NoSlot))
        ));
        assert_eq!(called.load(Ordering::SeqCst), 0);
        assert!(matches!(
            policy
                .callbacks
                .socket(&storage, effect::WebSocketError::Closed),
            ServerError::Memory(MemoryError::NoSlot)
        ));
        assert_eq!(called.load(Ordering::SeqCst), 1);
        assert!(matches!(
            policy.callbacks.native(&storage, ServerError::Disconnected),
            ServerError::Memory(MemoryError::Busy)
        ));
        let retained = policy.callbacks.try_clone()?;
        drop(policy);
        assert_eq!(recipes.active(), 1);
        drop(retained);
        assert_eq!(recipes.active(), 0);
        // Exercise the complete constructor's two invalid-configuration paths,
        // not only callback frame admission. Both return static diagnostics.
        for invalid_protocol in [false, true] {
            let mut invalid = options.try_clone()?;
            if invalid_protocol {
                invalid.protocols = metadata.protocols(["é"])?;
            } else {
                invalid.max_write_buffer_bytes = invalid.write_buffer_bytes;
            }
            let authorization = storage.try_clone()?;
            let attempts = called.clone();
            let result = WebSocketPolicy::new(
                &effect::websocket::WebSocketResources {
                    storage: &storage,
                    cleanup: &cleanup,
                    memory: &sockets,
                    execution: &execution,
                },
                &upgrades,
                invalid,
                move |_| {
                    attempts.fetch_add(1, Ordering::SeqCst);
                    effect::effect_sync! {storage:&authorization,body:||(),}
                },
                |_| ServerError::Memory(MemoryError::NoSlot),
                |_| ServerError::Memory(MemoryError::Busy),
            );
            match result {
                Err(ServerError::StaticConfiguration(message)) => assert_eq!(
                    message,
                    if invalid_protocol {
                        "WebSocket subprotocol UTF-8"
                    } else {
                        "WebSocket maximum write buffer must exceed write buffer"
                    }
                ),
                _ => return Err(MemoryError::UnsupportedRunContract),
            }
            assert_eq!(called.load(Ordering::SeqCst), 1);
            assert_eq!(recipes.active(), 0);
        }
        Ok::<_, MemoryError>(())
    });
    result?;
    assert_eq!(allocations, 0);
    assert_eq!(
        ServerError::StaticConfiguration("fixed").to_string(),
        "invalid server configuration: fixed"
    );
    Ok(())
}
