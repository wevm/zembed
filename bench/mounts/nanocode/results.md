# Native 4 KiB operations on Nanocode MemStore

Each pair shows p50/p95. Times use µs per operation. Peak and journal cover all owners.
The [method](README.md) describes the different durability guarantees.

| Phase | Owners | Worker | Wall | CPU | Peak KiB | Journal B | Conflicts |
|---|---:|---|---:|---:|---:|---:|---:|
| cold | 1 | direct | 124.72/196.89 | 123.31/194.58 | 1204/1256 | 0 | 0 |
| cold | 1 | mounted | 8006.53/9713.11 | 1440.89/1692.11 | 2924/2988 | 16607 | 0 |
| cold | 10 | direct | 21.27/27.99 | 21.11/27.75 | 1208/1248 | 0 | 0 |
| cold | 10 | mounted | 5930.87/6656.92 | 1115.00/1420.13 | 3736/3868 | 166070 | 0 |
| cold | 50 | direct | 11.71/16.57 | 11.66/13.94 | 2628/2716 | 0 | 0 |
| cold | 50 | mounted | 5618.04/6898.78 | 1113.83/1282.17 | 4312/4404 | 830350 | 0 |
| warm | 1 | direct | 8.91/17.25 | 8.79/17.10 | 1204/1256 | 0 | 0 |
| warm | 1 | mounted | 4173.56/5132.80 | 734.88/997.90 | 2924/2988 | 82379 | 0 |
| warm | 10 | direct | 6.39/9.25 | 6.37/9.23 | 1216/2588 | 0 | 0 |
| warm | 10 | mounted | 4437.53/4925.97 | 721.93/918.93 | 3736/3868 | 823790 | 0 |
| warm | 50 | direct | 5.46/9.30 | 5.46/9.29 | 2628/2716 | 0 | 0 |
| warm | 50 | mounted | 4164.74/4988.15 | 716.23/846.23 | 4312/4404 | 4118950 | 0 |
| read | 1 | direct | 0.79/1.41 | 0.70/1.27 | 1204/1256 | 0 | 0 |
| read | 1 | mounted | 4028.82/5530.66 | 703.77/895.56 | 2924/2988 | 131775 | 0 |
| read | 10 | direct | 0.34/0.91 | 0.33/0.89 | 1216/2588 | 0 | 0 |
| read | 10 | mounted | 4182.25/4892.39 | 719.70/828.81 | 3736/3868 | 1317750 | 0 |
| read | 50 | direct | 0.31/0.54 | 0.30/0.54 | 2628/2716 | 0 | 0 |
| read | 50 | mounted | 4029.08/4971.60 | 681.55/823.97 | 4312/4404 | 6588750 | 0 |
| resume | 1 | direct | 1.21/1.96 | 0.86/1.42 | 1204/1256 | 0 | 0 |
| resume | 1 | mounted | 1051.07/1217.62 | 247.89/388.90 | 2924/2988 | 131775 | 0 |
| resume | 10 | direct | 0.45/0.83 | 0.41/0.68 | 1216/2588 | 0 | 0 |
| resume | 10 | mounted | 977.19/1373.44 | 257.03/316.57 | 3736/3868 | 1317750 | 0 |
| resume | 50 | direct | 0.35/0.83 | 0.35/0.82 | 2628/2716 | 0 | 0 |
| resume | 50 | mounted | 986.16/1879.96 | 238.54/373.75 | 4312/4404 | 6588750 | 0 |
| stale | 1 | direct | 0.84/1.47 | 0.51/0.95 | 1204/1256 | 0 | 1 |
| stale | 1 | mounted | 3872.79/4585.58 | 647.49/832.52 | 2924/2988 | 135917 | 1 |
| stale | 10 | direct | 0.17/0.27 | 0.14/0.22 | 1216/2588 | 0 | 10 |
| stale | 10 | mounted | 4287.36/4872.17 | 671.57/802.86 | 3736/3868 | 1359170 | 10 |
| stale | 50 | direct | 0.11/0.13 | 0.11/0.12 | 2628/2716 | 0 | 50 |
| stale | 50 | mounted | 4091.20/5571.60 | 677.57/879.72 | 4312/4404 | 6795850 | 50 |

The direct executable occupies 614,064 bytes.

The mounted executable occupies 3,982,256 bytes.

Count each phase and width once. Exclude unlike resume operations.
Count peak RSS through read once per width and size once per binary pair.

| Lowest p50 | Mounted | Direct Nanocode | Ties | Mounted losses |
|---|---:|---:|---:|---|
| wall | 0 | 12 | 0 | cold-1, cold-10, cold-50, warm-1, warm-10, warm-50, read-1, read-10, read-50, stale-1, stale-10, stale-50 |
| cpu | 0 | 12 | 0 | cold-1, cold-10, cold-50, warm-1, warm-10, warm-50, read-1, read-10, read-50, stale-1, stale-10, stale-50 |
| rss | 0 | 3 | 0 | fleet-1, fleet-10, fleet-50 |
| size | 0 | 1 | 0 | executable |
