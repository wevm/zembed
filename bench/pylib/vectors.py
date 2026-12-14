import numpy as np
a = list(range(4096))
b = list(range(4096, 0, -1))
for i in range(32):
    result = np.dot(a, b)
print(result)
