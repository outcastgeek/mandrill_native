#![cfg(test)]

use super::{fix_invalid_json_escapes, trim_authoring_json_fence};
use std::borrow::Cow;

#[test]
fn unchanged_field_json_keeps_borrowed_storage() {
    for input in [
        br#"{"fields":{"a":"plain"}}"#.as_slice(),
        br#"{"a":"quote \" slash \/ backslash \\ newline \n \u1234"}"#,
        br#"outside\q {"a":"plain"}"#,
        br#"{"a":"\u12"}"#,
        br#"{"a":"trailing\"#,
    ] {
        let result = fix_invalid_json_escapes(input);
        assert!(matches!(result, Cow::Borrowed(_)));
        assert_eq!(result.as_ptr(), input.as_ptr());
        assert_eq!(result.as_ref(), input);
    }
    let fenced = " \n```json\n{\"fields\":{}}\n``` \n";
    assert_eq!(trim_authoring_json_fence(fenced), "{\"fields\":{}}");
}

#[test]
fn invalid_escapes_are_repaired_without_changing_valid_escape_or_quote_rules() {
    for (input, expected) in [
        (br#"{"x":"\q"}"#.as_slice(), br#"{"x":"\\q"}"#.as_slice()),
        (
            br#"{"x":"\q\z","y":"a\"b\j"}"#,
            br#"{"x":"\\q\\z","y":"a\"b\\j"}"#,
        ),
        (br#"{"x":"\u1234\q"}"#, br#"{"x":"\u1234\\q"}"#),
    ] {
        let result = fix_invalid_json_escapes(input);
        assert!(matches!(result, Cow::Owned(_)));
        assert_eq!(result.as_ref(), expected);
    }
}
