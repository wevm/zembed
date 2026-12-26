"""This module tries to retrieve as much platform-identifying data as
possible. It makes this information available via function APIs.

"""

# Ported from CPython 3.14's Lib/platform.py (PSF license) through RustPython's copy, trimmed
# to what a runtime can report. The machine has no `os.uname`, sockets or subprocesses, so
# uname() reports `sys.platform` and empty strings, as CPython does where those are missing.
# Its libc is no file in the volume, so libc_ver() without an executable returns its defaults
# where CPython would read `sys.executable`, and an executable it names is scanned for its
# highest GLIBC_ symbol version. sys.version parses without `re`.

import collections
import os
import sys

__version__ = '1.1.0'


def libc_ver(executable=None, lib='', version='', chunksize=16384):

    """ Tries to determine the libc version that the file executable
        (which defaults to the Python interpreter) is linked against.

        Returns a tuple of strings (lib,version) which default to the
        given parameters in case the lookup fails.

        Note that the function has intimate knowledge of how different
        libc versions add symbols to the executable and thus is probably
        only usable for executables compiled using gcc.

        The file is read and scanned in chunks of chunksize bytes.

    """
    if not executable:
        return lib, version
    with open(os.path.realpath(executable), 'rb') as f:
        binary = f.read()
    # Each GLIBC_x.y symbol names a version the executable needs, and the highest one wins.
    best = None
    pos = binary.find(b'GLIBC_')
    while pos >= 0:
        end = pos + 6
        while end < len(binary) and binary[end] in b'0123456789.':
            end += 1
        found = binary[pos + 6:end].decode('latin1')
        if found and (best is None or _comparable(found) > _comparable(best)):
            best = found
        pos = binary.find(b'GLIBC_', end)
    if best is not None:
        return 'glibc', best
    if b'musl' in binary:
        return 'musl', version
    if b'libc' in binary:
        return 'libc', version
    return lib, version


def _comparable(version):
    return [int(p) for p in version.split('.') if p.isdigit()]


def architecture(executable=sys.executable, bits='', linkage=''):

    """ Queries the given executable (defaults to the Python interpreter
        binary) for various architecture information.

        Returns a tuple (bits, linkage) which contains information about
        the bit architecture and the linkage format used for the
        executable. Both values are returned as strings.

        Values that cannot be determined are returned as given by the
        parameter presets. If bits is given as '', the sizeof(pointer)
        (or sizeof(long) on Python version < 1.5.2) is used as
        indicator for the supported pointer size.

        The function relies on the system's "file" command to do the
        actual work. This is available on most if not all Unix
        platforms. On some non-Unix platforms where the "file" command
        does not exist and the executable is set to the Python interpreter
        binary defaults from _default_architecture are used.

    """
    if not bits:
        import struct
        bits = str(struct.calcsize('P') * 8) + 'bit'
    return bits, linkage


uname_result = collections.namedtuple(
    'uname_result', 'system node release version machine processor')

_uname_cache = None


def uname():

    """ Fairly portable uname interface. Returns a tuple
        of strings (system, node, release, version, machine, processor)
        identifying the underlying platform.

        Note that unlike the os.uname function this also returns
        possible processor information as an additional tuple entry.

        Entries which cannot be determined are set to ''.

    """
    global _uname_cache
    if _uname_cache is None:
        _uname_cache = uname_result(sys.platform, '', '', '', '', '')
    return _uname_cache


def system():

    """ Returns the system/OS name, e.g. 'Linux', 'Windows' or 'Java'.

        An empty string is returned if the value cannot be determined.

    """
    return uname().system


def node():

    """ Returns the computer's network name (which may not be fully
        qualified)

        An empty string is returned if the value cannot be determined.

    """
    return uname().node


def release():

    """ Returns the system's release, e.g. '2.2.0' or 'NT'

        An empty string is returned if the value cannot be determined.

    """
    return uname().release


def version():

    """ Returns the system's release version, e.g. '#3 on degas'

        An empty string is returned if the value cannot be determined.

    """
    return uname().version


def machine():

    """ Returns the machine type, e.g. 'i386'

        An empty string is returned if the value cannot be determined.

    """
    return uname().machine


def processor():

    """ Returns the (true) processor name, e.g. 'amdk6'

        An empty string is returned if the value cannot be
        determined. Note that many platforms do not provide this
        information or simply return the same value as for machine(),
        e.g.  NetBSD does this.

    """
    return uname().processor


def mac_ver(release='', versioninfo=('', '', ''), machine=''):

    """ Get macOS version information and return it as tuple (release,
        versioninfo, machine) with versioninfo being a tuple (version,
        dev_stage, non_release_version).

        Entries which cannot be determined are set to the parameter values
        which default to ''. All tuple entries are strings.
    """
    return release, versioninfo, machine


def win32_ver(release='', version='', csd='', ptype=''):
    return release, version, csd, ptype


def win32_edition():
    return None


def win32_is_iot():
    return False


_sys_version_cache = {}


def _sys_version(sys_version=None):

    """ Returns a parsed version of Python's sys.version as tuple
        (name, version, branch, revision, buildno, builddate, compiler)
        referring to the Python implementation name, version, branch,
        revision, build number, build date/time as string and the compiler
        identification string.

        Note that unlike the Python sys.version, the returned value
        for the Python version will always include the patchlevel (it
        defaults to '.0').

        The function returns empty strings for tuple entries that
        cannot be determined.

        sys_version may be given to parse an alternative version
        string, e.g. if the version was read from a different Python
        interpreter.

    """
    if sys_version is None:
        sys_version = sys.version
    result = _sys_version_cache.get(sys_version)
    if result is not None:
        return result
    # The layout is "version (#buildno, builddate, buildtime) [compiler]".
    open_paren = sys_version.find('(')
    close_paren = sys_version.find(')', open_paren + 1)
    open_bracket = sys_version.find('[', close_paren + 1)
    if open_paren <= 0 or close_paren < 0 or open_bracket < 0:
        raise ValueError('failed to parse CPython sys.version: %s' % repr(sys_version))
    version = sys_version[:open_paren].split()[0]
    build = sys_version[open_paren + 1:close_paren].removeprefix('#').split(',')
    buildno = build[0]
    builddate = ' '.join(part.strip() for part in build[1:3])
    compiler = sys_version[open_bracket + 1:].removesuffix(']')
    name = 'CPython'
    _, branch, revision = sys._git if hasattr(sys, '_git') else ('', '', '')
    parts = version.split('.')
    if len(parts) == 2:
        version = version + '.0'
    result = (name, version, branch, revision, buildno, builddate, compiler)
    _sys_version_cache[sys_version] = result
    return result


def python_implementation():

    """ Returns a string identifying the Python implementation.

        Currently, the following implementations are identified:
          'CPython' (C implementation of Python),
          'Jython' (Java implementation of Python),
          'PyPy' (Python implementation of Python).

    """
    return _sys_version()[0]


def python_version():

    """ Returns the Python version as string 'major.minor.patchlevel'

        Note that unlike the Python sys.version, the returned value
        will always include the patchlevel (it defaults to 0).

    """
    return _sys_version()[1]


def python_version_tuple():

    """ Returns the Python version as tuple (major, minor, patchlevel)
        of strings.

        Note that unlike the Python sys.version, the returned value
        will always include the patchlevel (it defaults to 0).

    """
    return tuple(_sys_version()[1].split('.'))


def python_branch():

    """ Returns a string identifying the Python implementation
        branch.

        For CPython this is the SCM branch from which the
        Python binary was built.

        If not available, an empty string is returned.

    """
    return _sys_version()[2]


def python_revision():

    """ Returns a string identifying the Python implementation
        revision.

        For CPython this is the SCM revision from which the
        Python binary was built.

        If not available, an empty string is returned.

    """
    return _sys_version()[3]


def python_build():

    """ Returns a tuple (buildno, builddate) stating the Python
        build number and date as strings.

    """
    return _sys_version()[4:6]


def python_compiler():

    """ Returns a string identifying the compiler used for compiling
        Python.

    """
    return _sys_version()[6]


def _platform(*args):
    platform = '-'.join(x.strip() for x in filter(len, args))
    platform = platform.translate(str.maketrans(r' /\:;"()', r'_-------'))
    platform = platform.replace('unknown', '')
    while '--' in platform:
        platform = platform.replace('--', '-')
    return platform.rstrip('-')


def platform(aliased=False, terse=False):

    """ Returns a single string identifying the underlying platform
        with as much useful information as possible (but no more :).

        The output is intended to be human readable rather than
        machine parseable. It may look different on different
        platforms and this is intended.

        If "aliased" is true, the function will use aliases for
        various platforms that report system names which differ from
        their common names, e.g. SunOS will be reported as
        Solaris. The system_alias() function is used to implement
        this.

        Setting terse to true causes the function to return only the
        absolute minimum information needed to identify the platform.

    """
    system, node, release, version, machine, processor = uname()
    if machine == processor:
        processor = ''
    if terse:
        return _platform(system, release)
    bits, linkage = architecture(sys.executable)
    return _platform(system, release, machine, processor, bits, linkage)
