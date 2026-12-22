"""Write `src/python/stdlib.bin`, the pure-Python standard library modules of CPython 3.15
that the machine's own library (`src/python/lib`) lacks.

Run it from the repository root with the oracle interpreter:

    ~/.local/bin/python3.15 tools/gen_stdlib.py

`MODULES` lists the modules. It is the import closure of numpy, pandas, dateutil, the
`unittest` package their tests import and the modules agent scripts import, over CPython
3.15's `Lib`, without the modules the machine provides itself, `tracemalloc`,
`compression.zstd` and `concurrent.futures.process`, whose C modules (`_tracemalloc`, `_zstd`
and `multiprocessing`'s) the machine lacks. The codecs of `encodings` join it, except the
Windows ones.

The script copies each module's source without its comments and the blanks before them, so
every line keeps its number and every token its column. It checks that each stripped source
parses to the same tree, with positions, as the original.

The file starts with a little-endian u32 count of records. A record holds the name's length
in a byte, the dotted name, a flags byte (1 for a package), the source's length and the
packed length, each a u32. The packed sources follow in record order. Each is a raw LZMA1
stream (lc=3, lp=0, pb=0) with an end marker, so `imports.zig` decodes a module only when a
guest imports it.
"""
import ast
import io
import lzma
import os
import struct
import sys
import sysconfig
import tokenize

assert sys.version_info[:2] == (3, 15), "run with the CPython 3.15 oracle"

MODULES = """
__future__ _collections_abc _colorize _compat_pickle _markupbase _opcode_metadata _py_abc
_pydatetime _pydecimal _sitebuiltins _strptime _threading_local _weakrefset abc
annotationlib argparse ast base64 bdb bisect bz2 calendar cmd code codecs codeop colorsys
compression compression._common compression._common._streams concurrent concurrent.futures
concurrent.futures._base concurrent.futures.interpreter concurrent.futures.thread
concurrent.interpreters concurrent.interpreters._crossinterp concurrent.interpreters._queues
configparser contextlib contextvars copy copyreg dataclasses datetime decimal difflib dis
doctest email email._encoded_words email._header_value_parser email._parseaddr
email._policybase email.base64mime email.charset email.contentmanager email.encoders
email.errors email.feedparser email.generator email.header email.headerregistry
email.iterators email.message email.parser email.policy email.quoprimime email.utils
encodings encodings.aliases enum fnmatch fractions ftplib functools genericpath getopt
gettext glob graphlib gzip hmac html html.entities html.parser http http.client
http.cookiejar http.server importlib importlib._abc importlib._bootstrap
importlib._bootstrap_external importlib.abc importlib.machinery importlib.metadata
importlib.metadata._adapters importlib.metadata._collections importlib.metadata._context
importlib.metadata._functools importlib.metadata._itertools importlib.metadata._meta
importlib.metadata._text importlib.metadata._typing importlib.readers importlib.resources
importlib.resources._adapters importlib.resources._common importlib.resources._functional
importlib.resources._itertools importlib.resources.abc importlib.resources.readers
importlib.util inspect ipaddress json.tool keyword locale logging logging.handlers lzma
mimetypes netrc ntpath numbers opcode operator optparse pathlib pathlib._os pdb pickle
pkgutil plistlib pprint py_compile queue quopri reprlib rlcompleter runpy sched secrets
selectors shlex shutil signal site smtplib socket socketserver stat statistics subprocess
sysconfig tarfile tempfile textwrap threading timeit tomllib tomllib._parser tomllib._re
tomllib._types typing unittest unittest.__main__ unittest._log unittest.async_case
unittest.case unittest.loader unittest.main unittest.mock unittest.result unittest.runner
unittest.signals unittest.suite unittest.util urllib urllib.error urllib.parse urllib.request urllib.response uuid
wave xml xml.dom xml.dom.NodeFilter xml.dom.domreg xml.dom.expatbuilder xml.dom.minicompat
xml.dom.minidom xml.dom.pulldom xml.dom.xmlbuilder xml.etree xml.etree.ElementPath
xml.etree.ElementTree xml.parsers xml.parsers.expat xml.sax xml.sax._exceptions
xml.sax.expatreader xml.sax.handler xml.sax.saxutils xml.sax.xmlreader xml.utils zipfile
zipfile._path zipfile._path._functools zipfile._path.glob zipimport zoneinfo
zoneinfo._common zoneinfo._tzpath zoneinfo._zoneinfo
""".split()

FILTERS = [{"id": lzma.FILTER_LZMA1, "preset": 9 | lzma.PRESET_EXTREME, "lc": 3, "lp": 0,
            "pb": 0}]


def locate(lib, name):
    """The source path of `name` under `lib` and whether it is a package."""
    base = os.path.join(lib, *name.split("."))
    if os.path.isfile(os.path.join(base, "__init__.py")):
        return os.path.join(base, "__init__.py"), True
    assert os.path.isfile(base + ".py"), name
    return base + ".py", False


def strip(source):
    """`source` without comments and the blanks before them, with lines and columns kept."""
    text = source.decode("utf-8")
    lines = text.split("\n")
    cuts = {}
    for tok in tokenize.generate_tokens(io.StringIO(text).readline):
        if tok.type == tokenize.COMMENT:
            row, col = tok.start
            assert tok.end[0] == row
            line = lines[row - 1]
            start = len(line[:col].rstrip(" \t\f"))
            cuts[row - 1] = (start, tok.end[1])
    for row, (start, end) in cuts.items():
        line = lines[row]
        assert line[end:].strip() in ("", "\r"), (row, line)
        lines[row] = line[:start] + line[end:]
    out = "\n".join(lines)
    before = ast.dump(ast.parse(text), include_attributes=True)
    after = ast.dump(ast.parse(out), include_attributes=True)
    assert before == after
    return out.encode("utf-8")


def main():
    lib = sysconfig.get_paths()["stdlib"]
    # Every codec of `encodings` ships too, since a lookup imports the codec's module by name.
    windows = {"__init__.py", "mbcs.py", "oem.py", "_win_cp_codecs.py"}
    codecs = {"encodings." + f[:-3] for f in os.listdir(os.path.join(lib, "encodings"))
              if f.endswith(".py") and f not in windows}
    names = sorted(set(MODULES) | codecs)
    head = bytearray(struct.pack("<I", len(names)))
    body = bytearray()
    raw = 0
    for name in names:
        path, package = locate(lib, name)
        with open(path, "rb") as f:
            source = strip(f.read())
        packed = lzma.compress(source, format=lzma.FORMAT_RAW, filters=FILTERS)
        assert lzma.decompress(packed, format=lzma.FORMAT_RAW, filters=FILTERS) == source
        key = name.encode("ascii")
        assert len(key) < 256
        head += bytes([len(key)]) + key + bytes([1 if package else 0])
        head += struct.pack("<II", len(source), len(packed))
        body += packed
        raw += len(source)
    out = os.path.join(os.path.dirname(__file__), "..", "src", "python", "stdlib.bin")
    with open(out, "wb") as f:
        f.write(head + body)
    print(f"{len(names)} modules, {raw} bytes of source packed to {len(head) + len(body)}")


main()
