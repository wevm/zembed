def mandel(w, h, it):
    c = 0
    for y in range(h):
        ci = 2.0 * y / h - 1.0
        for x in range(w):
            cr = 2.0 * x / w - 1.5
            zr = zi = 0.0
            k = 0
            while k < it and zr*zr + zi*zi < 4.0:
                zr, zi = zr*zr - zi*zi + cr, 2*zr*zi + ci
                k += 1
            c += k
    return c
print(mandel(320, 240, 100))
