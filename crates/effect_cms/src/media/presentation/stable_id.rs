//! Stable media presenter identities.

use sha1::{Digest, Sha1};

/// Derive the source's stable media identity from provider and raw URL.
#[must_use]
pub fn stable_media_id(provider: &str, raw_url: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(provider.trim().as_bytes());
    hasher.update(b"|");
    hasher.update(raw_url.trim().as_bytes());
    let digest = hasher.finalize();
    let mut identity = String::with_capacity(24);
    for byte in digest.iter().take(12) {
        for digit in [byte >> 4, byte & 0x0f] {
            identity.push(char::from(if digit < 10 {
                b'0' + digit
            } else {
                b'a' + (digit - 10)
            }));
        }
    }
    identity
}
