import pandas as pd
print(pd.DataFrame({'k':['b','a','b'],'v':[2,7,8]}).groupby('k').sum().to_dict())
