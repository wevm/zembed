import gc
N = gc._native
import hashlib


def say(f, *a):
    try:
        print(f(*a))
    except Exception as e:
        print(type(e).__name__, e)


# Each algorithm on both sides of its block: 64, 128, 136 and 168 bytes.
for n in (0, 55, 56, 64, 111, 112, 128, 135, 136, 168, 200):
    data = bytes(i * 7 & 255 for i in range(n))
    for name in ("md5", "sha1", "sha224", "sha256", "sha384", "sha512", "sha3_224", "sha3_512", "blake2b", "blake2s"):
        h = hashlib.new(name, data[:9])
        h.update(data[9:])
        print(h.hexdigest()[:24], end=" ")
    print(hashlib.shake_128(data).hexdigest(200)[-16:], hashlib.shake_256(data).hexdigest(5))
print(hashlib.blake2b(b"x", digest_size=20, key=b"k" * 64, salt=b"s", person=b"p", fanout=2, depth=3, leaf_size=9,
                      node_offset=2 ** 40, node_depth=1, inner_size=64, last_node=True).hexdigest())
print(hashlib.pbkdf2_hmac("sha256", b"p", b"s", 2).hex())
work = bytearray(128 * 6)
work[:5] = b"seeds"
print(N.scrypt_romix(work, 4), hashlib.md5(work).hexdigest())
for a in ((14,), (12,), (None,), (2 ** 70,)):
    say(N.hash_new, *a)
state = N.hash_new(3)
for a in ((b"", b""), (state[1:], b""), (bytearray(b"\x20"), b""), (state, "x"), (state, None)):
    say(N.hash_update, *a)
# The byte after the block holds its length, which a valid state keeps below 64.
state[1 + 32 + 64] = 64
say(N.hash_update, state, b"")
say(N.hash_digest, state, 0)
for a in ((N.hash_new(10), -1), (N.hash_new(10), 2 ** 29), (N.hash_new(10), 0), (N.hash_new(3), None)):
    say(N.hash_digest, *a)
for a in ((work, 3), (work, 1), (work, 8), (b"", 2), (bytearray(), 2), (work, "a")):
    say(N.scrypt_romix, *a)
