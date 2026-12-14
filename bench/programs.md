# Program comparisons

These historical runs use different builds. Compare within a row.
Bold marks a unique lowest median before rounding. A tie has no winner.
Regenerate with `python3 bench/programs.py > bench/programs.md`.

## Private files

Twelve rounds per owner count. Times cover one operation. Peak covers the whole worker.

[Samples](files-tools-samples.jsonl)

| Lowest median | Zembed Wasm | Node | Ties |
| --- | ---: | ---: | ---: |
| CPU ms | 18 | 6 | 0 |
| Wall ms | 18 | 6 | 0 |
| Peak MiB | 0 | 3 | 0 |

| Workload | Count | Metric | Zembed Wasm | Node |
| --- | ---: | --- | ---: | ---: |
| seed | 1 | CPU ms | 13.018 | **1.532** |
| seed | 1 | Wall ms | 13.015 | **1.5008** |
| seed | 10 | CPU ms | 2.85115 | **0.8535** |
| seed | 10 | Wall ms | 2.85512 | **0.852816** |
| seed | 50 | CPU ms | 1.72495 | **0.77441** |
| seed | 50 | Wall ms | 1.77635 | **0.775598** |
| read | 1 | CPU ms | **0.062591** | 0.075008 |
| read | 1 | Wall ms | **0.0626438** | 0.0760529 |
| read | 10 | CPU ms | 0.078857 | **0.077351** |
| read | 10 | Wall ms | 0.0792498 | **0.0776407** |
| read | 50 | CPU ms | **0.055537** | 0.066006 |
| read | 50 | Wall ms | **0.0555411** | 0.066086 |
| handle | 1 | CPU ms | 0.040157 | **0.028018** |
| handle | 1 | Wall ms | 0.0409437 | **0.0279787** |
| handle | 10 | CPU ms | **0.045906** | 0.045951 |
| handle | 10 | Wall ms | **0.0459178** | 0.0462062 |
| handle | 50 | CPU ms | 0.044207 | **0.030798** |
| handle | 50 | Wall ms | 0.0442015 | **0.0307483** |
| glob | 1 | CPU ms | **0.0712** | 0.21518 |
| glob | 1 | Wall ms | **0.0709834** | 0.214957 |
| glob | 10 | CPU ms | **0.06207** | 0.22707 |
| glob | 10 | Wall ms | **0.0618098** | 0.228313 |
| glob | 50 | CPU ms | **0.04231** | 0.21475 |
| glob | 50 | Wall ms | **0.0421096** | 0.214313 |
| grep | 1 | CPU ms | **0.24761** | 0.99398 |
| grep | 1 | Wall ms | **0.255753** | 1.05179 |
| grep | 10 | CPU ms | **0.25549** | 1.02162 |
| grep | 10 | Wall ms | **0.254743** | 1.02267 |
| grep | 50 | CPU ms | **0.28574** | 1.05116 |
| grep | 50 | Wall ms | **0.287776** | 1.09688 |
| edit | 1 | CPU ms | **0.02933** | 0.78678 |
| edit | 1 | Wall ms | **0.0294126** | 0.900279 |
| edit | 10 | CPU ms | **0.02475** | 0.72706 |
| edit | 10 | Wall ms | **0.0250761** | 0.959337 |
| edit | 50 | CPU ms | **0.03358** | 0.77203 |
| edit | 50 | Wall ms | **0.0335389** | 0.878882 |
| patch | 1 | CPU ms | **0.12475** | 1.32341 |
| patch | 1 | Wall ms | **0.124333** | 1.41231 |
| patch | 10 | CPU ms | **0.14636** | 1.33672 |
| patch | 10 | Wall ms | **0.145932** | 1.34824 |
| patch | 50 | CPU ms | **0.20249** | 1.54342 |
| patch | 50 | Wall ms | **0.20202** | 1.84205 |
| temporary | 1 | CPU ms | **0.0433** | 0.22039 |
| temporary | 1 | Wall ms | **0.0431512** | 0.220351 |
| temporary | 10 | CPU ms | **0.04769** | 0.21306 |
| temporary | 10 | Wall ms | **0.047601** | 0.213621 |
| temporary | 50 | CPU ms | **0.08763** | 0.22277 |
| temporary | 50 | Wall ms | **0.0883506** | 0.22896 |
| process | 1 | Peak MiB | 172.238 | **143.674** |
| process | 10 | Peak MiB | 192.32 | **143.203** |
| process | 50 | Peak MiB | 191.098 | **137.273** |

## Shell

31 rounds after warmup. Count means repetitions or concurrent children for fleet. Fleet RSS covers the largest child. Binary sizes exclude external utilities.

[Samples](shell/matched.jsonl.gz)

| Lowest median | Zembed | psh | dash | bash | Ties |
| --- | ---: | ---: | ---: | ---: | ---: |
| CPU ms | 22 | 0 | 0 | 0 | 0 |
| Wall ms | 22 | 0 | 0 | 0 | 0 |
| Peak MiB | 22 | 0 | 0 | 0 | 0 |

| Workload | Count | Metric | Zembed | psh | dash | bash |
| --- | ---: | --- | ---: | ---: | ---: | ---: |
| printf | 1 | CPU ms | **0.318** | 2.006 | 0.705 | 1.096 |
| printf | 1 | Wall ms | **0.365956** | 2.11739 | 0.751457 | 1.21 |
| printf | 1 | Peak MiB | **0.84375** | 6.23047 | 1.74219 | 3.17578 |
| printf | 10 | CPU ms | **0.312** | 1.962 | 0.7 | 1.093 |
| printf | 10 | Wall ms | **0.358974** | 2.09559 | 0.754643 | 1.14817 |
| printf | 10 | Peak MiB | **0.847656** | 6.22266 | 1.74609 | 3.16016 |
| printf | 50 | CPU ms | **0.35** | 2.114 | 0.762 | 1.243 |
| printf | 50 | Wall ms | **0.400263** | 2.20014 | 0.820488 | 1.28823 |
| printf | 50 | Peak MiB | **0.847656** | 6.22656 | 1.74609 | 3.16016 |
| echo | 1 | CPU ms | **0.287** | 1.844 | 0.662 | 1.021 |
| echo | 1 | Wall ms | **0.336292** | 1.90185 | 0.705571 | 1.06293 |
| echo | 1 | Peak MiB | **0.84375** | 6.08984 | 1.74609 | 3.18359 |
| echo | 10 | CPU ms | **0.291** | 1.796 | 0.677 | 1.048 |
| echo | 10 | Wall ms | **0.33243** | 1.85275 | 0.720109 | 1.09975 |
| echo | 10 | Peak MiB | **0.847656** | 6.04688 | 1.74609 | 3.16406 |
| echo | 50 | CPU ms | **0.343** | 1.974 | 0.747 | 1.216 |
| echo | 50 | Wall ms | **0.387381** | 2.06741 | 0.794621 | 1.26189 |
| echo | 50 | Peak MiB | **0.847656** | 6.03125 | 1.75 | 3.15625 |
| pipeline | 1 | CPU ms | **0.436** | 2.1 | 1.64 | 2.113 |
| pipeline | 1 | Wall ms | **0.490382** | 2.22288 | 1.71669 | 2.22987 |
| pipeline | 1 | Peak MiB | **1.01562** | 8.03906 | 1.8125 | 3.13672 |
| pipeline | 10 | CPU ms | **0.533** | 2.52 | 9.364 | 11.668 |
| pipeline | 10 | Wall ms | **0.576907** | 2.58877 | 9.4987 | 11.8604 |
| pipeline | 10 | Peak MiB | **1.01562** | 8.01953 | 1.80859 | 3.13281 |
| pipeline | 50 | CPU ms | **0.982** | 3.601 | 44.484 | 54.556 |
| pipeline | 50 | Wall ms | **1.03441** | 3.7554 | 45.3151 | 55.4858 |
| pipeline | 50 | Peak MiB | **1.58984** | 8.10156 | 1.82812 | 3.17188 |
| lists | 1 | CPU ms | **0.318** | 1.997 | 0.702 | 1.07 |
| lists | 1 | Wall ms | **0.365057** | 2.06123 | 0.745064 | 1.13663 |
| lists | 1 | Peak MiB | **0.847656** | 6.10938 | 1.74609 | 3.16406 |
| lists | 10 | CPU ms | **0.345** | 2.004 | 0.715 | 1.157 |
| lists | 10 | Wall ms | **0.392551** | 2.13469 | 0.759777 | 1.2012 |
| lists | 10 | Peak MiB | **0.847656** | 6.17578 | 1.75 | 3.17188 |
| lists | 50 | CPU ms | **0.547** | 2.381 | 0.893 | 1.587 |
| lists | 50 | Wall ms | **0.593385** | 2.5143 | 0.938074 | 1.66609 |
| lists | 50 | Peak MiB | **1.01562** | 6.125 | 1.74609 | 3.16406 |
| files | 1 | CPU ms | **0.391** | 2.116 | 1.313 | 1.637 |
| files | 1 | Wall ms | **0.433773** | 2.17277 | 1.35619 | 1.70149 |
| files | 1 | Peak MiB | **1.07422** | 7.53906 | 1.80078 | 3.11328 |
| files | 10 | CPU ms | **0.443** | 3.38 | 7.436 | 9.385 |
| files | 10 | Wall ms | **0.486451** | 4.15894 | 7.60231 | 9.56632 |
| files | 10 | Peak MiB | **1.07422** | 7.60938 | 1.80859 | 3.14453 |
| files | 50 | CPU ms | **0.648** | 8.199 | 34.635 | 43.633 |
| files | 50 | Wall ms | **0.699221** | 11.2326 | 35.1431 | 44.6833 |
| files | 50 | Peak MiB | **1.07812** | 7.60156 | 1.80078 | 3.11719 |
| failure | 1 | CPU ms | **0.331** | 2.041 | 0.699 | 1.114 |
| failure | 1 | Wall ms | **0.377786** | 2.095 | 0.755586 | 1.18428 |
| failure | 1 | Peak MiB | **0.847656** | 6.08984 | 1.74609 | 3.13672 |
| failure | 10 | CPU ms | **0.316** | 1.94 | 0.702 | 1.096 |
| failure | 10 | Wall ms | **0.368694** | 2.00212 | 0.746475 | 1.14294 |
| failure | 10 | Peak MiB | **0.847656** | 6.14453 | 1.74609 | 3.13672 |
| failure | 50 | CPU ms | **0.363** | 2.066 | 0.778 | 1.296 |
| failure | 50 | Wall ms | **0.4151** | 2.18326 | 0.825028 | 1.35929 |
| failure | 50 | Peak MiB | **0.847656** | 6.11719 | 1.74219 | 3.14062 |
| fleet | 1 | CPU ms | **0.434** | 2.139 | 1.597 | 2.169 |
| fleet | 1 | Wall ms | **0.449128** | 2.18379 | 1.60532 | 2.24341 |
| fleet | 1 | Peak MiB | **1.01562** | 8.01562 | 1.83203 | 3.13672 |
| fleet | 10 | CPU ms | **4.058** | 19.168 | 16.166 | 21.853 |
| fleet | 10 | Wall ms | **4.23449** | 19.6953 | 16.5362 | 22.2859 |
| fleet | 10 | Peak MiB | **1.01953** | 8.23828 | 1.88672 | 3.22656 |
| fleet | 50 | CPU ms | **19.727** | 95.037 | 81.532 | 110.528 |
| fleet | 50 | Wall ms | **21.2182** | 98.0981 | 84.1641 | 113.886 |
| fleet | 50 | Peak MiB | **1.01953** | 8.25781 | 1.89844 | 3.27344 |
| syntax | 1 | CPU ms | **0.275** | 1.76 | 0.655 | 0.987 |
| syntax | 1 | Wall ms | **0.33872** | 1.85214 | 0.726891 | 1.06426 |
| syntax | 1 | Peak MiB | **0.785156** | 5.57812 | 1.70703 | 3.15234 |
| binary | 1 | Bytes | 677584 | 13220224 | **129736** | 1298416 |

## Python CLI

Seven rounds. Each process runs the indicated iteration count, including startup once.

[Samples](python/latest.csv)

| Lowest median | Zembed | CPython | RustPython | Ties |
| --- | ---: | ---: | ---: | ---: |
| CPU ms | 12 | 0 | 0 | 0 |
| Wall ms | 12 | 0 | 0 | 0 |
| Peak MiB | 12 | 0 | 0 | 0 |

| Workload | Count | Metric | Zembed | CPython | RustPython |
| --- | ---: | --- | ---: | ---: | ---: |
| start | 1 | CPU ms | **0.184** | 9.05 | 19.993 |
| start | 1 | Wall ms | **0.267695** | 9.45794 | 20.1008 |
| start | 1 | Peak MiB | **0.664062** | 8.54297 | 23.1328 |
| start | 4097 | CPU ms | **0.758** | 9.934 | 37.983 |
| start | 4097 | Wall ms | **0.905185** | 23.0909 | 38.3215 |
| start | 4097 | Peak MiB | **1.1875** | 8.63281 | 23.8008 |
| loop | 1 | CPU ms | **0.176** | 9.294 | 20.46 |
| loop | 1 | Wall ms | **0.231598** | 9.38959 | 20.6442 |
| loop | 1 | Peak MiB | **0.664062** | 8.5 | 23.0469 |
| loop | 17 | CPU ms | **0.299** | 16.715 | 38.633 |
| loop | 17 | Wall ms | **0.350392** | 16.8672 | 38.732 |
| loop | 17 | Peak MiB | **0.667969** | 8.40625 | 23.2539 |
| sum | 1 | CPU ms | **0.328** | 11.098 | 28.345 |
| sum | 1 | Wall ms | **0.406711** | 11.1903 | 28.8051 |
| sum | 1 | Peak MiB | **0.664062** | 8.53906 | 23.2891 |
| sum | 17 | CPU ms | **1.756** | 23.398 | 114.583 |
| sum | 17 | Wall ms | **1.80762** | 23.5541 | 114.774 |
| sum | 17 | Peak MiB | **0.667969** | 8.59766 | 23.2969 |
| stdin | 1 | CPU ms | **0.236** | 10.678 | 23.859 |
| stdin | 1 | Wall ms | **0.307567** | 10.8117 | 23.9768 |
| stdin | 1 | Peak MiB | **0.6875** | 8.78906 | 23.1172 |
| stdin | 33 | CPU ms | **0.783** | 12.564 | 33.603 |
| stdin | 33 | Wall ms | **0.859379** | 12.6708 | 33.7994 |
| stdin | 33 | Peak MiB | **1.28125** | 8.80469 | 23.3047 |
| pin | 1 | CPU ms | **0.243** | 19.418 | 54.412 |
| pin | 1 | Wall ms | **0.316799** | 19.9169 | 55.0307 |
| pin | 1 | Peak MiB | **0.65625** | 10.1914 | 27.3125 |
| pin | 257 | CPU ms | **0.57** | 19.182 | 62.101 |
| pin | 257 | Wall ms | **0.640959** | 19.5758 | 62.4353 |
| pin | 257 | Peak MiB | **1.05859** | 10.168 | 27.3086 |
| join | 1 | CPU ms | **0.244** | 11.154 | 24.656 |
| join | 1 | Wall ms | **0.313332** | 11.2879 | 24.842 |
| join | 1 | Peak MiB | **0.652344** | 8.49609 | 23.3555 |
| join | 1025 | CPU ms | **1.308** | 12.289 | 32.055 |
| join | 1025 | Wall ms | **1.39706** | 12.4557 | 34.0273 |
| join | 1025 | Peak MiB | **0.96875** | 8.5625 | 23.3203 |

## Python libraries

Five cold rounds per batch size. Plot implementations differ in rendering and storage. The rankings exclude plots.

[Samples](pylib/matched.json)

| Lowest median | Zembed | Zembed on Node | CPython | Nanocode | Ties |
| --- | ---: | ---: | ---: | ---: | ---: |
| CPU ms | 9 | 0 | 0 | 0 | 0 |
| Wall ms | 9 | 0 | 0 | 0 | 0 |
| Peak MiB | 9 | 0 | 0 | 0 | 0 |

| Workload | Count | Metric | Zembed | Zembed on Node | CPython | Nanocode |
| --- | ---: | --- | ---: | ---: | ---: | ---: |
| dot | 1 | CPU ms | **1.61** | 82.937 | 86.258 | 310.401 |
| dot | 1 | Wall ms | **1.64905** | 83.0715 | 86.7679 | 311.149 |
| dot | 1 | Peak MiB | **3.64453** | 65.4297 | 25.5703 | 49.0938 |
| dot | 10 | CPU ms | **1.69** | 87.444 | 90.484 | 355.999 |
| dot | 10 | Wall ms | **1.73225** | 87.6876 | 91.0621 | 357.25 |
| dot | 10 | Peak MiB | **3.64453** | 65.4375 | 25.5938 | 49.1797 |
| dot | 50 | CPU ms | **1.658** | 111.176 | 89.427 | 295.42 |
| dot | 50 | Wall ms | **1.70132** | 111.438 | 89.886 | 297.821 |
| dot | 50 | Peak MiB | **3.64453** | 72.9336 | 25.5781 | 49.2227 |
| group | 1 | CPU ms | **1.641** | 86.465 | 326.296 | 999.779 |
| group | 1 | Wall ms | **1.68114** | 86.5989 | 327.327 | 1007.91 |
| group | 1 | Peak MiB | **3.64453** | 65.3906 | 68.2656 | 137.086 |
| group | 10 | CPU ms | **1.682** | 86.988 | 318.781 | 1127.08 |
| group | 10 | Wall ms | **1.72774** | 87.1274 | 321.446 | 1150.02 |
| group | 10 | Peak MiB | **3.64453** | 65.4492 | 68.332 | 137.848 |
| group | 50 | CPU ms | **1.865** | 113.61 | 334.585 | 1284.05 |
| group | 50 | Wall ms | **1.90765** | 113.764 | 335.12 | 1295.5 |
| group | 50 | Peak MiB | **3.64453** | 72.9883 | 68.207 | 139.465 |
| json | 1 | CPU ms | **1.582** | 90.804 | 25.226 | 74.071 |
| json | 1 | Wall ms | **1.6317** | 92.5548 | 26.1757 | 74.349 |
| json | 1 | Peak MiB | **3.64453** | 65.3906 | 11.1094 | 29.4336 |
| json | 10 | CPU ms | **1.639** | 88.111 | 24.946 | 82.545 |
| json | 10 | Wall ms | **1.68606** | 88.2839 | 25.0004 | 84.2629 |
| json | 10 | Peak MiB | **3.64453** | 65.4492 | 11.1016 | 29.1367 |
| json | 50 | CPU ms | **1.676** | 148.414 | 25.513 | 82.448 |
| json | 50 | Wall ms | **1.71931** | 148.589 | 25.6018 | 82.7051 |
| json | 50 | Peak MiB | **3.64453** | 78.7188 | 11.0312 | 29.1406 |
| plot | 1 | CPU ms | 1.635 | 85.442 | 541.717 | 1611.54 |
| plot | 1 | Wall ms | 1.67976 | 85.6614 | 543.355 | 1628.42 |
| plot | 1 | Peak MiB | 3.64453 | 64.2695 | 69.0352 | 104.898 |
| plot | 10 | CPU ms | 1.671 | 83.478 | 1170.56 | 4847.1 |
| plot | 10 | Wall ms | 1.71688 | 83.6422 | 1198.22 | 4898.42 |
| plot | 10 | Peak MiB | 3.64453 | 65.4492 | 79.4648 | 121.066 |
| plot | 50 | CPU ms | 1.886 | 123.622 | 3935.99 | 18001.5 |
| plot | 50 | Wall ms | 1.92395 | 123.814 | 3952.5 | 18044.8 |
| plot | 50 | Peak MiB | 3.64453 | 72.9883 | 89.9102 | 188.539 |
