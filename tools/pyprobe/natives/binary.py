import gc
N = gc._native
import array
import binascii
import struct


def say(f, *a):
    try:
        print(f(*a))
    except Exception as e:
        print(type(e).__name__, e)


data = bytes(range(0, 256, 5))
for f in (binascii.b2a_base64, binascii.b2a_hex, binascii.b2a_qp, binascii.crc32):
    say(f, data)
print(binascii.a2b_base64(binascii.b2a_base64(data)) == data, binascii.a2b_hex(data.hex()) == data, binascii.crc_hqx(data, 9))
print(binascii.a2b_uu(binascii.b2a_uu(data[:45])) == data[:45], binascii.b2a_uu(b"\0\0a", backtick=True))
for text in (b"YQ==", b"YQ", b"Y", b"YQ=", b"=YQ==", b"YQ==YQ==", b"Y Q = =", b"YR=="):
    say(binascii.a2b_base64, text)
    say(lambda: binascii.a2b_base64(text, strict_mode=True))
for text in (b"a", b"zz", b"a b"):
    say(binascii.a2b_hex, text)
for text in (b"!!", b"#86)C ", b"#86)C\x7f", b"!86)Cxx"):
    say(binascii.a2b_uu, text)
say(binascii.a2b_qp, b"a=3D=\nb=\r\nc=zz=4", False)
say(lambda: binascii.b2a_qp(b"a b_ \t\n.\n" + b"x" * 80, quotetabs=True, header=True))
for form, values in (("<bBhHiIqQ", (-1, 255, -2, 65535, -3, 2 ** 32 - 1, -4, 2 ** 64 - 1)), (">efd?c", (1.5, -0.1, 2.0 ** 1000, 7, b"z")),
                     ("@b3xi0q", (1, 2)), ("4s3p2x", (b"abcdef", b"wxyz")), ("nNP", (-1, 1, 2)), ("<F", (1 + 2j,))):
    packed = struct.pack(form, *values)
    print(form, struct.calcsize(form), packed, struct.unpack(form, packed))
for form, values in (("b", (128,)), ("B", (-1,)), ("<Q", (2 ** 64,)), ("e", (65520.0,)), ("f", (1e39,)), ("c", (b"ab",)), ("i", ("a",)),
                     ("i", ()), ("z", ()), ("5", ()), ("<n", (1,)), ("s", (1,)), ("99999999999999999999b", ()), ("i", (1.5,))):
    say(struct.pack, form, *values)
buffer = bytearray(8)
struct.pack_into(">H", buffer, 3, 513)
print(buffer, struct.unpack_from("<H", buffer, 3), list(struct.iter_unpack("<I", buffer)))
say(struct.pack_into, ">H", buffer, 7, 1)
for code in "bBuwhHiIlLqQfd":
    a = array.array(code, "ab\u20ac" if code in "uw" else [1, 2, 3])
    a.append(a[0])
    a.insert(1, a[2])
    a.reverse()
    b = a[::-2] + a[1:3]
    a[1:3] = b
    del a[0]
    print(ascii(a), a.tobytes(), a.count(b[0]), a.index(b[0]), a == b, a < b)
    a.byteswap()
    print(a.tobytes(), len(a), a.itemsize)
for code, value in (("b", 128), ("B", -1), ("H", 65536), ("u", "ab"), ("i", 1.5), ("f", "x"), ("Q", 2 ** 64)):
    say(array.array(code).append, value)

# A repeat count of 0 aligns what comes before it and takes no value.
for f, *values in ("0i",), ("bi0q", 1, 2), ("0x",), ("@b0d0h", 3), ("0s0p", b"a", b"b"):
    data = struct.pack(f, *values)
    print(f, struct.calcsize(f), data, struct.unpack(f, data))
