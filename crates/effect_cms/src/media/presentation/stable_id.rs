//! Stable media presenter identities.

use sha1::{Digest, Sha1};

/// Number of SHA-1 digest bytes hex-encoded into a stable media identity.
const STABLE_ID_DIGEST_BYTES: usize = 12;

/// Derive the source's stable media identity from provider and raw URL.
#[must_use]
pub fn stable_media_id(provider: &str, raw_url: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(provider.trim().as_bytes());
    hasher.update(b"|");
    hasher.update(raw_url.trim().as_bytes());
    let digest = hasher.finalize();
    let mut identity = String::with_capacity(STABLE_ID_DIGEST_BYTES * 2);
    for byte in digest.iter().take(STABLE_ID_DIGEST_BYTES) {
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
