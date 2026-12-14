import pandas as pd
data = {'k': ['west', 'east', 'west', 'west'] * 512, 'v': list(range(2048)), 'n': [1] * 2048}
print(pd.DataFrame(data).groupby('k').sum().to_dict())
