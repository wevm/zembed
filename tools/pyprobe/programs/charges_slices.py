# Instructions that write a cell of 4096 bytes or more charge for it on each path, and a collection
# that runs one again changes nothing. The bounds are variables, so the slices build no constant.
a, b, step = 1, 508, 2
for n in (508, 512):
    l = list(range(n)); t = tuple(l); k = l[a:]; e = l[::step]
    for i in range(20):
        x = len(l[a:]), len(t[a:]), len(l[:b]), len(t[:b]), len(l[::step]), len(l[b::-1])
        l[a:] = k; l[::step] = e; l[a:a] = k[:b]; del l[a:b]
        l[a:b] = l; l[n:] = ()
    print(len(l), x)
