# Selected Service Operations and Resources

`effect.core.service` (re-exported from `effect`) provides selected-service boundaries matching Rust `crates/effect/src/service.rs`:

- **`ServiceOperation`**: Describes a receiver `Effect` (`ServiceOperation.new`), synchronous native `Outcome` (`ServiceOperation.try_sync`), or native `PendingOperation` (`ServiceOperation.try_future`). Maps only the provider error `P -> E` at its typed boundary.
- **`ServiceResource`**: Describes provider-typed acquisition and disposal (`ServiceResource.new`). Registers a single finalizer in the selection's owner scope and maps provider errors consistently on both acquisition and release while preserving primary outcomes.
- **`ServiceBindable` / `ApplicationEffect`**: Distinguishes provider operations from ordinary application `Effect`s and `ResourceBinding`s so application errors are never provider-mapped twice.
- **`ServiceContext`**: Owns the selected receiver `S` without hidden copies (`ctx.service()`) and exposes `bind`, `bind_operation`, `bind_resource`, `bind_effect`, `bind_application_resource`, and `cooperate`.
- **`ServiceBody`**: `ServiceBody.select` admits the retained mapper in caller `EffectConstruction` storage before selecting the receiver or entering the body; `ServiceBody.from_body` executes the scoped selection and settles registered finalizers before publishing the result.

## Tests and Example

- Positive test: [`tests/service/selected_service.mojo`](../tests/service/selected_service.mojo)
- Negative capture-audit test: [`tests/service/negative/borrowed_service_rejected.mojo`](../tests/service/negative/borrowed_service_rejected.mojo)
- Runnable example: [`examples/selected_service.mojo`](../examples/selected_service.mojo)
