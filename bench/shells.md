# Shell benchmark medians

| Native, 75 cases | bash 5.3 | dash | zembed | psh |
| :--- | ---: | ---: | ---: | ---: |
| Matched bash 5.3 | 73 | 49 | 75 | 72 |
| Lowest script time | 0 | 0 | 73 | 0 |
| Lowest wall time | 0 | 3 | 70 | 0 |
| Lowest CPU | 0 | 1 | 72 | 0 |
| Lowest peak RSS | 5 | 41 | 27 | 0 |

| Node, 75 cases | zembed | psh | just-bash |
| :--- | ---: | ---: | ---: |
| Matched bash 5.3 | 75 | 71 | 59 |
| Lowest script time | 59 | 12 | 2 |
| Lowest wall time | 64 | 9 | 0 |
| Lowest CPU | 64 | 9 | 0 |
| Lowest peak RSS | 70 | 3 | 0 |

| Bun, 75 cases | zembed | psh | just-bash |
| :--- | ---: | ---: | ---: |
| Matched bash 5.3 | 75 | 71 | 59 |
| Lowest script time | 62 | 8 | 3 |
| Lowest wall time | 67 | 1 | 5 |
| Lowest CPU | 66 | 2 | 5 |
| Lowest peak RSS | 52 | 1 | 20 |

Script time excludes process start and sandbox creation, except on native bash,
dash and psh, which run each script as a process. `fails` marks a result that
differs from bash 5.3 or a run over 60 s. `n/a` marks a shell without the syntax.

## Startup

| Creation and script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.81 | 1.11 | **0.20** | 2.57 | 29.6 | 27.4 | 23.2 | 67.8 | 91.9 | 28.8 |
| Start again in a warm process, no files | n/a | n/a | **0.01** | n/a | 1.61 | 1.55 | 2.35 | 2.29 | 1.96 | 2.04 |
| Start with 1,455 files and run true | 1.76 | 1.16 | **0.27** | 2.53 | 33.2 | 76.4 | 24.2 | 68.5 | 125 | 27.8 |
| Start again with 1,455 files in a warm process | n/a | n/a | **0.04** | n/a | 1.94 | 15.5 | 2.50 | 2.67 | 10.6 | 2.10 |

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.81 | 1.11 | **0.16** | 2.57 | 6.89 | 8.36 | 12.4 | 2.41 | 2.43 | 24.6 |
| Start again in a warm process, no files | n/a | n/a | **0.15** | n/a | 7.03 | 7.94 | 12.5 | 2.42 | 2.32 | 25.1 |
| Start with 1,455 files and run true | 1.76 | 1.16 | **0.14** | 2.53 | 6.67 | 8.84 | 13.3 | 2.27 | 2.67 | 24.0 |
| Start again with 1,455 files in a warm process | n/a | n/a | **0.15** | n/a | 6.12 | 8.22 | 13.4 | 2.22 | 3.83 | 24.9 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.81 | 1.11 | **0.92** | 2.57 | 73.3 | 68.0 | 170 | 88.8 | 115 | 74.6 |
| Start again in a warm process, no files | n/a | n/a | **1.21** | n/a | 121 | 126 | 232 | 142 | 160 | 124 |
| Start with 1,455 files and run true | 1.76 | 1.16 | **0.98** | 2.53 | 80.5 | 121 | 172 | 89.9 | 152 | 69.1 |
| Start again with 1,455 files in a warm process | n/a | n/a | **1.42** | n/a | 102 | 284 | 200 | 120 | 264 | 100 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.61 | 0.91 | **0.71** | 2.58 | 83.6 | 80.3 | 198 | 93.8 | 118 | 83.2 |
| Start again in a warm process, no files | n/a | n/a | **1.01** | n/a | 156 | 167 | 271 | 174 | 190 | 170 |
| Start with 1,455 files and run true | 1.60 | 0.97 | **0.79** | 2.52 | 91.5 | 159 | 203 | 95.1 | 177 | 77.7 |
| Start again with 1,455 files in a warm process | n/a | n/a | **1.23** | n/a | 127 | 372 | 235 | 146 | 356 | 132 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 3.38 | **3.24** | 3.24 | 6.05 | 65.2 | 66.3 | 86.1 | 54.6 | 66.5 | 42.7 |
| Start again in a warm process, no files | n/a | n/a | **3.25** | n/a | 75.7 | 82.6 | 99.2 | 61.6 | 76.2 | 59.8 |
| Start with 1,455 files and run true | 3.35 | **3.26** | **3.26** | 6.06 | 65.6 | 86.0 | 86.7 | 54.9 | 88.1 | 43.1 |
| Start again with 1,455 files in a warm process | n/a | n/a | **3.26** | n/a | 73.9 | 106 | 93.5 | 61.3 | 112 | 56.5 |

## Interpreter

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| true; 100,000 times in one command | 225 | 40.2 | **38.8** | 152 | 118 | 284 | fails | 113 | 279 | fails |
| for ((i=0;i<100000;i++)); do :; done | 194 | n/a | **88.9** | 225 | 199 | 446 | 1,169 | 197 | 442 | 1,333 |
| while [ $i -lt 20000 ] | 74.8 | n/a | **47.3** | 159 | 160 | 540 | 900 | 154 | 337 | 1,097 |
| 200,000 arithmetic updates | 539 | n/a | **281** | 604 | 608 | 1,064 | 2,655 | 606 | 1,027 | 2,674 |
| Seven parameter expansions, 20,000 times | 302 | n/a | **211** | 422 | 532 | 797 | fails | 531 | 776 | fails |
| Fill and sum a 50,000-element array | 1,364 | n/a | **201** | fails | 433 | fails | fails | 436 | fails | fails |
| 50,000 updates to a 997-key associative array | 308 | n/a | **225** | 399 | 463 | 651 | fails | 520 | 652 | fails |
| 50,000 function calls with a local | 379 | n/a | **217** | 419 | 511 | 801 | 2,662 | 516 | 729 | 3,225 |
| Recursive fib 20, 21,891 calls | 223 | n/a | **91.6** | 172 | 261 | 403 | 1,665 | 263 | 359 | 1,970 |
| Depth-first walk of 40,000 nodes on an array stack | 362 | n/a | **218** | 377 | 482 | 836 | 2,958 | 496 | 765 | 3,331 |
| 5,000 here-documents read by read | 88.8 | n/a | **25.3** | 63.1 | 127 | 178 | 333 | 98.8 | 142 | 439 |
| Globs with globstar and extglob over src | 7.40 | n/a | **2.70** | 5.39 | 43.9 | 28.9 | 107 | 31.4 | 32.9 | 139 |
| case over 30,000 words | 118 | n/a | **78.4** | 177 | 202 | 341 | 903 | 197 | 313 | 992 |
| Read 20,000 CSV rows with read | 2.13 | n/a | **1.13** | 3.58 | 14.0 | 18.8 | 36.1 | 8.67 | 14.4 | 61.1 |
| printf -v 30,000 times | 125 | n/a | **68.9** | 150 | 205 | 385 | 4,132 | 203 | 364 | 2,922 |
| Append to a string 20,000 times | 62.4 | n/a | **25.9** | 146 | 107 | 216 | 462 | 91.1 | 179 | 679 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| true; 100,000 times in one command | 225 | 40.2 | **40.0** | 152 | 186 | 348 | fails | 204 | 393 | fails |
| for ((i=0;i<100000;i++)); do :; done | 194 | n/a | **89.8** | 225 | 266 | 503 | 1,320 | 288 | 553 | 1,385 |
| while [ $i -lt 20000 ] | 74.8 | n/a | **48.4** | 159 | 228 | 599 | 1,069 | 241 | 449 | 1,148 |
| 200,000 arithmetic updates | 539 | n/a | **282** | 604 | 678 | 1,122 | 2,809 | 702 | 1,154 | 2,732 |
| Seven parameter expansions, 20,000 times | 302 | n/a | **212** | 422 | 598 | 863 | fails | 624 | 887 | fails |
| Fill and sum a 50,000-element array | 1,364 | n/a | **203** | fails | 497 | fails | fails | 527 | fails | fails |
| 50,000 updates to a 997-key associative array | 308 | n/a | **226** | 399 | 528 | 707 | fails | 611 | 772 | fails |
| 50,000 function calls with a local | 379 | n/a | **218** | 419 | 582 | 864 | 2,817 | 605 | 848 | 3,278 |
| Recursive fib 20, 21,891 calls | 223 | n/a | **92.5** | 172 | 326 | 465 | 1,825 | 354 | 476 | 2,017 |
| Depth-first walk of 40,000 nodes on an array stack | 362 | n/a | **219** | 377 | 553 | 900 | 3,117 | 587 | 876 | 3,379 |
| 5,000 here-documents read by read | 88.8 | n/a | **26.2** | 63.1 | 194 | 243 | 498 | 190 | 251 | 493 |
| Globs with globstar and extglob over src | 7.40 | n/a | **3.60** | 5.39 | 118 | 145 | 274 | 121 | 171 | 189 |
| case over 30,000 words | 118 | n/a | **79.4** | 177 | 270 | 398 | 1,075 | 285 | 428 | 1,041 |
| Read 20,000 CSV rows with read | 2.13 | n/a | **2.11** | 3.58 | 93.0 | 133 | 199 | 101 | 159 | 107 |
| printf -v 30,000 times | 125 | n/a | **69.8** | 150 | 271 | 447 | 4,299 | 295 | 474 | 2,969 |
| Append to a string 20,000 times | 62.4 | n/a | **26.7** | 146 | 173 | 278 | 618 | 176 | 291 | 736 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| true; 100,000 times in one command | 225 | 39.8 | **39.8** | 152 | 242 | 445 | fails | 317 | 559 | fails |
| for ((i=0;i<100000;i++)); do :; done | 193 | n/a | **89.4** | 225 | 322 | 596 | 1,528 | 416 | 721 | 1,763 |
| while [ $i -lt 20000 ] | 74.6 | n/a | **48.1** | 157 | 326 | 729 | 1,360 | 400 | 681 | 1,724 |
| 200,000 arithmetic updates | 538 | n/a | **282** | 604 | 708 | 1,192 | 3,029 | 802 | 1,270 | 3,046 |
| Seven parameter expansions, 20,000 times | 302 | n/a | **212** | 422 | 727 | 997 | fails | 883 | 1,110 | fails |
| Fill and sum a 50,000-element array | 1,363 | n/a | **202** | fails | 615 | fails | fails | 777 | fails | fails |
| 50,000 updates to a 997-key associative array | 307 | n/a | **226** | 399 | 646 | 814 | fails | 850 | 974 | fails |
| 50,000 function calls with a local | 378 | n/a | **217** | 419 | 698 | 1,007 | 3,237 | 866 | 1,105 | 4,103 |
| Recursive fib 20, 21,891 calls | 222 | n/a | **92.3** | 172 | 427 | 600 | 2,225 | 604 | 728 | 2,791 |
| Depth-first walk of 40,000 nodes on an array stack | 362 | n/a | **219** | 377 | 663 | 1,043 | 3,565 | 874 | 1,115 | 4,271 |
| 5,000 here-documents read by read | 87.5 | n/a | **26.0** | 62.9 | 304 | 349 | 629 | 293 | 402 | 849 |
| Globs with globstar and extglob over src | 9.42 | n/a | **3.43** | 5.43 | 157 | 192 | 353 | 159 | 222 | 279 |
| case over 30,000 words | 118 | n/a | **79.1** | 177 | 356 | 488 | 1,361 | 430 | 550 | 1,515 |
| Read 20,000 CSV rows with read | 1.99 | n/a | **1.89** | 3.56 | 107 | 177 | 235 | 113 | 194 | 118 |
| printf -v 30,000 times | 125 | n/a | **69.6** | 150 | 373 | 584 | 5,206 | 493 | 719 | 3,942 |
| Append to a string 20,000 times | 62.2 | n/a | **26.4** | 146 | 255 | 370 | 766 | 273 | 469 | 1,084 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| true; 100,000 times in one command | 111 | 19.4 | **11.5** | 65.4 | 79.0 | 116 | fails | 66.2 | 113 | fails |
| for ((i=0;i<100000;i++)); do :; done | 3.39 | n/a | **3.26** | 6.09 | 70.5 | 75.2 | 111 | 58.2 | 72.3 | 79.0 |
| while [ $i -lt 20000 ] | 3.45 | n/a | **3.33** | 6.21 | 70.5 | 79.2 | 111 | 58.9 | 109 | 80.3 |
| 200,000 arithmetic updates | 3.43 | n/a | **3.33** | 6.06 | 69.1 | 73.0 | 146 | 58.4 | 69.7 | 77.7 |
| Seven parameter expansions, 20,000 times | 3.40 | n/a | **3.34** | 6.04 | 72.6 | 75.0 | fails | 62.1 | 74.7 | fails |
| Fill and sum a 50,000-element array | 27.7 | n/a | **20.5** | fails | 80.3 | fails | fails | 69.6 | fails | fails |
| 50,000 updates to a 997-key associative array | 3.50 | n/a | **3.34** | 6.43 | 73.1 | 75.8 | fails | 60.0 | 76.4 | fails |
| 50,000 function calls with a local | 3.46 | n/a | **3.35** | 6.15 | 71.0 | 77.5 | 127 | 59.0 | 75.7 | 86.0 |
| Recursive fib 20, 21,891 calls | 3.53 | n/a | **3.35** | 6.16 | 70.5 | 77.7 | 162 | 59.1 | 75.1 | 88.8 |
| Depth-first walk of 40,000 nodes on an array stack | 3.43 | n/a | **3.35** | 6.13 | 73.2 | 76.3 | 126 | 62.2 | 74.5 | 88.4 |
| 5,000 here-documents read by read | 3.46 | n/a | **3.36** | 6.22 | 73.5 | 76.3 | 110 | 58.8 | 73.3 | 85.7 |
| Globs with globstar and extglob over src | **3.51** | n/a | 3.62 | 8.08 | 76.4 | 88.6 | 103 | 63.6 | 92.0 | 71.3 |
| case over 30,000 words | 3.44 | n/a | **3.36** | 6.05 | 69.9 | 73.8 | 114 | 58.5 | 70.5 | 72.6 |
| Read 20,000 CSV rows with read | **3.77** | n/a | 4.31 | 6.23 | 68.2 | 88.3 | 91.1 | 59.9 | 93.2 | 51.0 |
| printf -v 30,000 times | 3.45 | n/a | **3.36** | 6.18 | 70.7 | 81.2 | 261 | 58.2 | 100 | 88.7 |
| Append to a string 20,000 times | 3.59 | n/a | **3.37** | 6.51 | 70.6 | 76.2 | 124 | 59.2 | 78.8 | 191 |

## Substitution

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x=$(echo hi) 200 times | 68.2 | n/a | **2.02** | 4.80 | 19.0 | 23.7 | 82.9 | 14.5 | 16.2 | 145 |
| /bin/echo x 200 times | 164 | n/a | **0.60** | 161 | 13.8 | fails | 67.6 | 9.30 | fails | 114 |
| $(basename) and $(dirname) for 384 files | 757 | 556 | **10.9** | 15.2 | 59.2 | 52.2 | 251 | 50.7 | 51.6 | 282 |
| $(wc -l < f) for 384 files | 648 | 432 | **8.31** | 14.8 | 77.1 | 52.5 | 368 | 44.3 | 55.3 | 358 |
| Three nested substitutions, 300 times | 342 | n/a | **10.2** | 11.9 | 53.4 | 42.5 | 251 | 37.5 | 37.4 | 260 |
| $(printf) 2,000 times | 680 | n/a | **22.0** | 26.4 | 106 | 103 | 504 | 68.3 | 73.6 | 518 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x=$(echo hi) 200 times | 68.2 | n/a | **2.87** | 4.80 | 92.4 | 85.0 | 253 | 101 | 129 | 196 |
| /bin/echo x 200 times | 164 | n/a | **1.45** | 161 | 84.4 | fails | 227 | 99.3 | fails | 162 |
| $(basename) and $(dirname) for 384 files | 757 | 556 | **11.8** | 15.2 | 177 | 174 | 411 | 142 | 206 | 338 |
| $(wc -l < f) for 384 files | 648 | 432 | **9.26** | 14.8 | 158 | 178 | 513 | 140 | 201 | 413 |
| Three nested substitutions, 300 times | 342 | n/a | **11.1** | 11.9 | 135 | 106 | 412 | 130 | 152 | 308 |
| $(printf) 2,000 times | 680 | n/a | **22.9** | 26.4 | 184 | 164 | 670 | 169 | 203 | 575 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x=$(echo hi) 200 times | 75.5 | n/a | **2.66** | 4.77 | 119 | 111 | 308 | 125 | 153 | 287 |
| /bin/echo x 200 times | 173 | n/a | **1.19** | 172 | 104 | fails | 271 | 112 | fails | 229 |
| $(basename) and $(dirname) for 384 files | 781 | 568 | **11.6** | 15.3 | 277 | 252 | 538 | 199 | 283 | 526 |
| $(wc -l < f) for 384 files | 679 | 437 | **9.05** | 14.8 | 226 | 254 | 602 | 192 | 275 | 619 |
| Three nested substitutions, 300 times | 374 | n/a | **10.9** | 11.8 | 203 | 149 | 539 | 172 | 200 | 489 |
| $(printf) 2,000 times | 754 | n/a | **22.6** | 26.4 | 281 | 250 | 850 | 244 | 286 | 919 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x=$(echo hi) 200 times | 3.38 | n/a | **3.27** | 6.12 | 69.6 | 72.6 | 100 | 58.4 | 70.3 | 71.5 |
| /bin/echo x 200 times | 3.39 | n/a | **3.27** | 7.08 | 67.6 | fails | 99.1 | 57.7 | fails | 71.2 |
| $(basename) and $(dirname) for 384 files | 3.53 | **3.45** | 3.58 | 6.83 | 75.7 | 92.5 | 133 | 62.4 | 92.8 | 77.6 |
| $(wc -l < f) for 384 files | 3.67 | **3.58** | 3.59 | 7.17 | 79.8 | 92.1 | 117 | 64.0 | 91.6 | 80.2 |
| Three nested substitutions, 300 times | 3.65 | n/a | **3.59** | 6.33 | 73.3 | 74.9 | 134 | 59.5 | 74.1 | 74.3 |
| $(printf) 2,000 times | 3.65 | n/a | **3.59** | 6.24 | 71.5 | 78.8 | 183 | 59.3 | 77.5 | 78.1 |

## Pipelines

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| seq 200000 \| sort -r \| head -1 | 26.5 | 26.8 | **19.6** | 22.3 | 39.2 | 57.7 | 177 | 69.5 | 50.1 | 148 |
| seq 500000 to stdout, 3.4 MB | 13.2 | 12.3 | **5.23** | 21.7 | 58.8 | 54.7 | 308 | 57.8 | 42.9 | 187 |
| cat 4.4 MB to stdout | 7.80 | 6.93 | **3.93** | 8.07 | 57.3 | 24.6 | 149 | 49.9 | 19.0 | 78.3 |
| Ten-stage pipeline over a log | 32.1 | 31.3 | **28.9** | 94.5 | 111 | 231 | fails | 172 | 248 | fails |
| yes \| head -n 200000 \| wc -l | 9.12 | 9.25 | **2.38** | 20.0 | 15.3 | fails | 104 | 15.0 | fails | 116 |
| seq 100000 through eight cats | 8.74 | 6.68 | **2.18** | 13.8 | 12.7 | 32.7 | 86.0 | 13.4 | 37.9 | 95.2 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| seq 200000 \| sort -r \| head -1 | 26.5 | 26.8 | **20.6** | 22.3 | 108 | 117 | 338 | 159 | 162 | 196 |
| seq 500000 to stdout, 3.4 MB | 13.2 | 12.3 | **9.87** | 21.7 | 136 | 122 | 471 | 162 | 165 | 251 |
| cat 4.4 MB to stdout | 7.80 | **6.93** | 9.49 | 8.07 | 139 | 151 | 324 | 152 | 169 | 135 |
| Ten-stage pipeline over a log | 32.1 | 31.3 | **30.0** | 94.5 | 181 | 340 | fails | 265 | 393 | fails |
| yes \| head -n 200000 \| wc -l | 9.12 | 9.25 | **3.19** | 20.0 | 85.2 | fails | 279 | 110 | fails | 168 |
| seq 100000 through eight cats | 8.74 | 6.68 | **3.03** | 13.8 | 83.0 | 93.9 | 247 | 111 | 157 | 148 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| seq 200000 \| sort -r \| head -1 | 29.4 | 29.3 | **20.3** | 22.3 | 146 | 156 | 423 | 220 | 211 | 258 |
| seq 500000 to stdout, 3.4 MB | 12.5 | 12.1 | **7.22** | 20.5 | 155 | 141 | 567 | 187 | 196 | 324 |
| cat 4.4 MB to stdout | 5.13 | **4.21** | 6.49 | 7.96 | 150 | 187 | 360 | 165 | 197 | 154 |
| Ten-stage pipeline over a log | 54.0 | 53.3 | **29.7** | 97.5 | 262 | 479 | fails | 429 | 645 | fails |
| yes \| head -n 200000 \| wc -l | 13.5 | 13.7 | **3.01** | 21.2 | 98.6 | fails | 315 | 125 | fails | 195 |
| seq 100000 through eight cats | 14.8 | 11.8 | **2.86** | 13.8 | 104 | 116 | 307 | 135 | 194 | 191 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| seq 200000 \| sort -r \| head -1 | 7.86 | **7.85** | 16.8 | 12.7 | 80.4 | 79.7 | 131 | 74.6 | 79.2 | 87.0 |
| seq 500000 to stdout, 3.4 MB | 3.50 | **3.43** | 5.91 | 6.87 | 95.4 | 83.9 | 164 | 91.6 | 89.5 | 120 |
| cat 4.4 MB to stdout | 3.50 | **3.44** | 9.74 | 7.03 | 107 | 102 | 116 | 97.7 | 107 | 73.8 |
| Ten-stage pipeline over a log | 3.80 | **3.74** | 13.4 | 12.7 | 92.5 | 106 | fails | 80.0 | 108 | fails |
| yes \| head -n 200000 \| wc -l | 3.51 | **3.45** | **3.45** | 7.35 | 66.5 | fails | 153 | 58.0 | fails | 114 |
| seq 100000 through eight cats | 3.51 | **3.45** | 3.81 | 7.78 | 68.5 | 73.8 | 102 | 61.1 | 73.6 | 66.9 |

## Text

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tr a-z A-Z on 1 MiB | 5.17 | 3.62 | **1.79** | 19.2 | 24.5 | 49.6 | 129 | 25.9 | 37.6 | 93.9 |
| tr -d b on 1 MiB | 4.96 | 4.53 | **2.60** | 16.0 | 29.3 | 46.1 | 112 | 26.0 | 35.0 | 80.5 |
| tr -s abc on 1 MiB | 8.15 | 7.79 | **2.56** | 11.6 | 23.4 | 38.0 | 97.8 | 24.7 | 29.8 | 78.9 |
| sed 's/aaa/xyz/g' on 1 MiB | 32.9 | 33.1 | **13.9** | 64.4 | 57.7 | 133 | 467 | 48.1 | 119 | 396 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tr a-z A-Z on 1 MiB | 5.17 | **3.62** | 4.12 | 19.2 | 109 | 175 | 306 | 117 | 185 | 148 |
| tr -d b on 1 MiB | 4.96 | 4.53 | **4.38** | 16.0 | 98.4 | 165 | 297 | 119 | 181 | 129 |
| tr -s abc on 1 MiB | 8.15 | 7.79 | **4.06** | 11.6 | 101 | 157 | 267 | 117 | 174 | 130 |
| sed 's/aaa/xyz/g' on 1 MiB | 32.9 | 33.1 | **16.3** | 64.4 | 135 | 254 | 642 | 143 | 268 | 463 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tr a-z A-Z on 1 MiB | 4.96 | 3.36 | **3.09** | 19.2 | 123 | 229 | 357 | 139 | 228 | 195 |
| tr -d b on 1 MiB | 4.82 | 4.27 | **3.68** | 16.0 | 117 | 213 | 355 | 142 | 222 | 169 |
| tr -s abc on 1 MiB | 8.04 | 7.56 | **3.54** | 11.6 | 119 | 204 | 314 | 141 | 213 | 167 |
| sed 's/aaa/xyz/g' on 1 MiB | 32.4 | 32.4 | **15.0** | 63.0 | 161 | 324 | 790 | 181 | 353 | 738 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| tr a-z A-Z on 1 MiB | 3.40 | **3.28** | 5.64 | 7.24 | 75.8 | 91.7 | 98.2 | 67.2 | 95.6 | 60.3 |
| tr -d b on 1 MiB | 3.41 | **3.28** | 5.38 | 7.23 | 74.5 | 90.0 | 96.6 | 65.1 | 94.4 | 58.8 |
| tr -s abc on 1 MiB | 3.42 | **3.29** | 5.12 | 7.32 | 72.2 | 88.7 | 96.2 | 64.0 | 93.0 | 58.1 |
| sed 's/aaa/xyz/g' on 1 MiB | 3.39 | **3.29** | 7.08 | 7.39 | 78.6 | 92.3 | 135 | 69.5 | 97.7 | 100 |

## Find

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| find -path '*/pulls/*.json' over 1,106 nodes | 6.27 | 5.73 | **3.47** | 7.98 | 36.1 | 54.0 | 134 | 24.1 | 31.4 | 128 |
| find -maxdepth 3 -type d | 4.13 | 3.50 | **0.87** | 4.08 | 19.4 | 21.9 | 54.9 | 11.2 | 19.0 | 78.0 |
| find -name '*.json' -type f | 6.43 | 5.58 | **3.26** | 8.15 | 37.2 | 49.5 | 117 | 24.3 | 36.3 | 123 |
| find -mindepth 2 -maxdepth 2 -type d | 3.40 | 2.76 | **0.45** | 3.02 | 15.2 | 15.9 | 39.4 | 6.32 | 11.3 | 58.9 |
| find -prune node_modules, then *.ts | 3.47 | 3.13 | **0.64** | 4.03 | 18.4 | 26.3 | 56.2 | 10.9 | 19.6 | 86.1 |
| find -prune three directories, then *.ts and *.js | 3.49 | 2.73 | **0.55** | 3.94 | 18.7 | 25.2 | 51.3 | 8.71 | 17.8 | 80.5 |
| find test and spec files | 3.31 | 2.52 | **0.46** | 3.58 | 18.4 | 23.9 | 44.8 | 7.87 | 17.3 | 71.4 |
| find *.ts except tests | 3.48 | 2.90 | **0.44** | 3.71 | 17.4 | 27.8 | 45.7 | 7.35 | 17.3 | 69.3 |
| find *.ts \| wc -l | 3.21 | 2.51 | **0.43** | 3.53 | 16.1 | 25.3 | 36.9 | 7.33 | 15.6 | 60.8 |
| find -printf '%f %p\n' | 4.81 | 3.92 | **2.21** | 5.27 | 33.5 | 30.8 | fails | 19.7 | 21.1 | fails |
| find -maxdepth 1 -name '.*' | 3.07 | 2.73 | **0.33** | 3.41 | 16.7 | 23.9 | 43.2 | 5.17 | 12.1 | 61.7 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| find -path '*/pulls/*.json' over 1,106 nodes | 6.27 | 5.73 | **4.42** | 7.98 | 107 | 171 | 303 | 110 | 173 | 178 |
| find -maxdepth 3 -type d | 4.13 | 3.50 | **1.80** | 4.08 | 89.8 | 145 | 215 | 104 | 160 | 126 |
| find -name '*.json' -type f | 6.43 | 5.58 | **4.32** | 8.15 | 108 | 165 | 282 | 120 | 178 | 174 |
| find -mindepth 2 -maxdepth 2 -type d | 3.40 | 2.76 | **1.50** | 3.02 | 83.2 | 129 | 198 | 99.3 | 163 | 108 |
| find -prune node_modules, then *.ts | 3.47 | 3.13 | **1.58** | 4.03 | 83.5 | 144 | 227 | 99.7 | 156 | 134 |
| find -prune three directories, then *.ts and *.js | 3.49 | 2.73 | **1.52** | 3.94 | 87.8 | 145 | 222 | 96.3 | 158 | 126 |
| find test and spec files | 3.31 | 2.52 | **1.35** | 3.58 | 84.7 | 134 | 201 | 100 | 164 | 117 |
| find *.ts except tests | 3.48 | 2.90 | **1.33** | 3.71 | 91.2 | 144 | 205 | 94.3 | 161 | 114 |
| find *.ts \| wc -l | 3.21 | 2.51 | **1.33** | 3.53 | 84.3 | 144 | 187 | 97.2 | 167 | 108 |
| find -printf '%f %p\n' | 4.81 | 3.92 | **3.16** | 5.27 | 108 | 153 | fails | 108 | 166 | fails |
| find -maxdepth 1 -name '.*' | 3.07 | 2.73 | **1.24** | 3.41 | 81.1 | 137 | 198 | 94.0 | 157 | 110 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| find -path '*/pulls/*.json' over 1,106 nodes | 7.12 | 6.27 | **4.20** | 7.95 | 132 | 232 | 395 | 136 | 223 | 251 |
| find -maxdepth 3 -type d | 4.98 | 4.26 | **1.63** | 4.08 | 103 | 196 | 260 | 118 | 199 | 156 |
| find -name '*.json' -type f | 7.24 | 6.15 | **4.10** | 8.13 | 135 | 231 | 362 | 145 | 237 | 240 |
| find -mindepth 2 -maxdepth 2 -type d | 4.22 | 3.36 | **1.30** | 3.01 | 96.0 | 164 | 232 | 110 | 194 | 125 |
| find -prune node_modules, then *.ts | 4.25 | 3.83 | **1.38** | 4.02 | 95.1 | 191 | 272 | 114 | 198 | 171 |
| find -prune three directories, then *.ts and *.js | 4.33 | 3.36 | **1.29** | 3.96 | 98.2 | 192 | 261 | 109 | 200 | 159 |
| find test and spec files | 4.31 | 3.17 | **1.18** | 3.63 | 97.3 | 173 | 239 | 112 | 199 | 142 |
| find *.ts except tests | 4.14 | 3.66 | **1.12** | 3.74 | 102 | 188 | 250 | 107 | 194 | 138 |
| find *.ts \| wc -l | 4.38 | 3.44 | **1.14** | 3.56 | 97.3 | 184 | 223 | 108 | 202 | 126 |
| find -printf '%f %p\n' | 5.79 | 4.84 | **2.95** | 5.24 | 134 | 209 | fails | 128 | 206 | fails |
| find -maxdepth 1 -name '.*' | 3.79 | 3.39 | **1.04** | 3.39 | 91.5 | 171 | 237 | 103 | 187 | 124 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| find -path '*/pulls/*.json' over 1,106 nodes | 3.41 | **3.29** | 3.38 | 9.09 | 73.5 | 92.1 | 105 | 63.3 | 94.2 | 66.5 |
| find -maxdepth 3 -type d | 3.39 | **3.29** | 3.35 | 7.67 | 67.4 | 89.0 | 93.0 | 60.6 | 91.7 | 56.1 |
| find -name '*.json' -type f | 3.41 | **3.29** | 3.52 | 9.11 | 73.5 | 91.8 | 104 | 62.7 | 95.0 | 64.9 |
| find -mindepth 2 -maxdepth 2 -type d | 3.40 | **3.30** | 3.34 | 7.69 | 66.2 | 86.8 | 88.9 | 58.0 | 88.9 | 50.7 |
| find -prune node_modules, then *.ts | 3.38 | **3.30** | 3.38 | 8.96 | 67.6 | 89.9 | 92.6 | 60.4 | 91.3 | 57.9 |
| find -prune three directories, then *.ts and *.js | 3.40 | **3.31** | 3.38 | 9.05 | 66.7 | 89.6 | 91.3 | 58.2 | 91.0 | 57.8 |
| find test and spec files | 3.45 | **3.31** | 3.38 | 8.99 | 66.6 | 88.6 | 89.9 | 58.1 | 89.3 | 54.0 |
| find *.ts except tests | 3.42 | **3.32** | 3.38 | 9.06 | 66.6 | 88.8 | 90.1 | 58.1 | 89.7 | 54.2 |
| find *.ts \| wc -l | 3.45 | **3.32** | 3.32 | 8.99 | 66.3 | 88.5 | 88.9 | 58.0 | 89.5 | 52.0 |
| find -printf '%f %p\n' | 3.41 | **3.32** | 3.37 | 7.92 | 74.6 | 90.4 | fails | 61.3 | 91.6 | fails |
| find -maxdepth 1 -name '.*' | 3.42 | **3.33** | 3.38 | 8.95 | 66.2 | 87.4 | 89.2 | 57.7 | 88.9 | 49.9 |

## Agent

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| grep -rn TODO src | 8.93 | 8.11 | **5.25** | 11.0 | 46.7 | 50.7 | 226 | 29.5 | 45.9 | 172 |
| grep -rci error src | 5.72 | 5.09 | **2.64** | 7.41 | 31.6 | 51.6 | 153 | 21.5 | 37.7 | 140 |
| grep -rl FIXME src tests | 5.25 | 4.44 | **2.87** | 7.33 | 34.4 | 36.5 | 164 | 19.7 | 27.5 | 130 |
| grep -c and grep -E on a 4 MB log | 10.2 | 9.07 | **4.39** | 7.33 | 28.9 | 40.9 | 183 | 21.0 | 48.2 | 156 |
| rg -n and rg -c over src | 19.5 | 17.7 | **9.32** | 21.0 | 61.0 | 64.8 | fails | 43.4 | 51.1 | fails |
| rg --files | 37.4 | 34.2 | **9.13** | 24.8 | 68.1 | 136 | fails | 47.5 | 101 | fails |
| rg -w over one module | 6.54 | 5.96 | **0.78** | 6.23 | 20.6 | 34.7 | 82.8 | 12.8 | 30.3 | 103 |
| find \| xargs wc -l | 11.3 | 11.3 | **3.17** | 10.8 | 38.1 | 54.3 | fails | 27.3 | 46.1 | fails |
| find -print0 \| xargs -0 grep -l | 11.2 | 11.1 | **7.95** | 14.5 | 80.5 | 71.5 | 298 | 50.8 | 80.2 | 239 |
| sed -i over 384 files, then count | 38.2 | 36.9 | **14.5** | 60.4 | 83.3 | 133 | 406 | 73.4 | 113 | 351 |
| sed -n with a range and a quit | 3.30 | 2.38 | **1.97** | 3.03 | 16.1 | 15.4 | 39.7 | 11.9 | 8.09 | 71.0 |
| awk group-by over 20,000 CSV rows | 13.8 | 13.9 | **12.4** | 20.8 | 46.6 | 83.1 | 469 | 37.9 | 72.5 | 609 |
| awk averages over a 40,000-line log | 45.9 | 42.2 | **33.5** | 45.6 | 89.1 | 144 | 1,053 | 79.8 | 118 | 1,072 |
| jq select and length on 8,000 events | 31.0 | 32.5 | **19.5** | 37.5 | 62.2 | 115 | 177 | 66.2 | 102 | 165 |
| jq group_by on 8,000 events | 50.0 | 52.0 | **27.4** | 43.1 | 73.7 | 111 | fails | 118 | 130 | fails |
| jq -r \| sort \| uniq -c \| sort -rn | 57.7 | 51.8 | **26.2** | 55.1 | 76.8 | 150 | fails | 87.0 | 146 | fails |
| cut \| sort \| uniq -c \| sort -rn on a log | 17.0 | 15.3 | **8.94** | 21.1 | 39.7 | 48.7 | fails | 60.8 | 55.0 | fails |
| wc over 384 files and the docs | 12.1 | 10.6 | **3.51** | 12.0 | 34.1 | 40.0 | fails | 25.7 | 40.1 | fails |
| cut \| tr \| tr \| sort \| uniq | 20.4 | 19.9 | **11.9** | 43.6 | 45.2 | 91.8 | 285 | 77.1 | 92.2 | 236 |
| head and tail | 4.57 | 3.39 | **2.16** | 8.89 | 14.9 | 24.3 | 61.7 | 12.0 | 20.3 | 70.5 |
| diff -u after a sed rewrite | 7.10 | 5.46 | **0.64** | 3.59 | 23.3 | 25.5 | 66.1 | 10.0 | 16.2 | 95.9 |
| git init, add, commit, status, diff, log, commit | 144 | 133 | **78.4** | 138 | 305 | fails | fails | 277 | fails | fails |
| cp -r, mv, rm -rf over the source tree | 74.7 | 71.4 | **62.2** | 84.6 | 327 | 186 | 1,559 | 299 | 134 | 1,281 |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| grep -rn TODO src | 8.93 | 8.11 | **6.16** | 11.0 | 123 | 168 | 393 | 117 | 193 | 224 |
| grep -rci error src | 5.72 | 5.09 | **3.56** | 7.41 | 103 | 165 | 311 | 113 | 179 | 195 |
| grep -rl FIXME src tests | 5.25 | 4.44 | **3.85** | 7.33 | 105 | 153 | 337 | 109 | 178 | 177 |
| grep -c and grep -E on a 4 MB log | 10.2 | 9.07 | **5.49** | 7.33 | 97.9 | 153 | 347 | 112 | 189 | 206 |
| rg -n and rg -c over src | 19.5 | 17.7 | **10.3** | 21.0 | 131 | 185 | fails | 135 | 197 | fails |
| rg --files | 37.4 | 34.2 | **10.1** | 24.8 | 143 | 248 | fails | 135 | 241 | fails |
| rg -w over one module | 6.54 | 5.96 | **1.67** | 6.23 | 85.7 | 162 | 246 | 108 | 177 | 156 |
| find \| xargs wc -l | 11.3 | 11.3 | **4.15** | 10.8 | 104 | 164 | fails | 122 | 194 | fails |
| find -print0 \| xargs -0 grep -l | 11.2 | 11.1 | **8.87** | 14.5 | 151 | 187 | 460 | 154 | 231 | 291 |
| sed -i over 384 files, then count | 38.2 | 36.9 | **15.7** | 60.4 | 165 | 283 | 561 | 169 | 249 | 404 |
| sed -n with a range and a quit | 3.30 | **2.38** | 3.00 | 3.03 | 88.4 | 136 | 195 | 107 | 156 | 120 |
| awk group-by over 20,000 CSV rows | 13.8 | 13.9 | **13.5** | 20.8 | 118 | 193 | 626 | 128 | 219 | 661 |
| awk averages over a 40,000-line log | 45.9 | 42.2 | **34.5** | 45.6 | 158 | 262 | 1,212 | 172 | 264 | 1,125 |
| jq select and length on 8,000 events | 31.0 | 32.5 | **20.6** | 37.5 | 135 | 229 | 337 | 172 | 244 | 218 |
| jq group_by on 8,000 events | 50.0 | 52.0 | **28.4** | 43.1 | 144 | 226 | fails | 207 | 280 | fails |
| jq -r \| sort \| uniq -c \| sort -rn | 57.7 | 51.8 | **27.3** | 55.1 | 156 | 271 | fails | 179 | 297 | fails |
| cut \| sort \| uniq -c \| sort -rn on a log | 17.0 | 15.3 | **9.96** | 21.1 | 109 | 159 | fails | 153 | 191 | fails |
| wc over 384 files and the docs | 12.1 | 10.6 | **4.51** | 12.0 | 99.6 | 150 | fails | 123 | 182 | fails |
| cut \| tr \| tr \| sort \| uniq | 20.4 | 19.9 | **13.3** | 43.6 | 114 | 207 | 446 | 167 | 244 | 285 |
| head and tail | 4.57 | 3.39 | **3.30** | 8.89 | 83.3 | 141 | 223 | 104 | 156 | 120 |
| diff -u after a sed rewrite | 7.10 | 5.46 | **1.55** | 3.59 | 92.7 | 139 | 226 | 98.0 | 159 | 145 |
| git init, add, commit, status, diff, log, commit | 144 | 133 | **79.7** | 138 | 379 | fails | fails | 369 | fails | fails |
| cp -r, mv, rm -rf over the source tree | 74.7 | 71.4 | **63.7** | 84.6 | 400 | 294 | 1,720 | 393 | 284 | 1,331 |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| grep -rn TODO src | 12.2 | 10.7 | **5.99** | 11.0 | 157 | 228 | 480 | 148 | 257 | 328 |
| grep -rci error src | 7.42 | 6.56 | **3.37** | 7.38 | 126 | 223 | 385 | 134 | 240 | 274 |
| grep -rl FIXME src tests | 7.41 | 6.35 | **3.64** | 7.42 | 126 | 203 | 403 | 129 | 226 | 252 |
| grep -c and grep -E on a 4 MB log | 11.9 | 10.4 | **5.25** | 8.44 | 111 | 208 | 449 | 130 | 253 | 309 |
| rg -n and rg -c over src | 26.4 | 23.7 | **10.0** | 25.9 | 173 | 242 | fails | 182 | 269 | fails |
| rg --files | 56.1 | 50.5 | **9.89** | 24.8 | 202 | 322 | fails | 176 | 361 | fails |
| rg -w over one module | 8.40 | 7.58 | **1.48** | 6.76 | 99.5 | 211 | 309 | 126 | 223 | 213 |
| find \| xargs wc -l | 13.7 | 13.5 | **3.97** | 10.8 | 127 | 225 | fails | 149 | 257 | fails |
| find -print0 \| xargs -0 grep -l | 14.1 | 14.0 | **8.66** | 14.4 | 217 | 260 | 591 | 206 | 331 | 446 |
| sed -i over 384 files, then count | 39.6 | 38.3 | **15.5** | 60.5 | 227 | 401 | 710 | 241 | 371 | 636 |
| sed -n with a range and a quit | 4.03 | 2.97 | **2.79** | 3.00 | 99.6 | 180 | 228 | 115 | 183 | 135 |
| awk group-by over 20,000 CSV rows | 14.4 | 14.5 | **13.3** | 20.8 | 154 | 287 | 809 | 170 | 313 | 930 |
| awk averages over a 40,000-line log | 46.6 | 42.6 | **34.3** | 45.7 | 211 | 360 | 1,409 | 255 | 404 | 1,346 |
| jq select and length on 8,000 events | 30.5 | 31.8 | **20.4** | 37.2 | 181 | 308 | 430 | 246 | 358 | 313 |
| jq group_by on 8,000 events | 49.4 | 51.4 | **28.2** | 42.9 | 194 | 313 | fails | 330 | 412 | fails |
| jq -r \| sort \| uniq -c \| sort -rn | 61.7 | 55.1 | **26.9** | 55.1 | 218 | 369 | fails | 273 | 448 | fails |
| cut \| sort \| uniq -c \| sort -rn on a log | 21.4 | 19.5 | **9.78** | 21.0 | 140 | 218 | fails | 209 | 264 | fails |
| wc over 384 files and the docs | 14.8 | 12.9 | **4.33** | 12.0 | 122 | 204 | fails | 143 | 238 | fails |
| cut \| tr \| tr \| sort \| uniq | 26.5 | 25.7 | **12.8** | 43.4 | 150 | 277 | 549 | 242 | 336 | 407 |
| head and tail | 4.44 | 3.20 | **3.08** | 8.86 | 93.0 | 182 | 267 | 112 | 187 | 137 |
| diff -u after a sed rewrite | 9.05 | 7.03 | **1.34** | 3.63 | 104 | 181 | 272 | 112 | 192 | 175 |
| git init, add, commit, status, diff, log, commit | 135 | 121 | **78.8** | 126 | 492 | fails | fails | 602 | fails | fails |
| cp -r, mv, rm -rf over the source tree | 76.6 | 73.0 | **63.2** | 84.2 | 501 | 395 | 1,911 | 590 | 431 | 1,666 |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| grep -rn TODO src | 3.44 | **3.37** | 3.42 | 10.2 | 76.5 | 92.1 | 101 | 63.9 | 92.7 | 73.7 |
| grep -rci error src | 3.48 | 3.38 | **3.38** | 10.2 | 72.0 | 90.6 | 101 | 61.7 | 93.7 | 70.8 |
| grep -rl FIXME src tests | 3.44 | **3.38** | **3.38** | 9.86 | 72.5 | 89.8 | 98.5 | 61.8 | 91.7 | 68.3 |
| grep -c and grep -E on a 4 MB log | 3.46 | **3.38** | 6.53 | 9.54 | 76.1 | 90.6 | 111 | 71.8 | 93.0 | 93.6 |
| rg -n and rg -c over src | 5.63 | 5.63 | **4.52** | 11.8 | 77.9 | 93.3 | fails | 65.4 | 93.2 | fails |
| rg --files | 5.02 | 5.02 | **3.80** | 10.7 | 81.7 | 94.4 | fails | 65.8 | 108 | fails |
| rg -w over one module | 5.71 | 5.71 | **3.56** | 11.5 | 67.0 | 89.6 | 94.0 | 59.7 | 91.3 | 58.7 |
| find \| xargs wc -l | 3.45 | **3.39** | 3.86 | 9.85 | 73.4 | 91.7 | fails | 62.6 | 92.5 | fails |
| find -print0 \| xargs -0 grep -l | 3.46 | **3.40** | 3.78 | 10.6 | 82.0 | 95.9 | 114 | 66.8 | 98.8 | 80.5 |
| sed -i over 384 files, then count | **3.78** | 3.80 | 7.55 | 11.4 | 84.2 | 102 | 106 | 69.6 | 101 | 81.6 |
| sed -n with a range and a quit | 3.49 | **3.40** | 5.95 | 7.71 | 73.7 | 89.0 | 98.1 | 64.6 | 89.0 | 61.5 |
| awk group-by over 20,000 CSV rows | 3.81 | **3.78** | 4.03 | 8.78 | 71.2 | 94.2 | 105 | 61.1 | 98.6 | 71.2 |
| awk averages over a 40,000-line log | **3.80** | 3.81 | 9.45 | 8.93 | 79.6 | 94.4 | 134 | 71.7 | 99.3 | 76.4 |
| jq select and length on 8,000 events | 11.5 | **11.4** | 18.2 | 15.4 | 82.1 | 94.4 | 140 | 74.0 | 96.3 | 101 |
| jq group_by on 8,000 events | 11.9 | **11.9** | 24.2 | 17.1 | 87.0 | 96.6 | fails | 78.9 | 97.0 | fails |
| jq -r \| sort \| uniq -c \| sort -rn | 12.0 | **11.9** | 15.6 | 15.8 | 84.1 | 95.2 | fails | 72.7 | 95.8 | fails |
| cut \| sort \| uniq -c \| sort -rn on a log | **3.67** | 3.69 | 8.43 | 8.57 | 79.9 | 89.7 | fails | 73.9 | 93.0 | fails |
| wc over 384 files and the docs | 3.48 | **3.42** | 4.25 | 7.56 | 75.1 | 89.7 | fails | 64.6 | 92.0 | fails |
| cut \| tr \| tr \| sort \| uniq | 3.99 | **3.98** | 9.68 | 9.24 | 82.2 | 91.6 | 127 | 75.5 | 94.8 | 90.7 |
| head and tail | 3.49 | **3.43** | 5.68 | 8.29 | 75.2 | 94.2 | 112 | 65.3 | 97.0 | 69.8 |
| diff -u after a sed rewrite | 3.49 | **3.43** | 3.88 | 8.84 | 66.9 | 88.4 | 91.7 | 59.9 | 90.0 | 56.9 |
| git init, add, commit, status, diff, log, commit | 4.93 | **4.91** | 13.2 | 8.37 | 93.0 | fails | fails | 97.5 | fails | fails |
| cp -r, mv, rm -rf over the source tree | 3.50 | **3.44** | 11.7 | 9.78 | 90.0 | 101 | 134 | 81.8 | 125 | 98.1 |

## Errors

| Script (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 unknown commands | 83.3 | n/a | **1.52** | 8.77 | 23.4 | 88.9 | 52.1 | 17.5 | 45.1 | 95.0 |
| cat 1,000 missing files | 855 | n/a | **3.63** | 16.7 | 31.2 | 79.7 | 270 | 27.8 | 54.8 | 292 |
| set -e stops after 1,000 negated failures | 5.88 | n/a | **1.72** | 6.26 | 20.6 | 36.9 | fails | 15.5 | 24.4 | fails |
| pipefail over 500 failing pipelines | 551 | n/a | **10.4** | 66.0 | 85.5 | 92.3 | 516 | 48.8 | 75.3 | 493 |
| A syntax error in eval, then at the end of the script | 2.03 | n/a | **0.22** | 2.77 | 9.35 | 12.1 | fails | 3.09 | 3.74 | fails |

| Process wall (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 unknown commands | 83.3 | n/a | **2.32** | 8.77 | 99.9 | 147 | 201 | 118 | 163 | 150 |
| cat 1,000 missing files | 855 | n/a | **4.52** | 16.7 | 135 | 137 | 423 | 126 | 175 | 342 |
| set -e stops after 1,000 negated failures | 5.88 | n/a | **2.49** | 6.26 | 112 | 102 | fails | 110 | 141 | fails |
| pipefail over 500 failing pipelines | 551 | n/a | **11.3** | 66.0 | 157 | 206 | 672 | 152 | 224 | 547 |
| A syntax error in eval, then at the end of the script | 2.03 | n/a | **1.02** | 2.77 | 83.6 | 70.0 | fails | 96.1 | 119 | fails |

| Process CPU (ms) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 unknown commands | 95.2 | n/a | **2.10** | 8.72 | 132 | 191 | 246 | 145 | 215 | 212 |
| cat 1,000 missing files | 877 | n/a | **4.28** | 16.5 | 199 | 201 | 553 | 164 | 234 | 544 |
| set -e stops after 1,000 negated failures | 5.65 | n/a | **2.29** | 6.25 | 158 | 147 | fails | 135 | 173 | fails |
| pipefail over 500 failing pipelines | 988 | n/a | **11.2** | 77.1 | 235 | 306 | 778 | 209 | 320 | 787 |
| A syntax error in eval, then at the end of the script | 1.83 | n/a | **0.83** | 2.67 | 94.5 | 82.8 | fails | 103 | 123 | fails |

| Peak RSS (MiB) | bash 5.3 | dash | zembed | psh | zembed (node) | psh (node) | just-bash (node) | zembed (bun) | psh (bun) | just-bash (bun) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 unknown commands | 3.66 | n/a | **3.60** | 6.13 | 71.0 | 76.2 | 99.6 | 58.4 | 84.2 | 64.1 |
| cat 1,000 missing files | 3.66 | n/a | **3.60** | 7.05 | 72.9 | 79.3 | 134 | 59.0 | 82.1 | 75.0 |
| set -e stops after 1,000 negated failures | 3.66 | n/a | **3.60** | 6.12 | 71.1 | 75.0 | fails | 59.6 | 70.3 | fails |
| pipefail over 500 failing pipelines | 3.67 | n/a | **3.60** | 9.54 | 79.9 | 95.0 | 135 | 62.7 | 93.2 | 77.4 |
| A syntax error in eval, then at the end of the script | 3.67 | n/a | **3.61** | 6.21 | 65.5 | 66.6 | fails | 55.0 | 66.6 | fails |
