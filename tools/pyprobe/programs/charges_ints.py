# Calls on ints from 2,048 bits, on texts of many digits, and on source from 1,024 bytes.
for bits in (2047, 9000):
    i = 1 << bits
    m = i.to_bytes(bits // 8 + 1)
    print(-i < i, i == i + 1, hash(i) == hash(i + 0), i.bit_count(), int.from_bytes(m) == i, len(hex(i)), len(f'{i:o}'))
    print(int(hex(i), 16) == i, int(bin(i), 0) == i, (+i, ~i, abs(-i))[2] == i, int('7' * (bits // 10), 9) % 1000)
print(float(' ' * 5000 + '1.5'), float('1' * 400 + 'e-399'), int(' ' * 5000 + '12'))
print(len('%.20000f' % 1.5), ('%.1100f' % 5e-324)[1070:1080], format(5e-324, '.1200e')[748:755], round(1.5, 99999))
print(len(compile('a = 1\n' * 200, 'f', 'exec').co_code) > 0, eval(' ' * 1100 + '7'))
