# Recovery pipeline medians

12 rounds, 216 checked samples. Columns follow zembed.so, zembed.wasm, pipeline.mjs.

Module or executable bytes: 819040 / 20002 / 2724

| Lowest median | zembed.so | zembed.wasm | pipeline.mjs | Ties |
| --- | ---: | ---: | ---: | ---: |
| CPU ms | 4 | 0 | 2 | 0 |
| Wall ms | 4 | 0 | 2 | 0 |
| Peak RSS MiB | 6 | 0 | 0 | 0 |

| CPU ms, machines | zembed.so | zembed.wasm | pipeline.mjs |
| --- | ---: | ---: | ---: |
| save 1 | **2.10200** | 6.23700 | 2.82750 |
| save 10 | **10.80650** | 13.42250 | 12.22850 |
| save 50 | 51.01750 | 48.33550 | **48.01650** |
| resume 1 | **6.54800** | 10.42650 | 8.04100 |
| resume 10 | **46.99000** | 57.10050 | 57.47200 |
| resume 50 | 187.37500 | 199.17650 | **145.96450** |

| Wall ms, machines | zembed.so | zembed.wasm | pipeline.mjs |
| --- | ---: | ---: | ---: |
| save 1 | **4.68938** | 9.28874 | 5.60676 |
| save 10 | **34.39185** | 37.59557 | 38.54064 |
| save 50 | 182.68655 | 166.65665 | **163.59885** |
| resume 1 | **19.23752** | 23.28387 | 21.35243 |
| resume 10 | **159.79659** | 176.23034 | 168.10402 |
| resume 50 | 689.84385 | 665.55229 | **370.57611** |

| Peak RSS MiB, machines | zembed.so | zembed.wasm | pipeline.mjs |
| --- | ---: | ---: | ---: |
| save 1 | **51.00195** | 56.85352 | 52.76758 |
| save 10 | **51.19141** | 56.85742 | 54.08789 |
| save 50 | **52.63672** | 57.81836 | 57.21680 |
| resume 1 | **51.07422** | 56.74805 | 53.93164 |
| resume 10 | **52.68164** | 58.39062 | 57.29297 |
| resume 50 | **57.13477** | 62.96094 | 66.14453 |

| Paired losses to alternative | CPU | Wall | Peak RSS |
| --- | ---: | ---: | ---: |
| zembed.so vs zembed.wasm | 12/72 | 20/72 | 0/72 |
| zembed.so vs pipeline.mjs | 24/72 | 32/72 | 1/72 |
| zembed.wasm vs pipeline.mjs | 57/72 | 55/72 | 60/72 |
