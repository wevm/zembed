import gc
N = gc._native
import bz2
import lzma
import zlib


def say(f, *a):
    try:
        r = f(*a)
        print(r if len(repr(r)) < 200 else (len(repr(r)), hash(r)))
    except Exception as e:
        print(type(e).__name__, e)


text = b"".join(b"line %d of the text\n" % (i % 13) for i in range(60))
noise = bytes((i * i * 31 + i // 3) % 251 for i in range(300))
for data in (b"", b"a", b"ab" * 300, text, noise):
    for level in (0, 1, 6, 9):
        for wbits in (15, -15, 31, 9):
            z = zlib.compressobj(level, zlib.DEFLATED, wbits)
            packed = z.compress(data[:100]) + z.flush(zlib.Z_SYNC_FLUSH) + z.compress(data[100:]) + z.flush()
            assert zlib.decompress(packed, wbits) == data
            print(len(packed), zlib.adler32(packed), end=" ")
    print(zlib.adler32(data, 7), zlib.crc32(data))
    b = bz2.compress(data, 1)
    x = [lzma.compress(data, check=c) for c in (0, 1, 4, 10)] + [lzma.compress(data, lzma.FORMAT_ALONE)]
    assert bz2.decompress(b + b) == data * 2
    assert all(lzma.decompress(p) == data for p in x)
    print(b[-9:], [(len(p), zlib.crc32(p)) for p in x])
packed = zlib.compress(text)
d = zlib.decompressobj()
print(len(d.decompress(packed + b"tail", 50)), len(d.unconsumed_tail), len(d.decompress(d.unconsumed_tail)), d.unused_data)
head = b"\x1f\x8b\x08\x1e" + bytes(6) + b"\x02\0xyname\0note\0"
head += (zlib.crc32(head) & 0xffff).to_bytes(2, "little")
body = zlib.compress(b"body", 6, 31)[10:]
for i, bad in enumerate((head + body, head[:-1] + b"?" + body, head[:12], packed[:-1], packed[:1], packed[:-1] + b"?",
                         b"\x78\x9d", b"\x79\x9b", b"\x88\x1c", b"\x78\xbb\0\0\0\1", b"\x1f\x8b\x08\xe0")):
    say(N.zlib_inflate, bad, 47, None, 0, -1)
for raw in (b"\x07", b"\x01\0\0\0\0", b"\x03\x02", b"\x05\0", b"\x4b\x04\x12\0", b"\x04\xfe\xff", b"\x4b"):
    say(N.zlib_inflate, raw, -15, None, 0, -1)
for a in ((text, 99, None, 0, -1), (packed, 15, None, 5, 7), (packed, 15, None, 0, 0), ("x", 15, None, 0, 0)):
    say(N.zlib_inflate, *a)
for a in ((b"", 10, 15, 0, (), True, None), (b"", 1, 8, 0, (1,), True, None), (b"ab", 1, 8, 0, (2, 1), True, None),
          (b"ab", 1, 8, 0, [], True, None), (b"abc", 6, 15, 2, (1, 1), False, b"dict"), (b"abc", 6, 7, 0, (), True, None)):
    say(N.zlib_deflate, *a)
for a in ((b"a", 0xffffffff), (b"ab", 0xffffffff), (b"", 0xffffffff), (b"", -1)):
    say(N.zlib_adler32, *a)
b = bz2.compress(text)
for a in ((b[:-5], 32, 9, 0), (b, 32, 9, 1), (b, 33, 9, 0), (b[:20] + b"?" + b[21:], 32, 9, 0), (b, -1, 9, 0), (b, 32, 0, 0)):
    say(N.bz2_decode, *a)
for a in ((text, 1, False, 0, -1, 0), (text, 1, True, 5, 3, 7), (b"", 9, True, 0, -1, 0), (b"", 0, True, 0, 0, 0), (b"", 1, True, 256, 0, 0)):
    say(N.bz2_encode, *a)
x = lzma.compress(text)
for a in ((x, 1, None), (x[:-1], 1, None), (x[:40] + b"?" + x[41:], 1, None), (x[:6] + b"\1" + x[7:], 1, None), (b"\0" * 30, 1, None),
          (N.lzma_encode(text, 3, 0, None), 3, None), (N.lzma_encode(text, 3, 0, (3, 0, 2, 0)), 3, (3, 0, 2, 0)),
          (b"\xe1" + b"\0" * 20, 2, None), (b"", 0, None), (b"", 3, (1,)), (b"", 3, 5), (b"", 3, (4, 1, 0, 0)), (b"\3" * 9, 3, None)):
    say(N.lzma_decode, *a)
for a in ((b"", 2, 0, None), (b"", 1, 2, None), (b"a", 2, 0, (1, 2, 3, 2 ** 32 - 1)), (b"", 4, 0, None)):
    say(N.lzma_encode, *a)
