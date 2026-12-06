from std.testing import assert_equal
from effect.core.outcome import Defect, FailureReason
from effect.core.capture import require_owned_capture


def inspect(message: StaticString) -> StaticString:
    return message


def main() raises:
    require_owned_capture[Defect]()
    var defect = Defect(401, "random sample outside the unit interval")
    assert_equal(
        inspect(defect.diagnostic), "random sample outside the unit interval"
    )
    assert_equal(defect.code, 401)
    var reason = FailureReason[Int].defected(defect^)
    var extracted: Defect
    try:
        extracted = reason^.take_defect()
    except preserved:
        _ = preserved^
        raise Error("defect extractor rejected defect")
    assert_equal(extracted.code, 401)
    var expected = FailureReason[Int].expected(7)
    var unchanged = 0
    try:
        _ = expected^.take_defect()
    except preserved:
        try:
            unchanged = preserved^.take_expected()
        except other:
            _ = other^
            raise Error("defect extractor changed expected reason")
    assert_equal(unchanged, 7)
    print(
        "defect diagnostic remains a static span beyond String inline capacity"
    )
