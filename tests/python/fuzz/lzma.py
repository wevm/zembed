import lzma
mode, opts, stream = data[0] & 3, data[1], data[2:]
lc = opts % 5
lzma1 = {'id': lzma.FILTER_LZMA1, 'dict_size': 4096, 'lc': lc, 'lp': opts // 5 % (5 - lc), 'pb': opts // 25 % 5}
lzma2 = {'id': lzma.FILTER_LZMA2, 'dict_size': 4096}
def decoder():
    if mode == 0: return lzma.LZMADecompressor(lzma.FORMAT_XZ)
    if mode == 1: return lzma.LZMADecompressor(lzma.FORMAT_ALONE)
    return lzma.LZMADecompressor(lzma.FORMAT_RAW, filters=[lzma1 if mode == 2 else lzma2])
def decode(*pieces):
    d, out = decoder(), b''
    try:
        for piece in pieces:
            if not d.eof: out += d.decompress(piece)
    except lzma.LZMAError: return 'bad', out
    except MemoryError: raise SystemExit(0)
    return d.eof, out
whole = decode(stream)
cut = len(stream) // 2
pieces = decode(stream[:cut], stream[cut:])
assert whole[0] == pieces[0], (whole[0], pieces[0])
assert whole == pieces or whole[0] == 'bad', (len(whole[1]), len(pieces[1]))
