use effect::projection;
use serde_json::json;
#[path = "support/campaign_report.rs"]
mod campaign_report;

use effect::eventlog::{
    AggregateId, AppendDecision, AppendReceipt, AtomicProjectionStore, CompactionOutcome,
    EventEnvelope, EventGroupId, EventId, EventInspection, EventJournal, EventJournalId, EventTag,
    EventVersion, HasAtomicProjectionStore, HasEventJournal, JournalCompaction, JournalCursor,
    JournalEntry, JournalRead, JournalReadOutcome, JournalStream, MemoryEventJournal,
    MemoryJournalCapacity, MemoryJournalError, MemoryProjectionStore, MemoryRetentionAuthority,
    ProjectionAdvance, ProjectionAdvanceError, ProjectionId, ProjectionKey, ProjectionVersion,
    ReplayRetention,
};
use effect::{Exit, JsonValue, KeyDomain, KeyNamespace, KeySegment, StableKey, UtcMillis};
use futures_executor::block_on;
use std::collections::BTreeMap;
use std::io::Write;
use std::num::{NonZeroU32, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::time::{Duration, Instant};

struct Domain;
impl KeyDomain for Domain {
    const TAG: &'static str = "eventlog-campaign";
}

struct Environment {
    journal: Arc<MemoryEventJournal>,
    projections: Arc<MemoryProjectionStore<usize>>,
}

impl HasEventJournal for Environment {
    type Journal = MemoryEventJournal;
    fn event_journal(&self) -> Arc<Self::Journal> {
        Arc::clone(&self.journal)
    }
}

impl HasAtomicProjectionStore<usize> for Environment {
    type Store = MemoryProjectionStore<usize>;
    fn atomic_projection_store(&self) -> Arc<Self::Store> {
        Arc::clone(&self.projections)
    }
}

/// Advances the seeded xorshift generator for event-log workload choices.
const fn next(state: &mut u64) -> u64 {
    *state ^= *state << 13;
    *state ^= *state >> 7;
    *state ^= *state << 17;
    *state
}

/// Reads an unsigned integer at the requested event-log configuration path.
fn number(config: &JsonValue, path: &[&str]) -> Result<u64, String> {
    path.iter()
        .try_fold(config, |value, field| {
            value
                .get(*field)
                .ok_or_else(|| format!("missing campaign field {field}"))
        })?
        .as_u64()
        .ok_or_else(|| format!("campaign integer: {path:?}"))
}

enum Location {
    Retained(JournalEntry),
    Compacted,
}

struct Model {
    cursor: u64,
    first_available: u64,
    entries: Vec<JournalEntry>,
    by_id: BTreeMap<EventId, Location>,
}

impl Model {
    const fn new() -> Self {
        Self {
            cursor: 0,
            first_available: 1,
            entries: Vec::new(),
            by_id: BTreeMap::new(),
        }
    }

    fn append(
        &mut self,
        event: EventEnvelope,
        expected: JournalCursor,
    ) -> Result<AppendReceipt, &'static str> {
        let decision = match self.by_id.get(&event.id) {
            Some(Location::Compacted) => AppendDecision::CompactedEventId,
            Some(Location::Retained(entry)) if entry.event == event => {
                AppendDecision::Duplicate(entry.clone())
            }
            Some(Location::Retained(_)) => AppendDecision::ConflictingEventId,
            None if expected.value() != self.cursor => AppendDecision::StaleCursor {
                actual: JournalCursor::new(self.cursor),
            },
            None => {
                self.cursor += 1;
                let entry = JournalEntry {
                    sequence: NonZeroU64::new(self.cursor).ok_or("zero model cursor")?,
                    event,
                };
                self.by_id
                    .insert(entry.event.id.clone(), Location::Retained(entry.clone()));
                self.entries.push(entry.clone());
                AppendDecision::Committed(entry)
            }
        };
        Ok(AppendReceipt::Decided(decision))
    }

    fn inspect(&self, id: &EventId) -> EventInspection {
        match self.by_id.get(id) {
            Some(Location::Retained(entry)) => EventInspection::Present(entry.clone()),
            Some(Location::Compacted) => EventInspection::Compacted,
            None => EventInspection::Missing,
        }
    }

    fn read(&self, after: JournalCursor, limit: NonZeroUsize) -> JournalReadOutcome {
        if after.value() > self.cursor {
            return JournalReadOutcome::CursorAhead {
                head: JournalCursor::new(self.cursor),
            };
        }
        if after.value() + 1 < self.first_available {
            return JournalReadOutcome::HistoryTruncated {
                first_available: JournalCursor::new(self.first_available),
            };
        }
        let remaining: Vec<_> = self
            .entries
            .iter()
            .filter(|entry| entry.sequence.get() > after.value())
            .collect();
        let entries: Vec<_> = remaining
            .iter()
            .take(limit.get())
            .map(|entry| (*entry).clone())
            .collect();
        let next = entries
            .last()
            .map_or(after, |entry| JournalCursor::new(entry.sequence.get()));
        JournalReadOutcome::Complete(JournalRead {
            entries,
            next,
            has_more: remaining.len() > limit.get(),
        })
    }

    fn compact(&mut self, through: JournalCursor) -> CompactionOutcome {
        if self.cursor == 0 || through.value() < self.first_available {
            return CompactionOutcome::NoChange;
        }
        let removed = self
            .entries
            .iter()
            .take_while(|entry| entry.sequence.get() <= through.value())
            .count();
        for entry in self.entries.drain(..removed) {
            self.by_id.insert(entry.event.id, Location::Compacted);
        }
        self.first_available = through.value() + 1;
        CompactionOutcome::Compacted {
            removed,
            first_available: JournalCursor::new(self.first_available),
        }
    }
}

/// Tracks operation and outcome counts for the event-log campaign.
#[derive(Default)]
struct CampaignCounters {
    operations: [u64; 6],
    decisions: [u64; 5],
    inspections: [u64; 3],
    reads: [u64; 3],
    compactions: [u64; 2],
    projections: [u64; 3],
}

impl CampaignCounters {
    fn assert_nonzero(&self) {
        assert!(self.operations.iter().all(|count| *count > 0));
        assert!(self.decisions.iter().all(|count| *count > 0));
        assert!(self.inspections.iter().all(|count| *count > 0));
        assert!(self.reads.iter().all(|count| *count > 0));
        assert!(self.compactions.iter().all(|count| *count > 0));
        assert!(self.projections.iter().all(|count| *count > 0));
    }
}

/// Shared references passed to each step of the event-log campaign model check.
struct EventlogStep<'a> {
    seed: u64,
    identities: u64,
    page_limit: NonZeroUsize,
    key: &'a dyn Fn(u64) -> Result<StableKey<Domain>, String>,
    stream: &'a JournalStream,
    group: &'a EventGroupId,
    tag: &'a EventTag,
    version: EventVersion,
    journal: &'a MemoryEventJournal,
    retention: &'a MemoryRetentionAuthority,
    projection_store: &'a MemoryProjectionStore<usize>,
    environment: &'a Arc<Environment>,
    projection: &'a effect::eventlog::Projection<usize, ()>,
}

/// Applies one generated append step and checks the model decision.
fn step_append(
    ctx: &EventlogStep<'_>,
    model: &mut Model,
    generator: &mut u64,
    counters: &mut CampaignCounters,
) -> Result<(), Box<dyn std::error::Error>> {
    let id = EventId::from_stable((ctx.key)(next(generator) % ctx.identities)?);
    let event = if let Some(Location::Retained(entry)) = model.by_id.get(&id) {
        if next(generator) & 1 == 0 {
            entry.event.clone()
        } else {
            let mut changed = entry.event.clone();
            changed.payload = Arc::from(next(generator).to_be_bytes());
            changed
        }
    } else {
        EventEnvelope {
            journal: ctx.stream.journal.clone(),
            aggregate: ctx.stream.aggregate.clone(),
            id,
            group: ctx.group.clone(),
            tag: ctx.tag.clone(),
            version: ctx.version,
            payload: Arc::from(next(generator).to_be_bytes()),
            outcome: None,
            occurred_at: UtcMillis::new(0),
        }
    };
    let expected = JournalCursor::new(if next(generator) & 1 == 0 {
        model.cursor
    } else {
        model.cursor.saturating_sub(1)
    });
    let predicted = model.append(event.clone(), expected)?;
    if let AppendReceipt::Decided(decision) = &predicted {
        let index = match decision {
            AppendDecision::Committed(_) => 0,
            AppendDecision::Duplicate(_) => 1,
            AppendDecision::ConflictingEventId => 2,
            AppendDecision::CompactedEventId => 3,
            AppendDecision::StaleCursor { .. } => 4,
        };
        *counters.decisions.get_mut(index).ok_or("invalid decision index")? += 1;
    }
    assert_eq!(
        block_on(ctx.journal.append(event, expected).run(Arc::new(()))),
        Exit::Success(predicted),
        "seed {}: append disagrees with independent model",
        ctx.seed
    );
    Ok(())
}

/// Advances the projection and asserts agreement with the journal model.
fn step_projection(
    ctx: &EventlogStep<'_>,
    model: &Model,
    projected: &mut Option<(JournalCursor, usize)>,
    counters: &mut CampaignCounters,
) -> Result<(), Box<dyn std::error::Error>> {
    let after = projected.map_or(JournalCursor::new(0), |(cursor, _)| cursor);
    let current_count = projected.map_or(0, |(_, count)| count);
    let predicted = model.read(after, ctx.page_limit);
    let actual = block_on(
        ctx.projection
            .advance(ctx.page_limit)
            .run(Arc::clone(ctx.environment)),
    );
    match predicted {
        JournalReadOutcome::HistoryTruncated { first_available } => {
            counters.projections[2] += 1;
            assert!(
                matches!(actual, Exit::Fail(
                    ProjectionAdvanceError::HistoryTruncated { first_available: found }
                ) if found == first_available),
                "seed {}: projection did not reject truncated history",
                ctx.seed
            );
        }
        JournalReadOutcome::Complete(page) if page.entries.is_empty() => {
            counters.projections[0] += 1;
            assert!(
                matches!(actual, Exit::Success(ProjectionAdvance::Current(snapshot))
                    if snapshot.checkpoint == after && *snapshot.state == current_count),
                "seed {}: current projection disagrees with model",
                ctx.seed
            );
        }
        JournalReadOutcome::Complete(page) => {
            counters.projections[1] += 1;
            let next_count = current_count + page.entries.len();
            assert!(
                matches!(actual, Exit::Success(ProjectionAdvance::Advanced { snapshot, has_more })
                    if snapshot.checkpoint == page.next && *snapshot.state == next_count && has_more == page.has_more),
                "seed {}: advanced projection disagrees with model",
                ctx.seed
            );
            *projected = Some((page.next, next_count));
        }
        JournalReadOutcome::CursorAhead { .. } => {
            return Err("a projection checkpoint cannot exceed this model journal".into());
        }
    }
    let saved = block_on(
        ctx.projection_store
            .load(ctx.projection.key.clone())
            .run(Arc::new(())),
    );
    match *projected {
        Some((checkpoint, count)) => assert!(matches!(saved,
            Exit::Success(Some(snapshot))
            if snapshot.checkpoint == checkpoint && *snapshot.state == count)),
        None => assert!(matches!(saved, Exit::Success(None))),
    }
    Ok(())
}

/// Applies one generated append, inspect, read, compact, or projection step.
fn step_eventlog(
    choice: usize,
    ctx: &EventlogStep<'_>,
    model: &mut Model,
    projected: &mut Option<(JournalCursor, usize)>,
    generator: &mut u64,
    counters: &mut CampaignCounters,
) -> Result<(), Box<dyn std::error::Error>> {
    match choice {
        0 => step_append(ctx, model, generator, counters)?,
        1 => {
            let id = EventId::from_stable((ctx.key)(next(generator) % ctx.identities)?);
            let predicted = model.inspect(&id);
            let index = match &predicted {
                EventInspection::Present(_) => 0,
                EventInspection::Compacted => 1,
                EventInspection::Missing => 2,
            };
            *counters
                .inspections
                .get_mut(index)
                .ok_or("invalid inspection index")? += 1;
            assert_eq!(
                block_on(ctx.journal.inspect(ctx.stream.clone(), id).run(Arc::new(()))),
                Exit::Success(predicted),
                "seed {}: inspection disagrees with independent model",
                ctx.seed
            );
        }
        2 => {
            let after = JournalCursor::new(next(generator) % (model.cursor + 2));
            let predicted = model.read(after, ctx.page_limit);
            let index = match &predicted {
                JournalReadOutcome::Complete(_) => 0,
                JournalReadOutcome::HistoryTruncated { .. } => 1,
                JournalReadOutcome::CursorAhead { .. } => 2,
            };
            *counters.reads.get_mut(index).ok_or("invalid read index")? += 1;
            assert_eq!(
                block_on(
                    ctx.journal
                        .read(ctx.stream.clone(), after, ctx.page_limit)
                        .run(Arc::new(()))
                ),
                Exit::Success(predicted),
                "seed {}: page disagrees with independent model",
                ctx.seed
            );
        }
        3 => {
            let through = JournalCursor::new(next(generator) % (model.cursor + 1));
            let predicted = model.compact(through);
            *counters
                .compactions
                .get_mut(usize::from(matches!(
                    predicted,
                    CompactionOutcome::Compacted { .. }
                )))
                .ok_or("invalid compaction index")? += 1;
            assert_eq!(
                block_on(
                    ctx.journal
                        .compact(ctx.retention.permit(ctx.stream.clone(), through))
                        .run(Arc::new(()))
                ),
                Exit::Success(predicted),
                "seed {}: compaction disagrees with independent model",
                ctx.seed
            );
        }
        4 => step_projection(ctx, model, projected, counters)?,
        _ => {}
    }
    Ok(())
}

/// Validated configuration parameters for the event-log model check campaign.
struct EventlogConfig {
    seeds: u64,
    transitions: u64,
    identities: u64,
    page_limit: NonZeroUsize,
    capacity: NonZeroUsize,
    budget: Duration,
    base_seed: u64,
}

/// Loads and validates event-log campaign configuration from disk.
fn load_eventlog_config() -> Result<EventlogConfig, Box<dyn std::error::Error>> {
    let configured = std::env::var_os("EFFECT_CAMPAIGN_CONFIG").map_or_else(
        || std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/feature_campaigns.json"),
        std::path::PathBuf::from,
    );
    let config: JsonValue = std::fs::read_to_string(configured)?.parse()?;
    let seeds = number(&config, &["campaigns", "eventlog", "seeds"])?;
    let transitions = number(&config, &["campaigns", "eventlog", "transitions"])?;
    let identities = number(&config, &["campaigns", "eventlog", "identities"])?;
    let page_limit = NonZeroUsize::new(usize::try_from(number(
        &config,
        &["campaigns", "eventlog", "page_limit"],
    )?)?)
    .ok_or("zero page limit")?;
    let capacity = NonZeroUsize::new(usize::try_from(transitions)?).ok_or("zero workload")?;
    let budget = Duration::from_secs(number(&config, &["budgets", "seconds"])?);
    let base_seed = number(&config, &["seed"])?;
    assert!(seeds >= 1_000 && transitions >= 100 && identities > 0);
    Ok(EventlogConfig {
        seeds,
        transitions,
        identities,
        page_limit,
        capacity,
        budget,
        base_seed,
    })
}

/// Shared stream and event-type metadata passed into each seeded event-log run.
struct EventlogSeedTarget<'a> {
    stream: &'a JournalStream,
    group: &'a EventGroupId,
    tag: &'a EventTag,
    version: EventVersion,
}

/// Runs one seeded event-log history against the independent model.
fn run_eventlog_seed(
    cfg: &EventlogConfig,
    seed: u64,
    key: &dyn Fn(u64) -> Result<StableKey<Domain>, String>,
    target: &EventlogSeedTarget<'_>,
    counters: &mut CampaignCounters,
) -> Result<(), Box<dyn std::error::Error>> {
    let EventlogSeedTarget {
        stream,
        group,
        tag,
        version,
    } = *target;
    let journal = Arc::new(MemoryEventJournal::new(MemoryJournalCapacity {
        streams: NonZeroUsize::MIN,
        entries_per_stream: cfg.capacity,
        tombstones_per_stream: cfg.capacity,
    }));
    let projection_store = Arc::new(MemoryProjectionStore::new(NonZeroUsize::MIN));
    let environment = Arc::new(Environment {
        journal: Arc::clone(&journal),
        projections: Arc::clone(&projection_store),
    });
    let projection = projection! { key: ProjectionKey {
        id: ProjectionId::from_stable(key(2)?),
        stream: stream.clone(),
    }, version: ProjectionVersion::new(NonZeroU32::MIN), accepted: BTreeMap::from([((group.clone(), tag.clone()), version)]), initial: || 0usize, fold: |count, _| Ok::<usize, ()>(count + 1),  };
    let retention = journal.retention_authority();
    if seed == 0 {
        let unrelated = MemoryRetentionAuthority::new();
        assert_eq!(
            block_on(
                journal
                    .compact(unrelated.permit(stream.clone(), JournalCursor::new(0)))
                    .run(Arc::new(()))
            ),
            Exit::Fail(MemoryJournalError::WrongRetentionAuthority)
        );
    }
    retention
        .replay_policy(stream.clone(), ReplayRetention::DiscardHistory)
        .map_err(|error| format!("discard policy: {error:?}"))?;
    let mut model = Model::new();
    let mut projected: Option<(JournalCursor, usize)> = None;
    let mut generator = cfg.base_seed.wrapping_add(seed).max(1);
    let step_ctx = EventlogStep {
        seed,
        identities: cfg.identities,
        page_limit: cfg.page_limit,
        key,
        stream,
        group,
        tag,
        version,
        journal: &journal,
        retention: &retention,
        projection_store: &projection_store,
        environment: &environment,
        projection: &projection,
    };
    for _ in 0..cfg.transitions {
        let choice = usize::try_from(next(&mut generator) % counters.operations.len() as u64)?;
        *counters
            .operations
            .get_mut(choice)
            .ok_or("invalid operation index")? += 1;
        step_eventlog(
            choice,
            &step_ctx,
            &mut model,
            &mut projected,
            &mut generator,
            counters,
        )?;
        assert_eq!(
            block_on(journal.cursor(stream.clone()).run(Arc::new(()))),
            Exit::Success(JournalCursor::new(model.cursor)),
            "seed {seed}: cursor disagrees with independent model"
        );
    }
    Ok(())
}

#[test]
/// Verify configured journal histories agree with an independent state model.
fn configured_journal_histories_match_independent_model() -> Result<(), Box<dyn std::error::Error>>
{
    let cfg = load_eventlog_config()?;
    let namespace =
        KeyNamespace::<Domain>::new("journal").map_err(|error| format!("namespace: {error:?}"))?;
    let key = |slot| {
        StableKey::new(&namespace, [KeySegment::Unsigned(slot)])
            .map_err(|error| format!("campaign key: {error:?}"))
    };
    let stream = JournalStream {
        journal: EventJournalId::from_stable(key(0)?),
        aggregate: AggregateId::from_stable(key(1)?),
    };
    let group = EventGroupId::new("campaign").map_err(|error| format!("group: {error:?}"))?;
    let tag = EventTag::new("recorded").map_err(|error| format!("tag: {error:?}"))?;
    let version = EventVersion::new(NonZeroU32::MIN);
    let started = Instant::now();
    let mut counters = CampaignCounters::default();
    let target = EventlogSeedTarget {
        stream: &stream,
        group: &group,
        tag: &tag,
        version,
    };
    for seed in 0..cfg.seeds {
        run_eventlog_seed(&cfg, seed, &key, &target, &mut counters)?;
    }
    counters.assert_nonzero();
    assert!(
        started.elapsed() <= cfg.budget,
        "event journal campaign exceeded its time budget"
    );
    campaign_report::completed(
        "eventlog",
        &json!({
            "seeds": cfg.seeds, "transitions": cfg.transitions,
            "operations": counters.operations, "append_decisions": counters.decisions,
            "inspections": counters.inspections, "reads": counters.reads,
            "compactions": counters.compactions, "projections": counters.projections,
        }),
    )?;
    writeln!(
        std::io::stderr().lock(),
        "event journal/projection model completed {} seeds x {} transitions; operations {:?}; append decisions {:?}; inspections {:?}; reads {:?}; compactions {:?}; projections {:?}",
        cfg.seeds,
        cfg.transitions,
        counters.operations,
        counters.decisions,
        counters.inspections,
        counters.reads,
        counters.compactions,
        counters.projections
    )?;
    Ok(())
}
