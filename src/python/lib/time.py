"""Clocks and calendar conversions, as CPython's `time` module.

The host supplies the clocks. The sandbox has no time zone database, so local time is UTC.
`sleep` never blocks the host: other threads run, and the seconds that remain pass at once on
the wall and monotonic clocks, which add every second slept.
"""

import _native

_clock_ns = _native.clock_ns
_REALTIME, _MONOTONIC, _PROCESS, _THREAD = 0, 1, 2, 3
# Seconds that `sleep` waited, which the wall and monotonic clocks add.
_skew = [0.0]

CLOCK_REALTIME = 0
CLOCK_MONOTONIC = 1
CLOCK_PROCESS_CPUTIME_ID = 2
CLOCK_THREAD_CPUTIME_ID = 3
CLOCK_MONOTONIC_RAW = 4
CLOCK_BOOTTIME = 7
CLOCK_TAI = 11

timezone = 0
altzone = 0
daylight = 0
tzname = ("UTC", "UTC")

_CLOCKS = {
    CLOCK_REALTIME: _REALTIME,
    CLOCK_MONOTONIC: _MONOTONIC,
    CLOCK_MONOTONIC_RAW: _MONOTONIC,
    CLOCK_BOOTTIME: _MONOTONIC,
    CLOCK_TAI: _REALTIME,
    CLOCK_PROCESS_CPUTIME_ID: _PROCESS,
    CLOCK_THREAD_CPUTIME_ID: _THREAD,
}


def time_ns():
    return _clock_ns(_REALTIME) + int(_skew[0] * 1e9)


def time():
    return _clock_ns(_REALTIME) / 1e9 + _skew[0]


def monotonic_ns():
    return _clock_ns(_MONOTONIC) + int(_skew[0] * 1e9)


def monotonic():
    return _clock_ns(_MONOTONIC) / 1e9 + _skew[0]


perf_counter_ns = monotonic_ns
perf_counter = monotonic


def process_time_ns():
    return _clock_ns(_PROCESS)


def process_time():
    return _clock_ns(_PROCESS) / 1e9


def thread_time_ns():
    return _clock_ns(_THREAD)


def thread_time():
    return _clock_ns(_THREAD) / 1e9


def clock_gettime_ns(clk_id):
    try:
        ns = _clock_ns(_CLOCKS[clk_id])
    except KeyError:
        raise OSError(22, "Invalid argument") from None
    if _CLOCKS[clk_id] in (_REALTIME, _MONOTONIC):
        ns += int(_skew[0] * 1e9)
    return ns


def clock_gettime(clk_id):
    return clock_gettime_ns(clk_id) / 1e9


def clock_getres(clk_id):
    if clk_id not in _CLOCKS:
        raise OSError(22, "Invalid argument")
    return 1e-09


def clock_settime(clk_id, time):
    raise PermissionError(1, "Operation not permitted")


def clock_settime_ns(clk_id, time):
    raise PermissionError(1, "Operation not permitted")


def sleep(secs):
    if not isinstance(secs, (int, float)):
        try:
            secs = secs.__float__()
        except AttributeError:
            raise TypeError("'%s' object cannot be interpreted as an integer or float"
                            % type(secs).__name__) from None
    if secs != secs:
        raise ValueError("Invalid value NaN (not a number)")
    if secs < 0:
        raise ValueError("sleep length must be non-negative")
    import _thread
    _thread._sleep(secs)


class _ClockInfo:
    def __init__(self, implementation, monotonic, adjustable, resolution):
        self.implementation = implementation
        self.monotonic = monotonic
        self.adjustable = adjustable
        self.resolution = resolution

    def __repr__(self):
        return ("namespace(implementation=%r, monotonic=%r, adjustable=%r, resolution=%r)"
                % (self.implementation, self.monotonic, self.adjustable, self.resolution))


def get_clock_info(name):
    if name == "time":
        return _ClockInfo("clock_gettime(CLOCK_REALTIME)", False, True, 1e-09)
    if name in ("monotonic", "perf_counter"):
        return _ClockInfo("clock_gettime(CLOCK_MONOTONIC)", True, False, 1e-09)
    if name == "process_time":
        return _ClockInfo("clock_gettime(CLOCK_PROCESS_CPUTIME_ID)", True, False, 1e-09)
    if name == "thread_time":
        return _ClockInfo("clock_gettime(CLOCK_THREAD_CPUTIME_ID)", True, False, 1e-09)
    raise ValueError("unknown clock")


_FIELDS = ("tm_year", "tm_mon", "tm_mday", "tm_hour", "tm_min", "tm_sec", "tm_wday", "tm_yday",
           "tm_isdst")


class struct_time(tuple):
    """The time value as returned by gmtime(), localtime(), and strptime()."""

    n_sequence_fields = 9
    n_fields = 11
    n_unnamed_fields = 0
    __match_args__ = _FIELDS

    def __new__(cls, seq, dict=None):
        seq = tuple(seq)
        if len(seq) < 9:
            raise TypeError("time.struct_time() takes an at least 9-sequence (%d-sequence given)"
                            % len(seq))
        if len(seq) > 11:
            raise TypeError("time.struct_time() takes an at most 11-sequence (%d-sequence given)"
                            % len(seq))
        self = tuple.__new__(cls, seq[:9])
        extra = seq[9:] + (None,) * (11 - len(seq))
        zone, gmtoff = extra
        if dict is not None:
            zone = dict.get("tm_zone", zone)
            gmtoff = dict.get("tm_gmtoff", gmtoff)
        object.__setattr__(self, "_extra", (zone, gmtoff))
        return self

    tm_year = property(lambda self: self[0])
    tm_mon = property(lambda self: self[1])
    tm_mday = property(lambda self: self[2])
    tm_hour = property(lambda self: self[3])
    tm_min = property(lambda self: self[4])
    tm_sec = property(lambda self: self[5])
    tm_wday = property(lambda self: self[6])
    tm_yday = property(lambda self: self[7])
    tm_isdst = property(lambda self: self[8])
    tm_zone = property(lambda self: self._extra[0])
    tm_gmtoff = property(lambda self: self._extra[1])

    def __repr__(self):
        return "time.struct_time(%s)" % ", ".join("%s=%r" % (f, v) for f, v in zip(_FIELDS, self))

    def __reduce__(self):
        return (struct_time, (tuple(self), {"tm_zone": self.tm_zone, "tm_gmtoff": self.tm_gmtoff}))


struct_time.__module__ = "time"
# The fields of a `struct tm`, zone and offset included, which `_strptime` passes on.
_STRUCT_TM_ITEMS = 11


def _days_from_civil(y, m, d):
    y -= m <= 2
    era = (y if y >= 0 else y - 399) // 400
    yoe = y - era * 400
    doy = (153 * (m + (-3 if m > 2 else 9)) + 2) // 5 + d - 1
    doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def _civil_from_days(z):
    z += 719468
    era = (z if z >= 0 else z - 146096) // 146097
    doe = z - era * 146097
    yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    y = yoe + era * 400
    doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    mp = (5 * doy + 2) // 153
    d = doy - (153 * mp + 2) // 5 + 1
    m = mp + (3 if mp < 10 else -9)
    return y + (m <= 2), m, d


def _leap(y):
    return y % 4 == 0 and (y % 100 != 0 or y % 400 == 0)


def _seconds(secs):
    if secs is None:
        return time_ns() // 1_000_000_000
    if isinstance(secs, float):
        if secs != secs:
            raise ValueError("Invalid value NaN (not a number)")
        if secs in (float("inf"), float("-inf")):
            raise OverflowError("timestamp out of range for platform time_t")
        return int(secs // 1)
    try:
        return secs.__index__()
    except AttributeError:
        pass
    try:
        return int(float(secs) // 1)
    except (TypeError, ValueError):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(secs).__name__)


def gmtime(secs=None):
    t = _seconds(secs)
    if abs(t) > 67768036191676799:
        raise OverflowError("timestamp out of range for platform time_t")
    days, rem = divmod(t, 86400)
    y, m, d = _civil_from_days(days)
    yday = _days_from_civil(y, m, d) - _days_from_civil(y, 1, 1) + 1
    wday = (days + 3) % 7
    return struct_time((y, m, d, rem // 3600, rem // 60 % 60, rem % 60, wday, yday, 0), {"tm_zone": "UTC", "tm_gmtoff": 0})


def localtime(secs=None):
    return gmtime(secs)


def mktime(t):
    t = _check_tuple(t, "mktime")
    y, mo, d, h, mi, s = t[:6]
    return float(_days_from_civil(y, 1, 1) * 86400 + _month_days(y, mo, d) * 86400 + h * 3600 + mi * 60 + s)


def _month_days(y, mo, d):
    y += (mo - 1) // 12
    mo = (mo - 1) % 12 + 1
    return _days_from_civil(y, mo, 1) - _days_from_civil(y, 1, 1) + d - 1


def _check_tuple(t, name):
    if isinstance(t, struct_time):
        return tuple(t)
    if not isinstance(t, tuple):
        raise TypeError("Tuple or struct_time argument required")
    if len(t) != 9:
        raise TypeError("%s(): illegal time tuple argument" % name if name != "mktime"
                        else "mktime(): illegal time tuple argument")
    for v in t:
        if not isinstance(v, int):
            raise TypeError("'%s' object cannot be interpreted as an integer" % type(v).__name__)
    return t


_DAYS = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")
_DAYS_FULL = ("Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday")
_MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
_MONTHS_FULL = ("January", "February", "March", "April", "May", "June", "July", "August",
                "September", "October", "November", "December")


def _checked(t):
    t = list(_check_tuple(t, "strftime") if not isinstance(t, struct_time) else tuple(t))
    if t[1] == 0:
        t[1] = 1
    if t[2] == 0:
        t[2] = 1
    if t[7] == 0:
        t[7] = 1
    if not 1 <= t[1] <= 12:
        raise ValueError("month out of range")
    if not 1 <= t[2] <= 31:
        raise ValueError("day of month out of range")
    if not 0 <= t[3] <= 23:
        raise ValueError("hour out of range")
    if not 0 <= t[4] <= 59:
        raise ValueError("minute out of range")
    if not 0 <= t[5] <= 61:
        raise ValueError("seconds out of range")
    if t[6] < 0:
        raise ValueError("day of week out of range")
    t[6] %= 7
    if not 1 <= t[7] <= 366:
        raise ValueError("day of year out of range")
    if t[8] < -1:
        t[8] = -1
    elif t[8] > 1:
        t[8] = 1
    return t


def _iso_weeks(y):
    def p(y):
        return (y + y // 4 - y // 100 + y // 400) % 7
    return 53 if p(y) == 4 or p(y - 1) == 3 else 52


def _iso(y, yday, wday):
    week = (yday - (wday + 1) + 10) // 7
    if week < 1:
        return y - 1, _iso_weeks(y - 1)
    if week > _iso_weeks(y):
        return y + 1, 1
    return y, week


def strftime(format, t=None):
    if not isinstance(format, str):
        raise TypeError("strftime() argument 1 must be str, not %s" % type(format).__name__)
    t = _checked(localtime() if t is None else t)
    y, mo, d, h, mi, s, wd, yd, dst = t
    out = []
    i = 0
    n = len(format)
    while i < n:
        c = format[i]
        if c != "%" or i + 1 == n:
            out.append(c)
            i += 1
            continue
        i += 1
        c = format[i]
        i += 1
        out.append(_directive(c, y, mo, d, h, mi, s, wd, yd))
    return "".join(out)


def _directive(c, y, mo, d, h, mi, s, wd, yd):
    if c == "Y":
        return str(y)
    if c == "m":
        return "%02d" % mo
    if c == "d":
        return "%02d" % d
    if c == "H":
        return "%02d" % h
    if c == "M":
        return "%02d" % mi
    if c == "S":
        return "%02d" % s
    if c == "y":
        return "%02d" % (y % 100)
    if c == "a":
        return _DAYS[wd]
    if c == "A":
        return _DAYS_FULL[wd]
    if c == "b" or c == "h":
        return _MONTHS[mo - 1]
    if c == "B":
        return _MONTHS_FULL[mo - 1]
    if c == "j":
        return "%03d" % yd
    if c == "I":
        return "%02d" % ((h + 11) % 12 + 1)
    if c == "p":
        return "AM" if h < 12 else "PM"
    if c == "w":
        return str((wd + 1) % 7)
    if c == "u":
        return str(wd + 1)
    if c == "U":
        return "%02d" % ((yd - 1 + 7 - (wd + 1) % 7) // 7)
    if c == "W":
        return "%02d" % ((yd - 1 + 7 - wd) // 7)
    if c == "e":
        return "%2d" % d
    if c == "C":
        return "%02d" % (y // 100)
    if c == "D":
        return "%02d/%02d/%02d" % (mo, d, y % 100)
    if c == "F":
        return "%d-%02d-%02d" % (y, mo, d)
    if c == "T":
        return "%02d:%02d:%02d" % (h, mi, s)
    if c == "R":
        return "%02d:%02d" % (h, mi)
    if c == "r":
        return "%02d:%02d:%02d %s" % ((h + 11) % 12 + 1, mi, s, "AM" if h < 12 else "PM")
    if c == "c":
        return "%s %s %2d %02d:%02d:%02d %d" % (_DAYS[wd], _MONTHS[mo - 1], d, h, mi, s, y)
    if c == "x":
        return "%02d/%02d/%02d" % (mo, d, y % 100)
    if c == "X":
        return "%02d:%02d:%02d" % (h, mi, s)
    if c == "Z":
        return "UTC"
    if c == "z":
        return "+0000"
    if c == "G" or c == "g" or c == "V":
        iy, iw = _iso(y, yd, wd)
        if c == "G":
            return str(iy)
        if c == "g":
            return "%02d" % (iy % 100)
        return "%02d" % iw
    if c == "n":
        return "\n"
    if c == "t":
        return "\t"
    if c == "%":
        return "%"
    return "%" + c


def asctime(t=None):
    t = _checked(localtime() if t is None else t)
    y, mo, d, h, mi, s, wd = t[:7]
    return "%s %s %2d %02d:%02d:%02d %d" % (_DAYS[wd], _MONTHS[mo - 1], d, h, mi, s, y)


def ctime(secs=None):
    return asctime(localtime(secs))


def strptime(data_string, format="%a %b %d %H:%M:%S %Y"):
    import _strptime
    return _strptime._strptime_time(data_string, format)


def tzset():
    pass


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
