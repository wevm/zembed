# Private file publication on 4 KiB values

Each cell shows p50/p95. Cold covers the fleet. Warm covers one publication.

| Sessions | Subject | Cold wall ns | Cold CPU ns | Warm wall ns | Warm CPU ns | Peak KiB |
|---:|---|---:|---:|---:|---:|---:|
| 1 | sqlite | 398,170/556,686 | 407,804/560,821 | 25,019/33,551 | 25,031/31,191 | 3,716/3,756 |
| 1 | zembed | 192,031/245,760 | 195,633/250,339 | 9,526/15,134 | 9,493/15,155 | 2,512/2,536 |
| 10 | sqlite | 2,120,359/2,402,357 | 2,102,676/2,407,428 | 10,061/11,625 | 10,018/11,610 | 5,308/5,356 |
| 10 | zembed | 1,049,057/1,118,730 | 1,053,709/1,123,481 | 7,440/8,029 | 7,372/8,031 | 4,288/4,308 |
| 50 | sqlite | 9,289,130/10,597,557 | 9,294,761/10,603,689 | 11,340/12,340 | 11,331/12,331 | 12,436/12,476 |
| 50 | zembed | 4,427,449/5,034,960 | 4,432,851/5,041,984 | 7,392/8,084 | 7,377/8,070 | 12,360/12,380 |

Executable bytes: SQLite 1,699,192, SDK 1,057,184.

Compare raw totals before rounding. Count RSS once per fleet and size once overall.

| Lowest p50 | SDK | SQLite | Ties | SDK median losses | SDK pair losses |
|---|---:|---:|---:|---|---:|
| Wall | 6 | 0 | 0 | none | 0/126 |
| CPU | 6 | 0 | 0 | none | 0/126 |
| Peak RSS | 3 | 0 | 0 | none | 1/63 |
| Size | 1 | 0 | 0 | none | n/a |
