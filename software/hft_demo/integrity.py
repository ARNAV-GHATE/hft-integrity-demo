"""Integrity checks over weight memory: CRC-32 (unkeyed, linear) and SipHash-2-4 (keyed MAC).

Weights are split into fixed-size blocks; a reference tag per block is computed at load
time and stored in "trusted storage" (here: a Python object the attacker never touches).
"""
import struct
import zlib

MASK = (1 << 64) - 1


def _rotl(x, b):
    return ((x << b) | (x >> (64 - b))) & MASK


def siphash24(key: bytes, msg: bytes) -> int:
    """Reference SipHash-2-4 (Aumasson & Bernstein, 2012). Returns a 64-bit tag."""
    assert len(key) == 16
    k0, k1 = struct.unpack("<QQ", key)
    v0 = k0 ^ 0x736F6D6570736575
    v1 = k1 ^ 0x646F72616E646F6D
    v2 = k0 ^ 0x6C7967656E657261
    v3 = k1 ^ 0x7465646279746573

    def rounds(n):
        nonlocal v0, v1, v2, v3
        for _ in range(n):
            v0 = (v0 + v1) & MASK; v1 = _rotl(v1, 13); v1 ^= v0; v0 = _rotl(v0, 32)
            v2 = (v2 + v3) & MASK; v3 = _rotl(v3, 16); v3 ^= v2
            v0 = (v0 + v3) & MASK; v3 = _rotl(v3, 21); v3 ^= v0
            v2 = (v2 + v1) & MASK; v1 = _rotl(v1, 17); v1 ^= v2; v2 = _rotl(v2, 32)

    full = len(msg) // 8 * 8
    for i in range(0, full, 8):
        m = struct.unpack_from("<Q", msg, i)[0]
        v3 ^= m; rounds(2); v0 ^= m
    tail = msg[full:] + b"\x00" * (7 - (len(msg) - full))
    m = int.from_bytes(tail, "little") | ((len(msg) & 0xFF) << 56)
    v3 ^= m; rounds(2); v0 ^= m
    v2 ^= 0xFF; rounds(4)
    return v0 ^ v1 ^ v2 ^ v3


def crc32(block: bytes) -> int:
    return zlib.crc32(block) & 0xFFFFFFFF


def split_blocks(buf: bytes, block_size: int):
    return [buf[i:i + block_size] for i in range(0, len(buf), block_size)]


class BlockVerifier:
    """Per-block tags held in trusted storage. mode: 'crc32' or 'siphash'."""

    def __init__(self, mode: str, block_size: int = 64, key: bytes = None):
        self.mode, self.block_size, self.key = mode, block_size, key
        if mode == "siphash" and key is None:
            raise ValueError("SipHash needs a secret key")
        self.ref_tags = None

    def _tag(self, block: bytes) -> int:
        return crc32(block) if self.mode == "crc32" else siphash24(self.key, block)

    def enroll(self, buf: bytes):
        """Load-time: compute reference tags from the trusted golden model."""
        self.ref_tags = [self._tag(b) for b in split_blocks(buf, self.block_size)]

    def verify(self, buf: bytes):
        """Return list of block indices whose tag no longer matches."""
        return [i for i, b in enumerate(split_blocks(buf, self.block_size))
                if self._tag(b) != self.ref_tags[i]]


def _self_test():
    # Official SipHash-2-4 test vector: key = 00..0f, msg = 00..0e (15 bytes)
    assert siphash24(bytes(range(16)), bytes(range(15))) == 0xA129CA6149BE45E5
    assert crc32(b"123456789") == 0xCBF43926  # standard CRC-32 check value


_self_test()
