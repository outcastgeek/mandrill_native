"""An immutable typed AtomProgram and an R-backed derived Atom evaluator.

Recipes are cold. Evaluators run only when the returned refresh Effect runs.
The caller supplies the registry, stable AtomId and selected memory authorities.
"""
from effect.reactivity.atom import Atom, AtomError
from effect.reactivity.atom_program import AtomProgram
from effect.reactivity.atom_ref.context import AtomReadContext
from effect.reactivity.registry.runtime import AtomRegistry
from effect.reactivity.registry.identity import AtomId
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct Reading(Movable):
    var number: Int


@fieldwise_init
struct ApplicationError(Movable):
    var number: Int


@fieldwise_init
struct Application(HasMemory):
    var controls: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


def capacity(error: MemoryError) -> ApplicationError:
    return ApplicationError(error.code)


def reading() -> Reading:
    return Reading(42)


@fieldwise_init
struct Evaluate(
    Movable,
    UnsafeAuditedCapture,
    def(var AtomReadContext) -> Effect[Reading, ApplicationError, Application],
):
    var program: AtomProgram[Reading, ApplicationError, Application]

    @staticmethod
    def audit_capture():
        pass

    def __call__(
        self, var context: AtomReadContext
    ) -> Effect[Reading, ApplicationError, Application]:
        return self.program.evaluate(context^)


def make_atom(
    var registry: AtomRegistry, var id: AtomId, controls: PreparedMemory
) raises AtomError[ApplicationError] -> Atom[
    Reading, ApplicationError, Application
]:
    var construction: EffectConstruction[ApplicationError, Application]
    try:
        construction = EffectConstruction[ApplicationError, Application](
            controls.try_clone(), capacity
        )
    except error:
        raise AtomError[ApplicationError].memory(error)
    var program = AtomProgram[
        Reading, ApplicationError, Application
    ].succeed_with(construction, reading)
    return Atom[Reading, ApplicationError, Application].new(
        registry^, id^, 8, .drop_oldest, Evaluate(program^), controls
    )


@export
def construct_atom(
    var registry: AtomRegistry, var id: AtomId, var controls: PreparedMemory
) raises:
    try:
        var atom = make_atom(registry^, id^, controls)
        _ = atom^
    except:
        raise Error(
            "Atom construction refused its selected memory or primitive"
            " admission"
        )


def main():
    pass
