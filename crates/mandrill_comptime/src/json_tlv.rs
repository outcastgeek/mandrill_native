//! Compile-time RFC 8259 JSON parser encoding into the compact little-endian
//! binary TLV AST wire format shared with `cl/effect/json-codec.lisp`.

/// Compact binary TLV wire tags matching `crates/mandrill_runtime/src/effect_ops.rs`.
const JSON_TLV_NULL: u8 = 0;
const JSON_TLV_BOOL: u8 = 1;
const JSON_TLV_INT: u8 = 2;
const JSON_TLV_FLOAT: u8 = 3;
const JSON_TLV_STRING: u8 = 4;
const JSON_TLV_ARRAY: u8 = 5;
const JSON_TLV_OBJECT: u8 = 6;

fn encode_json_value_tlv(
    val: &serde_json::Value,
    depth: u32,
    max_depth: u32,
    out: &mut Vec<u8>,
) -> Result<(), String> {
    match val {
        serde_json::Value::Null => {
            out.push(JSON_TLV_NULL);
            Ok(())
        }
        serde_json::Value::Bool(flag) => {
            out.push(JSON_TLV_BOOL);
            out.push(u8::from(*flag));
            Ok(())
        }
        serde_json::Value::Number(num) => {
            if let Some(i) = num.as_i64() {
                out.push(JSON_TLV_INT);
                out.extend_from_slice(&i.to_le_bytes());
                Ok(())
            } else if let Some(f) = num.as_f64()
                && f.is_finite()
            {
                out.push(JSON_TLV_FLOAT);
                out.extend_from_slice(&f.to_le_bytes());
                Ok(())
            } else {
                Err("JSON number out of signed 64-bit integer / finite f64 range".to_owned())
            }
        }
        serde_json::Value::String(s) => {
            let len = u32::try_from(s.len()).map_err(|_| "JSON string exceeds u32 length".to_owned())?;
            out.push(JSON_TLV_STRING);
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(s.as_bytes());
            Ok(())
        }
        serde_json::Value::Array(items) => {
            let next_depth = depth
                .checked_add(1)
                .ok_or_else(|| "JSON nesting depth overflow".to_owned())?;
            if next_depth > max_depth {
                return Err(format!("JSON nesting depth exceeds max_depth ({max_depth})"));
            }
            let count =
                u32::try_from(items.len()).map_err(|_| "JSON array exceeds u32 length".to_owned())?;
            out.push(JSON_TLV_ARRAY);
            out.extend_from_slice(&count.to_le_bytes());
            for item in items {
                encode_json_value_tlv(item, next_depth, max_depth, out)?;
            }
            Ok(())
        }
        serde_json::Value::Object(map) => {
            let next_depth = depth
                .checked_add(1)
                .ok_or_else(|| "JSON nesting depth overflow".to_owned())?;
            if next_depth > max_depth {
                return Err(format!("JSON nesting depth exceeds max_depth ({max_depth})"));
            }
            let count =
                u32::try_from(map.len()).map_err(|_| "JSON object exceeds u32 length".to_owned())?;
            out.push(JSON_TLV_OBJECT);
            out.extend_from_slice(&count.to_le_bytes());
            for (key, field_val) in map {
                let klen = u32::try_from(key.len())
                    .map_err(|_| "JSON object key exceeds u32 length".to_owned())?;
                out.extend_from_slice(&klen.to_le_bytes());
                out.extend_from_slice(key.as_bytes());
                encode_json_value_tlv(field_val, next_depth, max_depth, out)?;
            }
            Ok(())
        }
    }
}

/// Strictly parse RFC 8259 UTF-8 JSON bytes via `serde_json` within `max_depth >= 1`
/// and encode into the compact little-endian TLV wire format.
pub fn parse_json_to_tlv(input: &[u8], max_depth: u32) -> Result<Vec<u8>, String> {
    if max_depth == 0 {
        return Err("max_depth must be >= 1".to_owned());
    }
    let parsed: serde_json::Value =
        serde_json::from_slice(input).map_err(|err| format!("invalid RFC 8259 JSON: {err}"))?;
    let mut out = Vec::new();
    encode_json_value_tlv(&parsed, 0, max_depth, &mut out)?;
    Ok(out)
}
