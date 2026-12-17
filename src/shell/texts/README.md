# Help texts

`help.z` is one zlib stream of four texts, in this order. Each is the standard output of the
released x86_64 Linux musl binary, run with no terminal:

| Text | Command | Bytes | sha256 |
| --- | --- | ---: | --- |
| fd short help | `fd -h` | 2,607 | `9aad1bb05489f8ffe2b894c11a9d4da592f443b7b6966517a4f4d4cd93264f4b` |
| fd long help | `fd --help` | 17,640 | `231e1ccac6b2b257f1637aa6a80fc16dff79ef5e1fbd58b3c461ad4cdcf8772e` |
| ripgrep short help | `rg -h` | 7,891 | `8cf7b5daab22ff81a183f6be517f70d0dc166139b8b89d9b96abcaedcf5bce9c` |
| ripgrep long help | `rg --help` | 74,695 | `537946d556964600879c6290f6d9efa4010e11872d6185f5ebf039f0cfc4e92b` |

- **fd 10.5.1:** `fd-v10.5.1-x86_64-unknown-linux-musl.tar.gz` from github.com/sharkdp/fd releases, under MIT or Apache-2.0.
- **ripgrep 15.2.0:** `ripgrep-15.2.0-x86_64-unknown-linux-musl.tar.gz` from github.com/BurntSushi/ripgrep releases, under MIT or the Unlicense.

The cksum of each text matches the goldens in `tests/shell/goldens/utils/fd` and `utils/rg`. Python's `zlib.compress(texts, 9)` wrote the stream.
