# A C type's buffer export through memoryview, bytes, struct, array and a file.
import array
import struct
import _capi_test as t

g = t.Grid()
m = memoryview(g)
print(m.format, m.itemsize, m.ndim, m.shape, m.strides, m.nbytes, m.readonly)
print(m.tolist(), g.exports, m.obj is g)
m.release()
print(g.exports)
with memoryview(g) as m:
    m2 = m.cast("B").cast("i")
    m2[4] = 99
    print(g.get(4), m.tolist()[1], len(m2))
    m2.release()
print(g.exports)
# A transposed grid reads its cells in its own order, as a C-contiguous copy does.
tg = t.Grid(transposed=True)
with memoryview(tg) as m:
    print(m.shape, m.tolist(), m.tobytes() == bytes(tg))
print(bytes(g)[16:20], len(bytes(g)), g.exports)
with memoryview(g) as m:
    print(struct.unpack_from("<3i", m, 4))
print(g.exports)
print(array.array("i", bytes(g)).tolist(), array.array("b", b"").__class__.__name__)
fg = t.Grid(frozen=True)
with memoryview(fg) as m:
    print(m.readonly, m.tolist()[0])
    try:
        m.cast("B")[0] = 1
    except TypeError as e:
        print("TypeError:", e)
print(fg.exports, fg.get(0))
import io
f = io.BytesIO()
print(f.write(g), f.getvalue()[:8], g.exports)
print(hasattr(t.Grid, "__buffer__"), hasattr(t.Grid, "__release_buffer__"))
print(hasattr(t.Counter, "__buffer__"))
# A bytearray exports its bytes to C, and a bytes object exports them read-only.
ba = bytearray(b"\x01\x02\x03")
print(t.buffer_sum(ba), t.buffer_sum(b"\x05\x05"), t.bytearray_head(ba))
ba[0] = 9
ba.extend(b"\x04")
print(t.buffer_sum(ba), t.bytearray_head(ba), t.bytearray_head(bytearray()))
