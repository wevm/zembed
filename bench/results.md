# Median results by script at `0675d63`

Twelve [runs](samples.csv) per engine. Bold marks the lowest median.
Each line ranks one engine’s medians independently. Compare the same script by row.

## CPU (ms)

![Median CPU (ms) across 29 scripts](charts/cpu_ms.png)

[Live objects](charts/memory-live-cpu_ms.png) · [Buffer size (MiB)](charts/memory-u8-cpu_ms.png) · [Object shapes](charts/app-shapes-cpu_ms.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **0.623** | 1.660 | 9.709 | 1.517 |
| cpu-loop | **0.803** | 322.986 | 76.089 | 135.469 |
| cpu-calls | **8.346** | 14.732 | 17.197 | 10.407 |
| cpu-json | **28.962** | 60.106 | 43.078 | 124.597 |
| cpu-regexp | 12.715 | 13.387 | 17.100 | **12.704** |
| cpu-strings | **21.290** | 27.029 | 33.454 | 22.554 |
| cpu-objects | **211.148** | 604.156 | 430.877 | 348.303 |
| cpu-promises | **9.187** | 20.444 | 24.850 | 37.250 |
| app-shapes-1 | **1.565** | 21.523 | 17.423 | 15.152 |
| app-shapes-2 | **1.596** | 58.864 | 17.687 | 15.050 |
| app-shapes-4 | **1.659** | 60.017 | 19.279 | 15.911 |
| app-schema | **11.988** | 54.598 | 17.937 | 30.475 |
| app-generator | **1.350** | 48.429 | 23.355 | 10.148 |
| array-pipeline | **13.135** | 26.719 | 38.739 | 19.494 |
| array-stack | **1.763** | 50.740 | 18.234 | 17.924 |
| micro-float | **2.912** | 18.905 | 16.301 | 12.235 |
| micro-properties | **4.317** | 23.069 | 19.647 | 11.427 |
| micro-closures | **1.184** | 10.561 | 12.994 | 12.634 |
| micro-utf16 | **2.739** | 3.609 | 11.753 | 7.010 |
| memory-map-churn | **16.746** | 60.061 | 25.110 | 22.590 |
| memory-live-1000 | **0.962** | 2.104 | 10.532 | 2.085 |
| memory-live-10000 | **1.591** | 5.209 | 10.527 | 4.485 |
| memory-live-100000 | **11.623** | 41.020 | 23.194 | 39.008 |
| memory-u8-1MiB | **1.198** | 2.311 | 9.877 | 1.995 |
| memory-u8-4MiB | **2.808** | 4.769 | 13.419 | 3.548 |
| memory-u8-16MiB | **7.910** | 14.448 | 19.520 | 10.648 |
| stream-batches | **117.702** | 449.724 | 120.649 | 306.393 |
| stream-pages | **44.290** | 162.357 | 71.524 | 97.939 |
| stream-search | **6.986** | 35.494 | 85.590 | 202.909 |

## Peak RSS (MiB)

![Median Peak RSS (MiB) across 29 scripts](charts/peak_mib.png)

[Live objects](charts/memory-live-peak_mib.png) · [Buffer size (MiB)](charts/memory-u8-peak_mib.png) · [Object shapes](charts/app-shapes-peak_mib.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **2.074** | 4.953 | 10.943 | 3.887 |
| cpu-loop | **2.090** | 4.953 | 10.920 | 3.928 |
| cpu-calls | **2.078** | 5.113 | 10.938 | 3.924 |
| cpu-json | **4.953** | 7.129 | 16.996 | 5.273 |
| cpu-regexp | **4.801** | 6.514 | 12.641 | 5.408 |
| cpu-strings | **7.047** | 9.203 | 18.000 | 8.020 |
| cpu-objects | **21.887** | 28.137 | 30.447 | 24.816 |
| cpu-promises | **3.109** | 5.295 | 13.898 | 3.963 |
| app-shapes-1 | **2.086** | 5.064 | 10.844 | 3.943 |
| app-shapes-2 | **2.086** | 5.045 | 10.859 | 3.928 |
| app-shapes-4 | **2.086** | 5.113 | 10.893 | 3.908 |
| app-schema | **2.246** | 5.262 | 12.277 | 3.936 |
| app-generator | **2.152** | 5.291 | 13.564 | 3.938 |
| array-pipeline | **3.938** | 7.172 | 12.838 | 4.885 |
| array-stack | **2.078** | 5.029 | 10.902 | 3.947 |
| micro-float | **2.078** | 4.967 | 10.961 | 3.928 |
| micro-properties | **2.078** | 5.039 | 14.146 | 3.979 |
| micro-closures | **2.086** | 5.271 | 12.361 | 3.922 |
| micro-utf16 | **2.941** | 5.336 | 11.342 | 5.293 |
| memory-map-churn | **3.426** | 5.557 | 15.992 | 4.145 |
| memory-live-1000 | **2.223** | 5.037 | 10.943 | 4.014 |
| memory-live-10000 | **3.004** | 5.947 | 11.078 | 4.994 |
| memory-live-100000 | **9.898** | 12.662 | 18.070 | 13.777 |
| memory-u8-1MiB | **3.203** | 5.809 | 11.896 | 4.760 |
| memory-u8-4MiB | **6.203** | 8.949 | 14.865 | 7.615 |
| memory-u8-16MiB | **18.203** | 21.381 | 26.916 | 19.725 |
| stream-batches | 9.016 | 9.650 | 33.955 | **7.367** |
| stream-pages | **20.508** | 26.414 | 36.947 | 21.924 |
| stream-search | **2.340** | 5.096 | 11.307 | 4.031 |

## Elapsed time (ms)

![Median Elapsed time (ms) across 29 scripts](charts/wall_ms.png)

[Live objects](charts/memory-live-wall_ms.png) · [Buffer size (MiB)](charts/memory-u8-wall_ms.png) · [Object shapes](charts/app-shapes-wall_ms.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **1.163** | 1.818 | 9.942 | 1.702 |
| cpu-loop | **1.504** | 328.115 | 77.110 | 136.800 |
| cpu-calls | **9.112** | 15.026 | 17.571 | 10.705 |
| cpu-json | **29.825** | 60.435 | 43.496 | 125.368 |
| cpu-regexp | 13.389 | 13.653 | 17.351 | **12.932** |
| cpu-strings | **21.933** | 27.302 | 33.790 | 22.846 |
| cpu-objects | **212.374** | 605.570 | 431.780 | 349.052 |
| cpu-promises | **9.815** | 20.737 | 25.110 | 37.487 |
| app-shapes-1 | **2.218** | 21.770 | 17.705 | 15.379 |
| app-shapes-2 | **2.218** | 59.189 | 17.938 | 15.297 |
| app-shapes-4 | **2.390** | 60.514 | 19.714 | 16.236 |
| app-schema | **12.606** | 54.960 | 18.274 | 30.760 |
| app-generator | **1.978** | 48.717 | 23.597 | 10.370 |
| array-pipeline | **13.800** | 27.039 | 39.019 | 19.728 |
| array-stack | **2.424** | 50.989 | 18.488 | 18.166 |
| micro-float | **3.539** | 19.196 | 16.578 | 12.491 |
| micro-properties | **5.041** | 23.414 | 19.957 | 11.689 |
| micro-closures | **1.855** | 10.800 | 13.276 | 12.945 |
| micro-utf16 | **3.376** | 3.825 | 12.059 | 7.268 |
| memory-map-churn | **17.570** | 60.671 | 25.524 | 22.975 |
| memory-live-1000 | **1.528** | 2.339 | 10.826 | 2.349 |
| memory-live-10000 | **2.081** | 5.484 | 10.773 | 4.691 |
| memory-live-100000 | **12.336** | 41.418 | 23.595 | 39.377 |
| memory-u8-1MiB | **1.687** | 2.480 | 10.178 | 2.149 |
| memory-u8-4MiB | **3.344** | 4.994 | 13.692 | 3.781 |
| memory-u8-16MiB | **8.611** | 14.732 | 19.869 | 10.922 |
| stream-batches | **118.560** | 450.612 | 121.011 | 307.024 |
| stream-pages | **44.988** | 163.870 | 72.268 | 98.721 |
| stream-search | **7.632** | 35.800 | 86.073 | 203.400 |
