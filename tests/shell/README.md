# Shell conformance corpus

These cases measure Zembed's shell against GNU bash 5.3. Each case runs in a fresh private volume through `corpus shell` (`src/apps/corpus/shell.blood`). The runner compares the exit status, stdout and the files the case left with the case's bash golden. Stderr counts as a separate score.

```sh
# Build the runner, run every case and check the outcome against expected-failures.txt.
blood build src/apps/corpus --release -o /tmp/corpus
/tmp/corpus shell tests/shell --jobs 4
# Rewrite expected-failures.txt and score.md after an intended change.
/tmp/corpus shell tests/shell --update --jobs 4
# Run the cases whose id starts with a prefix, or show one case in full.
/tmp/corpus shell tests/shell --only oils/quote
/tmp/corpus shell tests/shell --case oils/quote/3
```

## Provenance

Every file below comes from [earendil-works/psh](https://github.com/earendil-works/psh) at commit `234d9a999dd82bed91046b018feedb2a2016a123`, copied unmodified, except the differential cases. psh's shell code is not vendored.

| Here | psh path | Origin | License |
| --- | --- | --- | --- |
| `oils/spec/` | `tests/oils/spec/` | [Oils](https://github.com/oils-for-unix/oils) `d114978ca467143f171a835cbcbe8ab6ccc009a7`, the SUITE-compat spec files with their `bin/` and `testdata/` | Apache-2.0, `oils/LICENSE.txt` |
| `brush/brush-shell/tests/` | `tests/brush/brush-shell/tests/cases/`, `tests/brush/brush-shell/tests/utils/` | [brush](https://github.com/reubeno/brush) `943553433ae04f5b3bd55d2cf207e39eb9ef2af7` | MIT, `brush/LICENSE` |
| `agent/` | `tests/agent/*.test.sh` | psh's agent-shaped cases | MIT or Apache-2.0, `LICENSE-psh-MIT`, `LICENSE-psh-APACHE` |
| `utils/` | `tests/utils/*/*.test.sh` | psh's utility cases | MIT or Apache-2.0 |
| `goldens/` | `tests/goldens/{oils,brush,agent,utils,utils-bsd}/` | psh's recordings of GNU bash 5.3.9 in its pinned Debian container, and of macOS for `utils-bsd` | MIT or Apache-2.0 |

`utils/*/fuzz.test.sh` and `utils/*/gen.test.sh` are Zembed's own, from differential runs (see Differential fuzzing). Their goldens come from psh's recorder at the same commit, in the same container.

The expectations inside the Oils and brush files are not the oracle. The goldens are. psh's own ratchets, group file, jq upstream suites, shape corpus, parser snippets and brush's one insta snapshot stay out. Oils' `strict-options` file is absent upstream too, since psh recorded no golden for it.

## Cases

| Suite | Cases | How a case runs |
| --- | ---: | --- |
| `oils` | 2,745 | The code on stdin of `bash`, with `LC_ALL=C.UTF-8`, `TMP`, `SH` and `REPO_ROOT` |
| `brush` | 3,687 | The case's `args` and `stdin`, files and `env`, with `LC_ALL=C` |
| `agent` | 736 | `bash -c CODE`, with an empty stdin |
| `utils` | 1,001 | `bash -c CODE`, matched with the GNU golden unless the case reads `## expect: bsd` |

The loader requires each file's case count to equal its golden's, so a misread file stops the run.

## Groups

`groups.txt` names the cases left out of the denominator, each for one of these reasons. `score.md` lists each case with its reason, and every other case counts toward "matches bash 5.3: N/M".

- **Terminal.** 33 need a pseudo-terminal.
- **Not reproducible.** 28 have bash output that no rerun reproduces: process ids, clock times, `$RANDOM`, races, a host's free disk blocks, or the recording machine's `/usr/bin` and `env` binary.
- **Recording machine.** 1 runs `sh`, which is dash on the recording machine.
- **GPL text.** 1 prints GNU coreutils' GPL help text, which the project does not embed.
- **BSD only.** 2 record BSD `tail -r`. The shell's tail follows GNU, so they stay in the macOS recordings.

The same file labels the counted cases with categories, which the score reports apart:

- **interactive.** Interactive shell features without a terminal: `-i`, prompts, history, completion, line editing and `select`.
- **process.** Host processes, job control, signals, process limits, coprocesses and FIFOs.
- **external.** Programs outside the shell and its utilities, such as `git`, `python` and `perl`.
- **filesystem.** Symbolic links, file modes and special files.
- **language.** Every other case.

## Normalization

The runner applies the rules of psh's `crates/psh-spec/src/normalize.rs` to both sides. The case directory reads `<case>`, the home directory `<home>` and the Oils tree `<repo>`. The helper directory reads `<bin>` and the shell's path `<sh>`.

The shell runs as `bash`, so its messages carry the golden's name. Oils' Python helpers (`argv.py`, `printenv.py`, `stdout_stderr.py`) answer from the runner with Python 2 output, as psh's runner builds them in.

## Files

- **`expected-failures.txt`.** Every failing counted case with what differed. A run fails on a case outside the list that fails, or a listed case that passes.
- **`score.md`.** The recorded score by suite, category and source file.

## Fuzzing

`src/shell/corpora_tests.blood` runs each entry of `fuzz/<target>.txt`: `script` and `parse` for the shell itself, and `awk`, `sed`, `jq`, `regex`, `glob`, `arith`, `printf`, `find`, `date`, `text`, `binary`, `compare`, `scalar`, `files` and `git` for what reads a script's bytes. Each input runs on a fresh volume with bounded fuel and memory. The first comment of the module states what a run must hold.

```sh
# Run every corpus once.
blood test shell -k "corpus:" --release
# Search with drawn scripts, one test at a time.
blood test shell -k "any script runs" --fuzz
```

The seeds of each corpus come from the commands of the cases above, and the inputs of fixed crashes follow at its end.

## Differential fuzzing

`corpus gen` writes seeded cases in this corpus's form: whole scripts (`corpus gen script SEED COUNT`) or invocations of one utility (`corpus gen utils SEED COUNT UTILITY`). The cases read no clock, entropy or process id, so bash's output is a fixed function of the script.

1. Build psh's container from `docker/Dockerfile` at the commit above, and `psh-spec` with `cargo build --release -p psh-spec`.
2. Write the generated file to `tests/utils/<utility>/<name>.test.sh` in a psh checkout.
3. Record its goldens with `psh-spec --record --shell /usr/local/bin/bash --goldens OUT utils/<utility>/<name>` in the container.
4. Copy the file and its golden here, and run `corpus shell tests/shell --only utils/<utility>/<name>`.

`gen.test.sh` keeps generated cases for utilities with few cases. `fuzz.test.sh` keeps each mismatch a run found, cut to its smallest form, whether fixed or open.
