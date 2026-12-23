# Median results by script at `e75ca42`

Twelve [runs](samples.csv) per engine. Bold marks the lowest median.
Each line ranks one engine’s medians independently. Compare the same script by row.

## CPU (ms)

![Median CPU (ms) across 29 scripts](charts/cpu_ms.png)

[Live objects](charts/memory-live-cpu_ms.png) · [Buffer size (MiB)](charts/memory-u8-cpu_ms.png) · [Object shapes](charts/app-shapes-cpu_ms.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **0.469** | 1.151 | 6.739 | 1.099 |
| cpu-loop | **0.735** | 215.524 | 69.870 | 99.727 |
| cpu-calls | **5.173** | 10.023 | 11.335 | 5.742 |
| cpu-json | **24.262** | 44.230 | 32.154 | 80.599 |
| cpu-regexp | **9.698** | 10.494 | 14.268 | 10.589 |
| cpu-strings | **15.730** | 20.520 | 26.658 | 16.861 |
| cpu-objects | **171.758** | 439.009 | 290.714 | 261.930 |
| cpu-promises | **7.768** | 14.828 | 20.540 | 27.182 |
| app-shapes-1 | **1.393** | 17.438 | 14.965 | 11.590 |
| app-shapes-2 | **1.395** | 38.942 | 14.871 | 11.782 |
| app-shapes-4 | **1.492** | 41.361 | 15.484 | 12.136 |
| app-schema | **9.748** | 38.522 | 15.155 | 21.812 |
| app-generator | **1.312** | 33.647 | 18.148 | 7.118 |
| array-pipeline | **9.311** | 18.422 | 28.947 | 13.974 |
| array-stack | **1.494** | 36.624 | 14.817 | 13.384 |
| micro-float | **2.606** | 14.408 | 13.140 | 9.762 |
| micro-properties | **2.970** | 17.330 | 16.256 | 10.201 |
| micro-closures | **0.899** | 7.871 | 10.700 | 9.107 |
| micro-utf16 | **2.088** | 2.858 | 9.657 | 5.269 |
| memory-map-churn | 18.640 | 46.772 | 21.425 | **17.666** |
| memory-live-1000 | **0.722** | 1.719 | 8.556 | 1.618 |
| memory-live-10000 | **1.526** | 4.072 | 8.981 | 3.547 |
| memory-live-100000 | **14.167** | 28.030 | 18.032 | 30.344 |
| memory-u8-1MiB | **1.034** | 2.010 | 8.631 | 1.808 |
| memory-u8-4MiB | **2.087** | 3.722 | 10.067 | 2.971 |
| memory-u8-16MiB | **6.425** | 10.887 | 14.633 | 8.289 |
| stream-batches | 180.569 | 301.297 | **93.268** | 204.569 |
| stream-pages | **37.808** | 135.323 | 49.790 | 71.047 |
| stream-search | **5.703** | 27.138 | 78.555 | 166.976 |

## Peak RSS (MiB)

![Median Peak RSS (MiB) across 29 scripts](charts/peak_mib.png)

[Live objects](charts/memory-live-peak_mib.png) · [Buffer size (MiB)](charts/memory-u8-peak_mib.png) · [Object shapes](charts/app-shapes-peak_mib.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **2.143** | 4.939 | 10.906 | 3.896 |
| cpu-loop | **2.146** | 4.988 | 10.971 | 3.965 |
| cpu-calls | **2.148** | 5.088 | 10.980 | 3.932 |
| cpu-json | **5.033** | 7.248 | 17.119 | 5.258 |
| cpu-regexp | **4.781** | 6.596 | 12.670 | 5.410 |
| cpu-strings | **6.969** | 9.217 | 18.102 | 8.010 |
| cpu-objects | **24.531** | 28.180 | 30.506 | 24.834 |
| cpu-promises | **3.090** | 5.279 | 13.984 | 3.934 |
| app-shapes-1 | **2.156** | 5.092 | 10.932 | 3.914 |
| app-shapes-2 | **2.158** | 5.109 | 10.963 | 3.926 |
| app-shapes-4 | **2.160** | 5.090 | 10.984 | 3.930 |
| app-schema | **2.312** | 5.400 | 12.350 | 3.939 |
| app-generator | **2.156** | 5.328 | 13.783 | 3.934 |
| array-pipeline | **3.906** | 7.266 | 12.953 | 4.871 |
| array-stack | **2.145** | 5.098 | 11.033 | 3.973 |
| micro-float | **2.146** | 4.980 | 11.014 | 3.936 |
| micro-properties | **2.145** | 5.086 | 14.191 | 3.920 |
| micro-closures | **2.156** | 5.338 | 12.400 | 3.971 |
| micro-utf16 | **2.945** | 5.434 | 11.314 | 5.297 |
| memory-map-churn | **3.781** | 5.557 | 16.051 | 4.129 |
| memory-live-1000 | **2.309** | 5.080 | 10.967 | 4.051 |
| memory-live-10000 | **3.270** | 5.953 | 11.184 | 4.984 |
| memory-live-100000 | **11.188** | 12.717 | 18.129 | 13.768 |
| memory-u8-1MiB | **3.211** | 5.879 | 11.789 | 4.768 |
| memory-u8-4MiB | **6.211** | 8.979 | 14.855 | 7.590 |
| memory-u8-16MiB | **18.211** | 21.328 | 27.008 | 19.695 |
| stream-batches | 10.297 | 9.705 | 33.986 | **7.369** |
| stream-pages | **20.219** | 26.439 | 37.016 | 21.979 |
| stream-search | **2.414** | 5.102 | 11.312 | 4.080 |

## Elapsed time (ms)

![Median Elapsed time (ms) across 29 scripts](charts/wall_ms.png)

[Live objects](charts/memory-live-wall_ms.png) · [Buffer size (MiB)](charts/memory-u8-wall_ms.png) · [Object shapes](charts/app-shapes-wall_ms.png)

| Script | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| cell-start | **0.837** | 1.312 | 7.039 | 1.245 |
| cpu-loop | **1.347** | 215.872 | 70.124 | 99.983 |
| cpu-calls | **5.609** | 10.155 | 11.487 | 5.888 |
| cpu-json | **24.850** | 44.455 | 32.383 | 80.856 |
| cpu-regexp | **10.153** | 10.667 | 14.451 | 10.749 |
| cpu-strings | **16.242** | 20.724 | 26.878 | 17.056 |
| cpu-objects | **172.455** | 439.370 | 293.003 | 263.466 |
| cpu-promises | **8.312** | 15.007 | 20.777 | 27.381 |
| app-shapes-1 | **1.955** | 17.594 | 15.159 | 11.749 |
| app-shapes-2 | **1.861** | 39.166 | 15.058 | 11.959 |
| app-shapes-4 | **2.041** | 41.564 | 15.725 | 12.301 |
| app-schema | **10.344** | 38.723 | 15.370 | 22.018 |
| app-generator | **1.840** | 33.953 | 18.400 | 7.296 |
| array-pipeline | **9.844** | 18.607 | 29.144 | 14.194 |
| array-stack | **2.041** | 36.902 | 15.003 | 13.549 |
| micro-float | **3.090** | 14.584 | 13.315 | 9.945 |
| micro-properties | **3.448** | 17.540 | 16.473 | 10.359 |
| micro-closures | **1.397** | 8.049 | 10.907 | 9.270 |
| micro-utf16 | **2.612** | 3.036 | 9.937 | 5.483 |
| memory-map-churn | 20.305 | 48.976 | 22.081 | **19.157** |
| memory-live-1000 | **1.202** | 1.904 | 8.884 | 1.790 |
| memory-live-10000 | **2.051** | 4.297 | 9.216 | 3.763 |
| memory-live-100000 | **15.370** | 30.123 | 18.430 | 32.058 |
| memory-u8-1MiB | **1.557** | 2.224 | 9.022 | 1.989 |
| memory-u8-4MiB | **2.638** | 3.909 | 10.457 | 3.218 |
| memory-u8-16MiB | **7.091** | 12.442 | 15.138 | 8.863 |
| stream-batches | 182.919 | 305.640 | **93.855** | 205.635 |
| stream-pages | **38.706** | 136.446 | 50.341 | 71.785 |
| stream-search | **6.388** | 27.552 | 79.358 | 167.534 |
