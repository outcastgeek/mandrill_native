//! URL components needed by media classification and provider inference.

pub(super) struct MediaUrl {
    /// Parsed authority host used to classify the media provider.
    pub host: Vec<u8>,
    /// Decoded path used to inspect media URL segments.
    pub path: Vec<u8>,
}

pub(super) fn parse(raw: &[u8]) -> Option<MediaUrl> {
    let (raw, fragment) = split(raw, b'#');
    // Fragments are decoded separately; queries retain arbitrary escape text.
    if let Some(fragment) = fragment {
        unescape(fragment, Mode::Path)?;
    }
    if raw.iter().any(|byte| *byte < 0x20 || *byte == 0x7f) {
        return None;
    }
    let mut rest = raw;
    let mut scheme = &b""[..];
    for (index, byte) in raw.iter().copied().enumerate() {
        match byte {
            b'a'..=b'z' | b'A'..=b'Z' => {}
            b'0'..=b'9' | b'+' | b'-' | b'.' if index > 0 => {}
            b':' => {
                if index == 0 {
                    return None;
                }
                scheme = raw.get(..index)?;
                rest = raw.get(index + 1..)?;
                break;
            }
            _ => break,
        }
    }
    rest = split(rest, b'?').0;
    if !rest.starts_with(b"/") {
        if !scheme.is_empty() {
            return Some(MediaUrl {
                host: Vec::new(),
                path: Vec::new(),
            });
        }
        if split(rest, b'/').0.contains(&b':') {
            return None;
        }
    }
    let host = if rest.starts_with(b"//") && (!scheme.is_empty() || !rest.starts_with(b"///")) {
        let without_prefix = rest.strip_prefix(b"//")?;
        let (authority, path) = split(without_prefix, b'/');
        rest = match path {
            Some(_) => without_prefix.get(authority.len()..)?,
            None => b"",
        };
        let authority = if let Some(index) = authority.iter().rposition(|byte| *byte == b'@') {
            let userinfo = authority.get(..index)?;
            if !crate::url_text::valid_raw_userinfo(std::str::from_utf8(userinfo).ok()?) {
                return None;
            }
            unescape(userinfo, Mode::Path)?;
            authority.get(index + 1..)?
        } else {
            authority
        };
        parse_host(authority, scheme)?
    } else {
        Vec::new()
    };
    Some(MediaUrl {
        host,
        path: unescape(rest, Mode::Path)?,
    })
}

fn split(raw: &[u8], delimiter: u8) -> (&[u8], Option<&[u8]>) {
    let mut parts = raw.splitn(2, |byte| *byte == delimiter);
    (parts.next().unwrap_or_default(), parts.next())
}

fn parse_host(raw: &[u8], scheme: &[u8]) -> Option<Vec<u8>> {
    if raw
        .iter()
        .rposition(|byte| *byte == b'[')
        .is_some_and(|index| index > 0)
    {
        return None;
    }
    if raw.starts_with(b"[") {
        let close = raw.iter().rposition(|byte| *byte == b']')?;
        if !valid_port(raw.get(close + 1..)?) {
            return None;
        }
        let raw = raw.get(1..close)?;
        let host = if let Some(zone) = raw.windows(3).position(|bytes| bytes == b"%25") {
            let mut host = unescape(raw.get(..zone)?, Mode::Host)?;
            host.extend(unescape(raw.get(zone..)?, Mode::Zone)?);
            host
        } else {
            unescape(raw, Mode::Host)?
        };
        let (address, zone) = split(&host, b'%');
        if zone.is_some_and(<[u8]>::is_empty) {
            return None;
        }
        std::str::from_utf8(address)
            .ok()?
            .parse::<std::net::Ipv6Addr>()
            .ok()?;
        return Some(host);
    }
    let host = if let Some(first_colon) = raw.iter().position(|byte| *byte == b':') {
        let colon = if scheme.eq_ignore_ascii_case(b"http") || scheme.eq_ignore_ascii_case(b"https")
        {
            first_colon
        } else {
            raw.iter().rposition(|byte| *byte == b':')?
        };
        if !valid_port(raw.get(colon..)?) {
            return None;
        }
        raw.get(..colon)?
    } else {
        raw
    };
    unescape(host, Mode::Host)
}

fn valid_port(port: &[u8]) -> bool {
    match port.split_first() {
        None => true,
        Some((b':', digits)) => digits.iter().all(u8::is_ascii_digit),
        Some(_) => false,
    }
}

#[derive(Clone, Copy)]
enum Mode {
    Path,
    Host,
    Zone,
}

fn host_byte(byte: u8) -> bool {
    byte >= 0x80 || byte.is_ascii_alphanumeric() || b"!$&'()*+,;=:-._~[]\"<>".contains(&byte)
}

fn unescape(raw: &[u8], mode: Mode) -> Option<Vec<u8>> {
    let mut decoded = Vec::with_capacity(raw.len());
    let mut index = 0;
    while let Some(&byte) = raw.get(index) {
        if byte == b'%' {
            let high = u8::try_from(char::from(*raw.get(index + 1)?).to_digit(16)?).ok()?;
            let low = u8::try_from(char::from(*raw.get(index + 2)?).to_digit(16)?).ok()?;
            let value = high * 16 + low;
            if matches!(mode, Mode::Host) && value < 0x80 && value != b'%' {
                return None;
            }
            if matches!(mode, Mode::Zone) && value != b'%' && value != b' ' && !host_byte(value) {
                return None;
            }
            decoded.push(value);
            index += 3;
        } else {
            if !matches!(mode, Mode::Path) && !host_byte(byte) {
                return None;
            }
            decoded.push(byte);
            index += 1;
        }
    }
    Some(decoded)
}
