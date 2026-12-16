"""Cryptographically authenticated stateless signed-cookie sessions (`SignedCookieSessionConfig`,
`SignedCookieSessionCodec`, RFC 2104 HMAC-SHA256, FIPS 180-4 SHA-256, RFC 4648 §5 Base64url)
for `@mpkgs/mer` (`mer.session.signed_cookie`).

Zero hardcoded default secrets, zero silent clamps/truncation, and zero hand-concatenated
`Set-Cookie` headers:
- Consumer MUST supply explicit non-empty `cookie_name`, non-empty `secret_key`, and strictly
  positive `max_cookie_bytes`.
- Wire payload uses unambiguous big-endian length-prefixed binary framing + RFC 4648 §5
  Base64url + RFC 2104 HMAC-SHA256 over FIPS 180-4 SHA-256 with constant-time tag verification.
- `Set-Cookie` formatting delegates 100% to `MerCookie` (`asgi.cookies.format_cookie`).
"""

from std.collections import Array
from std.collections.string import StringSpan
from effect import HasMemory, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import SameSite
from effect_server_web import ascii_lower_eq
from ..http import MerCookie, MerError, MerRequest, MerResponse, SAMESITE_LAX
from ..security import constant_time_eq
from ..security.identity_adapter import _opt_i64_copy, _upsert_response_cookie
from .flash import MerFlashBucket, MerFlashQueue
from .session import MerSession, MerSessionEntry


# ---------------------------------------------------------------------------
# Authoritative Protocol & Cryptographic Constants (FIPS 180-4, RFC 2104, RFC 4648)
# ---------------------------------------------------------------------------

# FIPS 180-4 §5.1.1 / §6.2: SHA-256 block size (512 bits) and digest size (256 bits).
comptime SHA256_BLOCK_BYTES: Int = 64
comptime SHA256_DIGEST_BYTES: Int = 32

# RFC 2104 §2: HMAC inner and outer pad byte constants.
comptime HMAC_IPAD_BYTE: UInt8 = UInt8(0x36)
comptime HMAC_OPAD_BYTE: UInt8 = UInt8(0x5C)

# Signed cookie wire format version tag (`v1.<b64url_payload>.<b64url_hmac_sha256>`).
comptime SIGNED_COOKIE_VERSION: StaticString = StaticString("v1")

# RFC 4648 Table 2 URL-and-filename-safe Base64 alphabet (64 bytes, unpadded).
comptime _BASE64URL_ALPHABET: StaticString = StaticString(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
)


# ---------------------------------------------------------------------------
# 1. FIPS 180-4 SHA-256 & RFC 2104 HMAC-SHA256 (Stack-Only, Zero Heap Escapes)
# ---------------------------------------------------------------------------


@inline(.always)
def _rotr32(x: UInt32, n: UInt32) -> UInt32:
    return (x >> n) | (x << (UInt32(32) - n))


def _sha256_h0() -> Array[UInt32, 8]:
    """FIPS 180-4 §5.3.3 SHA-256 initial hash values (sqrt of first 8 primes).
    """
    var h: Array[UInt32, 8] = [
        UInt32(0x6A09E667),
        UInt32(0xBB67AE85),
        UInt32(0x3C6EF372),
        UInt32(0xA54FF53A),
        UInt32(0x510E527F),
        UInt32(0x9B05688C),
        UInt32(0x1F83D9AB),
        UInt32(0x5BE0CD19),
    ]
    return h^


def _sha256_k() -> Array[UInt32, 64]:
    """FIPS 180-4 §4.2.2 SHA-256 round constants (cbrt of first 64 primes)."""
    var k: Array[UInt32, 64] = [
        UInt32(0x428A2F98),
        UInt32(0x71374491),
        UInt32(0xB5C0FBCF),
        UInt32(0xE9B5DBA5),
        UInt32(0x3956C25B),
        UInt32(0x59F111F1),
        UInt32(0x923F82A4),
        UInt32(0xAB1C5ED5),
        UInt32(0xD807AA98),
        UInt32(0x12835B01),
        UInt32(0x243185BE),
        UInt32(0x550C7DC3),
        UInt32(0x72BE5D74),
        UInt32(0x80DEB1FE),
        UInt32(0x9BDC06A7),
        UInt32(0xC19BF174),
        UInt32(0xE49B69C1),
        UInt32(0xEFBE4786),
        UInt32(0x0FC19DC6),
        UInt32(0x240CA1CC),
        UInt32(0x2DE92C6F),
        UInt32(0x4A7484AA),
        UInt32(0x5CB0A9DC),
        UInt32(0x76F988DA),
        UInt32(0x983E5152),
        UInt32(0xA831C66D),
        UInt32(0xB00327C8),
        UInt32(0xBF597FC7),
        UInt32(0xC6E00BF3),
        UInt32(0xD5A79147),
        UInt32(0x06CA6351),
        UInt32(0x14292967),
        UInt32(0x27B70A85),
        UInt32(0x2E1B2138),
        UInt32(0x4D2C6DFC),
        UInt32(0x53380D13),
        UInt32(0x650A7354),
        UInt32(0x766A0ABB),
        UInt32(0x81C2C92E),
        UInt32(0x92722C85),
        UInt32(0xA2BFE8A1),
        UInt32(0xA81A664B),
        UInt32(0xC24B8B70),
        UInt32(0xC76C51A3),
        UInt32(0xD192E819),
        UInt32(0xD6990624),
        UInt32(0xF40E3585),
        UInt32(0x106AA070),
        UInt32(0x19A4C116),
        UInt32(0x1E376C08),
        UInt32(0x2748774C),
        UInt32(0x34B0BCB5),
        UInt32(0x391C0CB3),
        UInt32(0x4ED8AA4A),
        UInt32(0x5B9CCA4F),
        UInt32(0x682E6FF3),
        UInt32(0x748F82EE),
        UInt32(0x78A5636F),
        UInt32(0x84C87814),
        UInt32(0x8CC70208),
        UInt32(0x90BEFFFA),
        UInt32(0xA4506CEB),
        UInt32(0xBEF9A3F7),
        UInt32(0xC67178F2),
    ]
    return k^


def _sha256_compress(mut h: Array[UInt32, 8], block: Span[UInt8, _]):
    var w = Array[UInt32, 64](fill=UInt32(0))
    for t in range(16):
        var off = t * 4
        w[t] = (
            (UInt32(block[off]) << UInt32(24))
            | (UInt32(block[off + 1]) << UInt32(16))
            | (UInt32(block[off + 2]) << UInt32(8))
            | UInt32(block[off + 3])
        )
    for t in range(16, 64):
        var w15 = w[t - 15]
        var w2 = w[t - 2]
        var s0 = (
            _rotr32(w15, UInt32(7))
            ^ _rotr32(w15, UInt32(18))
            ^ (w15 >> UInt32(3))
        )
        var s1 = (
            _rotr32(w2, UInt32(17))
            ^ _rotr32(w2, UInt32(19))
            ^ (w2 >> UInt32(10))
        )
        w[t] = w[t - 16] + s0 + w[t - 7] + s1

    var a = h[0]
    var b = h[1]
    var c = h[2]
    var d = h[3]
    var e = h[4]
    var f = h[5]
    var g = h[6]
    var hh = h[7]
    var k = _sha256_k()

    for t in range(64):
        var big_s1 = (
            _rotr32(e, UInt32(6))
            ^ _rotr32(e, UInt32(11))
            ^ _rotr32(e, UInt32(25))
        )
        var ch = (e & f) ^ ((~e) & g)
        var temp1 = hh + big_s1 + ch + k[t] + w[t]
        var big_s0 = (
            _rotr32(a, UInt32(2))
            ^ _rotr32(a, UInt32(13))
            ^ _rotr32(a, UInt32(22))
        )
        var maj = (a & b) ^ (a & c) ^ (b & c)
        var temp2 = big_s0 + maj

        hh = g
        g = f
        f = e
        e = d + temp1
        d = c
        c = b
        b = a
        a = temp1 + temp2

    h[0] += a
    h[1] += b
    h[2] += c
    h[3] += d
    h[4] += e
    h[5] += f
    h[6] += g
    h[7] += hh


def _write_u64_be_into_block(
    mut block: Array[UInt8, 64], offset: Int, val: UInt64
):
    for i in range(8):
        block[offset + i] = UInt8((val >> UInt64((7 - i) * 8)) & UInt64(0xFF))


def _sha256_finish_stream(
    mut h: Array[UInt32, 8],
    data: Span[UInt8, _],
    total_bytes: UInt64,
) -> Array[UInt8, 32]:
    var n = len(data)
    var full_end = (n // SHA256_BLOCK_BYTES) * SHA256_BLOCK_BYTES
    var off = 0
    while off < full_end:
        _sha256_compress(h, data[off : off + SHA256_BLOCK_BYTES])
        off += SHA256_BLOCK_BYTES

    var rem = n - full_end
    var pad_block = Array[UInt8, 64](fill=UInt8(0))
    for i in range(rem):
        pad_block[i] = data[full_end + i]
    pad_block[rem] = UInt8(0x80)

    var bit_len = total_bytes * UInt64(8)
    if rem < 56:
        _write_u64_be_into_block(pad_block, 56, bit_len)
        _sha256_compress(h, Span(pad_block))
    else:
        _sha256_compress(h, Span(pad_block))
        var final_block = Array[UInt8, 64](fill=UInt8(0))
        _write_u64_be_into_block(final_block, 56, bit_len)
        _sha256_compress(h, Span(final_block))

    var digest = Array[UInt8, 32](fill=UInt8(0))
    for i in range(8):
        var word = h[i]
        digest[i * 4] = UInt8((word >> UInt32(24)) & UInt32(0xFF))
        digest[i * 4 + 1] = UInt8((word >> UInt32(16)) & UInt32(0xFF))
        digest[i * 4 + 2] = UInt8((word >> UInt32(8)) & UInt32(0xFF))
        digest[i * 4 + 3] = UInt8(word & UInt32(0xFF))
    return digest^


def sha256(data: Span[UInt8, _]) -> Array[UInt8, 32]:
    """Compute FIPS 180-4 SHA-256 digest (32 bytes) with zero heap allocation.
    """
    var h = _sha256_h0()
    return _sha256_finish_stream(h, data, UInt64(len(data)))


def _sha256_with_prefix_block(
    prefix: Array[UInt8, 64],
    msg: Span[UInt8, _],
) -> Array[UInt8, 32]:
    var h = _sha256_h0()
    _sha256_compress(h, Span(prefix))
    return _sha256_finish_stream(
        h, msg, UInt64(SHA256_BLOCK_BYTES) + UInt64(len(msg))
    )


def hmac_sha256(
    key: Span[UInt8, _],
    msg: Span[UInt8, _],
) -> Array[UInt8, 32]:
    """Compute RFC 2104 HMAC-SHA256 authentication tag (32 bytes) with zero heap allocation.
    """
    var k_block = Array[UInt8, 64](fill=UInt8(0))
    var klen = len(key)
    if klen > SHA256_BLOCK_BYTES:
        var hashed_key = sha256(key)
        for i in range(SHA256_DIGEST_BYTES):
            k_block[i] = hashed_key[i]
    else:
        for i in range(klen):
            k_block[i] = key[i]

    var ipad = Array[UInt8, 64](fill=UInt8(0))
    var opad = Array[UInt8, 64](fill=UInt8(0))
    for i in range(SHA256_BLOCK_BYTES):
        ipad[i] = k_block[i] ^ HMAC_IPAD_BYTE
        opad[i] = k_block[i] ^ HMAC_OPAD_BYTE

    var inner = _sha256_with_prefix_block(ipad, msg)
    return _sha256_with_prefix_block(opad, Span(inner))


# ---------------------------------------------------------------------------
# 2. Strict RFC 4648 §5 Unpadded Base64url Codec (Cookie-Safe ASCII)
# ---------------------------------------------------------------------------


def _utf8_from_bytes(raw: List[UInt8]) -> String:
    return String(StringSpan(unsafe_from_utf8=Span(raw)))


def base64url_encode(data: Span[UInt8, _]) -> String:
    """Encode raw bytes into unpadded RFC 4648 §5 Base64url ASCII text."""
    var alpha = _BASE64URL_ALPHABET.as_bytes()
    var n = len(data)
    if n == 0:
        return String("")
    var out = List[UInt8](capacity=((n * 4) + 2) // 3)
    var i = 0
    while i + 3 <= n:
        var v = (
            (UInt32(data[i]) << UInt32(16))
            | (UInt32(data[i + 1]) << UInt32(8))
            | UInt32(data[i + 2])
        )
        out.append(alpha[Int((v >> UInt32(18)) & UInt32(63))])
        out.append(alpha[Int((v >> UInt32(12)) & UInt32(63))])
        out.append(alpha[Int((v >> UInt32(6)) & UInt32(63))])
        out.append(alpha[Int(v & UInt32(63))])
        i += 3
    var rem = n - i
    if rem == 1:
        var v = UInt32(data[i]) << UInt32(16)
        out.append(alpha[Int((v >> UInt32(18)) & UInt32(63))])
        out.append(alpha[Int((v >> UInt32(12)) & UInt32(63))])
    elif rem == 2:
        var v = (UInt32(data[i]) << UInt32(16)) | (
            UInt32(data[i + 1]) << UInt32(8)
        )
        out.append(alpha[Int((v >> UInt32(18)) & UInt32(63))])
        out.append(alpha[Int((v >> UInt32(12)) & UInt32(63))])
        out.append(alpha[Int((v >> UInt32(6)) & UInt32(63))])
    return _utf8_from_bytes(out)


def _b64url_value(b: UInt8) -> Int:
    if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
        return Int(b - UInt8(ord("A")))
    if b >= UInt8(ord("a")) and b <= UInt8(ord("z")):
        return 26 + Int(b - UInt8(ord("a")))
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return 52 + Int(b - UInt8(ord("0")))
    if b == UInt8(ord("-")):
        return 62
    if b == UInt8(ord("_")):
        return 63
    return -1


def base64url_decode(encoded: Span[UInt8, _]) -> Optional[List[UInt8]]:
    """Strictly decode unpadded RFC 4648 §5 Base64url text, rejecting non-canonical trailing bits.
    """
    var n = len(encoded)
    var rem = n % 4
    if rem == 1:
        return None
    var out = List[UInt8](capacity=(n * 3) // 4)
    var full_end = n - rem
    var i = 0
    while i < full_end:
        var c0 = _b64url_value(encoded[i])
        var c1 = _b64url_value(encoded[i + 1])
        var c2 = _b64url_value(encoded[i + 2])
        var c3 = _b64url_value(encoded[i + 3])
        if c0 < 0 or c1 < 0 or c2 < 0 or c3 < 0:
            return None
        var v = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
        i += 4
    if rem == 2:
        var c0 = _b64url_value(encoded[i])
        var c1 = _b64url_value(encoded[i + 1])
        if c0 < 0 or c1 < 0 or (c1 & 0x0F) != 0:
            return None
        out.append(UInt8((c0 << 2) | (c1 >> 4)))
    elif rem == 3:
        var c0 = _b64url_value(encoded[i])
        var c1 = _b64url_value(encoded[i + 1])
        var c2 = _b64url_value(encoded[i + 2])
        if c0 < 0 or c1 < 0 or c2 < 0 or (c2 & 0x03) != 0:
            return None
        out.append(UInt8((c0 << 2) | (c1 >> 4)))
        out.append(UInt8(((c1 & 0x0F) << 4) | (c2 >> 2)))
    return out^


# ---------------------------------------------------------------------------
# 3. Canonical Binary Framing for `MerSession`
# ---------------------------------------------------------------------------


def _zigzag_encode_i64(val: Int64) -> UInt64:
    if val >= Int64(0):
        return UInt64(val) * UInt64(2)
    return UInt64(-(val + Int64(1))) * UInt64(2) + UInt64(1)


def _zigzag_decode_i64(u: UInt64) -> Int64:
    if (u & UInt64(1)) == UInt64(0):
        return Int64(u >> UInt64(1))
    return -Int64(u >> UInt64(1)) - Int64(1)


def _append_u32_be(mut buf: List[UInt8], val: UInt32):
    buf.append(UInt8((val >> UInt32(24)) & UInt32(0xFF)))
    buf.append(UInt8((val >> UInt32(16)) & UInt32(0xFF)))
    buf.append(UInt8((val >> UInt32(8)) & UInt32(0xFF)))
    buf.append(UInt8(val & UInt32(0xFF)))


def _append_u64_be(mut buf: List[UInt8], val: UInt64):
    for i in range(8):
        buf.append(UInt8((val >> UInt64((7 - i) * 8)) & UInt64(0xFF)))


def _append_len_str(mut buf: List[UInt8], text: String):
    var raw = text.as_bytes()
    _append_u32_be(buf, UInt32(len(raw)))
    for i in range(len(raw)):
        buf.append(raw[i])


def _read_u32_be(data: List[UInt8], mut cursor: Int) -> Optional[UInt32]:
    if cursor + 4 > len(data):
        return None
    var v = (
        (UInt32(data[cursor]) << UInt32(24))
        | (UInt32(data[cursor + 1]) << UInt32(16))
        | (UInt32(data[cursor + 2]) << UInt32(8))
        | UInt32(data[cursor + 3])
    )
    cursor += 4
    return v


def _read_u64_be(data: List[UInt8], mut cursor: Int) -> Optional[UInt64]:
    if cursor + 8 > len(data):
        return None
    var v = UInt64(0)
    for i in range(8):
        v = (v << UInt64(8)) | UInt64(data[cursor + i])
    cursor += 8
    return v


def _read_len_str(data: List[UInt8], mut cursor: Int) -> Optional[String]:
    var slen_opt = _read_u32_be(data, cursor)
    guard case .some(slen_u32) = slen_opt else:
        return None
    var slen = Int(slen_u32)
    if slen < 0 or cursor + slen > len(data):
        return None
    var sp = Span(data)[cursor : cursor + slen]
    cursor += slen
    try:
        var valid = StringSpan(from_utf8=sp)
        return String(valid)
    except:
        return None


def _serialize_session_payload(session: MerSession) -> List[UInt8]:
    var buf = List[UInt8]()
    _append_u64_be(buf, _zigzag_encode_i64(session.created_at_secs()))
    _append_u64_be(buf, _zigzag_encode_i64(session.accessed_at_secs()))

    var pid_opt = session.principal_id()
    if case .some(ref pid) = pid_opt:
        buf.append(UInt8(1))
        _append_len_str(buf, pid)
    else:
        buf.append(UInt8(0))

    _append_len_str(buf, session.csrf_token())

    var entries = session.entries()
    _append_u32_be(buf, UInt32(len(entries)))
    for i in range(len(entries)):
        _append_len_str(buf, entries[i].key)
        _append_len_str(buf, entries[i].value)

    var flash = session.flash_queues()
    var buckets = flash.buckets()
    _append_u32_be(buf, UInt32(len(buckets)))
    for i in range(len(buckets)):
        _append_len_str(buf, buckets[i].queue)
        _append_u32_be(buf, UInt32(len(buckets[i].messages)))
        for j in range(len(buckets[i].messages)):
            _append_len_str(buf, buckets[i].messages[j])

    return buf^


def _deserialize_session_payload(data: List[UInt8]) -> Optional[MerSession]:
    var cursor = 0
    var created_opt = _read_u64_be(data, cursor)
    guard case .some(created_u) = created_opt else:
        return None
    var accessed_opt = _read_u64_be(data, cursor)
    guard case .some(accessed_u) = accessed_opt else:
        return None
    var created_at = _zigzag_decode_i64(created_u)
    var accessed_at = _zigzag_decode_i64(accessed_u)

    if cursor >= len(data):
        return None
    var has_principal = data[cursor]
    cursor += 1
    var principal_id: Optional[String] = None
    if has_principal == UInt8(1):
        var pid_opt = _read_len_str(data, cursor)
        if not pid_opt:
            return None
        principal_id = pid_opt.take()
    elif has_principal != UInt8(0):
        return None

    var csrf_opt = _read_len_str(data, cursor)
    if not csrf_opt:
        return None
    var csrf_tok = csrf_opt.take()

    var entry_count_opt = _read_u32_be(data, cursor)
    guard case .some(entry_count_u) = entry_count_opt else:
        return None
    var entry_count = Int(entry_count_u)
    if entry_count < 0 or entry_count > (len(data) - cursor) // 8:
        return None
    var entries = List[MerSessionEntry](capacity=entry_count)
    for _ in range(entry_count):
        var k_opt = _read_len_str(data, cursor)
        if not k_opt:
            return None
        var v_opt = _read_len_str(data, cursor)
        if not v_opt:
            return None
        entries.append(MerSessionEntry(k_opt.take(), v_opt.take()))

    var bucket_count_opt = _read_u32_be(data, cursor)
    guard case .some(bucket_count_u) = bucket_count_opt else:
        return None
    var bucket_count = Int(bucket_count_u)
    if bucket_count < 0 or bucket_count > (len(data) - cursor) // 8:
        return None
    var buckets = List[MerFlashBucket](capacity=bucket_count)
    for _ in range(bucket_count):
        var qname_opt = _read_len_str(data, cursor)
        if not qname_opt:
            return None
        var msg_count_opt = _read_u32_be(data, cursor)
        guard case .some(msg_count_u) = msg_count_opt else:
            return None
        var msg_count = Int(msg_count_u)
        if msg_count < 0 or msg_count > (len(data) - cursor) // 4:
            return None
        var msgs = List[String](capacity=msg_count)
        for _ in range(msg_count):
            var m_opt = _read_len_str(data, cursor)
            if not m_opt:
                return None
            msgs.append(m_opt.take())
        buckets.append(MerFlashBucket(qname_opt.take(), msgs^))

    # Strictly reject trailing unparsed bytes.
    if cursor != len(data):
        return None

    return MerSession.restored(
        entries=entries^,
        flash=MerFlashQueue(buckets=buckets^),
        csrf_token=csrf_tok,
        created_at_secs=created_at,
        accessed_at_secs=accessed_at,
        principal_id=principal_id^,
    )


def _bytes_list_eq(a: List[UInt8], b: List[UInt8]) -> Bool:
    return constant_time_eq(Span(a), Span(b))


def _opt_i64_eq(a: Optional[Int64], b: Optional[Int64]) -> Bool:
    if case .some(av) = a:
        if case .some(bv) = b:
            return av == bv
        return False
    return not Bool(b)


# ---------------------------------------------------------------------------
# 4. Signed Cookie Session Configuration (`SignedCookieSessionConfig`)
# ---------------------------------------------------------------------------


struct SignedCookieSessionConfig(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Explicit consumer configuration for HMAC-SHA256 authenticated cookie sessions.

    Zero hardcoded default secrets and zero silent clamps: `cookie_name`, `secret_key`,
    and `max_cookie_bytes` must be explicitly provided by the consumer and validated.
    """

    var cookie_name: String
    var secret_key: List[UInt8]
    var path: String
    var domain: String
    var max_age_secs: Optional[Int64]
    var secure: Bool
    var http_only: Bool
    var same_site: SameSite
    var max_cookie_bytes: Int
    var timeout_secs: Optional[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        SameSite.audit_capture()

    def __init__(
        out self,
        cookie_name: String,
        var secret_key: List[UInt8],
        max_cookie_bytes: Int,
        path: String = String("/"),
        domain: String = String(""),
        max_age_secs: Optional[Int64] = None,
        secure: Bool = True,
        http_only: Bool = True,
        same_site: SameSite = SAMESITE_LAX,
        timeout_secs: Optional[Int64] = None,
    ):
        self.cookie_name = cookie_name.copy()
        self.secret_key = secret_key^
        self.path = path.copy()
        self.domain = domain.copy()
        self.max_age_secs = _opt_i64_copy(max_age_secs)
        self.secure = secure
        self.http_only = http_only
        self.same_site = same_site
        self.max_cookie_bytes = max_cookie_bytes
        self.timeout_secs = _opt_i64_copy(timeout_secs)

    def __init__(out self, *, copy: Self):
        self.cookie_name = copy.cookie_name.copy()
        self.secret_key = copy.secret_key.copy()
        self.path = copy.path.copy()
        self.domain = copy.domain.copy()
        self.max_age_secs = _opt_i64_copy(copy.max_age_secs)
        self.secure = copy.secure
        self.http_only = copy.http_only
        self.same_site = copy.same_site
        self.max_cookie_bytes = copy.max_cookie_bytes
        self.timeout_secs = _opt_i64_copy(copy.timeout_secs)

    def validate[E: Movable & Deinitable = NoneType](self) raises MerError[E]:
        """Validate all required consumer fields without silent clamping or fallback secrets.
        """
        if self.cookie_name.byte_length() == 0:
            raise MerError[E].config(
                String(
                    "SignedCookieSessionConfig: cookie_name must not be empty"
                )
            )
        if len(self.secret_key) == 0:
            raise MerError[E].config(
                String(
                    "SignedCookieSessionConfig: secret_key must not be empty"
                )
            )
        if self.max_cookie_bytes <= 0:
            raise MerError[E].config(
                String(
                    "SignedCookieSessionConfig: max_cookie_bytes must be"
                    " strictly positive"
                )
            )
        if case .some(max_age) = self.max_age_secs:
            if max_age < Int64(0):
                raise MerError[E].config(
                    String(
                        "SignedCookieSessionConfig: max_age_secs must be"
                        " non-negative"
                    )
                )
        if case .some(timeout) = self.timeout_secs:
            if timeout <= Int64(0):
                raise MerError[E].config(
                    String(
                        "SignedCookieSessionConfig: timeout_secs must be"
                        " strictly positive"
                    )
                )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cookie_name == other.cookie_name
            and _bytes_list_eq(self.secret_key, other.secret_key)
            and self.path == other.path
            and self.domain == other.domain
            and _opt_i64_eq(self.max_age_secs, other.max_age_secs)
            and self.secure == other.secure
            and self.http_only == other.http_only
            and self.same_site == other.same_site
            and self.max_cookie_bytes == other.max_cookie_bytes
            and _opt_i64_eq(self.timeout_secs, other.timeout_secs)
        )

    def write_to(self, mut writer: Some[Writer]):
        # Never log raw secret key bytes.
        writer.write(
            "SignedCookieSessionConfig(cookie_name=",
            self.cookie_name,
            ", secret_key_bytes=",
            len(self.secret_key),
            ", path=",
            self.path,
            ", secure=",
            self.secure,
            ", http_only=",
            self.http_only,
            ", same_site=",
            self.same_site,
            ", max_cookie_bytes=",
            self.max_cookie_bytes,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 5. Request Cookie Extraction Helper (Runtime Cookie Name, Live & Dummy)
# ---------------------------------------------------------------------------


def _extract_request_cookie[
    R: HasMemory & Deinitable
](req: MerRequest[R], cookie_name: String) -> Optional[String]:
    """Extract a unique named cookie from `req` (live `AsgiScope` or `DummyRequest`).

    Fails closed (`None`) if duplicate cookies share `cookie_name` to prevent cookie tossing.
    """
    var nb = cookie_name.as_bytes()
    var m = len(nb)
    if m == 0:
        return None

    var found_value = String("")
    var matches = 0

    if case .some(sc) = req.scope():
        var hdr_count = sc.header_count()
        for h_idx in range(hdr_count):
            if case .some(hdr) = sc.header_at(h_idx):
                if not ascii_lower_eq(hdr.name_bytes(), "cookie"):
                    continue
                var cb = hdr.value_bytes()
                var n = len(cb)
                var pos = 0
                while pos < n:
                    while pos < n and (
                        cb[pos] == UInt8(32)
                        or cb[pos] == UInt8(9)
                        or cb[pos] == UInt8(59)
                    ):
                        pos += 1
                    var start = pos
                    while pos < n and cb[pos] != UInt8(59):
                        pos += 1
                    var end = pos
                    while end > start and (
                        cb[end - 1] == UInt8(32) or cb[end - 1] == UInt8(9)
                    ):
                        end -= 1
                    var eq = -1
                    for i in range(start, end):
                        if cb[i] == UInt8(ord("=")):
                            eq = i
                            break
                    if eq >= 0 and (eq - start) == m:
                        var same = True
                        for j in range(m):
                            if cb[start + j] != nb[j]:
                                same = False
                                break
                        if same:
                            matches += 1
                            if matches == 1:
                                found_value = String(
                                    StringSpan(
                                        unsafe_from_utf8=cb[eq + 1 : end]
                                    )
                                )
                            else:
                                return None
        if matches == 1:
            return found_value^
        return None

    for h_idx in range(len(req._dummy_headers)):
        if not req._dummy_headers[h_idx].name_equals("cookie"):
            continue
        var cb = req._dummy_headers[h_idx].value.as_bytes()
        var n = len(cb)
        var pos = 0
        while pos < n:
            while pos < n and (
                cb[pos] == UInt8(32)
                or cb[pos] == UInt8(9)
                or cb[pos] == UInt8(59)
            ):
                pos += 1
            var start = pos
            while pos < n and cb[pos] != UInt8(59):
                pos += 1
            var end = pos
            while end > start and (
                cb[end - 1] == UInt8(32) or cb[end - 1] == UInt8(9)
            ):
                end -= 1
            var eq = -1
            for i in range(start, end):
                if cb[i] == UInt8(ord("=")):
                    eq = i
                    break
            if eq >= 0 and (eq - start) == m:
                var same = True
                for j in range(m):
                    if cb[start + j] != nb[j]:
                        same = False
                        break
                if same:
                    matches += 1
                    if matches == 1:
                        found_value = String(
                            StringSpan(unsafe_from_utf8=cb[eq + 1 : end])
                        )
                    else:
                        return None
    if matches == 1:
        return found_value^
    return None


# ---------------------------------------------------------------------------
# 6. Cryptographically Authenticated `SignedCookieSessionCodec`
# ---------------------------------------------------------------------------


struct SignedCookieSessionCodec(Copyable, Movable, UnsafeAuditedCapture):
    """HMAC-SHA256 authenticated cookie codec delegating `Set-Cookie` formatting to `MerCookie`.
    """

    var config: SignedCookieSessionConfig

    @staticmethod
    @inline(.always)
    def audit_capture():
        SignedCookieSessionConfig.audit_capture()

    def __init__(out self, var config: SignedCookieSessionConfig):
        self.config = config^

    def __init__(out self, *, copy: Self):
        self.config = copy.config.copy()

    @staticmethod
    def create[
        E: Movable & Deinitable = NoneType
    ](var config: SignedCookieSessionConfig) raises MerError[E] -> Self:
        """Construct and validate a `SignedCookieSessionCodec` up front."""
        config.validate[E]()
        return Self(config^)

    def encode_value[
        E: Movable & Deinitable = NoneType
    ](self, session: MerSession) raises MerError[E] -> String:
        """Serialize and HMAC-SHA256 sign `session` into `v1.<b64url_payload>.<b64url_mac>`.
        """
        self.config.validate[E]()
        var payload_bytes = _serialize_session_payload(session)
        var payload_b64 = base64url_encode(Span(payload_bytes))
        var signed_input = (
            String(SIGNED_COOKIE_VERSION) + String(".") + payload_b64
        )
        var mac = hmac_sha256(
            Span(self.config.secret_key), signed_input.as_bytes()
        )
        var mac_b64 = base64url_encode(Span(mac))
        var encoded = signed_input + String(".") + mac_b64
        if encoded.byte_length() > self.config.max_cookie_bytes:
            raise MerError[E].config(
                String(
                    "SignedCookieSessionCodec: encoded session exceeds"
                    " max_cookie_bytes"
                )
            )
        return encoded^

    def decode_value[
        E: Movable & Deinitable = NoneType
    ](
        self,
        raw_cookie_value: String,
        now_unix_secs: Optional[Int64] = None,
    ) raises MerError[E] -> MerSession:
        """Verify HMAC-SHA256 in constant time and decode `raw_cookie_value` into `MerSession`.
        """
        self.config.validate[E]()
        var raw = raw_cookie_value.as_bytes()
        var n = len(raw)
        if n == 0 or n > self.config.max_cookie_bytes:
            raise MerError[E].config(
                String(
                    "SignedCookieSessionCodec: cookie value empty or exceeds"
                    " max_cookie_bytes"
                )
            )

        # Split strictly into 3 `.`-delimited parts: `<version>.<payload_b64>.<mac_b64>`.
        var first_dot = -1
        var second_dot = -1
        for i in range(n):
            if raw[i] == UInt8(ord(".")):
                if first_dot < 0:
                    first_dot = i
                elif second_dot < 0:
                    second_dot = i
                else:
                    raise MerError[E].config(
                        String(
                            "SignedCookieSessionCodec: malformed cookie token"
                        )
                    )
        if first_dot <= 0 or second_dot <= first_dot + 1 or second_dot + 1 >= n:
            raise MerError[E].config(
                String("SignedCookieSessionCodec: malformed cookie token")
            )

        var version_span = raw[0:first_dot]
        var expected_ver = SIGNED_COOKIE_VERSION.as_bytes()
        if len(version_span) != len(expected_ver):
            raise MerError[E].config(
                String("SignedCookieSessionCodec: unsupported cookie version")
            )
        for i in range(len(expected_ver)):
            if version_span[i] != expected_ver[i]:
                raise MerError[E].config(
                    String(
                        "SignedCookieSessionCodec: unsupported cookie version"
                    )
                )

        var mac_b64_span = raw[second_dot + 1 : n]
        var decoded_mac_opt = base64url_decode(mac_b64_span)
        if not decoded_mac_opt:
            raise MerError[E].config(
                String("SignedCookieSessionCodec: invalid signature encoding")
            )
        var decoded_mac = decoded_mac_opt.take()
        if len(decoded_mac) != SHA256_DIGEST_BYTES:
            raise MerError[E].config(
                String("SignedCookieSessionCodec: invalid signature length")
            )

        var signed_input = raw[0:second_dot]
        var expected_mac = hmac_sha256(
            Span(self.config.secret_key), signed_input
        )
        if not constant_time_eq(Span(expected_mac), Span(decoded_mac)):
            raise MerError[E].config(
                String("SignedCookieSessionCodec: invalid HMAC signature")
            )

        var payload_b64_span = raw[first_dot + 1 : second_dot]
        var payload_bytes_opt = base64url_decode(payload_b64_span)
        if not payload_bytes_opt:
            raise MerError[E].config(
                String("SignedCookieSessionCodec: invalid payload encoding")
            )
        var payload_bytes = payload_bytes_opt.take()

        var session_opt = _deserialize_session_payload(payload_bytes)
        if not session_opt:
            raise MerError[E].config(
                String("SignedCookieSessionCodec: malformed session payload")
            )
        var session = session_opt.take()

        if case .some(timeout) = self.config.timeout_secs:
            if case .some(now_secs) = now_unix_secs:
                if now_secs - session.accessed_at_secs() > timeout:
                    raise MerError[E].config(
                        String("SignedCookieSessionCodec: session expired")
                    )

        return session^

    def try_decode_value(
        self,
        raw_cookie_value: String,
        now_unix_secs: Optional[Int64] = None,
    ) -> Optional[MerSession]:
        """Verify and decode `raw_cookie_value`, returning `None` if malformed, tampered, or expired.
        """
        try:
            return self.decode_value[NoneType](
                raw_cookie_value, now_unix_secs=now_unix_secs
            )
        except:
            return None

    def build_cookie[
        E: Movable & Deinitable = NoneType
    ](self, session: MerSession) raises MerError[E] -> MerCookie:
        """Build a `MerCookie` carrying the signed session value (or deletion cookie if invalidated).
        """
        self.config.validate[E]()
        if session.is_invalidated():
            return MerCookie.deletion(
                self.config.cookie_name,
                path=self.config.path,
                domain=self.config.domain,
            )
        var encoded = self.encode_value[E](session)
        var cookie = MerCookie(
            self.config.cookie_name,
            encoded,
            path=self.config.path,
            domain=self.config.domain,
            secure=self.config.secure,
            http_only=self.config.http_only,
            same_site=self.config.same_site,
        )
        if case .some(max_age) = self.config.max_age_secs:
            cookie = cookie.with_max_age(max_age)
        return cookie^

    def format_set_cookie[
        E: Movable & Deinitable = NoneType
    ](self, session: MerSession, alloc: RegionAllocator) raises MerError[
        E
    ] -> String:
        """Format the signed session cookie via `MerCookie` (`asgi.cookies.format_cookie`).
        """
        var cookie = self.build_cookie[E](session)
        try:
            return cookie.format_string(alloc)
        except asgi_err:
            raise MerError[E].from_asgi(asgi_err)

    def save_to_response[
        E: Movable & Deinitable = NoneType
    ](self, session: MerSession, mut resp: MerResponse) raises MerError[E]:
        """Attach the signed session `MerCookie` (or deletion cookie) onto `resp` when modified.
        """
        if not session.is_modified() and not session.is_invalidated():
            return
        var cookie = self.build_cookie[E](session)
        _upsert_response_cookie(resp, cookie)

    def load_from_request[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], now_unix_secs: Int64 = Int64(0)) -> MerSession:
        """Load and authenticate a `MerSession` from `req`'s cookie header, or create a fresh session.
        """
        var cookie_opt = _extract_request_cookie(req, self.config.cookie_name)
        if case .some(ref raw_val) = cookie_opt:
            var now_opt: Optional[Int64] = None
            if Bool(self.config.timeout_secs):
                now_opt = now_unix_secs
            var restored_opt = self.try_decode_value(
                raw_val, now_unix_secs=now_opt
            )
            if restored_opt:
                var restored = restored_opt.take()
                if now_unix_secs != Int64(0):
                    restored.touch(now_unix_secs)
                return restored^
        return MerSession(created_at_secs=now_unix_secs, is_new=True)
