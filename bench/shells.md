# Shell benchmark medians

| Native, 75 cases | bash 5.3 | dash | zembed | psh |
| :--- | ---: | ---: | ---: | ---: |
| Matched bash 5.3 | 73 | 49 | 75 | 72 |
| Lowest script time | 0 | 1 | 72 | 0 |
| Lowest wall time | 2 | 32 | 30 | 9 |
| Lowest CPU | 2 | 25 | 32 | 14 |
| Lowest peak RSS | 12 | 39 | 22 | 0 |

| Node, 75 cases | zembed | psh | just-bash |
| :--- | ---: | ---: | ---: |
| Matched bash 5.3 | 75 | 71 | 59 |
| Lowest script time | 65 | 5 | 3 |
| Lowest wall time | 17 | 56 | 0 |
| Lowest CPU | 17 | 56 | 0 |
| Lowest peak RSS | 5 | 68 | 0 |

| Bun, 75 cases | zembed | psh | just-bash |
| :--- | ---: | ---: | ---: |
| Matched bash 5.3 | 75 | 71 | 59 |
| Lowest script time | 64 | 6 | 3 |
| Lowest wall time | 28 | 26 | 19 |
| Lowest CPU | 30 | 27 | 16 |
| Lowest peak RSS | 24 | 13 | 36 |

Script time excludes process start and sandbox creation, except on native bash,
dash and psh, which run each script as a process. `fails` marks a result that
differs from bash 5.3 or a run over 60 s. `n/a` marks a shell without the syntax.

## Startup

| Creation and script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.75 | 1.26 | **0.22** | 2.96 | 38.4 | 26.2 | 24.3 | 59.3 | 84.4 | 26.9 |
| Start again in a warm process, no files | n/a | n/a | **0.01** | n/a | 1.61 | 1.77 | 2.12 | 2.47 | 2.09 | 2.12 |
| Start with 1,455 files and run true | 1.86 | **1.28** | 8.12 | 2.98 | 133 | 41.7 | 37.3 | 150 | 99.0 | 35.9 |
| Start again with 1,455 files in a warm process | n/a | n/a | **6.29** | n/a | 74.9 | 14.8 | 11.2 | 75.1 | 9.86 | 8.67 |

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.75 | 1.26 | **0.17** | 2.96 | 8.28 | 7.56 | 12.5 | 2.09 | 2.66 | 22.7 |
| Start again in a warm process, no files | n/a | n/a | **0.16** | n/a | 8.64 | 7.63 | 12.6 | 2.06 | 2.46 | 23.0 |
| Start with 1,455 files and run true | 1.86 | 1.28 | **0.14** | 2.98 | 6.85 | 8.03 | 12.1 | 2.15 | 3.73 | 22.7 |
| Start again with 1,455 files in a warm process | n/a | n/a | **0.14** | n/a | 6.63 | 8.01 | 11.9 | 2.32 | 4.01 | 22.5 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.75 | **1.26** | 1.29 | 2.96 | 84.9 | 66.1 | 170 | 79.3 | 109 | 67.5 |
| Start again in a warm process, no files | n/a | n/a | **1.46** | n/a | 137 | 128 | 210 | 131 | 148 | 118 |
| Start with 1,455 files and run true | 1.86 | **1.28** | 19.8 | 2.98 | 222 | 121 | 217 | 190 | 138 | 94.1 |
| Start again with 1,455 files in a warm process | n/a | n/a | **91.1** | n/a | 982 | 279 | 347 | 940 | 248 | 190 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.52 | **0.99** | 1.06 | 2.96 | 95.7 | 80.0 | 202 | 84.0 | 112 | 75.8 |
| Start again in a warm process, no files | n/a | n/a | **1.23** | n/a | 179 | 168 | 251 | 159 | 174 | 164 |
| Start with 1,455 files and run true | 1.64 | **1.11** | 19.4 | 2.98 | 273 | 157 | 273 | 236 | 163 | 111 |
| Start again with 1,455 files in a warm process | n/a | n/a | **90.3** | n/a | 1,091 | 381 | 464 | 1,088 | 338 | 269 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 3.39 | **3.28** | 3.28 | 6.01 | 65.1 | 64.3 | 84.2 | 54.2 | 66.5 | 42.7 |
| Start again in a warm process, no files | n/a | n/a | **3.29** | n/a | 71.9 | 82.8 | 97.5 | 61.1 | 75.9 | 59.7 |
| Start with 1,455 files and run true | 3.39 | **3.29** | 25.2 | 6.01 | 138 | 83.2 | 97.6 | 133 | 92.2 | 54.9 |
| Start again with 1,455 files in a warm process | n/a | n/a | **25.2** | n/a | 445 | 104 | 126 | 191 | 112 | 79.5 |

## Interpreter

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| true; 100,000 times in one command | 207 | 35.3 | **32.0** | 151 | 111 | 283 | fails | 97.2 | 243 | fails |
| for ((i=0;i<100000;i++)); do :; done | 173 | n/a | **69.0** | 205 | 197 | 440 | 1,043 | 168 | 417 | 1,280 |
| while [ $i -lt 20000 ] | 61.2 | n/a | **35.9** | 145 | 172 | 527 | 831 | 159 | 311 | 1,072 |
| 200,000 arithmetic updates | 461 | n/a | **233** | 551 | 521 | 1,002 | 2,411 | 473 | 949 | 2,391 |
| Seven parameter expansions, 20,000 times | 267 | n/a | **186** | 367 | 510 | 757 | fails | 474 | 704 | fails |
| Fill and sum a 50,000-element array | 1,780 | n/a | **151** | fails | 397 | fails | fails | 432 | fails | fails |
| 50,000 updates to a 997-key associative array | 241 | n/a | **192** | 343 | 459 | 651 | fails | 436 | 569 | fails |
| 50,000 function calls with a local | 318 | n/a | **174** | 347 | 490 | 729 | 2,387 | 477 | 665 | 3,028 |
| Recursive fib 20, 21,891 calls | 205 | n/a | **72.8** | 157 | 269 | 367 | 1,531 | 235 | 315 | 1,879 |
| Depth-first walk of 40,000 nodes on an array stack | 284 | n/a | **166** | 334 | 453 | 742 | 2,702 | 448 | 681 | 3,179 |
| 5,000 here-documents read by read | 78.6 | n/a | **20.9** | 51.1 | 155 | 162 | 294 | 85.8 | 131 | 435 |
| Globs with globstar and extglob over src | 7.74 | n/a | **1.81** | 5.72 | 24.5 | 30.6 | 94.9 | 15.5 | 30.4 | 133 |
| case over 30,000 words | 99.9 | n/a | **61.0** | 148 | 193 | 319 | 836 | 185 | 284 | 949 |
| Read 20,000 CSV rows with read | 2.25 | n/a | **1.15** | 3.77 | 12.5 | 14.7 | 28.0 | 4.96 | 14.1 | 55.4 |
| printf -v 30,000 times | 109 | n/a | **57.3** | 137 | 230 | 371 | 3,879 | 214 | 332 | 2,831 |
| Append to a string 20,000 times | 54.7 | n/a | **21.6** | 136 | 130 | 203 | 450 | 75.6 | 169 | 678 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| true; 100,000 times in one command | 207 | 35.3 | **33.6** | 151 | 187 | 344 | fails | 180 | 350 | fails |
| for ((i=0;i<100000;i++)); do :; done | 173 | n/a | **70.4** | 205 | 268 | 500 | 1,206 | 248 | 524 | 1,328 |
| while [ $i -lt 20000 ] | 61.2 | n/a | **36.9** | 145 | 242 | 597 | 984 | 246 | 420 | 1,120 |
| 200,000 arithmetic updates | 461 | n/a | **234** | 551 | 594 | 1,062 | 2,572 | 553 | 1,046 | 2,440 |
| Seven parameter expansions, 20,000 times | 267 | n/a | **187** | 367 | 578 | 816 | fails | 553 | 816 | fails |
| Fill and sum a 50,000-element array | 1,780 | n/a | **153** | fails | 468 | fails | fails | 510 | fails | fails |
| 50,000 updates to a 997-key associative array | 241 | n/a | **193** | 343 | 534 | 711 | fails | 512 | 668 | fails |
| 50,000 function calls with a local | 318 | n/a | **176** | 347 | 560 | 786 | 2,547 | 552 | 774 | 3,076 |
| Recursive fib 20, 21,891 calls | 205 | n/a | **73.9** | 157 | 338 | 431 | 1,691 | 316 | 418 | 1,925 |
| Depth-first walk of 40,000 nodes on an array stack | 284 | n/a | **167** | 334 | 527 | 799 | 2,857 | 529 | 784 | 3,230 |
| 5,000 here-documents read by read | 78.6 | n/a | **22.0** | 51.1 | 230 | 222 | 452 | 170 | 232 | 485 |
| Globs with globstar and extglob over src | 7.74 | n/a | 22.3 | **5.72** | 272 | 137 | 306 | 207 | 170 | 201 |
| case over 30,000 words | 99.9 | n/a | **62.1** | 148 | 271 | 378 | 1,008 | 274 | 383 | 1,001 |
| Read 20,000 CSV rows with read | **2.25** | n/a | 21.1 | 3.77 | 227 | 127 | 235 | 194 | 156 | 125 |
| printf -v 30,000 times | 109 | n/a | **58.5** | 137 | 295 | 428 | 4,035 | 293 | 436 | 2,874 |
| Append to a string 20,000 times | 54.7 | n/a | **22.6** | 136 | 201 | 260 | 604 | 157 | 271 | 728 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| true; 100,000 times in one command | 206 | 35.0 | **33.2** | 151 | 264 | 445 | fails | 286 | 496 | fails |
| for ((i=0;i<100000;i++)); do :; done | 172 | n/a | **70.0** | 205 | 366 | 587 | 1,419 | 426 | 695 | 1,708 |
| while [ $i -lt 20000 ] | 60.9 | n/a | **36.7** | 143 | 371 | 731 | 1,265 | 413 | 645 | 1,709 |
| 200,000 arithmetic updates | 461 | n/a | **234** | 543 | 669 | 1,128 | 2,806 | 728 | 1,154 | 2,735 |
| Seven parameter expansions, 20,000 times | 266 | n/a | **187** | 367 | 731 | 942 | fails | 896 | 1,028 | fails |
| Fill and sum a 50,000-element array | 1,779 | n/a | **152** | fails | 607 | fails | fails | 867 | fails | fails |
| 50,000 updates to a 997-key associative array | 241 | n/a | **193** | 343 | 666 | 810 | fails | 850 | 862 | fails |
| 50,000 function calls with a local | 317 | n/a | **175** | 346 | 721 | 906 | 2,943 | 951 | 1,028 | 3,916 |
| Recursive fib 20, 21,891 calls | 204 | n/a | **73.6** | 157 | 496 | 551 | 2,099 | 561 | 656 | 2,683 |
| Depth-first walk of 40,000 nodes on an array stack | 284 | n/a | **167** | 334 | 678 | 929 | 3,307 | 906 | 1,016 | 4,161 |
| 5,000 here-documents read by read | 77.2 | n/a | **21.8** | 51.1 | 373 | 321 | 569 | 266 | 370 | 837 |
| Globs with globstar and extglob over src | 9.70 | n/a | 21.8 | **5.63** | 365 | 185 | 412 | 271 | 219 | 290 |
| case over 30,000 words | 99.6 | n/a | **61.9** | 147 | 389 | 455 | 1,274 | 470 | 502 | 1,475 |
| Read 20,000 CSV rows with read | **2.07** | n/a | 20.6 | 3.83 | 285 | 165 | 292 | 241 | 194 | 145 |
| printf -v 30,000 times | 109 | n/a | **58.2** | 137 | 439 | 556 | 4,942 | 516 | 685 | 3,836 |
| Append to a string 20,000 times | 54.4 | n/a | **22.4** | 136 | 319 | 343 | 749 | 240 | 439 | 1,081 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| true; 100,000 times in one command | 111 | 19.5 | **11.2** | 65.4 | 88.2 | 114 | fails | 70.1 | 110 | fails |
| for ((i=0;i<100000;i++)); do :; done | 3.41 | n/a | **3.30** | 6.06 | 80.3 | 73.5 | 109 | 67.4 | 70.9 | 79.1 |
| while [ $i -lt 20000 ] | 3.47 | n/a | **3.37** | 6.21 | 83.5 | 79.3 | 109 | 66.2 | 109 | 80.6 |
| 200,000 arithmetic updates | 3.47 | n/a | **3.37** | 6.07 | 76.0 | 72.1 | 157 | 65.9 | 69.4 | 77.6 |
| Seven parameter expansions, 20,000 times | 3.45 | n/a | **3.37** | 6.19 | 83.1 | 74.3 | fails | 69.3 | 74.7 | fails |
| Fill and sum a 50,000-element array | 27.7 | n/a | **20.6** | fails | 93.5 | fails | fails | 76.8 | fails | fails |
| 50,000 updates to a 997-key associative array | 3.51 | n/a | **3.38** | 6.34 | 85.7 | 73.7 | fails | 71.4 | 75.9 | fails |
| 50,000 function calls with a local | 3.45 | n/a | **3.38** | 6.06 | 85.4 | 76.5 | 125 | 72.6 | 75.8 | 86.4 |
| Recursive fib 20, 21,891 calls | 3.54 | n/a | **3.38** | 6.21 | 86.0 | 75.9 | 159 | 73.6 | 75.9 | 88.7 |
| Depth-first walk of 40,000 nodes on an array stack | 3.46 | n/a | **3.38** | 6.08 | 84.1 | 75.1 | 124 | 68.3 | 74.8 | 88.4 |
| 5,000 here-documents read by read | 3.50 | n/a | **3.39** | 6.30 | 84.5 | 74.2 | 108 | 64.9 | 73.1 | 84.9 |
| Globs with globstar and extglob over src | **3.55** | n/a | 25.9 | 7.93 | 157 | 86.0 | 109 | 132 | 96.1 | 84.3 |
| case over 30,000 words | 3.46 | n/a | **3.40** | 6.13 | 80.2 | 71.0 | 110 | 67.3 | 70.1 | 73.6 |
| Read 20,000 CSV rows with read | **3.75** | n/a | 26.9 | 6.21 | 141 | 85.8 | 99.5 | 134 | 97.6 | 60.6 |
| printf -v 30,000 times | 3.46 | n/a | **3.40** | 6.17 | 84.0 | 77.9 | 260 | 65.8 | 101 | 88.4 |
| Append to a string 20,000 times | 3.58 | n/a | **3.40** | 6.58 | 84.9 | 74.0 | 121 | 59.5 | 78.1 | 191 |

## Substitution

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x=$(echo hi) 200 times | 70.9 | n/a | **1.77** | 5.06 | 18.9 | 20.5 | 78.9 | 14.5 | 14.8 | 130 |
| /bin/echo x 200 times | 175 | n/a | **0.54** | 159 | 13.3 | fails | 70.8 | 9.50 | fails | 113 |
| $(basename) and $(dirname) for 384 files | 783 | 585 | **9.36** | 13.0 | 56.8 | 48.3 | 236 | 37.3 | 46.0 | 268 |
| $(wc -l < f) for 384 files | 735 | 439 | **6.10** | 13.6 | 36.4 | 49.6 | 180 | 28.3 | 46.9 | 241 |
| Three nested substitutions, 300 times | 387 | n/a | **9.59** | 11.2 | 54.3 | 41.4 | 239 | 34.3 | 31.5 | 257 |
| $(printf) 2,000 times | 717 | n/a | **17.9** | 24.7 | 101 | 95.2 | 449 | 60.6 | 64.2 | 439 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x=$(echo hi) 200 times | 70.9 | n/a | **2.96** | 5.06 | 143 | 82.1 | 233 | 94.7 | 118 | 175 |
| /bin/echo x 200 times | 175 | n/a | **1.64** | 159 | 115 | fails | 243 | 88.1 | fails | 158 |
| $(basename) and $(dirname) for 384 files | 783 | 585 | 28.8 | **13.0** | 311 | 164 | 436 | 225 | 181 | 337 |
| $(wc -l < f) for 384 files | 735 | 439 | 25.6 | **13.6** | 295 | 169 | 386 | 217 | 182 | 315 |
| Three nested substitutions, 300 times | 387 | n/a | **10.8** | 11.2 | 170 | 99.8 | 412 | 114 | 133 | 303 |
| $(printf) 2,000 times | 717 | n/a | **19.0** | 24.7 | 200 | 152 | 609 | 138 | 169 | 483 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x=$(echo hi) 200 times | 78.3 | n/a | **2.69** | 5.07 | 202 | 106 | 285 | 118 | 142 | 259 |
| /bin/echo x 200 times | 182 | n/a | **1.33** | 171 | 145 | fails | 290 | 102 | fails | 226 |
| $(basename) and $(dirname) for 384 files | 807 | 597 | 28.2 | **13.1** | 448 | 239 | 587 | 312 | 249 | 530 |
| $(wc -l < f) for 384 files | 765 | 445 | 25.1 | **13.6** | 417 | 243 | 505 | 288 | 252 | 492 |
| Three nested substitutions, 300 times | 424 | n/a | **10.5** | 11.2 | 260 | 139 | 538 | 157 | 168 | 484 |
| $(printf) 2,000 times | 797 | n/a | **18.8** | 24.7 | 329 | 232 | 784 | 208 | 241 | 778 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x=$(echo hi) 200 times | 3.40 | n/a | **3.31** | 6.20 | 84.0 | 70.8 | 98.3 | 58.1 | 70.4 | 71.1 |
| /bin/echo x 200 times | 3.42 | n/a | **3.31** | 6.94 | 77.6 | fails | 97.3 | 57.4 | fails | 71.4 |
| $(basename) and $(dirname) for 384 files | 3.69 | **3.63** | 25.7 | 6.89 | 154 | 89.7 | 139 | 133 | 96.7 | 88.5 |
| $(wc -l < f) for 384 files | 3.70 | **3.63** | 26.0 | 7.28 | 155 | 90.0 | 130 | 134 | 96.5 | 90.0 |
| Three nested substitutions, 300 times | 3.70 | n/a | **3.64** | 6.30 | 86.5 | 72.6 | 132 | 59.0 | 73.7 | 74.4 |
| $(printf) 2,000 times | 3.70 | n/a | **3.64** | 6.27 | 86.4 | 77.2 | 182 | 58.3 | 77.5 | 78.8 |

## Pipelines

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| seq 200000 \| sort -r \| head -1 | 24.6 | 24.7 | **20.3** | 22.7 | 37.0 | 56.7 | 169 | 69.3 | 52.4 | 147 |
| seq 500000 to stdout, 3.4 MB | 13.3 | 12.2 | **6.40** | 21.2 | 59.9 | 45.7 | 272 | 55.1 | 37.7 | 170 |
| cat 4.4 MB to stdout | 8.48 | 7.28 | **4.51** | 8.92 | 46.1 | 21.9 | 119 | 36.9 | 18.8 | 58.9 |
| Ten-stage pipeline over a log | 30.2 | 28.7 | **27.6** | 81.4 | 90.4 | 207 | fails | 161 | 232 | fails |
| yes \| head -n 200000 \| wc -l | 9.61 | 8.93 | **6.02** | 19.4 | 23.1 | fails | 111 | 16.7 | fails | 115 |
| seq 100000 through eight cats | 8.46 | 7.10 | **2.59** | 11.7 | 13.4 | 29.3 | 78.6 | 9.22 | 33.2 | 83.4 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| seq 200000 \| sort -r \| head -1 | 24.6 | 24.7 | **21.5** | 22.7 | 112 | 114 | 325 | 151 | 165 | 195 |
| seq 500000 to stdout, 3.4 MB | 13.3 | **12.2** | 12.9 | 21.2 | 134 | 111 | 437 | 146 | 146 | 225 |
| cat 4.4 MB to stdout | 8.48 | **7.28** | 32.9 | 8.92 | 259 | 143 | 334 | 238 | 165 | 138 |
| Ten-stage pipeline over a log | 30.2 | **28.7** | 47.6 | 81.4 | 300 | 321 | fails | 344 | 369 | fails |
| yes \| head -n 200000 \| wc -l | 9.61 | 8.93 | **7.56** | 19.4 | 93.4 | fails | 281 | 94.3 | fails | 162 |
| seq 100000 through eight cats | 8.46 | 7.10 | **3.75** | 11.7 | 89.8 | 86.1 | 239 | 81.6 | 135 | 129 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| seq 200000 \| sort -r \| head -1 | 27.3 | 27.7 | **21.2** | 22.7 | 144 | 150 | 402 | 207 | 214 | 261 |
| seq 500000 to stdout, 3.4 MB | 13.2 | 12.0 | **10.2** | 19.0 | 151 | 131 | 531 | 166 | 174 | 293 |
| cat 4.4 MB to stdout | 5.57 | **4.42** | 29.3 | 8.75 | 315 | 180 | 407 | 285 | 192 | 163 |
| Ten-stage pipeline over a log | 51.4 | 48.1 | **47.0** | 84.7 | 412 | 456 | fails | 541 | 608 | fails |
| yes \| head -n 200000 \| wc -l | 15.0 | 14.4 | **7.02** | 20.7 | 107 | fails | 325 | 106 | fails | 189 |
| seq 100000 through eight cats | 14.4 | 12.3 | **3.47** | 11.6 | 109 | 108 | 297 | 98.2 | 166 | 169 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| seq 200000 \| sort -r \| head -1 | **7.84** | 7.86 | 16.3 | 12.6 | 83.6 | 77.0 | 126 | 72.5 | 79.1 | 86.8 |
| seq 500000 to stdout, 3.4 MB | 3.68 | **3.61** | 9.41 | 6.87 | 97.7 | 82.5 | 150 | 92.0 | 89.7 | 121 |
| cat 4.4 MB to stdout | 3.68 | **3.62** | 33.8 | 7.10 | 170 | 99.4 | 113 | 156 | 111 | 75.7 |
| Ten-stage pipeline over a log | 3.87 | **3.83** | 33.9 | 12.6 | 164 | 104 | fails | 151 | 112 | fails |
| yes \| head -n 200000 \| wc -l | 3.68 | **3.62** | 9.96 | 7.39 | 78.4 | fails | 151 | 69.8 | fails | 114 |
| seq 100000 through eight cats | 3.68 | **3.62** | 4.26 | 7.81 | 69.2 | 71.2 | 100 | 61.2 | 73.5 | 67.1 |

## Text

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tr a-z A-Z on 1 MiB | 4.87 | 4.03 | **2.09** | 16.2 | 19.8 | 45.1 | 113 | 22.2 | 35.9 | 84.1 |
| tr -d b on 1 MiB | 4.72 | 3.90 | **2.66** | 14.6 | 22.3 | 38.1 | 99.7 | 21.1 | 31.3 | 68.8 |
| tr -s abc on 1 MiB | 7.66 | 7.01 | **2.63** | 10.9 | 21.1 | 34.3 | 87.6 | 19.3 | 26.5 | 64.7 |
| sed 's/aaa/xyz/g' on 1 MiB | 28.1 | 28.1 | **12.5** | 48.0 | 46.8 | 112 | 388 | 42.4 | 107 | 369 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tr a-z A-Z on 1 MiB | 4.87 | **4.03** | 24.1 | 16.2 | 247 | 167 | 332 | 217 | 171 | 154 |
| tr -d b on 1 MiB | 4.72 | **3.90** | 23.6 | 14.6 | 236 | 159 | 315 | 212 | 180 | 147 |
| tr -s abc on 1 MiB | 7.66 | **7.01** | 23.6 | 10.9 | 239 | 149 | 309 | 214 | 168 | 136 |
| sed 's/aaa/xyz/g' on 1 MiB | **28.1** | 28.1 | 34.8 | 48.0 | 263 | 231 | 590 | 232 | 246 | 446 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tr a-z A-Z on 1 MiB | 4.61 | **3.85** | 22.9 | 16.2 | 304 | 215 | 417 | 277 | 211 | 207 |
| tr -d b on 1 MiB | 4.57 | **3.66** | 22.6 | 14.6 | 297 | 201 | 398 | 272 | 222 | 199 |
| tr -s abc on 1 MiB | 7.54 | **6.72** | 22.5 | 10.9 | 300 | 196 | 383 | 275 | 206 | 180 |
| sed 's/aaa/xyz/g' on 1 MiB | **27.6** | 27.8 | 33.3 | 46.3 | 326 | 296 | 743 | 307 | 332 | 739 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tr a-z A-Z on 1 MiB | 3.42 | **3.31** | 28.5 | 7.17 | 147 | 88.8 | 106 | 140 | 100 | 68.2 |
| tr -d b on 1 MiB | 3.47 | **3.32** | 28.2 | 7.30 | 149 | 87.6 | 105 | 139 | 99.1 | 66.9 |
| tr -s abc on 1 MiB | 3.42 | **3.32** | 28.0 | 7.24 | 144 | 86.5 | 104 | 136 | 97.6 | 66.2 |
| sed 's/aaa/xyz/g' on 1 MiB | 3.39 | **3.32** | 29.7 | 7.36 | 151 | 89.1 | 142 | 140 | 101 | 113 |

## Find

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| find -path '*/pulls/*.json' over 1,106 nodes | 6.33 | 5.75 | **2.59** | 8.03 | 23.1 | 46.0 | 138 | 15.0 | 34.0 | 142 |
| find -maxdepth 3 -type d | 4.04 | 3.42 | **1.26** | 4.31 | 15.1 | 18.5 | 63.3 | 9.59 | 15.7 | 81.4 |
| find -name '*.json' -type f | 6.34 | 5.48 | **2.46** | 8.24 | 23.1 | 46.3 | 130 | 15.6 | 31.6 | 124 |
| find -mindepth 2 -maxdepth 2 -type d | 3.66 | 2.88 | **0.96** | 3.40 | 12.1 | 14.6 | 37.5 | 7.34 | 11.6 | 60.4 |
| find -prune node_modules, then *.ts | 3.69 | 3.18 | **1.11** | 4.25 | 13.4 | 23.9 | 55.2 | 8.32 | 17.0 | 77.8 |
| find -prune three directories, then *.ts and *.js | 3.63 | 2.87 | **1.04** | 4.17 | 12.9 | 22.2 | 47.7 | 8.33 | 17.9 | 77.2 |
| find test and spec files | 3.62 | 2.94 | **0.97** | 4.09 | 12.9 | 21.8 | 45.9 | 7.25 | 16.9 | 73.3 |
| find *.ts except tests | 3.70 | 2.95 | **1.00** | 4.06 | 12.9 | 20.4 | 45.5 | 7.44 | 16.5 | 73.8 |
| find *.ts \| wc -l | 3.71 | 2.87 | **1.06** | 3.78 | 12.3 | 20.5 | 38.5 | 5.99 | 14.4 | 65.5 |
| find -printf '%f %p\n' | 4.87 | 3.82 | **1.45** | 5.12 | 15.7 | 24.7 | fails | 9.71 | 18.5 | fails |
| find -maxdepth 1 -name '.*' | 3.69 | 2.85 | **0.30** | 3.71 | 10.7 | 20.2 | 37.4 | 4.01 | 12.2 | 55.6 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| find -path '*/pulls/*.json' over 1,106 nodes | 6.33 | **5.75** | 22.9 | 8.03 | 241 | 161 | 353 | 209 | 170 | 216 |
| find -maxdepth 3 -type d | 4.04 | **3.42** | 20.4 | 4.31 | 229 | 138 | 269 | 204 | 151 | 154 |
| find -name '*.json' -type f | 6.34 | **5.48** | 22.2 | 8.24 | 242 | 158 | 340 | 205 | 171 | 195 |
| find -mindepth 2 -maxdepth 2 -type d | 3.66 | **2.88** | 20.1 | 3.40 | 223 | 125 | 245 | 203 | 147 | 132 |
| find -prune node_modules, then *.ts | 3.69 | **3.18** | 20.1 | 4.25 | 221 | 142 | 254 | 197 | 150 | 142 |
| find -prune three directories, then *.ts and *.js | 3.63 | **2.87** | 20.8 | 4.17 | 224 | 137 | 262 | 201 | 152 | 147 |
| find test and spec files | 3.62 | **2.94** | 20.7 | 4.09 | 231 | 137 | 248 | 201 | 154 | 151 |
| find *.ts except tests | 3.70 | **2.95** | 20.3 | 4.06 | 223 | 137 | 255 | 199 | 158 | 151 |
| find *.ts \| wc -l | 3.71 | **2.87** | 20.6 | 3.78 | 225 | 129 | 247 | 193 | 149 | 134 |
| find -printf '%f %p\n' | 4.87 | **3.82** | 21.4 | 5.12 | 234 | 137 | fails | 192 | 154 | fails |
| find -maxdepth 1 -name '.*' | 3.69 | **2.85** | 19.9 | 3.71 | 231 | 139 | 244 | 194 | 145 | 126 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| find -path '*/pulls/*.json' over 1,106 nodes | 7.21 | **6.50** | 22.4 | 8.01 | 304 | 222 | 474 | 270 | 223 | 304 |
| find -maxdepth 3 -type d | 4.80 | **4.05** | 20.0 | 4.34 | 284 | 185 | 356 | 253 | 187 | 199 |
| find -name '*.json' -type f | 7.22 | **6.33** | 21.8 | 8.16 | 313 | 214 | 454 | 261 | 226 | 274 |
| find -mindepth 2 -maxdepth 2 -type d | 4.50 | 3.37 | 19.5 | **3.36** | 280 | 162 | 311 | 252 | 174 | 161 |
| find -prune node_modules, then *.ts | 4.53 | **3.81** | 19.7 | 4.20 | 273 | 188 | 334 | 248 | 189 | 189 |
| find -prune three directories, then *.ts and *.js | 4.53 | **3.50** | 20.0 | 4.20 | 278 | 183 | 331 | 254 | 192 | 195 |
| find test and spec files | 4.59 | **3.61** | 20.4 | 4.14 | 288 | 182 | 318 | 252 | 188 | 190 |
| find *.ts except tests | 4.65 | **3.66** | 20.1 | 4.08 | 274 | 174 | 326 | 250 | 193 | 190 |
| find *.ts \| wc -l | 4.85 | 3.86 | 20.1 | **3.77** | 279 | 170 | 309 | 243 | 181 | 170 |
| find -printf '%f %p\n' | 5.68 | **4.44** | 21.1 | 5.17 | 295 | 186 | fails | 241 | 193 | fails |
| find -maxdepth 1 -name '.*' | 4.63 | **3.48** | 19.5 | 3.69 | 284 | 181 | 304 | 240 | 175 | 148 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| find -path '*/pulls/*.json' over 1,106 nodes | 3.43 | **3.33** | 25.9 | 9.08 | 148 | 90.0 | 109 | 133 | 97.1 | 83.8 |
| find -maxdepth 3 -type d | 3.40 | **3.33** | 25.8 | 7.55 | 146 | 86.8 | 108 | 132 | 95.7 | 75.2 |
| find -name '*.json' -type f | 3.41 | **3.33** | 25.9 | 9.10 | 142 | 89.6 | 107 | 133 | 97.5 | 82.6 |
| find -mindepth 2 -maxdepth 2 -type d | 3.45 | **3.34** | 25.8 | 7.59 | 143 | 84.2 | 105 | 132 | 92.9 | 65.0 |
| find -prune node_modules, then *.ts | 3.44 | **3.35** | 25.8 | 9.04 | 141 | 86.7 | 108 | 133 | 95.6 | 74.6 |
| find -prune three directories, then *.ts and *.js | 3.44 | **3.35** | 25.8 | 9.05 | 138 | 87.1 | 104 | 132 | 95.8 | 68.6 |
| find test and spec files | 3.47 | **3.35** | 25.8 | 8.98 | 138 | 85.8 | 104 | 132 | 93.7 | 68.4 |
| find *.ts except tests | 3.43 | **3.36** | 25.8 | 8.97 | 138 | 85.8 | 104 | 132 | 93.8 | 68.5 |
| find *.ts \| wc -l | 3.42 | **3.36** | 25.8 | 9.04 | 146 | 85.9 | 103 | 133 | 93.7 | 66.9 |
| find -printf '%f %p\n' | 3.44 | **3.36** | 25.8 | 7.80 | 142 | 87.9 | fails | 134 | 95.8 | fails |
| find -maxdepth 1 -name '.*' | 3.43 | **3.36** | 25.8 | 8.92 | 144 | 84.6 | 99.9 | 132 | 93.1 | 61.0 |

## Agent

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| grep -rn TODO src | 9.05 | 8.20 | **3.43** | 11.4 | 22.7 | 46.8 | 95.5 | 15.4 | 42.7 | 141 |
| grep -rci error src | 6.22 | 5.06 | **2.46** | 7.74 | 21.3 | 46.6 | 72.6 | 11.3 | 33.3 | 108 |
| grep -rl FIXME src tests | 5.04 | 4.41 | **2.18** | 7.65 | 16.4 | 35.4 | 70.2 | 11.2 | 28.4 | 98.0 |
| grep -c and grep -E on a 4 MB log | 10.4 | 9.35 | **2.63** | 7.34 | 13.8 | 38.5 | 177 | 8.95 | 46.3 | 139 |
| rg -n and rg -c over src | 21.4 | 21.1 | **7.49** | 19.9 | 35.8 | 55.4 | fails | 23.1 | 44.3 | fails |
| rg --files | 35.3 | 35.0 | **15.1** | 22.4 | 70.6 | 123 | fails | 75.5 | 91.5 | fails |
| rg -w over one module | 6.74 | 6.17 | **0.64** | 6.48 | 11.6 | 30.1 | 64.9 | 7.34 | 27.5 | 89.2 |
| find \| xargs wc -l | 11.9 | 10.6 | **2.45** | 10.3 | 27.7 | 47.0 | fails | 17.8 | 44.8 | fails |
| find -print0 \| xargs -0 grep -l | 11.4 | 10.2 | **4.45** | 15.2 | 37.8 | 68.9 | 211 | 37.0 | 74.1 | 200 |
| sed -i over 384 files, then count | 37.7 | 36.2 | **5.75** | 58.9 | 37.0 | 121 | 195 | 29.0 | 103 | 259 |
| sed -n with a range and a quit | 3.35 | 2.67 | **2.27** | 3.39 | 11.7 | 13.6 | 33.5 | 5.61 | 7.44 | 58.4 |
| awk group-by over 20,000 CSV rows | 12.7 | 12.2 | **12.1** | 20.2 | 51.0 | 77.5 | 400 | 34.3 | 59.6 | 512 |
| awk averages over a 40,000-line log | 38.3 | 37.8 | **30.6** | 42.7 | 82.2 | 123 | 861 | 74.2 | 102 | 893 |
| jq select and length on 8,000 events | 28.7 | 28.5 | **18.2** | 36.3 | 53.0 | 105 | 169 | 52.7 | 90.9 | 159 |
| jq group_by on 8,000 events | 45.0 | 44.3 | **26.7** | 43.0 | 67.2 | 106 | fails | 173 | 114 | fails |
| jq -r \| sort \| uniq -c \| sort -rn | 51.1 | 51.2 | **23.5** | 54.6 | 67.9 | 142 | fails | 76.8 | 139 | fails |
| cut \| sort \| uniq -c \| sort -rn on a log | 15.7 | 14.4 | **7.63** | 20.6 | 25.9 | 44.0 | fails | 50.1 | 50.2 | fails |
| wc over 384 files and the docs | 12.3 | 11.1 | **2.44** | 11.7 | 16.8 | 36.5 | fails | 9.93 | 37.4 | fails |
| cut \| tr \| tr \| sort \| uniq | 19.4 | 18.6 | **10.3** | 40.9 | 32.3 | 84.7 | 248 | 62.7 | 82.6 | 192 |
| head and tail | 4.79 | 3.52 | **2.26** | 9.16 | 10.4 | 21.1 | 32.7 | 5.28 | 17.8 | 56.7 |
| diff -u after a sed rewrite | 7.28 | 6.21 | **0.55** | 4.12 | 14.8 | 23.3 | 62.6 | 5.83 | 15.3 | 84.2 |
| git init, add, commit, status, diff, log, commit | 125 | 125 | **52.0** | 117 | 187 | fails | fails | 221 | fails | fails |
| cp -r, mv, rm -rf over the source tree | 69.5 | 64.8 | **29.9** | 77.7 | 84.6 | 190 | 416 | 94.9 | 121 | 321 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| grep -rn TODO src | 9.05 | **8.20** | 23.6 | 11.4 | 237 | 164 | 303 | 213 | 182 | 213 |
| grep -rci error src | 6.22 | **5.06** | 22.1 | 7.74 | 239 | 161 | 284 | 201 | 169 | 182 |
| grep -rl FIXME src tests | 5.04 | **4.41** | 22.1 | 7.65 | 241 | 146 | 284 | 197 | 162 | 169 |
| grep -c and grep -E on a 4 MB log | 10.4 | 9.35 | 23.2 | **7.34** | 222 | 152 | 384 | 202 | 183 | 210 |
| rg -n and rg -c over src | 21.4 | 21.1 | 26.7 | **19.9** | 248 | 170 | fails | 214 | 178 | fails |
| rg --files | 35.3 | 35.0 | 35.0 | **22.4** | 284 | 232 | fails | 268 | 225 | fails |
| rg -w over one module | 6.74 | **6.17** | 20.8 | 6.48 | 226 | 151 | 271 | 200 | 159 | 156 |
| find \| xargs wc -l | 11.9 | 10.6 | 22.4 | **10.3** | 255 | 157 | fails | 215 | 185 | fails |
| find -print0 \| xargs -0 grep -l | 11.4 | **10.2** | 24.1 | 15.2 | 288 | 187 | 426 | 234 | 209 | 281 |
| sed -i over 384 files, then count | 37.7 | 36.2 | **25.6** | 58.9 | 267 | 250 | 403 | 218 | 236 | 327 |
| sed -n with a range and a quit | 3.35 | **2.67** | 21.9 | 3.39 | 215 | 128 | 245 | 197 | 139 | 134 |
| awk group-by over 20,000 CSV rows | 12.7 | **12.2** | 32.7 | 20.2 | 270 | 188 | 592 | 225 | 196 | 586 |
| awk averages over a 40,000-line log | 38.3 | **37.8** | 50.6 | 42.7 | 296 | 235 | 1,107 | 272 | 240 | 965 |
| jq select and length on 8,000 events | 28.7 | **28.5** | 37.4 | 36.3 | 312 | 221 | 385 | 244 | 224 | 231 |
| jq group_by on 8,000 events | 45.0 | 44.3 | 46.3 | **43.0** | 316 | 219 | fails | 360 | 248 | fails |
| jq -r \| sort \| uniq -c \| sort -rn | 51.1 | 51.2 | **43.7** | 54.6 | 321 | 253 | fails | 270 | 272 | fails |
| cut \| sort \| uniq -c \| sort -rn on a log | 15.7 | **14.4** | 27.4 | 20.6 | 242 | 158 | fails | 250 | 184 | fails |
| wc over 384 files and the docs | 12.3 | **11.1** | 22.6 | 11.7 | 239 | 152 | fails | 204 | 168 | fails |
| cut \| tr \| tr \| sort \| uniq | 19.4 | **18.6** | 30.5 | 40.9 | 250 | 195 | 455 | 253 | 217 | 263 |
| head and tail | 4.79 | **3.52** | 22.4 | 9.16 | 218 | 131 | 246 | 200 | 156 | 127 |
| diff -u after a sed rewrite | 7.28 | 6.21 | 20.6 | **4.12** | 236 | 138 | 270 | 197 | 148 | 154 |
| git init, add, commit, status, diff, log, commit | 125 | 125 | **72.3** | 117 | 406 | fails | fails | 414 | fails | fails |
| cp -r, mv, rm -rf over the source tree | 69.5 | 64.8 | **50.1** | 77.7 | 302 | 303 | 615 | 286 | 257 | 396 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| grep -rn TODO src | 12.1 | **10.9** | 23.3 | 11.3 | 304 | 223 | 406 | 278 | 243 | 310 |
| grep -rci error src | 8.01 | **6.51** | 21.6 | 7.92 | 304 | 219 | 375 | 260 | 227 | 256 |
| grep -rl FIXME src tests | 7.21 | **6.31** | 21.7 | 7.53 | 304 | 194 | 373 | 256 | 205 | 236 |
| grep -c and grep -E on a 4 MB log | 11.8 | 10.7 | 23.0 | **8.75** | 281 | 205 | 516 | 254 | 244 | 312 |
| rg -n and rg -c over src | 28.2 | 26.9 | 26.1 | **24.3** | 319 | 224 | fails | 287 | 244 | fails |
| rg --files | 53.1 | 51.1 | 34.3 | **22.5** | 369 | 305 | fails | 384 | 335 | fails |
| rg -w over one module | 8.73 | 7.75 | 20.4 | **7.04** | 287 | 195 | 364 | 255 | 201 | 210 |
| find \| xargs wc -l | 14.6 | 12.8 | 21.9 | **10.3** | 341 | 224 | fails | 272 | 246 | fails |
| find -print0 \| xargs -0 grep -l | 14.4 | **12.8** | 23.7 | 15.2 | 384 | 256 | 550 | 318 | 301 | 411 |
| sed -i over 384 files, then count | 39.1 | 37.4 | **25.3** | 59.0 | 352 | 350 | 584 | 291 | 350 | 540 |
| sed -n with a range and a quit | 4.23 | 3.31 | 21.5 | **3.28** | 273 | 168 | 304 | 244 | 166 | 156 |
| awk group-by over 20,000 CSV rows | 13.2 | **12.7** | 32.0 | 20.2 | 360 | 271 | 786 | 306 | 279 | 846 |
| awk averages over a 40,000-line log | 38.8 | **38.1** | 50.0 | 42.7 | 392 | 322 | 1,301 | 399 | 359 | 1,178 |
| jq select and length on 8,000 events | 28.2 | **28.0** | 36.7 | 35.9 | 406 | 293 | 502 | 342 | 334 | 332 |
| jq group_by on 8,000 events | 44.2 | 43.7 | 45.7 | **42.6** | 429 | 298 | fails | 574 | 372 | fails |
| jq -r \| sort \| uniq -c \| sort -rn | 54.6 | 55.4 | **43.0** | 54.9 | 435 | 349 | fails | 395 | 415 | fails |
| cut \| sort \| uniq -c \| sort -rn on a log | 20.5 | **18.2** | 26.8 | 20.6 | 313 | 223 | fails | 344 | 252 | fails |
| wc over 384 files and the docs | 15.1 | 13.5 | 22.3 | **11.8** | 310 | 204 | fails | 254 | 224 | fails |
| cut \| tr \| tr \| sort \| uniq | 25.5 | **23.8** | 29.8 | 40.9 | 326 | 262 | 569 | 359 | 302 | 388 |
| head and tail | 4.71 | **3.31** | 22.1 | 9.07 | 276 | 168 | 303 | 248 | 187 | 150 |
| diff -u after a sed rewrite | 9.50 | 7.80 | 20.3 | **4.11** | 291 | 179 | 342 | 250 | 180 | 195 |
| git init, add, commit, status, diff, log, commit | 120 | 117 | **71.6** | 110 | 505 | fails | fails | 615 | fails | fails |
| cp -r, mv, rm -rf over the source tree | 71.7 | 66.5 | **49.3** | 77.1 | 389 | 407 | 762 | 419 | 390 | 563 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| grep -rn TODO src | 3.47 | **3.41** | 26.0 | 10.2 | 148 | 89.7 | 109 | 133 | 97.0 | 86.2 |
| grep -rci error src | 3.48 | **3.41** | 25.7 | 10.2 | 148 | 88.3 | 108 | 133 | 96.7 | 83.1 |
| grep -rl FIXME src tests | 3.48 | **3.42** | 25.8 | 9.87 | 142 | 87.3 | 106 | 133 | 96.4 | 79.5 |
| grep -c and grep -E on a 4 MB log | 3.51 | **3.42** | 26.4 | 9.55 | 139 | 87.8 | 116 | 133 | 97.6 | 94.5 |
| rg -n and rg -c over src | **5.63** | 5.65 | 27.4 | 11.8 | 142 | 89.9 | fails | 134 | 97.2 | fails |
| rg --files | **5.03** | 5.03 | 28.5 | 10.8 | 151 | 91.7 | fails | 135 | 109 | fails |
| rg -w over one module | **5.71** | 5.71 | 26.1 | 11.4 | 141 | 86.8 | 106 | 132 | 96.0 | 71.1 |
| find \| xargs wc -l | 3.49 | **3.43** | 26.4 | 10.0 | 151 | 89.3 | fails | 132 | 96.6 | fails |
| find -print0 \| xargs -0 grep -l | 3.50 | **3.44** | 26.5 | 10.6 | 158 | 92.9 | 127 | 134 | 100 | 92.8 |
| sed -i over 384 files, then count | **3.77** | 3.80 | 28.1 | 11.3 | 149 | 99.1 | 115 | 135 | 103 | 95.7 |
| sed -n with a range and a quit | 3.51 | **3.44** | 28.3 | 7.60 | 144 | 87.6 | 103 | 135 | 92.7 | 65.7 |
| awk group-by over 20,000 CSV rows | 3.79 | **3.79** | 26.4 | 8.79 | 151 | 92.4 | 109 | 135 | 102 | 84.3 |
| awk averages over a 40,000-line log | **3.80** | 3.80 | 29.2 | 8.80 | 150 | 92.3 | 127 | 143 | 103 | 87.2 |
| jq select and length on 8,000 events | **11.4** | 11.4 | 40.2 | 15.4 | 173 | 91.8 | 145 | 148 | 99.8 | 115 |
| jq group_by on 8,000 events | 12.0 | **11.9** | 46.0 | 17.2 | 177 | 93.8 | fails | 171 | 102 | fails |
| jq -r \| sort \| uniq -c \| sort -rn | 11.9 | **11.9** | 37.4 | 15.8 | 179 | 92.8 | fails | 148 | 100 | fails |
| cut \| sort \| uniq -c \| sort -rn on a log | **3.80** | 3.80 | 28.4 | 8.55 | 144 | 86.9 | fails | 137 | 97.9 | fails |
| wc over 384 files and the docs | 3.66 | **3.59** | 27.4 | 7.50 | 142 | 87.3 | fails | 133 | 96.8 | fails |
| cut \| tr \| tr \| sort \| uniq | 4.02 | **3.95** | 29.6 | 9.28 | 146 | 88.6 | 132 | 139 | 99.4 | 104 |
| head and tail | 3.66 | **3.60** | 28.2 | 8.39 | 141 | 91.5 | 112 | 134 | 101 | 72.8 |
| diff -u after a sed rewrite | 3.67 | **3.61** | 26.6 | 8.92 | 142 | 86.2 | 104 | 134 | 93.8 | 67.5 |
| git init, add, commit, status, diff, log, commit | **4.90** | 4.94 | 37.8 | 8.33 | 155 | fails | fails | 141 | fails | fails |
| cp -r, mv, rm -rf over the source tree | 3.68 | **3.61** | 34.9 | 9.85 | 152 | 98.6 | 135 | 141 | 123 | 96.9 |

## Errors

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 unknown commands | 92.4 | n/a | **1.45** | 8.68 | 20.8 | 79.7 | 51.5 | 17.3 | 40.8 | 86.9 |
| cat 1,000 missing files | 903 | n/a | **3.33** | 15.1 | 35.1 | 81.3 | 247 | 23.6 | 51.0 | 271 |
| set -e stops after 1,000 negated failures | 5.15 | n/a | **1.39** | 6.23 | 18.8 | 35.2 | fails | 14.0 | 21.5 | fails |
| pipefail over 500 failing pipelines | 603 | n/a | **6.82** | 69.6 | 39.0 | 84.5 | 255 | 27.4 | 68.9 | 278 |
| A syntax error in eval, then at the end of the script | 1.88 | n/a | **0.22** | 2.98 | 10.5 | 12.7 | fails | 2.62 | 3.84 | fails |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 unknown commands | 92.4 | n/a | **2.57** | 8.68 | 144 | 138 | 207 | 97.7 | 141 | 132 |
| cat 1,000 missing files | 903 | n/a | **4.38** | 15.1 | 159 | 140 | 404 | 102 | 156 | 324 |
| set -e stops after 1,000 negated failures | 5.15 | n/a | **2.48** | 6.23 | 132 | 91.9 | fails | 92.1 | 124 | fails |
| pipefail over 500 failing pipelines | 603 | n/a | **26.7** | 69.6 | 285 | 204 | 460 | 221 | 209 | 351 |
| A syntax error in eval, then at the end of the script | 1.88 | n/a | **1.31** | 2.98 | 81.5 | 71.3 | fails | 84.0 | 105 | fails |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 unknown commands | 103 | n/a | **2.31** | 8.64 | 202 | 179 | 254 | 123 | 186 | 194 |
| cat 1,000 missing files | 923 | n/a | **4.18** | 15.0 | 239 | 199 | 535 | 134 | 216 | 513 |
| set -e stops after 1,000 negated failures | 4.93 | n/a | **2.25** | 6.20 | 184 | 131 | fails | 115 | 153 | fails |
| pipefail over 500 failing pipelines | 1,076 | n/a | **26.2** | 80.8 | 396 | 299 | 620 | 297 | 296 | 555 |
| A syntax error in eval, then at the end of the script | 1.67 | n/a | **1.08** | 2.94 | 92.3 | 84.9 | fails | 90.9 | 110 | fails |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 unknown commands | 3.71 | n/a | **3.64** | 6.08 | 84.5 | 76.1 | 97.2 | 58.0 | 84.3 | 63.7 |
| cat 1,000 missing files | 3.71 | n/a | **3.64** | 7.13 | 86.0 | 77.7 | 133 | 58.8 | 82.8 | 74.9 |
| set -e stops after 1,000 negated failures | 3.71 | n/a | **3.65** | 6.09 | 79.9 | 73.0 | fails | 58.1 | 70.4 | fails |
| pipefail over 500 failing pipelines | **3.71** | n/a | 25.7 | 9.57 | 151 | 93.0 | 146 | 133 | 98.0 | 93.0 |
| A syntax error in eval, then at the end of the script | 3.71 | n/a | **3.65** | 6.20 | 65.4 | 64.6 | fails | 54.6 | 66.4 | fails |
