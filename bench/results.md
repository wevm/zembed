# Median results by script at `780eaa2`

Twelve [runs](samples.csv) per engine. Bold marks the lowest median.
Each line ranks one engine’s medians independently. Compare the same script by row.

## CPU (ms)

![Median CPU (ms) across 29 scripts](charts/cpu_ms.png)

[Live objects](charts/memory-live-cpu_ms.png) · [Buffer size (MiB)](charts/memory-u8-cpu_ms.png) · [Object shapes](charts/app-shapes-cpu_ms.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **0.361** | 1.418 | 6.868 | 1.290 |
| cpu-loop | **0.507** | 173.221 | 54.934 | 80.871 |
| cpu-calls | **4.947** | 9.107 | 10.150 | 5.389 |
| cpu-json | **17.406** | 34.177 | 23.547 | 61.578 |
| cpu-regexp | **7.280** | 8.756 | 11.645 | 8.985 |
| cpu-strings | **11.394** | 16.422 | 20.752 | 13.466 |
| cpu-objects | **130.994** | 323.286 | 204.276 | 182.564 |
| cpu-promises | **5.864** | 11.619 | 15.462 | 21.606 |
| app-shapes-1 | **0.974** | 13.663 | 11.569 | 9.602 |
| app-shapes-2 | **0.946** | 30.817 | 11.632 | 9.535 |
| app-shapes-4 | **0.954** | 32.236 | 11.750 | 9.495 |
| app-schema | **7.182** | 29.527 | 11.298 | 17.000 |
| app-generator | **1.051** | 26.087 | 13.438 | 5.723 |
| array-pipeline | **6.913** | 14.607 | 22.429 | 11.271 |
| array-stack | **1.373** | 27.494 | 11.533 | 10.279 |
| micro-float | **2.642** | 11.354 | 10.037 | 7.770 |
| micro-properties | **3.191** | 13.458 | 11.824 | 8.142 |
| micro-closures | **0.794** | 6.139 | 8.147 | 6.892 |
| micro-utf16 | **1.398** | 2.437 | 7.528 | 4.276 |
| memory-map-churn | **12.896** | 33.793 | 15.299 | 13.159 |
| memory-live-1000 | **0.524** | 1.530 | 6.883 | 1.530 |
| memory-live-10000 | **1.595** | 3.583 | 7.370 | 3.066 |
| memory-live-100000 | **7.672** | 21.393 | 13.488 | 22.492 |
| memory-u8-1MiB | **0.794** | 1.833 | 7.006 | 1.635 |
| memory-u8-4MiB | **1.655** | 3.085 | 7.941 | 2.515 |
| memory-u8-16MiB | **4.204** | 8.306 | 10.965 | 6.401 |
| stream-batches | 131.764 | 227.174 | **70.567** | 156.229 |
| stream-pages | 81.444 | 107.790 | **38.629** | 54.925 |
| stream-search | **4.740** | 21.738 | 63.613 | 136.014 |

## Peak RSS (MiB)

![Median Peak RSS (MiB) across 29 scripts](charts/peak_mib.png)

[Live objects](charts/memory-live-peak_mib.png) · [Buffer size (MiB)](charts/memory-u8-peak_mib.png) · [Object shapes](charts/app-shapes-peak_mib.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **2.141** | 4.928 | 10.945 | 3.916 |
| cpu-loop | **2.141** | 4.982 | 10.969 | 3.896 |
| cpu-calls | **2.145** | 5.080 | 11.000 | 3.967 |
| cpu-json | **4.945** | 7.184 | 17.141 | 5.277 |
| cpu-regexp | **4.742** | 6.600 | 12.652 | 5.447 |
| cpu-strings | **7.064** | 9.182 | 18.137 | 7.984 |
| cpu-objects | **23.434** | 28.162 | 30.543 | 24.840 |
| cpu-promises | **3.082** | 5.322 | 14.008 | 3.914 |
| app-shapes-1 | **2.156** | 5.035 | 10.930 | 3.977 |
| app-shapes-2 | **2.154** | 5.023 | 10.869 | 3.904 |
| app-shapes-4 | **2.156** | 5.082 | 10.857 | 3.930 |
| app-schema | **2.191** | 5.326 | 12.350 | 3.941 |
| app-generator | **2.154** | 5.318 | 13.674 | 3.953 |
| array-pipeline | **3.625** | 7.180 | 12.908 | 4.850 |
| array-stack | **2.148** | 5.051 | 10.961 | 3.955 |
| micro-float | **2.145** | 4.971 | 10.979 | 3.924 |
| micro-properties | **2.150** | 5.078 | 14.191 | 3.936 |
| micro-closures | **2.156** | 5.281 | 12.391 | 3.959 |
| micro-utf16 | **2.885** | 5.396 | 11.416 | 5.283 |
| memory-map-churn | **3.561** | 5.566 | 16.018 | 4.107 |
| memory-live-1000 | **2.238** | 5.051 | 10.998 | 4.039 |
| memory-live-10000 | **3.074** | 5.998 | 11.111 | 5.000 |
| memory-live-100000 | **11.451** | 12.658 | 18.078 | 13.748 |
| memory-u8-1MiB | **3.176** | 5.863 | 11.812 | 4.768 |
| memory-u8-4MiB | **6.242** | 8.996 | 14.877 | 7.602 |
| memory-u8-16MiB | **18.301** | 21.328 | 27.023 | 19.740 |
| stream-batches | 9.707 | 9.660 | 34.004 | **7.383** |
| stream-pages | **17.252** | 26.436 | 36.982 | 21.920 |
| stream-search | **2.410** | 5.072 | 11.350 | 4.066 |

## Elapsed time (ms)

![Median Elapsed time (ms) across 29 scripts](charts/wall_ms.png)

[Live objects](charts/memory-live-wall_ms.png) · [Buffer size (MiB)](charts/memory-u8-wall_ms.png) · [Object shapes](charts/app-shapes-wall_ms.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **0.705** | 1.532 | 7.010 | 1.394 |
| cpu-loop | **0.882** | 173.567 | 55.119 | 80.999 |
| cpu-calls | **5.288** | 9.221 | 10.296 | 5.504 |
| cpu-json | **17.766** | 34.328 | 23.711 | 61.748 |
| cpu-regexp | **7.674** | 8.891 | 11.777 | 9.136 |
| cpu-strings | **11.774** | 16.543 | 20.875 | 13.591 |
| cpu-objects | **131.538** | 323.721 | 204.724 | 182.912 |
| cpu-promises | **6.211** | 11.731 | 15.598 | 21.738 |
| app-shapes-1 | **1.324** | 13.773 | 11.701 | 9.719 |
| app-shapes-2 | **1.272** | 30.944 | 11.756 | 9.639 |
| app-shapes-4 | **1.300** | 32.412 | 11.876 | 9.605 |
| app-schema | **7.513** | 29.671 | 11.411 | 17.139 |
| app-generator | **1.376** | 26.247 | 13.589 | 5.844 |
| array-pipeline | **7.249** | 14.736 | 22.582 | 11.390 |
| array-stack | **1.690** | 27.610 | 11.646 | 10.392 |
| micro-float | **2.982** | 11.463 | 10.147 | 7.886 |
| micro-properties | **3.529** | 13.570 | 11.945 | 8.259 |
| micro-closures | **1.148** | 6.274 | 8.280 | 7.015 |
| micro-utf16 | **1.736** | 2.547 | 7.683 | 4.404 |
| memory-map-churn | **13.265** | 33.943 | 15.426 | 13.271 |
| memory-live-1000 | **0.856** | 1.657 | 7.063 | 1.660 |
| memory-live-10000 | **1.941** | 3.707 | 7.534 | 3.202 |
| memory-live-100000 | **8.036** | 21.547 | 13.652 | 22.622 |
| memory-u8-1MiB | **1.128** | 1.961 | 7.151 | 1.753 |
| memory-u8-4MiB | **2.034** | 3.230 | 8.080 | 2.639 |
| memory-u8-16MiB | **4.537** | 8.449 | 11.140 | 6.534 |
| stream-batches | 132.213 | 227.374 | **70.743** | 156.396 |
| stream-pages | 81.805 | 108.059 | **38.958** | 55.138 |
| stream-search | **5.136** | 21.902 | 63.770 | 136.228 |
