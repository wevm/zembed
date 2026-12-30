def f(k):
    try:
        if k == 0: raise ValueError('bad')
        if k == 1: return 1 // 0
        if k == 2: return [][3]
        return 'ok'
    except ValueError as e:
        return 'V'
    except (ZeroDivisionError, IndexError) as e:
        return type(e) is ZeroDivisionError
    else:
        return 'else'
    finally:
        print('fin', k)
print(f(0), f(1), f(2), f(3))
try:
    try: raise KeyError(1)
    except KeyError as e: raise RuntimeError from e
except RuntimeError as e:
    print(type(e.__cause__) is KeyError, e.__context__ is e.__cause__)
class E(Exception): pass
for i in range(3):
    try:
        if i: raise E
    except E:
        continue
    finally:
        print(i)
