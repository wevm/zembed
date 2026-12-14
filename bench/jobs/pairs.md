# Jobs pipeline medians

30 rounds, 270 checked samples. Columns follow pair, dash, busybox.

Module or executable bytes: 802920 / 177328 / 1210176

| Lowest median | pair | dash | busybox | Ties |
| --- | ---: | ---: | ---: | ---: |
| CPU ms | 3 | 0 | 0 | 0 |
| Wall ms | 3 | 0 | 0 | 0 |
| Peak RSS MiB | 0 | 0 | 3 | 0 |

| CPU ms, bytes | pair | dash | busybox |
| --- | ---: | ---: | ---: |
| cold 1 | **0.23100** | 1.86850 | 0.43450 |
| cold 4096 | **0.24050** | 1.85900 | 0.41850 |
| cold 65536 | **0.28100** | 1.94650 | 0.45400 |

| Wall ms, bytes | pair | dash | busybox |
| --- | ---: | ---: | ---: |
| cold 1 | **0.26576** | 1.90450 | 0.46859 |
| cold 4096 | **0.27378** | 1.89278 | 0.45282 |
| cold 65536 | **0.31544** | 1.98741 | 0.48669 |

| Peak RSS MiB, bytes | pair | dash | busybox |
| --- | ---: | ---: | ---: |
| cold 1 | 0.82422 | 1.82812 | **0.69141** |
| cold 4096 | 0.82422 | 1.83203 | **0.69141** |
| cold 65536 | 0.82422 | 1.80469 | **0.69141** |

| Paired losses to alternative | CPU | Wall | Peak RSS |
| --- | ---: | ---: | ---: |
| pair vs dash | 0/90 | 0/90 | 0/90 |
| pair vs busybox | 0/90 | 1/90 | 90/90 |
| dash vs busybox | 90/90 | 90/90 | 90/90 |
