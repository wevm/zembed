text = "The quick brown fox jumps over the lazy dog. " * 2000
t = 0
for _ in range(150):
    u = text.upper().replace("FOX", "cat").lower()
    t += u.find("lazy") + u.count("o") + len(u.split()) + len(u.strip())
    t += sum(1 for w in u.split() if w.startswith("t"))
print(t)
