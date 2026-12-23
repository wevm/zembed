recs = [{"id": i, "name": "u" + str(i), "tags": [i % 3, i % 5]} for i in range(200000)]
print(len(recs), sum(r["id"] for r in recs if 2 in r["tags"]))
