"""Ordinary metric identity bytes and label rows use their selected region."""
from std.collections import Dict
from std.testing import assert_equal, assert_true
from effect.memory.storage import PreparedMemory
from effect.services.metric import MetricName, MetricLabels


def text(size: Int, byte: StringSpan) -> String:
    var value = String()
    for _ in range(size):
        value += byte
    return value^


def escaped_identity() raises -> Tuple[MetricName, MetricLabels]:
    var memory = PreparedMemory(48, 256)
    var initial = memory.usage().active_payload
    var name = MetricName(text(1024, "n"), memory)
    assert_true(memory.usage().active_payload - initial >= 1024)
    var named = memory.usage().active_payload
    var input: Dict[String, String] = {"z": text(1024, "v"), "a": "first"}
    var labels = MetricLabels(input^, memory)
    # A control wrapper alone cannot account for these initialized UTF-8 bytes.
    assert_true(memory.usage().active_payload - named >= 1024 + 1 + 1 + 5)
    var retained = labels.try_clone()
    _ = labels^
    return name^, retained^


def main() raises:
    var memory = PreparedMemory(32, 256)
    var before = memory.usage().active_payload
    var empty = MetricLabels()
    var empty_clone = empty.try_clone()
    assert_equal(len(empty.as_map()), 0)
    assert_equal(memory.usage().active_payload, before)
    assert_true(empty == empty_clone)

    var name, labels = escaped_identity()
    assert_equal(name.as_str().byte_length(), 1024)
    var name_clone = name.try_clone()
    assert_true(name == name_clone)
    var map = labels.as_map()
    assert_equal(len(map), 2)
    var entries = map.items()
    var first = entries.__next__()
    var second = entries.__next__()
    assert_equal(first.key, "a")
    assert_equal(first.value, "first")
    assert_equal(second.key, "z")
    assert_equal(second.value.byte_length(), 1024)
    assert_true("a" in map)
    assert_equal(map["a"], "first")
    assert_true(not Bool(map.get("absent")))
    var reversed: Dict[String, String] = {"a": "first", "z": text(1024, "v")}
    var same = MetricLabels(reversed^, memory)
    assert_true(labels == same)
    assert_true(not labels < same)
    assert_true(empty < labels)
    var changed: Dict[String, String] = {"a": "second", "z": text(1024, "v")}
    var later = MetricLabels(changed^, memory)
    assert_true(labels < later)
