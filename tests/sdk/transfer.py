total = sum(map(int, open('numbers').read().splitlines()))
with open('log', 'a') as f:
    f.write(str(total))
