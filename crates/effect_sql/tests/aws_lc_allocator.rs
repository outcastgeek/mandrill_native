//! Scoped non-FIPS native allocation and TLS linkage evidence.
#[cfg(all(
    target_os = "macos",
    any(target_arch = "aarch64", target_arch = "x86_64")
))]
use effect_sql::native_allocator as adapter;

#[cfg(all(
    target_os = "macos",
    any(target_arch = "aarch64", target_arch = "x86_64")
))]
#[expect(
    clippy::too_many_lines,
    reason = "isolated non-FIPS root proof installs global allocator once in main"
)]
fn main() -> Result<(), &'static str> {
    use effect::memory::{
        Bytes, Memory, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator, RegionId,
        StaticBootstrap,
    };
    use std::mem::MaybeUninit;
    static BOOTSTRAP: StaticBootstrap<65536> = StaticBootstrap::new();
    #[global_allocator]
    static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
    static UNACTIVATED: ProgramAllocator = ProgramAllocator::new();
    const BACKING_BYTES: usize = if cfg!(feature = "sync") {
        32 * 1024 * 1024
    } else {
        128 * 1024
    };
    static mut BACKING: [MaybeUninit<u8>; BACKING_BYTES] = [MaybeUninit::uninit(); BACKING_BYTES];
    const REGION: RegionId = RegionId(0);
    struct Environment {
        /// Sealed region owner retained while native allocator callbacks can reach its backing.
        memory: Memory<'static>,
    }
    let partitions = [Partition {
        id: REGION,
        capacity: Bytes::new(BACKING_BYTES),
    }];
    let plan = MemoryPlan::new(Bytes::new(BACKING_BYTES), &partitions)
        .map_err(|_| "invalid root plan")?
        .policy(MemoryPolicy::BoundedAllocation)
        .metadata(REGION)
        .map_err(|_| "invalid metadata region")?
        .alignment(4096)
        .map_err(|_| "invalid native alignment")?;
    // SAFETY: main is the sole accessor; these bytes never move or get reused.
    let backing = unsafe {
        std::slice::from_raw_parts_mut(
            std::ptr::addr_of_mut!(BACKING).cast::<MaybeUninit<u8>>(),
            BACKING_BYTES,
        )
    };
    let environment = Environment {
        memory: plan
            .prepare_borrowed(backing)
            .map_err(|_| "root preparation refused")?
            .seal(),
    };
    GLOBAL
        .activate(&environment.memory, REGION)
        .map_err(|_| "root activation refused")?;
    // SAFETY: no native operation has run; this preflight must refuse before
    // mutating the native callback table or consuming the one-time install.
    if !matches!(
        unsafe { adapter::install_aws_lc_allocator(&UNACTIVATED) },
        Err(adapter::AwsLcInstallError::NotActivated)
    ) {
        return Err("unactivated native adapter was not refused");
    }
    // SAFETY: this isolated non-FIPS executable starts no runtime or crypto
    // operations. The audited non-FIPS native constructor only sets CPUID data.
    // Installation is this executable's first explicit AWS-LC call.
    let capability = unsafe { adapter::install_aws_lc_allocator(&GLOBAL) }
        .map_err(|_| "native callback installation refused")?;
    if capability.usage().process_reserved.get() == 0 {
        return Err("native capability lost activated process authority");
    }
    let baseline = environment
        .memory
        .usage(REGION)
        .map_err(|_| "usage unavailable")?
        .active_backing;
    let before = GLOBAL.usage().allocation_calls;
    // SAFETY: all calls below use the installed native allocator; every live
    // allocation is owned uniquely until its paired native free.
    unsafe {
        let zero = aws_lc_sys::OPENSSL_malloc(0);
        if zero.is_null() {
            return Err("zero-size native allocation refused");
        }
        aws_lc_sys::OPENSSL_free(zero);
        aws_lc_sys::OPENSSL_free(std::ptr::null_mut());
        let value = aws_lc_sys::OPENSSL_zalloc(32).cast::<u8>();
        if value.is_null() {
            return Err("native allocation refused");
        }
        if value.addr() % adapter::AWS_LC_REQUIRED_ALIGNMENT != 0 {
            return Err("native alignment incorrect");
        }
        for offset in 0..32_usize {
            let byte = u8::try_from(offset).map_err(|_| "offset exceeded u8")?;
            if value.add(offset).read() != 0 {
                return Err("native zalloc is not zeroed");
            }
            value.add(offset).write(byte);
        }
        let grown = aws_lc_sys::OPENSSL_realloc(value.cast(), 96).cast::<u8>();
        if grown.is_null() {
            return Err("native growth refused");
        }
        for offset in 0..32_usize {
            let byte = u8::try_from(offset).map_err(|_| "offset exceeded u8")?;
            if grown.add(offset).read() != byte {
                return Err("native growth lost payload");
            }
        }
        let refused = aws_lc_sys::OPENSSL_realloc(grown.cast(), BACKING_BYTES + 1);
        if !refused.is_null() {
            return Err("native growth escaped fixed budget");
        }
        for offset in 0..32_usize {
            let byte = u8::try_from(offset).map_err(|_| "offset exceeded u8")?;
            if grown.add(offset).read() != byte {
                return Err("failed realloc changed original");
            }
        }
        let shrunk = aws_lc_sys::OPENSSL_realloc(grown.cast(), 8).cast::<u8>();
        if shrunk.is_null() {
            return Err("native shrink refused");
        }
        for offset in 0..8_usize {
            let byte = u8::try_from(offset).map_err(|_| "offset exceeded u8")?;
            if shrunk.add(offset).read() != byte {
                return Err("native shrink lost payload");
            }
        }
        aws_lc_sys::OPENSSL_free(shrunk.cast());
    }
    if GLOBAL.usage().allocation_calls <= before {
        return Err("native traffic bypassed program adapter");
    }
    if environment
        .memory
        .usage(REGION)
        .map_err(|_| "usage unavailable")?
        .active_backing
        != baseline
    {
        return Err("native allocations did not return to baseline");
    }
    // Cross-thread native free retains the same static allocator and layout.
    let pointer = unsafe { aws_lc_sys::OPENSSL_malloc(64) };
    if pointer.is_null() {
        return Err("cross-thread native allocation refused");
    }
    let address = pointer.expose_provenance();
    std::thread::spawn(move || {
        // SAFETY: sole ownership of this live native pointer moved to this worker.
        unsafe { aws_lc_sys::OPENSSL_free(address as *mut std::ffi::c_void) };
    })
    .join()
    .map_err(|_| "native free worker failed")?;
    if GLOBAL.usage().refused_calls == 0 {
        return Err("capacity refusal was not observed");
    }
    let before = GLOBAL.usage().allocation_calls;
    let native = capability.native_allocation_calls();
    ring_client_hello()?;
    if GLOBAL.usage().allocation_calls <= before || capability.native_allocation_calls() != native {
        return Err("ring TLS used the wrong allocation route");
    }
    #[cfg(feature = "sync")]
    {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| "Turso TLS runtime setup failed")?;
        runtime.block_on(turso_tls_client_hello(&capability))?;
    }
    Ok(())
}

#[cfg(all(
    target_os = "macos",
    any(target_arch = "aarch64", target_arch = "x86_64")
))]
fn ring_client_hello() -> Result<(), &'static str> {
    let provider = std::sync::Arc::new(rustls::crypto::ring::default_provider());
    let config = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|_| "ring protocol setup failed")?
        .with_root_certificates(rustls::RootCertStore::empty())
        .with_no_client_auth();
    let host =
        rustls::pki_types::ServerName::try_from("localhost").map_err(|_| "invalid TLS host")?;
    let mut client = rustls::ClientConnection::new(std::sync::Arc::new(config), host)
        .map_err(|_| "ring TLS client creation failed")?;
    let mut bytes = [0; 4096];
    let written = client
        .write_tls(&mut std::io::Cursor::new(bytes.as_mut_slice()))
        .map_err(|_| "ring TLS request exceeded the fixture bound")?;
    if written < 5 || bytes[0] != 22 {
        return Err("ring TLS client did not emit a handshake record");
    }
    Ok(())
}

#[cfg(all(
    feature = "sync",
    target_os = "macos",
    any(target_arch = "aarch64", target_arch = "x86_64")
))]
async fn turso_tls_client_hello(capability: &adapter::AwsLcAllocator) -> Result<(), &'static str> {
    use effect_sql::sqlx::{TursoConnectOptions, TursoPoolOptions, TursoSyncOptions};
    use std::{net::Ipv4Addr, time::Duration};
    use tokio::io::AsyncReadExt;

    rustls::crypto::aws_lc_rs::default_provider()
        .install_default()
        .map_err(|_| "Turso TLS provider was initialized before the fixture root")?;
    let listener = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .await
        .map_err(|_| "Turso TLS peer bind failed")?;
    let address = listener
        .local_addr()
        .map_err(|_| "Turso TLS peer address unavailable")?;
    let directory = std::env::temp_dir().join(format!("mandrill-turso-tls-{}", std::process::id()));
    std::fs::create_dir(&directory)
        .map_err(|_| "Turso TLS fixture could not create an exclusive directory")?;
    let path = directory.join("local.db");
    let before = capability.native_allocation_calls();
    let peer = async {
        let (mut stream, _) = listener
            .accept()
            .await
            .map_err(|_| "Turso TLS peer accept failed")?;
        let mut header = [0; 5];
        stream
            .read_exact(&mut header)
            .await
            .map_err(|_| "Turso TLS record unavailable")?;
        if header[0] != 22 {
            return Err("Turso sync did not emit a TLS handshake");
        }
        Ok(())
    };
    let connect = TursoPoolOptions::new()
        .max_connections(1)
        .acquire_timeout(Duration::from_secs(3))
        .connect_with(
            TursoConnectOptions::new()
                .filename(&path)
                .create_if_missing(true)
                .with_sync_options(
                    TursoSyncOptions::new(format!("https://{address}"))
                        .with_bootstrap_if_empty(true),
                ),
        );
    let observed = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(peer, connect)
    })
    .await;
    let cleanup = std::fs::remove_dir_all(directory);
    let (handshake, pool) = observed.map_err(|_| "Turso TLS connection did not settle")?;
    handshake?;
    if pool.is_ok() {
        return Err("test peer unexpectedly established a trusted connection");
    }
    cleanup.map_err(|_| "Turso TLS fixture cleanup failed")?;
    if capability.native_allocation_calls() <= before {
        return Err("Turso TLS bypassed the selected AWS-LC callbacks");
    }
    Ok(())
}

// This proof deliberately makes no initialization/ABI claim on other targets.
#[cfg(not(all(
    target_os = "macos",
    any(target_arch = "aarch64", target_arch = "x86_64")
)))]
fn main() -> Result<(), &'static str> {
    static GLOBAL: effect::memory::ProgramAllocator = effect::memory::ProgramAllocator::new();
    // SAFETY: unsupported targets return before calling any native function.
    match unsafe { effect_sql::native_allocator::install_aws_lc_allocator(&GLOBAL) } {
        Err(effect_sql::native_allocator::AwsLcInstallError::UnsupportedTarget) => Ok(()),
        _ => Err("unsupported target did not return its typed refusal"),
    }
}
