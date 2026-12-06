"""Rust-compatible Unicode White_Space over already validated UTF-8 views."""
from std.collections.string import StringSpan


def is_white_space(codepoint: Int) -> Bool:
    return (
        (codepoint >= 9 and codepoint <= 13)
        or codepoint == 32
        or codepoint == 0x85
        or codepoint == 0xA0
        or codepoint == 0x1680
        or (codepoint >= 0x2000 and codepoint <= 0x200A)
        or codepoint == 0x2028
        or codepoint == 0x2029
        or codepoint == 0x202F
        or codepoint == 0x205F
        or codepoint == 0x3000
    )


def validated_nonblank(input: Span[mut=False, UInt8, _]) -> Bool:
    """Input must be valid UTF-8; callers validate before invoking this role."""
    var text = StringSpan(unsafe_from_utf8=input)
    for value in text.codepoints():
        if not is_white_space(Int(value)):
            return True
    return False
