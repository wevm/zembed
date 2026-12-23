s = ""
for i in range(400000):
    s += chr(97 + i % 26)
print(len(s), s[-5:], s.count("abc"))
