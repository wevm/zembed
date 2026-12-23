# Python medians at `e75ca42`

Five [runs](python.csv) per interpreter and workload. Each row compares Zembed with the fastest interpreter whose output matched CPython's.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| CPython | 1.44× slower, 9 of 38 | 1.43× more, 9 of 38 | 1.20× smaller, 23 of 38 |
| PyPy | 1.71× slower, 9 of 38 | 1.70× more, 9 of 38 | 6.92× smaller, 38 of 38 |
| RustPython | 3.05× faster, 38 of 38 | 3.12× less, 38 of 38 | 5.18× smaller, 38 of 38 |
| MicroPython | 1.48× faster, 16 of 31 | 1.47× less, 16 of 31 | 1.95× smaller, 21 of 31 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 15.2 ms | 20.1 ms · CPython | **1.32× faster** |
| `calls_kw` | 306 ms | 34.4 ms · PyPy | 8.91× slower |
| `closures` | 123 ms | 30.9 ms · PyPy | 3.98× slower |
| `comprehensions` | 135 ms | 63.4 ms · PyPy | 2.14× slower |
| `counter` | 145 ms | 51.9 ms · CPython | 2.79× slower |
| `dict_int` | 275 ms | 81.8 ms · PyPy | 3.36× slower |
| `dict_ops` | 378 ms | 124 ms · PyPy | 3.06× slower |
| `dunder` | 196 ms | 60.2 ms · CPython | 3.26× slower |
| `exceptions` | 168 ms | 65.4 ms · CPython | 2.57× slower |
| `fannkuch` | 769 ms | 136 ms · PyPy | 5.64× slower |
| `fib` | 190 ms | 74.2 ms · PyPy | 2.57× slower |
| `float_nbody` | 657 ms | 69.9 ms · PyPy | 9.40× slower |
| `for_range` | 146 ms | 39.6 ms · PyPy | 3.68× slower |
| `fstrings` | 307 ms | 138 ms · CPython | 2.23× slower |
| `gc_cycles` | 75.4 ms | 45.3 ms · PyPy | 1.66× slower |
| `generators` | 196 ms | 60.1 ms · CPython | 3.26× slower |
| `heapq_dijkstra` | 131 ms | 54.8 ms · MicroPython | 2.39× slower |
| `hello` | 2.73 ms | 2.56 ms · MicroPython | 1.07× slower |
| `inherit` | 248 ms | 39.7 ms · PyPy | 6.26× slower |
| `int_loop` | 225 ms | 35.1 ms · PyPy | 6.43× slower |
| `list_ops` | 124 ms | 62.7 ms · PyPy | 1.98× slower |
| `mandelbrot` | 396 ms | 45.5 ms · PyPy | 8.70× slower |
| `mem_dicts` | fails | 154 ms · PyPy | n/a |
| `mem_objects` | 138 ms | 71.1 ms · PyPy | 1.94× slower |
| `mem_tuples` | 334 ms | 109 ms · PyPy | 3.06× slower |
| `methods` | 117 ms | 44.1 ms · PyPy | 2.66× slower |
| `nqueens` | 28.1 ms | 19.5 ms · MicroPython | 1.44× slower |
| `pidigits` | 66 ms | 90.6 ms · RustPython | **1.37× faster** |
| `richards_lite` | 125 ms | 38.9 ms · PyPy | 3.20× slower |
| `set_ops` | 419 ms | 173 ms · CPython | 2.41× slower |
| `sort_ints` | 227 ms | 73.6 ms · PyPy | 3.09× slower |
| `sort_key` | 299 ms | 204 ms · CPython | 1.47× slower |
| `spectral` | 161 ms | 67 ms · PyPy | 2.40× slower |
| `startup` | 2.76 ms | 2.56 ms · MicroPython | 1.08× slower |
| `str_build` | 196 ms | 71.9 ms · CPython | 2.72× slower |
| `str_concat` | 107 ms | 2.93 s · RustPython | **27.28× faster** |
| `str_methods` | 544 ms | 173 ms · CPython | 3.15× slower |
| `tuples` | 194 ms | 49.6 ms · PyPy | 3.92× slower |
| `unicode` | 127 ms | 71.6 ms · CPython | 1.78× slower |

| CPU time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 14.4 ms | 19.1 ms · CPython | **1.33× less** |
| `calls_kw` | 305 ms | 33.1 ms · PyPy | 9.21× more |
| `closures` | 122 ms | 29.8 ms · PyPy | 4.09× more |
| `comprehensions` | 134 ms | 62.2 ms · PyPy | 2.16× more |
| `counter` | 144 ms | 50.4 ms · CPython | 2.85× more |
| `dict_int` | 274 ms | 80.5 ms · PyPy | 3.40× more |
| `dict_ops` | 377 ms | 123 ms · PyPy | 3.08× more |
| `dunder` | 195 ms | 59.1 ms · CPython | 3.30× more |
| `exceptions` | 167 ms | 64.2 ms · CPython | 2.60× more |
| `fannkuch` | 768 ms | 134 ms · PyPy | 5.72× more |
| `fib` | 186 ms | 72.6 ms · PyPy | 2.57× more |
| `float_nbody` | 655 ms | 67.4 ms · PyPy | 9.73× more |
| `for_range` | 144 ms | 38.4 ms · PyPy | 3.74× more |
| `fstrings` | 306 ms | 137 ms · CPython | 2.24× more |
| `gc_cycles` | 74.3 ms | 43.9 ms · PyPy | 1.69× more |
| `generators` | 195 ms | 59.2 ms · CPython | 3.30× more |
| `heapq_dijkstra` | 130 ms | 53.7 ms · MicroPython | 2.42× more |
| `hello` | 1.84 ms | 1.63 ms · MicroPython | 1.13× more |
| `inherit` | 246 ms | 38.4 ms · PyPy | 6.41× more |
| `int_loop` | 224 ms | 33.9 ms · PyPy | 6.60× more |
| `list_ops` | 123 ms | 61.2 ms · PyPy | 2.01× more |
| `mandelbrot` | 395 ms | 44.1 ms · PyPy | 8.95× more |
| `mem_dicts` | fails | 153 ms · PyPy | n/a |
| `mem_objects` | 137 ms | 69.8 ms · PyPy | 1.96× more |
| `mem_tuples` | 333 ms | 107 ms · PyPy | 3.10× more |
| `methods` | 114 ms | 42.9 ms · PyPy | 2.65× more |
| `nqueens` | 27 ms | 18.5 ms · MicroPython | 1.46× more |
| `pidigits` | 65.1 ms | 89.5 ms · RustPython | **1.38× less** |
| `richards_lite` | 123 ms | 37.6 ms · PyPy | 3.28× more |
| `set_ops` | 417 ms | 172 ms · CPython | 2.42× more |
| `sort_ints` | 226 ms | 72.5 ms · PyPy | 3.12× more |
| `sort_key` | 298 ms | 202 ms · CPython | 1.47× more |
| `spectral` | 160 ms | 65.6 ms · PyPy | 2.43× more |
| `startup` | 1.92 ms | 1.7 ms · MicroPython | 1.13× more |
| `str_build` | 194 ms | 70.6 ms · CPython | 2.75× more |
| `str_concat` | 106 ms | 2.92 s · RustPython | **27.55× less** |
| `str_methods` | 541 ms | 172 ms · CPython | 3.15× more |
| `tuples` | 193 ms | 48.1 ms · PyPy | 4.02× more |
| `unicode` | 126 ms | 70.4 ms · CPython | 1.79× more |

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 11 MiB | 10.2 MiB · CPython | 1.08× larger |
| `calls_kw` | 10.9 MiB | 10.2 MiB · CPython | 1.07× larger |
| `closures` | 10.9 MiB | 10.8 MiB · CPython | 1.01× larger |
| `comprehensions` | 11.5 MiB | 13.7 MiB · CPython | **1.19× smaller** |
| `counter` | 27.3 MiB | 26.6 MiB · CPython | 1.03× larger |
| `dict_int` | 21.8 MiB | 36.4 MiB · CPython | **1.67× smaller** |
| `dict_ops` | 18.3 MiB | 16.9 MiB · CPython | 1.08× larger |
| `dunder` | 11.2 MiB | 10.7 MiB · CPython | 1.04× larger |
| `exceptions` | 11.1 MiB | 10.2 MiB · CPython | 1.08× larger |
| `fannkuch` | 10.9 MiB | 10.7 MiB · CPython | 1.02× larger |
| `fib` | 6.75 MiB | 3.84 MiB · MicroPython | 1.76× larger |
| `float_nbody` | 11.7 MiB | 10.7 MiB · CPython | 1.09× larger |
| `for_range` | 6.81 MiB | 3.79 MiB · MicroPython | 1.80× larger |
| `fstrings` | 11.1 MiB | 10.2 MiB · CPython | 1.09× larger |
| `gc_cycles` | 11 MiB | 10.7 MiB · CPython | 1.03× larger |
| `generators` | 6.96 MiB | 3.78 MiB · MicroPython | 1.84× larger |
| `heapq_dijkstra` | 14.1 MiB | 8.1 MiB · MicroPython | 1.74× larger |
| `hello` | 6.61 MiB | 3.77 MiB · MicroPython | 1.75× larger |
| `inherit` | 11 MiB | 3.83 MiB · MicroPython | 2.88× larger |
| `int_loop` | 6.74 MiB | 3.78 MiB · MicroPython | 1.78× larger |
| `list_ops` | 19.6 MiB | 23.2 MiB · MicroPython | **1.19× smaller** |
| `mandelbrot` | 7.11 MiB | 10.2 MiB · CPython | **1.43× smaller** |
| `mem_dicts` | fails | 60.7 MiB · MicroPython | n/a |
| `mem_objects` | 29.9 MiB | 34.4 MiB · MicroPython | **1.15× smaller** |
| `mem_tuples` | 52.6 MiB | 68.9 MiB · MicroPython | **1.31× smaller** |
| `methods` | 11 MiB | 10.7 MiB · CPython | 1.03× larger |
| `nqueens` | 9.38 MiB | 3.83 MiB · MicroPython | 2.45× larger |
| `pidigits` | 11 MiB | 11 MiB · CPython | **1.00× smaller** |
| `richards_lite` | 7.84 MiB | 10.9 MiB · CPython | **1.39× smaller** |
| `set_ops` | 34.2 MiB | 36.4 MiB · CPython | **1.07× smaller** |
| `sort_ints` | 15.2 MiB | 11.8 MiB · MicroPython | 1.29× larger |
| `sort_key` | 29.7 MiB | 33.9 MiB · CPython | **1.14× smaller** |
| `spectral` | 11.4 MiB | 10.7 MiB · CPython | 1.06× larger |
| `startup` | 6.54 MiB | 3.77 MiB · MicroPython | 1.73× larger |
| `str_build` | 41.6 MiB | 44.8 MiB · CPython | **1.08× smaller** |
| `str_concat` | 11 MiB | 11.8 MiB · CPython | **1.07× smaller** |
| `str_methods` | 11.3 MiB | 12 MiB · CPython | **1.06× smaller** |
| `tuples` | 10.8 MiB | 10.2 MiB · CPython | 1.06× larger |
| `unicode` | 11.4 MiB | 13.5 MiB · CPython | **1.19× smaller** |

