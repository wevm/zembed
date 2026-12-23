import heapq
n = 20000
adj = [[] for _ in range(n)]
for i in range(n):
    for k in (1, 7, 31):
        j = (i * k + 13) % n
        adj[i].append((j, (i * 31 + j) % 17 + 1))
dist = [10**9] * n; dist[0] = 0
h = [(0, 0)]
while h:
    d, u = heapq.heappop(h)
    if d > dist[u]: continue
    for v, w in adj[u]:
        nd = d + w
        if nd < dist[v]:
            dist[v] = nd; heapq.heappush(h, (nd, v))
print(sum(x for x in dist if x < 10**9), max(x for x in dist if x < 10**9))
