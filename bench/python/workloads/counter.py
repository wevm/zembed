from collections import Counter, defaultdict
words = ("alpha beta gamma delta alpha beta alpha epsilon " * 20000).split()
c = Counter(words)
g = defaultdict(list)
for i, w in enumerate(words):
    g[w[0]].append(i)
print(c.most_common(2), sorted((k, len(v)) for k, v in g.items()))
