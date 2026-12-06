# Singleton ownership

`ClusterSingleton.new(address).run(...)` is a cold Effect description. Its
environment supplies `HasClusterActivationStore`, `HasWallClock`, and memory.
It starts no scheduler and supplies no physical durability guarantee.

An activated lease runs the supplied body under the original environment.
Already-active and busy leases return `SingletonOutcome.busy` without entering
the body. Successful bodies passivate; failed, interrupted or defected bodies
abandon ownership. Cleanup obtains a fresh wall-clock reading and retains the
exact activation owner. Outstanding claims prevent successful passivation.

Each evaluation owns a separate owner record. The canonical protected
finalization wrapper admits its cleanup before activation can call the store.
The owner stays retained through body-construction refusal, body settlement,
and cleanup. No environment clone or separate execution engine is used.

`SingletonError[Body, Activation, Clock]` keeps body, activation, clock,
uncertain passivation, uncertain abandonment and outstanding-claim failures
distinct. Cleanup failures join the original primary outcome. Physical
refusals use the caller's `EffectConstruction` policy.

`SingletonOutcome` provides `is_ran`, consuming `take_ran` and `take_busy`;
selecting the wrong arm returns the intact outcome as a typed error.

[Consumer source](../tests/cluster/singleton.mojo) covers success/passivation,
body failure/abandonment and busy ownership using the actual prepared store.
It has been compiled and linked; execution remains deferred under the
whole-goal execution restriction.
