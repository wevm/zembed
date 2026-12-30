import csv
import io


class Text:
    def __str__(self):
        return "q,q"


SOURCE = 'a,b\r\n"x ""y""",2\n\n1.5,"","mul\nti",é\n a, b\\,c\n"open'
for options in ({}, {"doublequote": False, "escapechar": "\\"}, {"strict": True}, {"quoting": csv.QUOTE_NONE, "escapechar": "\\"},
                {"quoting": csv.QUOTE_NONNUMERIC}, {"quoting": csv.QUOTE_STRINGS}, {"quoting": csv.QUOTE_NOTNULL},
                {"skipinitialspace": True}, {"delimiter": "é"}, {"quotechar": None, "quoting": csv.QUOTE_NONE}, {"delimiter": " "}):
    lines = SOURCE.splitlines(True)
    for source in (lines, (l for l in lines), io.StringIO(SOURCE, newline=""), io.TextIOWrapper(io.BytesIO(SOURCE.encode()), encoding="utf-8")):
        r = csv.reader(source, **options)
        for _ in range(9):
            try:
                print(ascii(next(r)), r.line_num, end=" ")
            except StopIteration:
                print("end")
                break
            except Exception as e:
                print(type(e).__name__, e, end=" ")
    out = io.StringIO(newline="")
    try:
        w = csv.writer(out, **options)
        for row in (["a", 1, 2.5, None], ("",), [None], [], ["x,y", 'q"q', "l\nb", " s", "é\\"], [True, 2 ** 70, -3], [Text(), float("nan")]):
            try:
                w.writerow(row)
            except Exception as e:
                print(type(e).__name__, e)
    except Exception as e:
        print(type(e).__name__, e)
    print(ascii(out.getvalue()))
for limit in (3, 0, 2 ** 70):
    csv.field_size_limit(limit)
    for lines in (["ab,cde,fghi"], ['"ab""cd"'], ["", "a"], ["a,\nb"], ["a\rb"], [5], ["a", b"b"]):
        try:
            print(list(csv.reader(lines)))
        except Exception as e:
            print(type(e).__name__, e)
