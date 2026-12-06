//! Startup backing carried by the caller's CMS effect environment.

use std::num::NonZeroUsize;
use std::sync::Arc;

use effect::memory::{Buffer, Bytes, MemoryError, PreparedMemory, RegionId, SlotPool};
use effect::{Effect, EffectConstruction, effect_try_future};
use effect_server::{HasRequest, ServerError};

use crate::content::PreparedCmsContent;
use crate::forms::{
    InitializeForm, MergedFormCapacity, MergedFormPolicy, PreparedMergedForm, PreparedMergedForms,
};
use crate::localization::{LocalizedDraftCapacity, PreparedLocalizedDrafts};
use crate::validation::{PreparedValidationResults, ValidationResultCapacity};

/// Startup capacity of the common request, result and publication workspaces.
#[derive(Clone, Copy)]
pub struct CmsMemoryCapacity {
    /// Form and query snapshots and their decoded fields.
    pub forms: MergedFormCapacity,
    /// Published form and schema validation reports.
    pub validation_results: ValidationResultCapacity,
    /// Localized text/content drafts.
    pub localized_drafts: LocalizedDraftCapacity,
    /// Concurrent retained Datastar event frames.
    pub event_frames: NonZeroUsize,
    /// Bytes in each event frame.
    pub event_frame_bytes: Bytes,
}

/// Region-backed Datastar buffers, retained separately by each emitted frame.
pub type CmsEventFrames = SlotPool<'static, Buffer<'static>>;

/// Shared startup workspaces selected by prepared CMS consumers.
///
/// A consumer can size these workspaces with its definition, access, command and
/// provider owners within one application memory plan. HTTP body and HTML reply
/// slots belong to the selected Server endpoint and are claimed through its
/// request.
pub struct PreparedCmsMemory {
    /// Prepared decoded form/query snapshot owner.
    forms: Arc<PreparedMergedForms>,
    /// Prepared published validation report owner.
    validation_results: Arc<PreparedValidationResults>,
    /// Prepared localized draft snapshot owner.
    localized_drafts: PreparedLocalizedDrafts,
    /// Transport-retained Datastar frame buffer pool.
    event_frames: Arc<CmsEventFrames>,
    /// Optional content, media, and authoring workspace selected by the consumer.
    content: Option<Arc<PreparedCmsContent>>,
}

impl PreparedCmsMemory {
    /// Compute payload and slot-table demand for the common workspaces.
    /// Account separately for allocator metadata, alignment and other owners.
    ///
    /// # Errors
    /// Returns a memory error if a workspace layout or combined payload size overflows.
    pub fn storage_bytes(capacity: CmsMemoryCapacity) -> Result<Bytes, MemoryError> {
        let forms = PreparedMergedForms::storage_bytes(capacity.forms)?;
        let validation = PreparedValidationResults::storage_bytes(capacity.validation_results)?;
        let drafts = PreparedLocalizedDrafts::storage_bytes(capacity.localized_drafts)?;
        let frames = CmsEventFrames::storage_bytes(capacity.event_frames.get())?.checked_add(
            capacity
                .event_frame_bytes
                .checked_mul(capacity.event_frames.get())?,
        )?;
        forms
            .checked_add(validation)?
            .checked_add(drafts)?
            .checked_add(frames)
    }

    /// Reserve the actual owner storage from the caller's selected region at startup.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot provide the requested workspace layouts, slots, buffers or retained owners.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: CmsMemoryCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        Ok(Self {
            forms: Arc::new(PreparedMergedForms::prepare(
                memory,
                region,
                capacity.forms,
            )?),
            validation_results: Arc::new(PreparedValidationResults::prepare(
                memory,
                region,
                capacity.validation_results,
            )?),
            localized_drafts: PreparedLocalizedDrafts::prepare(
                memory,
                region,
                capacity.localized_drafts,
            )?,
            event_frames: Arc::new(memory.buffers(
                region,
                capacity.event_frames.get(),
                capacity.event_frame_bytes,
            )?),
            content: None,
        })
    }

    /// Select explicitly provisioned content/media/authoring backing.
    #[must_use]
    pub fn with_content(mut self, content: Arc<PreparedCmsContent>) -> Self {
        self.content = Some(content);
        self
    }

    /// Borrow the optional content workspace supplied by the application.
    #[must_use]
    pub const fn content(&self) -> Option<&Arc<PreparedCmsContent>> {
        self.content.as_ref()
    }

    /// Select the decoded form/query snapshot owner.
    #[must_use]
    pub const fn forms(&self) -> &Arc<PreparedMergedForms> {
        &self.forms
    }

    /// Select the finalized validation report owner.
    #[must_use]
    pub const fn validation_results(&self) -> &Arc<PreparedValidationResults> {
        &self.validation_results
    }

    /// Select the localized draft snapshot owner.
    #[must_use]
    pub const fn localized_drafts(&self) -> &PreparedLocalizedDrafts {
        &self.localized_drafts
    }

    /// Select the transport-held Datastar frame owner.
    #[must_use]
    pub const fn event_frames(&self) -> &Arc<CmsEventFrames> {
        &self.event_frames
    }
}

/// An application environment that explicitly selects prepared CMS storage.
#[effect::__private::derive_cms_request_environment]
pub trait HasCmsMemory {
    /// Borrow the startup capability with its region owners.
    fn cms_memory(&self) -> &Arc<PreparedCmsMemory>;
}

/// Read this effect's request into the application's prepared CMS form workspace.
pub fn read_prepared_cms_form<E, R>(
    storage: &EffectConstruction<R, E>,
    policy: MergedFormPolicy,
    mode: InitializeForm,
    on_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
) -> Effect<PreparedMergedForm, E, R>
where
    E: Send + 'static,
    R: HasCmsMemory + HasRequest + Send + Sync + 'static,
{
    effect_try_future! {
        with_env; storage: storage,
        body: move |env: Arc<R>, _| async move {
            env.cms_memory().forms().read_request(env.request(), policy, mode).await
        },
        on_error: on_error,
    }
}

#[cfg(test)]
/// Capacity-admission regression coverage for the prepared CMS request reader.
mod tests {
    use super::*;
    use effect::memory::{MemoryPlan, Partition, RunFrames};
    use effect_server::{BodyLimit, ByteFieldBounds, ByteFormPolicy, MultipartPolicy, Request};
    use std::alloc::Layout;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// Test environment counting request capability access during construction refusal.
    struct Environment {
        /// Prepared CMS capability used by the request reader under test.
        memory: Arc<PreparedCmsMemory>,
        /// Native request containing the fixture query.
        request: Request,
        /// Number of times the request capability has been observed.
        reads: AtomicUsize,
    }

    impl HasRequest for Environment {
        /// Count the capability access before returning the fixture request.
        fn request(&self) -> &Request {
            self.reads.fetch_add(1, Ordering::SeqCst);
            &self.request
        }
    }

    impl HasCmsMemory for Environment {
        /// Borrow the fixture's prepared CMS workspace owner.
        fn cms_memory(&self) -> &Arc<PreparedCmsMemory> {
            &self.memory
        }
    }

    #[test]
    /// Verify exhausted construction slots reject before request access and release correctly after retry.
    fn prepared_form_reader_refuses_before_touching_the_request()
    -> Result<(), Box<dyn std::error::Error>> {
        let region = RegionId::named("cms-form-reader");
        let bytes = Bytes::new(1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(16)?
        .prepare()?;
        let one = NonZeroUsize::MIN;
        let text_bytes = Bytes::new(64);
        let cms = PreparedCmsMemory::prepare(
            &memory,
            region,
            CmsMemoryCapacity {
                forms: MergedFormCapacity {
                    forms: one,
                    pairs: one,
                    bytes: text_bytes,
                    query_segments: one,
                    body_segments: one,
                },
                validation_results: ValidationResultCapacity {
                    results: one,
                    issues: one,
                    arguments: 0,
                    path_bytes: text_bytes,
                    text_bytes,
                },
                localized_drafts: LocalizedDraftCapacity {
                    snapshots: one,
                    drafts: one,
                    bytes: text_bytes,
                },
                event_frames: one,
                event_frame_bytes: text_bytes,
            },
        )?;
        let layout = Layout::from_size_align(8192, 16)?;
        let recipes = memory.frames(region, 1, layout)?;
        let storage =
            effect::effect! { construction; pool: &recipes, on_capacity: std::convert::identity, }?;
        let frames = RunFrames::new(
            memory.frames(region, 16, layout)?,
            memory.frames(region, 8, layout)?,
        )?
        .with_cancellation(&memory, region, 1, 1)?;
        let _sealed = memory.seal();
        let request = Request::from_native(
            http::Request::builder()
                .uri("/article?title=Draft")
                .body(effect_server::native::axum::body::Body::empty())?,
            effect::Cancellation::try_new()?,
        )?;
        let environment = Arc::new(Environment {
            memory: Arc::new(cms),
            request,
            reads: AtomicUsize::new(0),
        });
        let fields = ByteFieldBounds {
            count: one,
            bytes: one,
        };
        let policy = MergedFormPolicy {
            urlencoded: ByteFormPolicy {
                body: BodyLimit::new(one),
                fields: one,
                values: fields,
            },
            multipart: MultipartPolicy {
                body: BodyLimit::new(one),
                part_bytes: one,
                header_bytes: one,
                parts: one,
                field_bytes: one,
            },
            multipart_fields: one,
            multipart_values: fields,
            file_memory: 0,
        };
        let read =
            || {
                read_prepared_cms_form(&storage, policy, InitializeForm::ParseForm, |error| {
                    match error {
                        ServerError::Memory(error) => error,
                        other => panic!("unexpected form error: {other:?}"),
                    }
                })
            };

        let held = recipes.reserve::<()>()?;
        let refused = futures_executor::block_on(
            read().run_with_frames(Arc::clone(&environment), frames.try_clone()?),
        );
        assert!(matches!(refused, effect::Exit::Fail(MemoryError::NoSlot)));
        assert_eq!(environment.reads.load(Ordering::SeqCst), 0);
        drop(held);

        let outcome =
            futures_executor::block_on(read().run_with_frames(Arc::clone(&environment), frames));
        let effect::Exit::Success(form) = outcome else {
            panic!("form read failed: {:?}", outcome.into_failure::<()>().err());
        };
        assert_eq!(form.values(b"title").next(), Some(b"Draft".as_slice()));
        assert_eq!(environment.reads.load(Ordering::SeqCst), 1);
        assert_eq!(recipes.active(), 0);
        Ok(())
    }
}
