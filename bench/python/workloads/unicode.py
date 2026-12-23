w = "naïve café 日本語 ü€ "
s = w * 20000
t = 0
for _ in range(60):
    t += len(s) + len(s.encode()) + s.find("日本") + s.upper().count("É")
print(t, s[3:8])
