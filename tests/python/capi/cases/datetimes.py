# The datetime classes as C reads them, and a C subclass of datetime.
import _capi_test as t
from datetime import date, datetime, time, timedelta, timezone

print(t.datetime_sizes())
east = timezone(timedelta(hours=5, minutes=30), "IST")
print(t.datetime_fields(date(2024, 2, 29)))
print(t.datetime_fields(datetime(1999, 12, 31, 23, 59, 58, 123456, tzinfo=east, fold=1)))
print(t.datetime_fields(time(7, 8, 9, 654321)))
print(t.datetime_fields(timedelta(days=-3, seconds=75, microseconds=9)))


class Deadline(datetime):
    pass


print(t.datetime_fields(Deadline(2030, 1, 2, 3, 4, 5)))
Moment = t.moment_type()
m = Moment(2025, 7, 14, 9, 30, tzinfo=east)
print(type(m).__name__, m.ticks(), m._year, m.hour, m.isoformat())
print(t.datetime_fields(m), m == datetime(2025, 7, 14, 9, 30, tzinfo=east))


class Shift(Moment):
    def label(self):
        return f"shift {self.ticks()} at {self:%H:%M}"


s = Shift(2026, 3, 1, 22)
print(s.label(), isinstance(s, datetime), t.datetime_fields(s)[1:4])
print((s + timedelta(days=1)).isoformat(), s.replace(day=5).day)
