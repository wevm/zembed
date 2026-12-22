# A callback inside C that lets another thread run and collects, so the call's instruction
# reruns to commit its result. The C function runs once.
import gc
import threading
import time
import _capi_test as t

done = []


def work():
    for _ in range(3):
        done.append(sum(range(2000)))


calls = []


def callback(x):
    calls.append(x)
    time.sleep(0.0005)
    junk = [[i] * 20 for i in range(300)]
    gc.collect()
    return x * 2 + len(junk) - 300


worker = threading.Thread(target=work)
worker.start()
print(t.call_with(callback, 21), len(calls))
worker.join()
print(len(done), done[0])
print(t.map_calls(callback, 4), len(calls))
