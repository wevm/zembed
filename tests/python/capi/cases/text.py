# Py_UNICODE_ISSPACE inline and in C, and a block a constructor allocated at load.
import _capi_test as t

text = "a \t\n\x0b\x0c\r\x1c\x1d\x1e\x1f\x85\xa0\u2028\u3000b_"
print(t.is_space(text))
print([hex(ord(c)) for c, space in zip(text, t.is_space(text)) if space])
print(t.is_space(""), t.is_space("é"))
# A block a constructor allocated as the extension loaded, grown and freed inside a call.
print(t.loaded_text(), t.loaded_text())
