"""Heterogeneous bindings retain already-typed programs, never erased values."""
from .description import HydrationDescription, HydrationRuntimeError
from .environment import HydrationEnvironment, import_environment
from .operations import export_description, memory_error
from .types import HydrationImportOutcome
from ..registry.identity import AtomId
from ..atom_ref.runtime import AtomRef
from ...core.computation import Effect, EffectConstruction
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues


@fieldwise_init
struct HydrationBinding[B: Movable & Deinitable, E: HydrationRuntimeError](
    Movable
):
    var atom: AtomId
    var export: Effect[Self.B, Self.E, HydrationEnvironment]
    var import_: Effect[HydrationImportOutcome, Self.E, HydrationEnvironment]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.atom.try_clone(),
            self.export.try_clone_shared(),
            self.import_.try_clone_shared(),
        )


def make_binding[
    D: HydrationDescription
](
    source: AtomRef[D.A], description: D, controls: PreparedMemory
) raises MemoryError -> HydrationBinding[D.Encoded, D.Error]:
    var selected = EffectConstruction[D.Error, HydrationEnvironment](
        controls.try_clone(), memory_error[D.Error]
    )
    var export = export_description[D, HydrationEnvironment](
        source, description, selected
    )
    var import_ = import_environment[D](source, description, selected)
    var export_error = export.construction_error()
    if export_error:
        raise export_error.take()
    var import_error = import_.construction_error()
    if import_error:
        raise import_error.take()
    var retained_controls = controls.try_clone()
    var shared_export = export.try_clone_recipe(retained_controls)
    var shared_import = import_.try_clone_recipe(retained_controls)
    return HydrationBinding[D.Encoded, D.Error](
        source.id().try_clone(), shared_export^, shared_import^
    )


def clone_bindings[
    B: Movable & Deinitable, E: HydrationRuntimeError
](
    bindings: PreparedValues[HydrationBinding[B, E]], controls: PreparedMemory
) raises MemoryError -> PreparedValues[HydrationBinding[B, E]]:
    var copied = PreparedValues[HydrationBinding[B, E]](controls, len(bindings))
    for index in range(len(bindings)):
        ref binding = bindings.as_span()[index]
        copied.append(binding.try_clone())
    return copied^


def insert_binding[
    B: Movable & Deinitable, E: HydrationRuntimeError
](
    mut bindings: PreparedValues[HydrationBinding[B, E]],
    var binding: HydrationBinding[B, E],
) raises MemoryError:
    # All output capacity is admitted before custody starts to move. Rotating
    # the initialized prefix uses no auxiliary allocation or application cast.
    var pending = Optional[HydrationBinding[B, E]](value=binding^)
    var count = len(bindings)
    for index in range(count):
        var old = bindings.pop_front()
        if pending and pending.value().atom.less(old.value().atom):
            bindings.append(pending.take())
        bindings.append(old.take())
    if pending:
        bindings.append(pending.take())
