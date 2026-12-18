"""Pure-Mojo zero-socket testing harness (`mer.testing`) for `@mpkgs/mer`.

Mirrors `pyramid.testing` (`DummyRequest`, `DummyResource`, `DummySecurityPolicy`,
`DummyAclSecurityPolicy`, `test_config`) strictly inside consumer-owned regional
`MerDummyMemory` with zero sockets, zero Rust FFI, and deterministic
`check_zero_leaks() == 0` verification.
"""

from .dummy_request import (
    DummyRequest,
    DummyTestEnv,
    MerDummyMemory,
    dummy_matchdict,
    make_dummy_request,
    make_dummy_request_from_memory,
    read_trace_entries,
)
from .dummy_resource import DummyResource
from .dummy_security import (
    DUMMY_FORGET_HEADER,
    DUMMY_FORGET_VALUE,
    DUMMY_REMEMBER_HEADER,
    DummyAclSecurityPolicy,
    DummySecurityPolicy,
)
from .test_config import (
    MerTestFailurePolicy,
    MerTestHarness,
    expect_exit_ok,
    run_test_effect,
    run_test_effect_exit,
    test_config,
)
