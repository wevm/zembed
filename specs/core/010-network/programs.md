# Network commands describe one request

[`parse`](../../../src/net/programs.zig) translates an argument vector and binary stdin into one
request. The [kernel HTTP contract](../001-kernel/README.md#http-transport) governs dispatch.
The parser neither runs host executables nor opens files, reads configuration or grants access.

Keep the argument bytes, stdin and request arena alive until dispatch ends. The arena holds the
header array or the Git URL. The parser accepts 128 arguments including the program name,
1 MiB of argument bytes in total, 1 MiB of stdin and 64 headers. Excess returns `RequestTooLarge`.

## Curl and wget

Use `curl [options] URL` or `wget [options] URL`. Options may follow the URL. Supply one
`https://` URL without credentials or a fragment. The exchange checks the host, port, headers,
transport capabilities and budgets before each hop.

| Purpose | curl | wget |
| --- | --- | --- |
| Method | `-X METHOD`, `--request METHOD`, `-I` or `--head` | `--method METHOD` |
| Header | `-H 'Name: value'`, `--header 'Name: value'` | `--header 'Name: value'` |
| Literal body | `-d X`, `--data X`, `--data-binary X` | `--post-data X`, `--body-data X` |
| Binary stdin | `--data-binary @-`, `-T -`, `--upload-file -` | None |
| Follow redirects | `-L`, `--location` | Always request follow mode |
| Quiet mode | `-s`, `--silent`, `-S`, `--show-error` | `-q`, `--quiet` |
| Output | No flag | `-O -`, `--output-document -`, `-qO-` |

Short options accept attached values. Long options accept `=VALUE`. Curl also accepts combinations
of `s`, `S` and `L`, such as `-sSL`. Presentation flags change no request fields.
The caller receives response bytes instead of a file or terminal output.

Choose at most one method and one body. The default method is GET without data, PUT for upload
and POST for other data. Only POST and PUT allow a body. `-I` and `--head` select HEAD.
The parser rejects other methods and literal bodies that start with `@`.

Header pairs preserve order, duplicates and name case. The parser trims outer spaces and tabs
from values and rejects empty values. Unlike the host clients, these commands add no default
form content type or user agent. Unknown flags, file paths for input or output and NUL in argv fail.

## Git smart HTTP

Use a repository URL without a query. The parser drops trailing slashes and appends one path
from the [Git HTTP protocol](https://git-scm.com/docs/gitprotocol-http).

| Command | Method | Path |
| --- | --- | --- |
| `git ls-remote [--heads] URL` | GET | `/info/refs?service=git-upload-pack` |
| `git ls-remote --receive-pack URL` | GET | `/info/refs?service=git-receive-pack` |
| `git upload-pack URL` | POST | `/git-upload-pack` |
| `git receive-pack URL` | POST | `/git-receive-pack` |

Discovery follows redirects and sets `Accept: application/x-SERVICE-advertisement`, where
`SERVICE` includes `git-`. Each POST sends stdin unchanged and refuses redirects.
It sets `Content-Type` to `application/x-SERVICE-request` and `Accept` to
`application/x-SERVICE-result`.

These commands describe wire exchanges, not local Git operations. `--heads` changes no discovery
bytes. The caller filters the advertisement and supplies protocol packets for each POST.
`--receive-pack` selects push discovery here. No command negotiates a pack or modifies a repository.
