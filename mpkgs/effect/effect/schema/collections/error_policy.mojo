"""Checked callback roles without dependent generic default arguments."""
from std.builtin.rebind import rebind_var
from ..issue import SchemaIssue
from ..prepared_codec import PreparedCodec
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct _SchemaIdentityMap(Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct _SchemaIdentityClassify(Movable, UnsafeAuditedCapture):
    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct CheckedMap[C: PreparedCodec, F: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, def(var SchemaIssue) -> C.Error
):
    var callback: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        comptime if Self.F == _SchemaIdentityMap:
            comptime assert (
                Self.C.Error == SchemaIssue
            ), "default collection mapper requires SchemaIssue"
        else:
            comptime assert conforms_to(
                Self.F, def(var SchemaIssue) -> Self.C.Error
            ), (
                "collection mapper must consume SchemaIssue and return the"
                " exact child error type"
            )

    def __call__(self, var issue: SchemaIssue) -> Self.C.Error:
        comptime if Self.F == _SchemaIdentityMap:
            comptime assert (
                Self.C.Error == SchemaIssue
            ), "default collection mapper requires SchemaIssue"
            return rebind_var[Self.C.Error](issue^)
        elif conforms_to(Self.F, def(var SchemaIssue) -> Self.C.Error):
            return self.callback(issue^)
        else:
            comptime assert False, (
                "collection mapper must consume SchemaIssue and return the"
                " exact child error type"
            )


@fieldwise_init
struct CheckedClassify[C: PreparedCodec, G: Movable & Deinitable](
    Movable,
    UnsafeAuditedCapture,
    def(var C.Error) -> Outcome[SchemaIssue, C.Error],
):
    var callback: Self.G

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.G]()
        comptime if Self.G == _SchemaIdentityClassify:
            comptime assert (
                Self.C.Error == SchemaIssue
            ), "default collection classifier requires SchemaIssue"
        else:
            comptime assert conforms_to(
                Self.G,
                def(var Self.C.Error) -> Outcome[SchemaIssue, Self.C.Error],
            ), (
                "collection classifier must consume the exact child error type"
                " and preserve its remainder"
            )

    def __call__(
        self, var error: Self.C.Error
    ) -> Outcome[SchemaIssue, Self.C.Error]:
        comptime if Self.G == _SchemaIdentityClassify:
            comptime assert (
                Self.C.Error == SchemaIssue
            ), "default collection classifier requires SchemaIssue"
            return .success(rebind_var[SchemaIssue](error^))
        elif conforms_to(
            Self.G, def(var Self.C.Error) -> Outcome[SchemaIssue, Self.C.Error]
        ):
            return self.callback(error^)
        else:
            comptime assert False, (
                "collection classifier must consume the exact child error type"
                " and preserve its remainder"
            )
