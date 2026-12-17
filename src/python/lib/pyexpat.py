"""An incremental XML 1.0 parser with the interface of CPython's `pyexpat` module.

The parser follows Expat 2.8.4 as CPython 3.15 links it: the same events in the same order, the
same error codes, and the same line and column numbers. Input bytes become one UTF-8 buffer that a
hand-written scanner reads token by token, as Expat's tokenizer does. A token that the buffer ends
inside waits for the next call to `Parse`, and the final call reports it with Expat's error code.
Internal entities expand through an explicit stack of frames, so no function calls itself."""

import sys as _sys

EXPAT_VERSION = "expat_2.8.4"
version_info = (2, 8, 4)
native_encoding = "UTF-8"
features = [("sizeof(XML_Char)", 1), ("sizeof(XML_LChar)", 1), ("XML_DTD", 0),
            ("XML_CONTEXT_BYTES", 1024), ("XML_NS", 0), ("XML_BLAP_MAX_AMP", 100),
            ("XML_BLAP_ACT_THRES", 8388608), ("XML_GE", 0), ("XML_AT_MAX_AMP", 100),
            ("XML_AT_ACT_THRES", 67108864)]
XML_PARAM_ENTITY_PARSING_NEVER = 0
XML_PARAM_ENTITY_PARSING_UNLESS_STANDALONE = 1
XML_PARAM_ENTITY_PARSING_ALWAYS = 2

# Expat's messages, indexed by error code.
_MESSAGES = (None, "out of memory", "syntax error", "no element found",
             "not well-formed (invalid token)", "unclosed token", "partial character",
             "mismatched tag", "duplicate attribute", "junk after document element",
             "illegal parameter entity reference", "undefined entity",
             "recursive entity reference", "asynchronous entity",
             "reference to invalid character number", "reference to binary entity",
             "reference to external entity in attribute",
             "XML or text declaration not at start of entity", "unknown encoding",
             "encoding specified in XML declaration is incorrect", "unclosed CDATA section",
             "error in processing external entity reference", "document is not standalone",
             "unexpected parser state - please send a bug report",
             "entity declared in parameter entity",
             "requested feature requires XML_DTD support in Expat",
             "cannot change setting once parsing has begun", "unbound prefix",
             "must not undeclare prefix", "incomplete markup in parameter entity",
             "XML declaration not well-formed", "text declaration not well-formed",
             "illegal character(s) in public id", "parser suspended", "parser not suspended",
             "parsing aborted", "parsing finished", "cannot suspend in external parameter entity",
             "reserved prefix (xml) must not be undeclared or bound to another namespace name",
             "reserved prefix (xmlns) must not be declared or undeclared",
             "prefix must not be bound to one of the reserved namespace names",
             "invalid argument",
             "a successful prior call to function XML_GetBuffer is required",
             "limit on input amplification factor (from DTD and entities) breached",
             "parser not started")
# The names of `pyexpat.errors`, indexed by error code.
_ERROR_NAMES = (None, "NO_MEMORY", "SYNTAX", "NO_ELEMENTS", "INVALID_TOKEN", "UNCLOSED_TOKEN",
                "PARTIAL_CHAR", "TAG_MISMATCH", "DUPLICATE_ATTRIBUTE", "JUNK_AFTER_DOC_ELEMENT",
                "PARAM_ENTITY_REF", "UNDEFINED_ENTITY", "RECURSIVE_ENTITY_REF", "ASYNC_ENTITY",
                "BAD_CHAR_REF", "BINARY_ENTITY_REF", "ATTRIBUTE_EXTERNAL_ENTITY_REF",
                "MISPLACED_XML_PI", "UNKNOWN_ENCODING", "INCORRECT_ENCODING",
                "UNCLOSED_CDATA_SECTION", "EXTERNAL_ENTITY_HANDLING", "NOT_STANDALONE",
                "UNEXPECTED_STATE", "ENTITY_DECLARED_IN_PE", "FEATURE_REQUIRES_XML_DTD",
                "CANT_CHANGE_FEATURE_ONCE_PARSING", "UNBOUND_PREFIX", "UNDECLARING_PREFIX",
                "INCOMPLETE_PE", "XML_DECL", "TEXT_DECL", "PUBLICID", "SUSPENDED",
                "NOT_SUSPENDED", "ABORTED", "FINISHED", "SUSPEND_PE", "RESERVED_PREFIX_XML",
                "RESERVED_PREFIX_XMLNS", "RESERVED_NAMESPACE_URI", "INVALID_ARGUMENT",
                "NO_BUFFER", "AMPLIFICATION_LIMIT_BREACH", "NOT_STARTED")


class ExpatError(Exception):
    pass


ExpatError.__module__ = "xml.parsers.expat"
error = ExpatError


def ErrorString(code):
    """Returns Expat's message for an error code, or None for a code Expat does not define."""
    code = code.__index__()
    if 0 < code < len(_MESSAGES):
        return _MESSAGES[code]
    return None


def _submodule(name, doc):
    module = type(_sys)(name, doc)
    module.__package__ = ""
    _sys.modules[name] = module
    return module


errors = _submodule("pyexpat.errors", "Constants used to describe error conditions.")
errors.codes = {}
errors.messages = {}
for _code in range(1, len(_MESSAGES)):
    setattr(errors, "XML_ERROR_" + _ERROR_NAMES[_code], _MESSAGES[_code])
    errors.codes[_MESSAGES[_code]] = _code
    errors.messages[_code] = _MESSAGES[_code]
del _code
model = _submodule("pyexpat.model", "Constants used to interpret content model information.")
model.XML_CTYPE_EMPTY = 1
model.XML_CTYPE_ANY = 2
model.XML_CTYPE_MIXED = 3
model.XML_CTYPE_NAME = 4
model.XML_CTYPE_CHOICE = 5
model.XML_CTYPE_SEQ = 6
model.XML_CQUANT_NONE = 0
model.XML_CQUANT_OPT = 1
model.XML_CQUANT_REP = 2
model.XML_CQUANT_PLUS = 3

# Token codes, numbered as Expat's `xmltok.h` numbers them. A token that the end of the buffer
# might extend comes back negated.
_T_TRAILING_RSQB = -5
_T_NONE = -4
_T_TRAILING_CR = -3
_T_PARTIAL_CHAR = -2
_T_PARTIAL = -1
_T_INVALID = 0
_T_START_TAG_WITH_ATTS = 1
_T_START_TAG_NO_ATTS = 2
_T_EMPTY_ELEMENT_WITH_ATTS = 3
_T_EMPTY_ELEMENT_NO_ATTS = 4
_T_END_TAG = 5
_T_CDATA_SECT_OPEN = 8
_T_PI = 11
_T_XML_DECL = 12
_T_COMMENT = 13
_T_PROLOG_S = 15
_T_DECL_OPEN = 16
_T_DECL_CLOSE = 17
_T_NAME = 18
_T_NMTOKEN = 19
_T_POUND_NAME = 20
_T_OR = 21
_T_PERCENT = 22
_T_OPEN_PAREN = 23
_T_CLOSE_PAREN = 24
_T_OPEN_BRACKET = 25
_T_CLOSE_BRACKET = 26
_T_LITERAL = 27
_T_PARAM_ENTITY_REF = 28
_T_INSTANCE_START = 29
_T_NAME_QUESTION = 30
_T_NAME_ASTERISK = 31
_T_NAME_PLUS = 32
_T_COND_SECT_OPEN = 33
_T_COND_SECT_CLOSE = 34
_T_CLOSE_PAREN_QUESTION = 35
_T_CLOSE_PAREN_ASTERISK = 36
_T_CLOSE_PAREN_PLUS = 37
# The token of a name that a quantifier byte ends.
_NAME_SUFFIX = {43: _T_NAME_PLUS, 42: _T_NAME_ASTERISK, 63: _T_NAME_QUESTION}
# The content model quantifier that each token carries, in pyexpat's model numbering.
_QUANT = {_T_NAME_QUESTION: 1, _T_NAME_ASTERISK: 2, _T_NAME_PLUS: 3, _T_CLOSE_PAREN_QUESTION: 1,
          _T_CLOSE_PAREN_ASTERISK: 2, _T_CLOSE_PAREN_PLUS: 3}
_T_COMMA = 38
_T_PREFIXED_NAME = 41


def _name_classes():
    # Builds the byte classes for the scanner. 1 marks a name character, 2 a name start
    # character as well, 3 the lead byte of a multibyte UTF-8 character, and 0 anything else.
    out = bytearray(256)
    for i in range(256):
        if 65 <= i <= 90 or 97 <= i <= 122 or i == 95 or i == 58:
            out[i] = 2
        elif 48 <= i <= 57 or i == 46 or i == 45:
            out[i] = 1
        elif i >= 0xC0:
            out[i] = 3
    return bytes(out)


_NAMECLASS = _name_classes()
# The same classes in namespace mode, where a colon separates a prefix and is no name character.
_NAMECLASS_NS = bytes(0 if i == 58 else _NAMECLASS[i] for i in range(256))
# Maps each byte to 0 when it is a control character that XML forbids, and to 1 otherwise.
_CONTROLS = bytes(0 if (i < 32 and i not in (9, 10, 13)) else 1 for i in range(256))
_SPACE = b" \t\r\n"
_XML_NS = "http://www.w3.org/XML/1998/namespace"
_XMLNS_NS = "http://www.w3.org/2000/xmlns/"
_PREDEFINED = {b"lt": "<", b"gt": ">", b"amp": "&", b"quot": '"', b"apos": "'"}
_KNOWN_ENCODINGS = {"ISO-8859-1": "latin-1", "US-ASCII": "ascii", "UTF-8": "utf-8",
                    "UTF-16": "utf-16", "UTF-16BE": "utf-16-be", "UTF-16LE": "utf-16-le"}
# The characters a public identifier may contain.
_PUBID = frozenset(b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
                   b" \r\n-'()+,./:=?;!*#@$_%")
# The ASCII characters whose meaning an encoding map must keep, as Expat requires.
_ASCII_FIXED = frozenset(i for i in range(128)
                         if (i >= 32 or i in (9, 10, 13)) and chr(i) not in "$@\\^`{}~\x7f")
# Characters that RFC 3986 allows in a URI, which a namespace separator may also be.
_URI_CHARS = frozenset("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
                       "-._~:/?#[]@!$&'()*+,;=%")
_ATT_TYPES = ("CDATA", "ID", "IDREF", "IDREFS", "ENTITY", "ENTITIES", "NMTOKEN", "NMTOKENS")
_HANDLER_NAMES = (
    "StartElementHandler", "EndElementHandler", "ProcessingInstructionHandler",
    "CharacterDataHandler", "UnparsedEntityDeclHandler", "NotationDeclHandler",
    "StartNamespaceDeclHandler", "EndNamespaceDeclHandler", "CommentHandler",
    "StartCdataSectionHandler", "EndCdataSectionHandler", "DefaultHandler",
    "DefaultHandlerExpand", "NotStandaloneHandler", "ExternalEntityRefHandler",
    "StartDoctypeDeclHandler", "EndDoctypeDeclHandler", "EntityDeclHandler", "XmlDeclHandler",
    "ElementDeclHandler", "AttlistDeclHandler", "SkippedEntityHandler")
_MISSING = object()

# Expat's name characters outside ASCII, generated from Expat 2.8.4: each pair of numbers opens
# and closes a range of code points. Expat never accepts a character beyond U+FFFF in a name.
_NMSTRT_RANGES = (0xC0, 0xD7, 0xD8, 0xF7, 0xF8, 0x132, 0x134, 0x13F, 0x141, 0x149, 0x14A, 0x17F,
    0x180, 0x1C4, 0x1CD, 0x1F1, 0x1F4, 0x1F6, 0x1FA, 0x218, 0x250, 0x2A9, 0x2BB, 0x2C2, 0x386,
    0x387, 0x388, 0x38B, 0x38C, 0x38D, 0x38E, 0x3A2, 0x3A3, 0x3CF, 0x3D0, 0x3D7, 0x3DA, 0x3DB,
    0x3DC, 0x3DD, 0x3DE, 0x3DF, 0x3E0, 0x3E1, 0x3E2, 0x3F4, 0x401, 0x40D, 0x40E, 0x450, 0x451,
    0x45D, 0x45E, 0x482, 0x490, 0x4C5, 0x4C7, 0x4C9, 0x4CB, 0x4CD, 0x4D0, 0x4EC, 0x4EE, 0x4F6,
    0x4F8, 0x4FA, 0x531, 0x557, 0x559, 0x55A, 0x561, 0x587, 0x5D0, 0x5EB, 0x5F0, 0x5F3, 0x621,
    0x63B, 0x641, 0x64B, 0x671, 0x6B8, 0x6BA, 0x6BF, 0x6C0, 0x6CF, 0x6D0, 0x6D4, 0x6D5, 0x6D6,
    0x6E5, 0x6E7, 0x905, 0x93A, 0x93D, 0x93E, 0x958, 0x962, 0x985, 0x98D, 0x98F, 0x991, 0x993,
    0x9A9, 0x9AA, 0x9B1, 0x9B2, 0x9B3, 0x9B6, 0x9BA, 0x9DC, 0x9DE, 0x9DF, 0x9E2, 0x9F0, 0x9F2,
    0xA05, 0xA0B, 0xA0F, 0xA11, 0xA13, 0xA29, 0xA2A, 0xA31, 0xA32, 0xA34, 0xA35, 0xA37, 0xA38,
    0xA3A, 0xA59, 0xA5D, 0xA5E, 0xA5F, 0xA72, 0xA75, 0xA85, 0xA8C, 0xA8D, 0xA8E, 0xA8F, 0xA92,
    0xA93, 0xAA9, 0xAAA, 0xAB1, 0xAB2, 0xAB4, 0xAB5, 0xABA, 0xABD, 0xABE, 0xAE0, 0xAE1, 0xB05,
    0xB0D, 0xB0F, 0xB11, 0xB13, 0xB29, 0xB2A, 0xB31, 0xB32, 0xB34, 0xB36, 0xB3A, 0xB3D, 0xB3E,
    0xB5C, 0xB5E, 0xB5F, 0xB62, 0xB85, 0xB8B, 0xB8E, 0xB91, 0xB92, 0xB96, 0xB99, 0xB9B, 0xB9C,
    0xB9D, 0xB9E, 0xBA0, 0xBA3, 0xBA5, 0xBA8, 0xBAB, 0xBAE, 0xBB6, 0xBB7, 0xBBA, 0xC05, 0xC0D,
    0xC0E, 0xC11, 0xC12, 0xC29, 0xC2A, 0xC34, 0xC35, 0xC3A, 0xC60, 0xC62, 0xC85, 0xC8D, 0xC8E,
    0xC91, 0xC92, 0xCA9, 0xCAA, 0xCB4, 0xCB5, 0xCBA, 0xCDE, 0xCDF, 0xCE0, 0xCE2, 0xD05, 0xD0D,
    0xD0E, 0xD11, 0xD12, 0xD29, 0xD2A, 0xD3A, 0xD60, 0xD62, 0xE01, 0xE2F, 0xE30, 0xE31, 0xE32,
    0xE34, 0xE40, 0xE46, 0xE81, 0xE83, 0xE84, 0xE85, 0xE87, 0xE89, 0xE8A, 0xE8B, 0xE8D, 0xE8E,
    0xE94, 0xE98, 0xE99, 0xEA0, 0xEA1, 0xEA4, 0xEA5, 0xEA6, 0xEA7, 0xEA8, 0xEAA, 0xEAC, 0xEAD,
    0xEAF, 0xEB0, 0xEB1, 0xEB2, 0xEB4, 0xEBD, 0xEBE, 0xEC0, 0xEC5, 0xF40, 0xF48, 0xF49, 0xF6A,
    0x10A0, 0x10C6, 0x10D0, 0x10F7, 0x1100, 0x1101, 0x1102, 0x1104, 0x1105, 0x1108, 0x1109,
    0x110A, 0x110B, 0x110D, 0x110E, 0x1113, 0x113C, 0x113D, 0x113E, 0x113F, 0x1140, 0x1141,
    0x114C, 0x114D, 0x114E, 0x114F, 0x1150, 0x1151, 0x1154, 0x1156, 0x1159, 0x115A, 0x115F,
    0x1162, 0x1163, 0x1164, 0x1165, 0x1166, 0x1167, 0x1168, 0x1169, 0x116A, 0x116D, 0x116F,
    0x1172, 0x1174, 0x1175, 0x1176, 0x119E, 0x119F, 0x11A8, 0x11A9, 0x11AB, 0x11AC, 0x11AE,
    0x11B0, 0x11B7, 0x11B9, 0x11BA, 0x11BB, 0x11BC, 0x11C3, 0x11EB, 0x11EC, 0x11F0, 0x11F1,
    0x11F9, 0x11FA, 0x1E00, 0x1E9C, 0x1EA0, 0x1EFA, 0x1F00, 0x1F16, 0x1F18, 0x1F1E, 0x1F20,
    0x1F46, 0x1F48, 0x1F4E, 0x1F50, 0x1F58, 0x1F59, 0x1F5A, 0x1F5B, 0x1F5C, 0x1F5D, 0x1F5E,
    0x1F5F, 0x1F7E, 0x1F80, 0x1FB5, 0x1FB6, 0x1FBD, 0x1FBE, 0x1FBF, 0x1FC2, 0x1FC5, 0x1FC6,
    0x1FCD, 0x1FD0, 0x1FD4, 0x1FD6, 0x1FDC, 0x1FE0, 0x1FED, 0x1FF2, 0x1FF5, 0x1FF6, 0x1FFD,
    0x2126, 0x2127, 0x212A, 0x212C, 0x212E, 0x212F, 0x2180, 0x2183, 0x3007, 0x3008, 0x3021,
    0x302A, 0x3041, 0x3095, 0x30A1, 0x30FB, 0x3105, 0x312D, 0x4E00, 0x9FA6, 0xAC00, 0xD7A4)
_NAME_RANGES = (0xB7, 0xB8, 0xC0, 0xD7, 0xD8, 0xF7, 0xF8, 0x132, 0x134, 0x13F, 0x141, 0x149,
    0x14A, 0x17F, 0x180, 0x1C4, 0x1CD, 0x1F1, 0x1F4, 0x1F6, 0x1FA, 0x218, 0x250, 0x2A9, 0x2BB,
    0x2C2, 0x2D0, 0x2D2, 0x300, 0x346, 0x360, 0x362, 0x386, 0x38B, 0x38C, 0x38D, 0x38E, 0x3A2,
    0x3A3, 0x3CF, 0x3D0, 0x3D7, 0x3DA, 0x3DB, 0x3DC, 0x3DD, 0x3DE, 0x3DF, 0x3E0, 0x3E1, 0x3E2,
    0x3F4, 0x401, 0x40D, 0x40E, 0x450, 0x451, 0x45D, 0x45E, 0x482, 0x483, 0x487, 0x490, 0x4C5,
    0x4C7, 0x4C9, 0x4CB, 0x4CD, 0x4D0, 0x4EC, 0x4EE, 0x4F6, 0x4F8, 0x4FA, 0x531, 0x557, 0x559,
    0x55A, 0x561, 0x587, 0x591, 0x5A2, 0x5A3, 0x5BA, 0x5BB, 0x5BE, 0x5BF, 0x5C0, 0x5C1, 0x5C3,
    0x5C4, 0x5C5, 0x5D0, 0x5EB, 0x5F0, 0x5F3, 0x621, 0x63B, 0x640, 0x653, 0x660, 0x66A, 0x670,
    0x6B8, 0x6BA, 0x6BF, 0x6C0, 0x6CF, 0x6D0, 0x6D4, 0x6D5, 0x6E9, 0x6EA, 0x6EE, 0x6F0, 0x6FA,
    0x901, 0x904, 0x905, 0x93A, 0x93C, 0x94E, 0x951, 0x955, 0x958, 0x964, 0x966, 0x970, 0x981,
    0x984, 0x985, 0x98D, 0x98F, 0x991, 0x993, 0x9A9, 0x9AA, 0x9B1, 0x9B2, 0x9B3, 0x9B6, 0x9BA,
    0x9BC, 0x9BD, 0x9BE, 0x9C5, 0x9C7, 0x9C9, 0x9CB, 0x9CE, 0x9D7, 0x9D8, 0x9DC, 0x9DE, 0x9DF,
    0x9E4, 0x9E6, 0x9F2, 0xA02, 0xA03, 0xA05, 0xA0B, 0xA0F, 0xA11, 0xA13, 0xA29, 0xA2A, 0xA31,
    0xA32, 0xA34, 0xA35, 0xA37, 0xA38, 0xA3A, 0xA3C, 0xA3D, 0xA3E, 0xA43, 0xA47, 0xA49, 0xA4B,
    0xA4E, 0xA59, 0xA5D, 0xA5E, 0xA5F, 0xA66, 0xA75, 0xA81, 0xA84, 0xA85, 0xA8C, 0xA8D, 0xA8E,
    0xA8F, 0xA92, 0xA93, 0xAA9, 0xAAA, 0xAB1, 0xAB2, 0xAB4, 0xAB5, 0xABA, 0xABC, 0xAC6, 0xAC7,
    0xACA, 0xACB, 0xACE, 0xAE0, 0xAE1, 0xAE6, 0xAF0, 0xB01, 0xB04, 0xB05, 0xB0D, 0xB0F, 0xB11,
    0xB13, 0xB29, 0xB2A, 0xB31, 0xB32, 0xB34, 0xB36, 0xB3A, 0xB3C, 0xB44, 0xB47, 0xB49, 0xB4B,
    0xB4E, 0xB56, 0xB58, 0xB5C, 0xB5E, 0xB5F, 0xB62, 0xB66, 0xB70, 0xB82, 0xB84, 0xB85, 0xB8B,
    0xB8E, 0xB91, 0xB92, 0xB96, 0xB99, 0xB9B, 0xB9C, 0xB9D, 0xB9E, 0xBA0, 0xBA3, 0xBA5, 0xBA8,
    0xBAB, 0xBAE, 0xBB6, 0xBB7, 0xBBA, 0xBBE, 0xBC3, 0xBC6, 0xBC9, 0xBCA, 0xBCE, 0xBD7, 0xBD8,
    0xBE7, 0xBF0, 0xC01, 0xC04, 0xC05, 0xC0D, 0xC0E, 0xC11, 0xC12, 0xC29, 0xC2A, 0xC34, 0xC35,
    0xC3A, 0xC3E, 0xC45, 0xC46, 0xC49, 0xC4A, 0xC4E, 0xC55, 0xC57, 0xC60, 0xC62, 0xC66, 0xC70,
    0xC82, 0xC84, 0xC85, 0xC8D, 0xC8E, 0xC91, 0xC92, 0xCA9, 0xCAA, 0xCB4, 0xCB5, 0xCBA, 0xCBE,
    0xCC5, 0xCC6, 0xCC9, 0xCCA, 0xCCE, 0xCD5, 0xCD7, 0xCDE, 0xCDF, 0xCE0, 0xCE2, 0xCE6, 0xCF0,
    0xD02, 0xD04, 0xD05, 0xD0D, 0xD0E, 0xD11, 0xD12, 0xD29, 0xD2A, 0xD3A, 0xD3E, 0xD44, 0xD46,
    0xD49, 0xD4A, 0xD4E, 0xD57, 0xD58, 0xD60, 0xD62, 0xD66, 0xD70, 0xE01, 0xE2F, 0xE30, 0xE3B,
    0xE40, 0xE4F, 0xE50, 0xE5A, 0xE81, 0xE83, 0xE84, 0xE85, 0xE87, 0xE89, 0xE8A, 0xE8B, 0xE8D,
    0xE8E, 0xE94, 0xE98, 0xE99, 0xEA0, 0xEA1, 0xEA4, 0xEA5, 0xEA6, 0xEA7, 0xEA8, 0xEAA, 0xEAC,
    0xEAD, 0xEAF, 0xEB0, 0xEBA, 0xEBB, 0xEBE, 0xEC0, 0xEC5, 0xEC6, 0xEC7, 0xEC8, 0xECE, 0xED0,
    0xEDA, 0xF18, 0xF1A, 0xF20, 0xF2A, 0xF35, 0xF36, 0xF37, 0xF38, 0xF39, 0xF3A, 0xF3E, 0xF48,
    0xF49, 0xF6A, 0xF71, 0xF85, 0xF86, 0xF8C, 0xF90, 0xF96, 0xF97, 0xF98, 0xF99, 0xFAE, 0xFB1,
    0xFB8, 0xFB9, 0xFBA, 0x10A0, 0x10C6, 0x10D0, 0x10F7, 0x1100, 0x1101, 0x1102, 0x1104, 0x1105,
    0x1108, 0x1109, 0x110A, 0x110B, 0x110D, 0x110E, 0x1113, 0x113C, 0x113D, 0x113E, 0x113F,
    0x1140, 0x1141, 0x114C, 0x114D, 0x114E, 0x114F, 0x1150, 0x1151, 0x1154, 0x1156, 0x1159,
    0x115A, 0x115F, 0x1162, 0x1163, 0x1164, 0x1165, 0x1166, 0x1167, 0x1168, 0x1169, 0x116A,
    0x116D, 0x116F, 0x1172, 0x1174, 0x1175, 0x1176, 0x119E, 0x119F, 0x11A8, 0x11A9, 0x11AB,
    0x11AC, 0x11AE, 0x11B0, 0x11B7, 0x11B9, 0x11BA, 0x11BB, 0x11BC, 0x11C3, 0x11EB, 0x11EC,
    0x11F0, 0x11F1, 0x11F9, 0x11FA, 0x1E00, 0x1E9C, 0x1EA0, 0x1EFA, 0x1F00, 0x1F16, 0x1F18,
    0x1F1E, 0x1F20, 0x1F46, 0x1F48, 0x1F4E, 0x1F50, 0x1F58, 0x1F59, 0x1F5A, 0x1F5B, 0x1F5C,
    0x1F5D, 0x1F5E, 0x1F5F, 0x1F7E, 0x1F80, 0x1FB5, 0x1FB6, 0x1FBD, 0x1FBE, 0x1FBF, 0x1FC2,
    0x1FC5, 0x1FC6, 0x1FCD, 0x1FD0, 0x1FD4, 0x1FD6, 0x1FDC, 0x1FE0, 0x1FED, 0x1FF2, 0x1FF5,
    0x1FF6, 0x1FFD, 0x20D0, 0x20DD, 0x20E1, 0x20E2, 0x2126, 0x2127, 0x212A, 0x212C, 0x212E,
    0x212F, 0x2180, 0x2183, 0x3005, 0x3006, 0x3007, 0x3008, 0x3021, 0x3030, 0x3031, 0x3036,
    0x3041, 0x3095, 0x3099, 0x309B, 0x309D, 0x309F, 0x30A1, 0x30FB, 0x30FC, 0x30FF, 0x3105,
    0x312D, 0x4E00, 0x9FA6, 0xAC00, 0xD7A4)


def _in_ranges(c, ranges):
    lo = 0
    hi = len(ranges)
    while lo < hi:
        mid = (lo + hi) >> 1
        if ranges[mid] <= c:
            lo = mid + 1
        else:
            hi = mid
    return lo & 1


def _start_len(buf, i, cls):
    # Returns the length of the name start character at `i`, or 0 if it starts no name.
    b = buf[i]
    t = cls[b]
    if t == 2:
        return 1
    if t != 3 or b >= 0xF0:
        return 0
    n = 2 if b < 0xE0 else 3
    if _in_ranges(ord(buf[i:i + n].decode("utf-8")), _NMSTRT_RANGES):
        return n
    return 0


def _name_end(buf, i, stop, cls):
    # Returns the index of the first byte at or after `i` that continues no name.
    while i < stop:
        b = buf[i]
        t = cls[b]
        if t == 1 or t == 2:
            i += 1
            continue
        if t != 3 or b >= 0xF0:
            return i
        n = 2 if b < 0xE0 else 3
        if not _in_ranges(ord(buf[i:i + n].decode("utf-8")), _NAME_RANGES):
            return i
        i += n
    return i


def _utf8_prefix(data, i):
    # Reports whether `data[i:]` is a UTF-8 sequence cut short by the end of the data.
    # Expat waits for the rest of a character by its lead byte alone.
    b = data[i]
    if 0xC0 <= b <= 0xDF:
        need = 2
    elif 0xE0 <= b <= 0xEF:
        need = 3
    elif 0xF0 <= b <= 0xF4:
        need = 4
    else:
        return False
    return len(data) - i < need


def _unit(data, i, codec):
    # Returns the UTF-16 code unit at byte `i`.
    if codec == "utf-16-be":
        return data[i] << 8 | data[i + 1]
    return data[i + 1] << 8 | data[i]


def _chars(data):
    # Counts the characters in UTF-8 bytes.
    return len(data.decode("utf-8", "replace"))


def _newlines(text):
    if "\r" in text:
        return text.replace("\r\n", "\n").replace("\r", "\n")
    return text


def _char_ref(text):
    # Returns the code point of a character reference, or -1 if XML forbids it.
    if text[2] == 120:
        n = int(text[3:-1].decode("ascii"), 16)
    else:
        n = int(text[2:-1].decode("ascii"))
    if n >= 0x110000 or 0xD800 <= n <= 0xDFFF or n == 0xFFFE or n == 0xFFFF:
        return -1
    if n < 32 and n not in (9, 10, 13):
        return -1
    return n


def _public_id(text):
    # Collapses the white space of a public identifier as Expat does.
    return " ".join(text.split())




class _XErr(Exception):
    # An Expat error code with its offset in the buffer that the scanner reads.
    def __init__(self, code, pos):
        Exception.__init__(self, code)
        self.code = code
        self.pos = pos


class _Entity:
    __slots__ = ("name", "value", "data", "system", "public", "base", "notation", "is_param",
                 "internal", "open")

    def __init__(self, name, is_param, internal):
        self.name = name
        self.value = None
        self.data = None
        self.system = None
        self.public = None
        self.base = None
        self.notation = None
        self.is_param = is_param
        self.internal = internal
        self.open = False


class _Dtd:
    # The declarations a document and its external entities share.
    def __init__(self):
        self.general = {}
        self.param = {}
        self.atts = {}
        self.standalone = False
        self.has_param_refs = False
        self.keep = True
        self.param_read = False

    def copy(self):
        dtd = _Dtd()
        dtd.general = dict(self.general)
        dtd.param = self.param
        dtd.atts = self.atts
        dtd.standalone = self.standalone
        dtd.has_param_refs = self.has_param_refs
        dtd.keep = self.keep
        return dtd


class xmlparser:
    """XML parser"""

    __slots__ = ("_p",)

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create 'pyexpat.xmlparser' instances")

    def Parse(self, data, isfinal=False, /):
        """Parse XML data. `isfinal` should be true at end of input."""
        return self._p.parse(data, isfinal)

    def ParseFile(self, file, /):
        """Parse XML data from a file-like object."""
        return self._p.parse_file(file)

    def SetBase(self, base, /):
        """Set the base URL for the parser."""
        if not isinstance(base, str):
            raise TypeError("SetBase() argument must be str, not %s" % type(base).__name__)
        self._p.base = base

    def GetBase(self):
        """Return base URL string for the parser."""
        return self._p.base

    def GetInputContext(self):
        """Return the untranslated text of the input that caused the current event."""
        return self._p.input_context()

    def ExternalEntityParserCreate(self, context, encoding=None, /):
        """Create a parser for parsing an external entity based on the information passed."""
        if context is not None and not isinstance(context, str):
            raise TypeError("ExternalEntityParserCreate() argument 1 must be str or None, not %s"
                            % type(context).__name__)
        if encoding is not None and not isinstance(encoding, str):
            raise TypeError("ExternalEntityParserCreate() argument 2 must be str, not %s"
                            % type(encoding).__name__)
        child = object.__new__(XMLParserType)
        child._p = self._p.external(context, encoding)
        return child

    def SetParamEntityParsing(self, flag, /):
        """Controls parsing of parameter entities (including the external DTD subset)."""
        return self._p.set_param_entity_parsing(flag.__index__())

    def UseForeignDTD(self, flag=True, /):
        """Allows the application to provide an artificial external subset if one is not
        specified as part of the document instance."""
        self._p.use_foreign_dtd(bool(flag))

    def GetReparseDeferralEnabled(self):
        """Retrieve reparse deferral enabled status, always returns false with Expat < 2.6.0."""
        return self._p.deferral

    def SetReparseDeferralEnabled(self, enabled, /):
        """Enable/Disable reparse deferral enabled status of the parser."""
        self._p.deferral = bool(enabled)

    def SetBillionLaughsAttackProtectionActivationThreshold(self, threshold, /):
        """Sets the number of output bytes needed to activate protection against billion
        laughs attacks."""
        if not isinstance(threshold, int):
            raise TypeError("'%s' object cannot be interpreted as an integer"
                            % type(threshold).__name__)
        if threshold < 0:
            raise ValueError("Cannot convert negative int")
        if threshold >= 1 << 64:
            raise OverflowError("Python int too large for C unsigned long long")
        self._p.root_check()
        self._p.amp_threshold = threshold

    def SetBillionLaughsAttackProtectionMaximumAmplification(self, max_factor, /):
        """Sets the maximum tolerated amplification factor for protection against billion
        laughs attacks."""
        if isinstance(max_factor, str) or not hasattr(type(max_factor), "__float__") and \
                not hasattr(type(max_factor), "__index__"):
            raise TypeError("must be real number, not %s" % type(max_factor).__name__)
        max_factor = float(max_factor)
        self._p.root_check()
        if not max_factor >= 1.0:
            raise ExpatError("'max_factor' must be at least 1.0")
        self._p.amp_max = max_factor


def _handler_property(name):
    def get(self):
        return getattr(self._p, name)

    def set(self, value):
        self._p.set_handler(name, value)

    def delete(self):
        raise RuntimeError("Cannot delete attribute")
    return property(get, set, delete)


def _flag_property(name):
    def get(self):
        return getattr(self._p, name)

    def set(self, value):
        setattr(self._p, name, bool(value))

    def delete(self):
        raise RuntimeError("Cannot delete attribute")
    return property(get, set, delete)


def _buffer_text_get(self):
    return self._p.cbuf is not None


def _buffer_text_set(self, value):
    self._p.set_buffer_text(bool(value))


def _buffer_size_set(self, value):
    self._p.set_buffer_size(value)


def _no_delete(self):
    raise RuntimeError("Cannot delete attribute")


for _name in _HANDLER_NAMES:
    setattr(xmlparser, _name, _handler_property(_name))
for _name in ("ordered_attributes", "specified_attributes", "namespace_prefixes"):
    setattr(xmlparser, _name, _flag_property(_name))
del _name
xmlparser.buffer_text = property(_buffer_text_get, _buffer_text_set, _no_delete)
xmlparser.buffer_size = property(lambda self: self._p.bufsize, _buffer_size_set, _no_delete)
xmlparser.buffer_used = property(lambda self: self._p.used)
xmlparser.intern = property(lambda self: self._p.intern)
xmlparser.ErrorCode = property(lambda self: self._p.errcode)
xmlparser.ErrorLineNumber = property(lambda self: self._p.linecol()[0])
xmlparser.ErrorColumnNumber = property(lambda self: self._p.linecol()[1])
xmlparser.ErrorByteIndex = property(lambda self: self._p.byte_index())
xmlparser.CurrentLineNumber = property(lambda self: self._p.linecol()[0])
xmlparser.CurrentColumnNumber = property(lambda self: self._p.linecol()[1])
xmlparser.CurrentByteIndex = property(lambda self: self._p.byte_index())
xmlparser.__module__ = "pyexpat"
XMLParserType = xmlparser
del xmlparser


def ParserCreate(encoding=None, namespace_separator=None, intern=_MISSING):
    """Return a new XML parser object."""
    if encoding is not None and not isinstance(encoding, str):
        raise TypeError("ParserCreate() argument 'encoding' must be str or None, not %s"
                        % type(encoding).__name__)
    if namespace_separator is not None:
        if not isinstance(namespace_separator, str):
            raise TypeError("ParserCreate() argument 'namespace_separator' must be str or "
                            "None, not %s" % type(namespace_separator).__name__)
        if len(namespace_separator) > 1:
            raise ValueError("namespace_separator must be at most one character, omitted, "
                             "or None")
    if intern is _MISSING:
        intern = {}
    elif intern is not None and not isinstance(intern, dict):
        raise TypeError("intern must be a dictionary")
    parser = object.__new__(XMLParserType)
    parser._p = _Parser(encoding, namespace_separator, intern, None)
    return parser


# The offset that stands for no invalid byte in the buffer.
_NO_BAD = 1 << 62


class _Parser:
    # The state of one parser: its handlers, its input buffer, and its place in the document.

    def __init__(self, encoding, sep, intern, parent):
        for name in _HANDLER_NAMES:
            setattr(self, name, None)
        self.intern = intern
        self.ordered_attributes = False
        self.specified_attributes = False
        self.namespace_prefixes = False
        self.cbuf = None
        self.used = 0
        self.bufsize = 8192
        self.base = None
        self.deferral = True
        self.amp_threshold = 8388608
        self.amp_max = 100.0
        self.errcode = 0
        self._parent = parent
        self._ns = sep is not None
        self._sep = sep if sep is not None else ""
        self._cls = _NAMECLASS_NS if self._ns else _NAMECLASS
        # The handler that Expat's single default slot holds, and whether it expands entities.
        self._dslot = None
        self._expand = True
        # Whether Expat's character data slot holds a handler, which may be a no-op.
        self._cd_c = False
        self._dtd = _Dtd()
        self._nsmap = {"xml": [_XML_NS]} if self._ns else {}
        self._tags = []
        self._in_cdata = False
        self._st = 0
        self._ext = False
        self._rs = 0
        self._top = _RS_IS
        self._doc_entity = True
        self._include = 0
        self._pe_parsing = 0
        self._foreign = False
        self._dt_name = None
        self._dt_sys = None
        self._dt_pub = None
        self._decl_ent = None
        self._decl_not_name = None
        self._decl_not_pub = None
        self._decl_el = None
        self._decl_att = None
        self._decl_att_type = None
        self._decl_att_cdata = False
        self._decl_att_id = False
        self._in_eldecl = False
        self._model = None
        self._connectors = []
        self._level = 0
        self._role_none = 0
        self._indirect = 0
        # Input: the protocol encoding, the codec, and the bytes not yet in the buffer.
        self._proto = encoding
        self._codec = None
        self._kind = -1
        self._conv = False
        self._raw = b""
        self._pend = None
        self._held = b""
        self._sniff = 0
        self._last = b""
        self._raw_in = 0
        self._had = 0
        # The UTF-8 buffer, the scan position, and the first invalid byte in it.
        self.buf = b""
        self._pos = 0
        self._bad = _NO_BAD
        self._pchar = -1
        self._tail = _NO_BAD
        self._odd = False
        self._consumed = 0
        self._exc = None
        self._evfix = -1
        self._bstart = 0
        self._blim = 0
        self._req = 0
        self._base = 0
        self._ob = 0
        self._bl = 1
        self._bc = 0
        self._cl = 1
        self._cc = 0
        self._co = 0
        self._ev = None
        self._started = False
        self._final = False
        self._parsing = False
        self._finished = False
        self._err = 0

    def set_handler(self, name, value):
        if name == "CharacterDataHandler":
            self._flush()
            if value is not None:
                self._cd_c = True
            elif not self._parsing:
                self._cd_c = False
        elif name == "DefaultHandler":
            self._dslot = name if value is not None else None
            self._expand = False
        elif name == "DefaultHandlerExpand":
            self._dslot = name if value is not None else None
            self._expand = True
        setattr(self, name, value)

    def set_buffer_text(self, on):
        if on:
            if self.cbuf is None:
                self.cbuf = []
                self.used = 0
        elif self.cbuf is not None:
            self._flush()
            self.cbuf = None

    def set_buffer_size(self, value):
        if not isinstance(value, int):
            raise TypeError("buffer_size must be an integer")
        if value <= 0:
            raise ValueError("buffer_size must be greater than zero")
        if value == self.bufsize:
            return
        if value >= 1 << 63:
            raise OverflowError("Python int too large to convert to C long")
        if value > 2147483647:
            raise ValueError("buffer_size must not be greater than 2147483647")
        if self.cbuf is not None and self.used:
            self._flush()
        self.cbuf = []
        self.used = 0
        self.bufsize = value

    def set_param_entity_parsing(self, flag):
        if self._parsing:
            return 0
        self._pe_parsing = flag
        return 1

    def use_foreign_dtd(self, flag):
        if self._parsing:
            self.errcode = 26
            raise self._error(26)
        self._foreign = flag

    def root_check(self):
        if self._parent is not None:
            raise ExpatError("parser must be a root parser")

    def input_context(self):
        if not self._parsing or self._ev is None:
            return None
        return self.buf[self._ev - self._base:]

    def external(self, context, encoding):
        child = _Parser(encoding, self._sep if self._ns else None, self.intern, self)
        for name in _HANDLER_NAMES:
            setattr(child, name, getattr(self, name))
        child._dslot = self._dslot
        child._expand = self._expand
        child._cd_c = self._cd_c
        child.bufsize = self.bufsize
        child.cbuf = [] if self.cbuf is not None else None
        child.ordered_attributes = self.ordered_attributes
        child.specified_attributes = self.specified_attributes
        child.namespace_prefixes = self.namespace_prefixes
        child.deferral = self.deferral
        child.base = self.base
        child._pe_parsing = self._pe_parsing
        if context is None:
            child._dtd = self._dtd
            child._st = 4
            child._rs = _RS_EX0
            child._top = _RS_EX1
            child._doc_entity = False
        else:
            child._dtd = self._dtd.copy()
            child._st = 3
            child._ext = True
            for item in context.split("\f"):
                k = item.find("=")
                if k >= 0 and child._ns:
                    prefix = item[:k] if k else None
                    child._nsmap.setdefault(prefix, []).append(item[k + 1:] or None)
        return child

    def _intern(self, s):
        d = self.intern
        if d is None or s is None:
            return s
        return d.setdefault(s, s)

    def _flush(self):
        if not self.used or self._exc is not None:
            return
        data = b"".join(self.cbuf)
        self.cbuf = []
        self.used = 0
        h = self.CharacterDataHandler
        if h is not None:
            h(data.decode("utf-8"))

    def _rc(self, rv, event):
        # Converts a handler's return value to an integer. A bad value becomes the pending
        # exception, which later handlers skip and the parse call raises, as pyexpat does.
        if isinstance(rv, int):
            return rv
        try:
            return type(rv).__index__(rv)
        except (AttributeError, TypeError):
            e = TypeError("'%s' object cannot be interpreted as an integer" % type(rv).__name__)
            e.add_note("invalid '%s' event handler return value" % event)
            self._exc = e
            return -1

    def _chardata(self, data):
        if self._exc is not None:
            return
        if self.cbuf is None:
            h = self.CharacterDataHandler
            if h is not None:
                h(data.decode("utf-8"))
            return
        n = len(data)
        if self.used + n > self.bufsize:
            self._flush()
            h = self.CharacterDataHandler
            if h is None:
                return
            if self.cbuf is None:
                h(data.decode("utf-8"))
                return
        if n > self.bufsize:
            h = self.CharacterDataHandler
            if h is not None:
                h(data.decode("utf-8"))
            self.used = 0
        else:
            self.cbuf.append(data)
            self.used += n

    def _text(self, data, doc):
        # Delivers character data, in pieces of 1024 bytes when it came through a converter.
        if doc and self._conv and len(data) > 1024:
            ev = self._ev
            for piece in self._pieces(data):
                self._ev = ev
                ev += len(piece)
                if self._cd_c:
                    self._chardata(piece)
                elif self._dslot is not None:
                    self._default(piece)
            return
        if self._cd_c:
            self._chardata(data)
        elif self._dslot is not None:
            self._default(data)

    def _pieces(self, data):
        out = []
        i = 0
        n = len(data)
        while i < n:
            j = i + 1024
            if j >= n:
                j = n
            else:
                while data[j] & 0xC0 == 0x80:
                    j -= 1
            out.append(data[i:j])
            i = j
        return out

    def _default(self, data):
        if self._exc is not None:
            return
        name = self._dslot
        if self.used:
            self._flush()
        h = getattr(self, name)
        if h is not None:
            h(data.decode("utf-8"))

    def _report_default(self, data, doc):
        if doc and self._conv and len(data) > 1024:
            ev = self._ev
            for piece in self._pieces(data):
                self._ev = ev
                ev += len(piece)
                self._default(piece)
        else:
            self._default(data)

    def _cb(self, name, args):
        if self._exc is not None:
            return 0
        if self.used:
            self._flush()
        h = getattr(self, name)
        if h is None:
            return 0
        return h(*args)

    def _error(self, code):
        line, col = self.linecol()
        e = ExpatError("%s: line %d, column %d" % (_MESSAGES[code], line, col))
        e.code = code
        e.offset = col
        e.lineno = line
        return e

    def linecol(self):
        ev = self._ev
        if ev is None:
            return (1, 0)
        rel = ev - self._base
        if rel < self._co:
            self._co = 0
            self._cl = self._bl
            self._cc = self._bc
        if rel > self._co:
            seg = self.buf[self._co:rel]
            nl = seg.count(b"\n")
            cr = seg.count(b"\r")
            if nl or cr:
                breaks = nl + cr - seg.count(b"\r\n")
                k = max(seg.rfind(b"\n"), seg.rfind(b"\r"))
                self._cl += breaks
                self._cc = _chars(seg[k + 1:])
            else:
                self._cc += _chars(seg)
            self._co = rel
        return (self._cl, self._cc)

    def byte_index(self):
        if self._ev is None:
            return -1
        return self._orig(self._ev - self._base)

    def _orig(self, rel):
        # Returns the offset in the input bytes of an offset in the UTF-8 buffer.
        if self._kind <= 0:
            return self._ob + rel
        seg = self.buf[:rel]
        n = _chars(seg)
        if self._kind == 1:
            return self._ob + n
        four = 0
        for b in (b"\xf0", b"\xf1", b"\xf2", b"\xf3", b"\xf4"):
            four += seg.count(b)
        return self._ob + 2 * n + 2 * four

    def parse(self, data, isfinal):
        if self._parsing:
            raise RuntimeError("cannot call Parse() from within a handler")
        if isinstance(data, str):
            data = data.encode("utf-8")
            if not self._started:
                self._proto = "utf-8"
        elif isinstance(data, (bytes, bytearray, memoryview)):
            data = bytes(data)
        else:
            raise TypeError("a bytes-like object is required, not '%s'" % type(data).__name__)
        return self._run(data, bool(isfinal))

    def parse_file(self, file):
        if self._parsing:
            raise RuntimeError("cannot call ParseFile() from within a handler")
        try:
            read = file.read
        except AttributeError:
            raise TypeError("argument must have 'read' attribute") from None
        while True:
            data = read(2048)
            if isinstance(data, bytearray):
                data = bytes(data)
            elif not isinstance(data, bytes):
                raise TypeError("read() did not return a bytes object (type=%s)"
                                % type(data).__name__)
            if len(data) > 2048:
                raise ValueError("read() returned too much data: 2048 bytes requested, %d "
                                 "returned" % len(data))
            self._run(data, not data, 2048)
            if not data:
                return 1

    def _reserve(self, n):
        # Mirrors the buffer that Expat's XML_GetBuffer keeps, in input bytes, since reparse
        # deferral depends on its free space. The buffer keeps up to 1,024 parsed bytes.
        size = self._blim
        ptr = self._consumed - self._bstart
        end = self._raw_in - self._bstart
        self._req = n
        if size and n <= size - end:
            return
        keep = min(ptr, 1024)
        needed = n + end - ptr + keep
        if size and needed <= size:
            self._bstart += ptr - keep
            return
        size = (size or 1024) * 2
        while size < needed:
            size *= 2
        self._blim = size
        self._bstart = self._consumed - keep

    def _run(self, data, final, req=-1):
        if self._err:
            raise self._error(self._err)
        if self._finished:
            self.errcode = 36
            raise self._error(36)
        self._started = True
        if self._st == 4:
            self._dtd.param_read = True
        self._final = final
        self._parsing = True
        try:
            self._reserve(len(data) if req < 0 else req)
            self._input(data, final)
            have = self._raw_in - self._consumed
            ptr = self._consumed - self._bstart
            free = ptr - min(ptr, 1024) + self._blim - (self._raw_in - self._bstart)
            if final or not self.deferral or have >= 2 * self._had or self._req > free:
                self._process()
                self._ev = self._base + self._pos if self._evfix < 0 else self._evfix
                done = self._orig(self._pos)
                self._had = have if done == self._consumed else 0
                self._consumed = done
            if final:
                self._finished = True
            else:
                self._trim()
            if self.used and self._exc is None:
                self._flush()
        except _XErr as e:
            self._ev = e.pos
            self._err = e.code
            self.errcode = e.code
            exc = self._exc
            if exc is not None:
                self._exc = None
                raise exc from None
            raise self._error(e.code) from None
        except BaseException:
            self._finished = True
            for name in _HANDLER_NAMES:
                setattr(self, name, None)
            self._dslot = None
            self._cd_c = False
            raise
        finally:
            self._parsing = False
        exc = self._exc
        if exc is not None:
            self._exc = None
            raise exc
        return 1

    def _trim(self):
        k = self._pos
        if not k:
            return
        ev = self._ev
        self._ev = self._base + k
        line, col = self.linecol()
        self._bl = self._cl
        self._bc = self._cc
        self._ob = self._orig(k)
        self.buf = self.buf[k:]
        self._base += k
        self._pos = 0
        if self._bad != _NO_BAD:
            self._bad -= k
        if self._pchar >= 0:
            self._pchar -= k
        if self._tail != _NO_BAD:
            self._tail -= k
        self._co = 0
        self._ev = ev

    def _input(self, data, final):
        self._raw_in += len(data)
        if self._kind < 0:
            self._raw += data
            if not self._detect(final):
                return
            data = self._raw
            self._raw = b""
        elif self._pend is not None:
            self._pend += data
            return
        if self._sniff == 2:
            # The first six bytes decide whether an XML declaration opens the input.
            head = self._last + data
            if len(head) < 6 and b"<?xml"[:len(head)] == head[:5] and not final:
                self._last = head
                self._append(data, final)
                return
            self._last = b""
            self._sniff = 1 if head[:5] == b"<?xml" and len(head) > 5 and head[5] in _SPACE \
                else 0
        if self._sniff:
            # The bytes up to the end of the XML declaration enter the buffer at once. The rest
            # waits until the declaration names its encoding.
            last = self._last
            k = (last + data).find(b"?>")
            if k < 0:
                self._last = (last + data)[-1:]
            else:
                k += 2 - len(last)
                self._sniff = 0
                self._pend = data[k:]
                data = data[:k]
        self._append(data, final)

    def _detect(self, final):
        # Chooses the input encoding from the first bytes as Expat's `initScan` does.
        raw = self._raw
        n = len(raw)
        proto = self._proto
        up = proto.upper() if proto is not None else "UTF-8"
        if up not in _KNOWN_ENCODINGS:
            self._unknown_encoding(proto, 0)
            return True
        if n < 2 and not final:
            if n == 0 or raw[0] in (0xFE, 0xFF, 0xEF, 0x00, 0x3C):
                return False
        if n == 1 and raw[0] in (0xFE, 0xFF, 0xEF, 0x00):
            # Expat cannot choose an encoding from this one byte and reports a cut token.
            if raw[0] == 0 or up != "ISO-8859-1" or self._st != 3:
                raise _XErr(5, 0)
        codec = _KNOWN_ENCODINGS[up]
        if codec == "utf-16":
            codec = "utf-16-be"
        bom = 0
        if n >= 2:
            b0 = raw[0]
            b1 = raw[1]
            if b0 == 0xFE and b1 == 0xFF:
                codec = "utf-16-be"
                bom = 2
            elif b0 == 0xFF and b1 == 0xFE:
                codec = "utf-16-le"
                bom = 2
            elif b0 == 0xEF and b1 == 0xBB:
                if n < 3 and not final:
                    return False
                if n >= 3 and raw[2] == 0xBF:
                    codec = "utf-8"
                    bom = 3
            elif b0 == 0x3C and b1 == 0:
                codec = "utf-16-le"
            elif b0 == 0:
                codec = "utf-16-be"
            elif b1 == 0:
                codec = "utf-16-le"
        if proto is None and not codec.startswith("utf-16"):
            self._sniff = 2
        self._set_codec(codec)
        self._raw = raw[bom:]
        self._ob = bom
        if bom:
            self._bc = self._cc = 1
        return True

    def _set_codec(self, codec):
        self._codec = codec
        if codec == "utf-8":
            self._kind = 0
        elif codec.startswith("utf-16"):
            self._kind = 2
        else:
            self._kind = 1
        self._conv = self._kind != 0

    def _unknown_encoding(self, name, pos):
        # Builds the byte map of an encoding Expat does not know, as CPython's handler does.
        table = bytes(range(256)).decode(name, "replace")
        if len(table) != 256:
            raise ValueError("multi-byte encodings are not supported")
        for i in range(256):
            c = ord(table[i])
            if i < 128 and i in _ASCII_FIXED and c != i:
                raise _XErr(18, pos)
            if c == 0xFFFD:
                continue
            if c < 128 and c in _ASCII_FIXED and c != i:
                raise _XErr(18, pos)
        if self._kind < 0:
            self._ob = 0
        self._set_codec(name)

    def _switch_encoding(self, name, pos):
        # Applies the encoding that the XML declaration names, as Expat's processXmlDecl does.
        if self._proto is not None:
            return
        codec = _KNOWN_ENCODINGS.get(name.upper())
        if codec is not None:
            if self._kind == 2:
                if codec == "utf-16" or codec == self._codec:
                    return
                raise _XErr(19, pos)
            if codec.startswith("utf-16"):
                raise _XErr(19, pos)
            self._set_codec(codec)
            return
        self._unknown_encoding(name, pos)

    def _append(self, data, final):
        # Converts input bytes to UTF-8, appends them to the buffer, and finds the first
        # character that XML forbids. A character cut at the end stays visible past `_tail`
        # until more input completes it. Bytes after an invalid one still enter the buffer,
        # since a few checks compare bytes past it as Expat does.
        if self._tail != _NO_BAD:
            self.buf = self.buf[:self._tail]
            self._tail = _NO_BAD
        if self._held:
            data = self._held + data
            self._held = b""
        if self._bad != _NO_BAD:
            if self._kind == 0:
                self.buf += data
            elif self._kind == 1:
                self.buf += data.decode(self._codec, "replace").encode("utf-8")
            else:
                n = len(data) & ~1
                self.buf += data[:n].decode(self._codec, "replace").encode("utf-8")
                self._held = data[n:]
            return
        kind = self._kind
        badat = -1
        pchar = False
        tail = b""
        if kind == 0:
            try:
                data.decode("utf-8")
            except UnicodeDecodeError as e:
                s = e.start
                if _utf8_prefix(data, s):
                    if final:
                        badat = s
                        pchar = True
                    else:
                        self._held = tail = data[s:]
                        data = data[:s]
                else:
                    badat = s
            out = data
        elif kind == 2:
            codec = self._codec
            n = len(data) & ~1
            if not final and n >= 2:
                if codec == "utf-16-be":
                    u = data[n - 2] << 8 | data[n - 1]
                else:
                    u = data[n - 1] << 8 | data[n - 2]
                if 0xD800 <= u <= 0xDBFF:
                    n -= 2
                    tail = b"\xf0"
            text = ""
            k = 0
            while True:
                try:
                    text += data[k:n].decode(codec)
                    break
                except UnicodeDecodeError as e:
                    st = k + e.start
                    text += data[k:st].decode(codec)
                    hi = _unit(data, st, codec)
                    if 0xD800 <= hi <= 0xDBFF and st + 4 <= n:
                        # Expat pairs a high surrogate with whatever unit follows it.
                        lo = _unit(data, st + 2, codec)
                        text += chr(0x10000 + ((hi & 0x3FF) << 10 | lo & 0x3FF))
                        k = st + 4
                        continue
                    badat = 0
                    pchar = final and k + e.end >= n
                    break
            out = text.encode("utf-8")
            if badat == 0:
                badat = len(out)
                out += b"\xff"
            elif n < len(data):
                if final:
                    self._odd = True
                else:
                    self._held = data[n:]
        else:
            try:
                text = data.decode(self._codec)
            except UnicodeDecodeError as e:
                text = data[:e.start].decode(self._codec)
                badat = 0
            out = text.encode("utf-8")
            if badat == 0:
                badat = len(out)
                out += b"\xff"
        start = len(self.buf)
        lim = len(out) if badat < 0 else badat
        k = out.translate(_CONTROLS).find(b"\x00", 0, lim)
        if k >= 0:
            lim = k
            pchar = False
        for pat in (b"\xef\xbf\xbe", b"\xef\xbf\xbf"):
            k = out.find(pat, 0, lim)
            if k >= 0:
                lim = k
                pchar = False
        if lim < len(out):
            self._bad = start + lim
            if pchar:
                self._pchar = start + lim
        self.buf += out
        if tail:
            self._tail = len(self.buf)
            self.buf += tail

    def _flush_pending(self):
        pend = self._pend
        if pend is not None:
            self._pend = None
            self._append(pend, self._final)

    def _process(self):
        while True:
            st = self._st
            if st == 1:
                done = self._content()
            elif st == 0 or st == 4:
                done = self._prolog()
            elif st == 2:
                done = self._epilog()
            else:
                done = self._ext_start()
            if done:
                return

    def _content(self):
        # Reads content tokens, as Expat's doContent does, until the buffer ends inside a
        # token or the root element closes. Internal entities expand through `frames`.
        buf = self.buf
        end = len(buf)
        bad = self._bad
        stop = min(bad, self._tail, end)
        final = self._final
        pos = self._pos
        base = self._base
        tags = self._tags
        frames = None
        ref = -1
        lvl = 0 if self._ext else -1
        cdata = self._in_cdata
        nlt = namp = nrsq = ncr = nlf = -1
        try:
            while True:
                if pos >= stop:
                    if frames:
                        if cdata:
                            raise _XErr(20, pos)
                        if len(tags) != lvl:
                            raise _XErr(13, pos)
                        buf, end, stop, bad, pos, lvl, ref, ent = frames.pop()
                        ent.open = False
                        nlt = namp = nrsq = ncr = nlf = -1
                        continue
                    if pos < end and pos != self._tail:
                        if pos == self._pchar:
                            raise _XErr(6, pos)
                        raise _XErr(4, pos)
                    self._pos = pos
                    self._in_cdata = cdata
                    if not final:
                        return True
                    if cdata:
                        raise _XErr(20, pos)
                    if self._odd:
                        raise _XErr(5, pos)
                    if self._ext:
                        if tags:
                            raise _XErr(13, pos)
                        return True
                    raise _XErr(3, pos)
                if ref < 0:
                    self._ev = base + pos
                c = buf[pos]
                if cdata:
                    nxt = -1
                    if c == 93:
                        if pos + 1 >= end:
                            nxt = -2
                        elif buf[pos + 1] != 93:
                            nxt = pos + 1
                        elif pos + 2 >= end:
                            nxt = -2
                        elif buf[pos + 2] == 62:
                            if self.EndCdataSectionHandler is not None:
                                self._cb("EndCdataSectionHandler", ())
                            elif self._dslot is not None:
                                self._default(buf[pos:pos + 3])
                            cdata = False
                            pos += 3
                            continue
                        else:
                            e = pos + 1
                    elif c == 10 or c == 13 and ref < 0:
                        if c == 13 and pos + 1 >= end:
                            nxt = -2
                        else:
                            nxt = pos + 2 if c == 13 and buf[pos + 1] == 10 else pos + 1
                            if self._cd_c:
                                self._chardata(b"\n")
                            elif self._dslot is not None:
                                self._default(buf[pos:nxt])
                            pos = nxt
                            continue
                    else:
                        nxt = pos
                    if nxt == -2:
                        if frames or final:
                            raise _XErr(20, pos)
                        self._pos = pos
                        self._in_cdata = True
                        return True
                    if nxt >= 0:
                        if nrsq < nxt:
                            nrsq = buf.find(b"]", nxt, stop)
                            if nrsq < 0:
                                nrsq = end
                        if ncr < nxt:
                            ncr = buf.find(b"\r", nxt, stop) if ref < 0 else -1
                            if ncr < 0:
                                ncr = end
                        if nlf < nxt:
                            nlf = buf.find(b"\n", nxt, stop)
                            if nlf < 0:
                                nlf = end
                        e = min(nrsq, ncr, nlf, stop)
                    self._text(buf[pos:e], ref < 0)
                    pos = e
                    continue
                if c == 60:
                    tok, nxt, ne, atts = self._scan_lt(buf, pos, stop, bad)
                    if tok <= 0:
                        if tok == _T_INVALID:
                            raise _XErr(4, nxt)
                        if frames or final:
                            raise _XErr(5 if tok == _T_PARTIAL else 6, pos)
                        self._pos = pos
                        self._in_cdata = False
                        return True
                    if tok <= _T_EMPTY_ELEMENT_NO_ATTS:
                        self._start_tag(buf, pos, nxt, ne, atts, tok >= _T_EMPTY_ELEMENT_WITH_ATTS,
                                        ref >= 0)
                        if not tags and lvl < 0:
                            self._pos = nxt
                            self._st = 2
                            return False
                    elif tok == _T_END_TAG:
                        if len(tags) == lvl:
                            raise _XErr(13, pos)
                        raw, name, bindings = tags[-1]
                        if buf[pos + 2:ne] != raw:
                            raise _XErr(7, pos + 2)
                        tags.pop()
                        if self.EndElementHandler is not None:
                            self._cb("EndElementHandler", (self._intern(name),))
                        elif self._dslot is not None:
                            self._default(buf[pos:nxt])
                        if bindings:
                            self._unbind(bindings)
                        if not tags and lvl < 0:
                            self._pos = nxt
                            self._st = 2
                            return False
                    elif tok == _T_COMMENT:
                        if self.CommentHandler is not None:
                            self._cb("CommentHandler",
                                     (_newlines(buf[pos + 4:nxt - 3].decode("utf-8")),))
                        elif self._dslot is not None:
                            self._default(buf[pos:nxt])
                    elif tok == _T_PI:
                        self._pi(buf, pos, nxt)
                    elif tok == _T_XML_DECL:
                        raise _XErr(17, pos)
                    else:
                        if self.StartCdataSectionHandler is not None:
                            self._cb("StartCdataSectionHandler", ())
                        elif self._dslot is not None:
                            self._default(buf[pos:nxt])
                        cdata = True
                    pos = nxt
                    continue
                if c == 38:
                    tok, nxt = self._scan_ref(buf, pos + 1, stop, bad)
                    if tok <= 0:
                        if tok == _T_INVALID:
                            raise _XErr(4, nxt)
                        if frames or final:
                            raise _XErr(5 if tok == _T_PARTIAL else 6, pos)
                        self._pos = pos
                        self._in_cdata = False
                        return True
                    if buf[pos + 1] == 35:
                        n = _char_ref(buf[pos:nxt])
                        if n < 0:
                            raise _XErr(14, pos)
                        if self._cd_c:
                            self._chardata(chr(n).encode("utf-8"))
                        elif self._dslot is not None:
                            self._default(buf[pos:nxt])
                        pos = nxt
                        continue
                    name = buf[pos + 1:nxt - 1]
                    ch = _PREDEFINED.get(name)
                    if ch is not None:
                        if self._cd_c:
                            self._chardata(ch.encode("ascii"))
                        elif self._dslot is not None:
                            self._default(buf[pos:nxt])
                        pos = nxt
                        continue
                    ent = self._general_ref(name.decode("utf-8"), buf, pos, nxt)
                    if ent is not None:
                        if frames is None:
                            frames = []
                        frames.append((buf, end, stop, bad, nxt, lvl, ref, ent))
                        ent.open = True
                        if ref < 0:
                            ref = base + pos
                        lvl = len(tags)
                        if ent.data is None:
                            ent.data = ent.value.encode("utf-8")
                        buf = ent.data
                        self._amplify(len(buf), pos)
                        end = stop = len(buf)
                        bad = _NO_BAD
                        pos = 0
                        nlt = namp = nrsq = ncr = nlf = -1
                        continue
                    pos = nxt
                    continue
                if c == 10 or c == 13 and ref < 0:
                    if c == 13 and pos + 1 >= end:
                        if not frames and not final:
                            self._pos = pos
                            self._in_cdata = False
                            return True
                        self._text(b"\n" if self._cd_c else buf[pos:end], False)
                        self._trailing(frames, tags, lvl, pos)
                        pos = end
                        continue
                    nxt = pos + 2 if c == 13 and buf[pos + 1] == 10 else pos + 1
                    if self._cd_c:
                        self._chardata(b"\n")
                    elif self._dslot is not None:
                        self._default(buf[pos:nxt])
                    pos = nxt
                    continue
                i = pos
                if c == 93:
                    if pos + 1 >= end or buf[pos + 1] == 93 and pos + 2 >= end:
                        if not frames and not final:
                            self._pos = pos
                            self._in_cdata = False
                            return True
                        self._text(buf[pos:end], ref < 0)
                        self._trailing(frames, tags, lvl, end)
                        pos = end
                        continue
                    if buf[pos + 1] == 93 and buf[pos + 2] == 62:
                        raise _XErr(4, pos + 2)
                    i = pos + 1
                while True:
                    if nlt < i:
                        nlt = buf.find(b"<", i, stop)
                        if nlt < 0:
                            nlt = end
                    if namp < i:
                        namp = buf.find(b"&", i, stop)
                        if namp < 0:
                            namp = end
                    if nrsq < i:
                        nrsq = buf.find(b"]", i, stop)
                        if nrsq < 0:
                            nrsq = end
                    if ncr < i:
                        ncr = buf.find(b"\r", i, stop) if ref < 0 else -1
                        if ncr < 0:
                            ncr = end
                    if nlf < i:
                        nlf = buf.find(b"\n", i, stop)
                        if nlf < 0:
                            nlf = end
                    e = min(nlt, namp, nrsq, ncr, nlf, stop)
                    if e == nrsq and e < stop:
                        if e + 1 >= end:
                            break
                        if buf[e + 1] == 93:
                            if e + 2 >= end:
                                break
                            if buf[e + 2] == 62:
                                raise _XErr(4, e + 2)
                        i = e + 1
                        continue
                    break
                self._text(buf[pos:e], ref < 0)
                pos = e
        except _XErr as err:
            err.pos = ref if ref >= 0 else base + err.pos
            raise

    def _trailing(self, frames, tags, lvl, pos):
        # Ends the input after a trailing `]` or carriage return, as Expat does.
        if frames:
            if len(tags) != lvl:
                raise _XErr(13, pos)
            return
        if self._ext:
            if tags:
                raise _XErr(13, pos)
            return
        raise _XErr(3, pos)

    def _general_ref(self, name, buf, pos, nxt):
        # Resolves a reference to a general entity in content. Returns the entity to expand,
        # or None once a handler has taken the reference.
        dtd = self._dtd
        ent = dtd.general.get(name)
        if not dtd.has_param_refs or dtd.standalone:
            if ent is None:
                raise _XErr(11, pos)
            if not ent.internal:
                raise _XErr(24, pos)
        elif ent is None:
            if self.SkippedEntityHandler is not None:
                self._cb("SkippedEntityHandler", (self._intern(name), 0))
            elif self._dslot is not None:
                self._default(buf[pos:nxt])
            return None
        if ent.open:
            raise _XErr(12, pos)
        if ent.notation is not None:
            raise _XErr(15, pos)
        if ent.value is not None:
            if not self._expand:
                if self.SkippedEntityHandler is not None:
                    self._cb("SkippedEntityHandler", (self._intern(name), 0))
                elif self._dslot is not None:
                    self._default(buf[pos:nxt])
                return None
            return ent
        if self.ExternalEntityRefHandler is not None:
            ent.open = True
            context = self._context()
            ent.open = False
            rc = self._rc(self._cb("ExternalEntityRefHandler",
                                       (context, ent.base, ent.system, ent.public)),
                              "ExternalEntityRef")
            if rc == 0:
                raise _XErr(21, pos)
        elif self._dslot is not None:
            self._default(buf[pos:nxt])
        return None

    def _context(self):
        parts = []
        if self._ns:
            uri = self._lookup(None)
            if uri:
                parts.append("=" + uri)
            for prefix, stack in self._nsmap.items():
                if prefix is not None and stack and stack[-1]:
                    parts.append(prefix + "=" + stack[-1])
        for ent in self._dtd.general.values():
            if ent.open:
                parts.append(ent.name)
        return "\f".join(parts)

    def _amplify(self, n, pos):
        root = self
        while root._parent is not None:
            root = root._parent
        root._indirect += n
        direct = root._raw_in or 1
        total = direct + root._indirect
        if total >= root.amp_threshold and total / direct > root.amp_max:
            raise _XErr(43, pos)

    def _lookup(self, prefix):
        stack = self._nsmap.get(prefix)
        if stack:
            return stack[-1]
        return None

    def _pi(self, buf, pos, nxt):
        if self.ProcessingInstructionHandler is None:
            if self._dslot is not None:
                self._default(buf[pos:nxt])
            return
        te = _name_end(buf, pos + 2, nxt, self._cls)
        i = te
        while i < nxt - 2 and buf[i] in _SPACE:
            i += 1
        self._cb("ProcessingInstructionHandler",
                 (self._intern(buf[pos + 2:te].decode("utf-8")),
                  _newlines(buf[i:nxt - 2].decode("utf-8"))))

    def _edge(self, i, bad):
        # Classifies a scan that reached the end of the valid bytes at `i`.
        if i != bad:
            return (_T_PARTIAL, i, 0, None)
        if i == self._pchar:
            return (_T_PARTIAL_CHAR, i, 0, None)
        return (_T_INVALID, i, 0, None)

    def _edge_a(self, buf, i, bad):
        # Classifies a scan that reached the end of the valid bytes at `i` where only an ASCII
        # character may follow. A byte there, even the lead byte of a cut character, is invalid.
        if i < len(buf):
            return (_T_INVALID, i, 0, None)
        return self._edge(i, bad)

    def _scan_lt(self, buf, pos, stop, bad):
        # Scans markup that starts with `<` in content, as Expat's scanLt does.
        i = pos + 1
        if i >= stop:
            return self._edge(i, bad)
        b = buf[i]
        if b == 47:
            return self._scan_end_tag(buf, i + 1, stop, bad)
        if b == 33:
            i += 1
            if i >= stop:
                return self._edge_a(buf, i, bad)
            b = buf[i]
            if b == 45:
                return self._scan_comment(buf, i + 1, stop, bad)
            if b == 91:
                if len(buf) - i - 1 < 6 or self._kind and _chars(buf[i + 1:i + 25]) < 6:
                    return (_T_PARTIAL, i, 0, None)
                for k in range(6):
                    if buf[i + 1 + k] != b"CDATA["[k]:
                        return (_T_INVALID, i + 1 + k, 0, None)
                return (_T_CDATA_SECT_OPEN, i + 7, 0, None)
            return (_T_INVALID, i, 0, None)
        if b == 63:
            return self._scan_pi(buf, i + 1, stop, bad)
        cls = self._cls
        n = _start_len(buf, i, cls)
        if not n:
            return (_T_INVALID, i, 0, None)
        i, b = self._qname(buf, i + n, stop, bad)
        if i < 0:
            return b
        ne = i
        if b == 62:
            return (_T_START_TAG_NO_ATTS, i + 1, ne, None)
        if b == 47:
            i += 1
            if i >= stop:
                return self._edge_a(buf, i, bad)
            if buf[i] != 62:
                return (_T_INVALID, i, 0, None)
            return (_T_EMPTY_ELEMENT_NO_ATTS, i + 1, ne, None)
        if b == 32 or b == 10 or b == 9 or b == 13:
            while True:
                i += 1
                if i >= stop:
                    return self._edge(i, bad)
                b = buf[i]
                if b == 32 or b == 10 or b == 9 or b == 13:
                    continue
                if b == 62:
                    return (_T_START_TAG_NO_ATTS, i + 1, ne, None)
                if b == 47:
                    i += 1
                    if i >= stop:
                        return self._edge_a(buf, i, bad)
                    if buf[i] != 62:
                        return (_T_INVALID, i, 0, None)
                    return (_T_EMPTY_ELEMENT_NO_ATTS, i + 1, ne, None)
                if not _start_len(buf, i, cls):
                    return (_T_INVALID, i, 0, None)
                return self._scan_atts(buf, i, stop, bad, ne)
        return (_T_INVALID, i, 0, None)

    def _qname(self, buf, i, stop, bad):
        # Scans the rest of an element or attribute name whose first character is behind `i`.
        # Returns the end and the byte there, or -1 and the token for an invalid or cut name.
        cls = self._cls
        colon = False
        while True:
            i = _name_end(buf, i, stop, cls)
            if i >= stop:
                return (-1, self._edge(i, bad))
            b = buf[i]
            if b != 58:
                return (i, b)
            if colon:
                return (-1, (_T_INVALID, i, 0, None))
            colon = True
            i += 1
            if i >= stop:
                return (-1, self._edge(i, bad))
            n = _start_len(buf, i, cls)
            if not n:
                return (-1, (_T_INVALID, i, 0, None))
            i += n

    def _scan_atts(self, buf, i, stop, bad, ne):
        cls = self._cls
        atts = []
        while True:
            a0 = i
            i, b = self._qname(buf, i + _start_len(buf, i, cls), stop, bad)
            if i < 0:
                return b
            a1 = i
            if b == 32 or b == 10 or b == 9 or b == 13:
                while True:
                    i += 1
                    if i >= stop:
                        return self._edge_a(buf, i, bad)
                    b = buf[i]
                    if b == 61:
                        break
                    if not (b == 32 or b == 10 or b == 9 or b == 13):
                        return (_T_INVALID, i, 0, None)
            elif b != 61:
                return (_T_INVALID, i, 0, None)
            while True:
                i += 1
                if i >= stop:
                    return self._edge_a(buf, i, bad)
                b = buf[i]
                if b == 34 or b == 39:
                    break
                if not (b == 32 or b == 10 or b == 9 or b == 13):
                    return (_T_INVALID, i, 0, None)
            v0 = i + 1
            k = buf.find(b'"' if b == 34 else b"'", v0, stop)
            j = k if k >= 0 else stop
            lt = buf.find(b"<", v0, j)
            amp = buf.find(b"&", v0, j)
            while amp >= 0 and (lt < 0 or amp < lt):
                tok, nx = self._scan_ref(buf, amp + 1, stop, bad)
                if tok <= 0:
                    return (tok, nx, 0, None)
                amp = buf.find(b"&", nx, j)
            if lt >= 0:
                return (_T_INVALID, lt, 0, None)
            if k < 0:
                return self._edge(stop, bad)
            atts.append((a0, a1, v0, k))
            i = k + 1
            if i >= stop:
                return self._edge_a(buf, i, bad)
            b = buf[i]
            if not (b == 32 or b == 10 or b == 9 or b == 13):
                if b == 62:
                    return (_T_START_TAG_WITH_ATTS, i + 1, ne, atts)
                if b == 47:
                    i += 1
                    if i >= stop:
                        return self._edge_a(buf, i, bad)
                    if buf[i] != 62:
                        return (_T_INVALID, i, 0, None)
                    return (_T_EMPTY_ELEMENT_WITH_ATTS, i + 1, ne, atts)
                return (_T_INVALID, i, 0, None)
            while True:
                i += 1
                if i >= stop:
                    return self._edge(i, bad)
                b = buf[i]
                if b == 32 or b == 10 or b == 9 or b == 13:
                    continue
                if b == 62:
                    return (_T_START_TAG_WITH_ATTS, i + 1, ne, atts)
                if b == 47:
                    i += 1
                    if i >= stop:
                        return self._edge_a(buf, i, bad)
                    if buf[i] != 62:
                        return (_T_INVALID, i, 0, None)
                    return (_T_EMPTY_ELEMENT_WITH_ATTS, i + 1, ne, atts)
                if not _start_len(buf, i, cls):
                    return (_T_INVALID, i, 0, None)
                break

    def _scan_ref(self, buf, i, stop, bad):
        # Scans a reference after its `&`. Returns the token and the offset after it.
        if i >= stop:
            return self._edge(i, bad)[:2]
        b = buf[i]
        if b == 35:
            i += 1
            if i >= stop:
                return self._edge_a(buf, i, bad)[:2]
            hexa = buf[i] == 120
            if hexa:
                i += 1
                if i >= stop:
                    return self._edge_a(buf, i, bad)[:2]
            b = buf[i]
            if not (48 <= b <= 57 or hexa and (97 <= b <= 102 or 65 <= b <= 70)):
                return (_T_INVALID, i)
            while True:
                i += 1
                if i >= stop:
                    return self._edge_a(buf, i, bad)[:2]
                b = buf[i]
                if 48 <= b <= 57 or hexa and (97 <= b <= 102 or 65 <= b <= 70):
                    continue
                if b == 59:
                    return (10, i + 1)
                return (_T_INVALID, i)
        n = _start_len(buf, i, self._cls)
        if not n:
            return (_T_INVALID, i)
        i = _name_end(buf, i + n, stop, self._cls)
        if i >= stop:
            return self._edge(i, bad)[:2]
        if buf[i] == 59:
            return (9, i + 1)
        return (_T_INVALID, i)

    def _scan_end_tag(self, buf, i, stop, bad):
        if i >= stop:
            return self._edge(i, bad)
        cls = self._cls
        n = _start_len(buf, i, cls)
        if not n:
            return (_T_INVALID, i, 0, None)
        i += n
        while True:
            i = _name_end(buf, i, stop, cls)
            if i >= stop:
                return self._edge(i, bad)
            b = buf[i]
            if b == 58:
                i += 1
                continue
            break
        ne = i
        if b == 62:
            return (_T_END_TAG, i + 1, ne, None)
        if b == 32 or b == 10 or b == 9 or b == 13:
            while True:
                i += 1
                if i >= stop:
                    return self._edge_a(buf, i, bad)
                b = buf[i]
                if b == 32 or b == 10 or b == 9 or b == 13:
                    continue
                if b == 62:
                    return (_T_END_TAG, i + 1, ne, None)
                return (_T_INVALID, i, 0, None)
        return (_T_INVALID, i, 0, None)

    def _scan_comment(self, buf, i, stop, bad):
        # Scans a comment after its `<!-`.
        if i >= stop:
            return self._edge_a(buf, i, bad)
        if buf[i] != 45:
            return (_T_INVALID, i, 0, None)
        k = buf.find(b"--", i + 1, stop)
        if k < 0:
            return self._edge(stop, bad)
        if k + 2 >= stop:
            return self._edge_a(buf, k + 2, bad)
        if buf[k + 2] != 62:
            return (_T_INVALID, k + 2, 0, None)
        return (_T_COMMENT, k + 3, 0, None)

    def _scan_pi(self, buf, i, stop, bad):
        # Scans a processing instruction after its `<?`.
        if i >= stop:
            return self._edge(i, bad)
        cls = self._cls
        n = _start_len(buf, i, cls)
        if not n:
            return (_T_INVALID, i, 0, None)
        t0 = i
        i = _name_end(buf, i + n, stop, cls)
        if i >= stop:
            return self._edge(i, bad)
        b = buf[i]
        tok = _T_PI
        if i - t0 == 3 and buf[t0:i].lower() == b"xml":
            if buf[t0:i] != b"xml":
                return (_T_INVALID, i, 0, None)
            tok = _T_XML_DECL
        if b == 32 or b == 10 or b == 9 or b == 13:
            k = buf.find(b"?>", i + 1, stop)
            if k < 0:
                return self._edge(stop, bad)
            return (tok, k + 2, 0, None)
        if b == 63:
            i += 1
            if i >= stop:
                return self._edge_a(buf, i, bad)
            if buf[i] == 62:
                return (tok, i + 1, 0, None)
        return (_T_INVALID, i, 0, None)

    def _start_tag(self, buf, pos, nxt, ne, atts, empty, inent):
        raw = buf[pos + 1:ne]
        bindings = []
        try:
            name, pairs, nspec = self._store_atts(buf, pos, raw, atts, inent, bindings)
        except _XErr:
            if empty and bindings:
                self._unbind(bindings)
            raise
        h = self.StartElementHandler
        started = h is not None
        if started and self._exc is None:
            if self.used:
                self._flush()
                h = self.StartElementHandler
            if h is not None:
                if self.specified_attributes:
                    del pairs[nspec:]
                intern = self.intern
                if intern is not None:
                    for i in range(0, len(pairs), 2):
                        an = pairs[i]
                        pairs[i] = intern.setdefault(an, an)
                if self.ordered_attributes:
                    attrs = pairs
                else:
                    attrs = {}
                    for i in range(0, len(pairs), 2):
                        attrs[pairs[i]] = pairs[i + 1]
                h(self._intern(name), attrs)
        elif not empty and self._dslot is not None:
            self._default(buf[pos:nxt])
        if not empty:
            self._tags.append((raw, name, bindings or None))
            return
        if self.EndElementHandler is not None:
            if started and not inent:
                self._ev = self._base + nxt
            self._cb("EndElementHandler", (self._intern(name),))
        elif not started and self._dslot is not None:
            self._default(buf[pos:nxt])
        if bindings:
            self._unbind(bindings)

    def _store_atts(self, buf, pos, raw, atts, inent, bindings):
        # Normalizes the attributes of a start tag, adds declared defaults, and applies
        # namespaces, as Expat's storeAtts does. Returns the element name, the attributes as
        # a flat list of names and values, and the length of the specified part. The prefixes
        # the tag binds go into `bindings`.
        name = raw.decode("utf-8")
        defs = self._dtd.atts.get(name)
        ns = self._ns
        pairs = []
        prefixed = 0
        seen = None
        if atts:
            seen = set()
            for a0, a1, v0, v1 in atts:
                an = buf[a0:a1].decode("utf-8")
                if an in seen:
                    raise _XErr(8, a0)
                seen.add(an)
                cdata = True
                if defs is not None:
                    for d in defs:
                        if d[0] == an:
                            cdata = d[2]
                            break
                v = buf[v0:v1]
                if cdata and 38 not in v and 9 not in v and 10 not in v and 13 not in v:
                    val = v.decode("utf-8")
                else:
                    val = self._att_value(buf, v0, v1, cdata, pos, inent, False)
                if ns and an[:5] == "xmlns" and (len(an) == 5 or an[5] == ":"):
                    self._bind(an[6:] if len(an) > 5 else None, val, bindings, pos)
                    continue
                if ns and ":" in an:
                    prefixed += 1
                pairs.append(an)
                pairs.append(val)
        nspec = len(pairs)
        if defs is not None:
            for d in defs:
                an = d[0]
                if d[1] is None or seen is not None and an in seen:
                    continue
                if seen is None:
                    seen = set()
                seen.add(an)
                if ns and an[:5] == "xmlns" and (len(an) == 5 or an[5] == ":"):
                    self._bind(an[6:] if len(an) > 5 else None, d[1], bindings, pos)
                    continue
                if ns and ":" in an:
                    prefixed += 1
                pairs.append(an)
                pairs.append(d[1])
        if not ns:
            return name, pairs, nspec
        sep = self._sep
        triplets = self.namespace_prefixes and sep
        if prefixed:
            expanded = set()
            for i in range(0, len(pairs), 2):
                an = pairs[i]
                k = an.find(":")
                if k < 0:
                    continue
                uri = self._lookup(an[:k])
                if uri is None:
                    raise _XErr(27, pos)
                en = uri + sep + an[k + 1:]
                if en in expanded:
                    raise _XErr(8, pos)
                expanded.add(en)
                pairs[i] = en + sep + an[:k] if triplets else en
        k = name.find(":")
        if k >= 0:
            uri = self._lookup(name[:k])
            if uri is None:
                raise _XErr(27, pos)
            local = name[k + 1:]
            name = uri + sep + local + sep + name[:k] if triplets else uri + sep + local
        else:
            uri = self._lookup(None)
            if uri:
                name = uri + sep + name
        return name, pairs, nspec

    def _bind(self, prefix, uri, bindings, pos):
        # Binds a namespace prefix for the scope of a tag, as Expat's addBinding does.
        if not uri and prefix is not None:
            raise _XErr(28, pos)
        if prefix == "xmlns":
            raise _XErr(39, pos)
        sep = self._sep
        if sep and sep in uri and sep not in _URI_CHARS:
            raise _XErr(2, pos)
        must = prefix == "xml"
        if must != (uri == _XML_NS):
            raise _XErr(38 if must else 40, pos)
        if uri == _XMLNS_NS:
            raise _XErr(40, pos)
        stack = self._nsmap.get(prefix)
        if stack is None:
            stack = self._nsmap[prefix] = []
        stack.append(uri or None)
        bindings.append(prefix)
        if self.StartNamespaceDeclHandler is not None:
            self._cb("StartNamespaceDeclHandler", (prefix, uri or None))

    def _unbind(self, bindings):
        k = len(bindings)
        while k:
            k -= 1
            prefix = bindings[k]
            if self.EndNamespaceDeclHandler is not None:
                self._cb("EndNamespaceDeclHandler", (prefix,))
            self._nsmap[prefix].pop()

    def _att_value(self, buf, i, e, cdata, tagpos, inent, prolog):
        # Normalizes an attribute value and expands its references, as Expat's
        # appendAttributeValue does. Entity text expands through an explicit stack.
        out = []
        stack = None
        indoc = not inent
        dtd = self._dtd
        space = True
        while True:
            if i >= e:
                if not stack:
                    break
                buf, i, e, indoc, ent = stack.pop()
                ent.open = False
                continue
            j = buf.find(b"&", i, e)
            if j < 0:
                j = e
            if j > i:
                seg = buf[i:j]
                if not indoc and 60 in seg:
                    raise _XErr(4, tagpos)
                if prolog and indoc and 60 in seg:
                    raise _XErr(4, i + seg.find(b"<"))
                s = seg.decode("utf-8")
                if "\r" in s:
                    if indoc:
                        s = s.replace("\r\n", " ")
                    s = s.replace("\r", " ")
                if "\n" in s or "\t" in s:
                    s = s.replace("\n", " ").replace("\t", " ")
                if cdata:
                    out.append(s)
                else:
                    for ch in s:
                        if ch == " ":
                            if space:
                                continue
                            space = True
                        else:
                            space = False
                        out.append(ch)
                i = j
                continue
            if prolog and indoc:
                # A default value in the DTD reaches here unscanned, so its references are
                # checked as Expat's attribute value tokenizer checks them.
                tok, nx = self._scan_ref(buf, j + 1, e, _NO_BAD)
                if tok == _T_INVALID and nx < e:
                    raise _XErr(4, nx)
                if tok <= 0:
                    raise _XErr(4, j)
            k = buf.find(b";", j, e)
            ref = buf[j:k + 1]
            i = k + 1
            if ref[1] == 35:
                n = _char_ref(ref)
                if n < 0:
                    raise _XErr(14, j if indoc else tagpos)
                if not cdata:
                    if n == 32:
                        if space:
                            continue
                        space = True
                    else:
                        space = False
                out.append(chr(n))
                continue
            ch = _PREDEFINED.get(ref[1:-1])
            if ch is not None:
                out.append(ch)
                space = False
                continue
            name = ref[1:-1].decode("utf-8")
            ent = dtd.general.get(name)
            if prolog:
                check = not dtd.has_param_refs if not dtd.standalone else True
            else:
                check = not dtd.has_param_refs or dtd.standalone
            if check:
                if ent is None:
                    raise _XErr(11, tagpos)
                if not ent.internal:
                    raise _XErr(24, tagpos)
            elif ent is None:
                continue
            if ent.open:
                raise _XErr(12, j if indoc else tagpos)
            if ent.notation is not None:
                raise _XErr(15, j if indoc else tagpos)
            if ent.value is None:
                raise _XErr(16, j if indoc else tagpos)
            if stack is None:
                stack = []
            stack.append((buf, i, e, indoc, ent))
            ent.open = True
            if ent.data is None:
                ent.data = ent.value.encode("utf-8")
            buf = ent.data
            self._amplify(len(buf), tagpos)
            i = 0
            e = len(buf)
            indoc = False
        if not cdata and out and out[-1] == " ":
            out.pop()
        return "".join(out)

    def _common(self, tok):
        if tok == _T_PARAM_ENTITY_REF and not self._doc_entity:
            return _R_INNER_PARAM_ENTITY_REF
        self._rs = _RS_ERR
        return _R_ERROR

    def _xmlrole(self, tok, buf, pos, nxt):
        # Steps the prolog state machine on one token, as Expat's xmlrole.c does, and
        # returns the role of the token.
        s = self._rs
        if tok == _T_PROLOG_S:
            if s <= _RS_P2 or s == _RS_IS or s == _RS_EX1 or s == _RS_EX0 or s == _RS_CS0 \
                    or s == _RS_CS1 or s == _RS_CS2:
                if s == _RS_EX0:
                    self._rs = _RS_EX1
                elif s == _RS_P0:
                    self._rs = _RS_P1
                return _R_NONE
            if _RS_DT0 <= s <= _RS_DT5:
                return _R_DOCTYPE_NONE
            if _RS_E0 <= s <= _RS_E10:
                return _R_ENTITY_NONE
            if _RS_N0 <= s <= _RS_N4:
                return _R_NOTATION_NONE
            if _RS_A0 <= s <= _RS_A9:
                return _R_ATTLIST_NONE
            if _RS_EL0 <= s <= _RS_EL7:
                return _R_ELEMENT_NONE
            if s == _RS_DC:
                return self._role_none
            return _R_NONE
        if s <= _RS_P2:
            if tok == _T_PI or tok == _T_COMMENT:
                if s == _RS_P0:
                    self._rs = _RS_P1
                return _R_PI if tok == _T_PI else _R_COMMENT
            if tok == _T_XML_DECL and s == _RS_P0:
                self._rs = _RS_P1
                return _R_XML_DECL
            if tok == _T_DECL_OPEN and s != _RS_P2 and buf[pos + 2:nxt] == b"DOCTYPE":
                self._rs = _RS_DT0
                return _R_DOCTYPE_NONE
            if tok == _T_INSTANCE_START:
                self._rs = _RS_ERR
                return _R_INSTANCE_START
            return self._common(tok)
        if s == _RS_EX0:
            self._rs = _RS_EX1
            if tok == _T_XML_DECL:
                return _R_TEXT_DECL
            s = _RS_EX1
        if s == _RS_IS or s == _RS_EX1:
            if tok == _T_DECL_OPEN:
                kw = buf[pos + 2:nxt]
                if kw == b"ENTITY":
                    self._rs = _RS_E0
                    return _R_ENTITY_NONE
                if kw == b"ATTLIST":
                    self._rs = _RS_A0
                    return _R_ATTLIST_NONE
                if kw == b"ELEMENT":
                    self._rs = _RS_EL0
                    return _R_ELEMENT_NONE
                if kw == b"NOTATION":
                    self._rs = _RS_N0
                    return _R_NOTATION_NONE
                return self._common(tok)
            if tok == _T_PI:
                return _R_PI
            if tok == _T_COMMENT:
                return _R_COMMENT
            if tok == _T_PARAM_ENTITY_REF:
                return _R_PARAM_ENTITY_REF
            if s == _RS_IS:
                if tok == _T_CLOSE_BRACKET:
                    self._rs = _RS_DT5
                    return _R_DOCTYPE_NONE
            else:
                if tok == _T_COND_SECT_OPEN:
                    self._rs = _RS_CS0
                    return _R_NONE
                if tok == _T_COND_SECT_CLOSE and self._include:
                    self._include -= 1
                    return _R_NONE
            return self._common(tok)
        name = tok == _T_NAME or tok == _T_PREFIXED_NAME
        if s == _RS_DT0:
            if name:
                self._rs = _RS_DT1
                return _R_DOCTYPE_NAME
        elif s == _RS_DT1 or s == _RS_DT4:
            if tok == _T_OPEN_BRACKET:
                self._rs = _RS_IS
                return _R_DOCTYPE_INTERNAL_SUBSET
            if tok == _T_DECL_CLOSE:
                self._rs = _RS_P2
                return _R_DOCTYPE_CLOSE
            if s == _RS_DT1 and tok == _T_NAME:
                kw = buf[pos:nxt]
                if kw == b"SYSTEM":
                    self._rs = _RS_DT3
                    return _R_DOCTYPE_NONE
                if kw == b"PUBLIC":
                    self._rs = _RS_DT2
                    return _R_DOCTYPE_NONE
        elif s == _RS_DT2:
            if tok == _T_LITERAL:
                self._rs = _RS_DT3
                return _R_DOCTYPE_PUBLIC_ID
        elif s == _RS_DT3:
            if tok == _T_LITERAL:
                self._rs = _RS_DT4
                return _R_DOCTYPE_SYSTEM_ID
        elif s == _RS_DT5:
            if tok == _T_DECL_CLOSE:
                self._rs = _RS_P2
                return _R_DOCTYPE_CLOSE
        elif _RS_E0 <= s <= _RS_E10:
            return self._entity_role(s, tok, buf, pos, nxt)
        elif _RS_N0 <= s <= _RS_N4:
            self._role_none = _R_NOTATION_NONE
            if s == _RS_N0:
                if tok == _T_NAME:
                    self._rs = _RS_N1
                    return _R_NOTATION_NAME
            elif s == _RS_N1:
                if tok == _T_NAME:
                    kw = buf[pos:nxt]
                    if kw == b"SYSTEM":
                        self._rs = _RS_N3
                        return _R_NOTATION_NONE
                    if kw == b"PUBLIC":
                        self._rs = _RS_N2
                        return _R_NOTATION_NONE
            elif s == _RS_N2:
                if tok == _T_LITERAL:
                    self._rs = _RS_N4
                    return _R_NOTATION_PUBLIC_ID
            elif s == _RS_N3:
                if tok == _T_LITERAL:
                    self._rs = _RS_DC
                    return _R_NOTATION_SYSTEM_ID
            else:
                if tok == _T_LITERAL:
                    self._rs = _RS_DC
                    return _R_NOTATION_SYSTEM_ID
                if tok == _T_DECL_CLOSE:
                    self._rs = self._top
                    return _R_NOTATION_NO_SYSTEM_ID
        elif _RS_A0 <= s <= _RS_A9:
            return self._attlist_role(s, tok, buf, pos, nxt)
        elif _RS_EL0 <= s <= _RS_EL7:
            return self._element_role(s, tok, buf, pos, nxt)
        elif s == _RS_DC:
            if tok == _T_DECL_CLOSE:
                self._rs = self._top
                return self._role_none
        elif s == _RS_CS0:
            if tok == _T_NAME:
                kw = buf[pos:nxt]
                if kw == b"INCLUDE":
                    self._rs = _RS_CS1
                    return _R_NONE
                if kw == b"IGNORE":
                    self._rs = _RS_CS2
                    return _R_NONE
        elif s == _RS_CS1 or s == _RS_CS2:
            if tok == _T_OPEN_BRACKET:
                self._rs = _RS_EX1
                if s == _RS_CS1:
                    self._include += 1
                    return _R_NONE
                return _R_IGNORE_SECT
        elif s == _RS_ERR:
            return _R_NONE
        return self._common(tok)

    def _entity_role(self, s, tok, buf, pos, nxt):
        self._role_none = _R_ENTITY_NONE
        if s == _RS_E0:
            if tok == _T_PERCENT:
                self._rs = _RS_E1
                return _R_ENTITY_NONE
            if tok == _T_NAME:
                self._rs = _RS_E2
                return _R_GENERAL_ENTITY_NAME
        elif s == _RS_E1:
            if tok == _T_NAME:
                self._rs = _RS_E7
                return _R_PARAM_ENTITY_NAME
        elif s == _RS_E2 or s == _RS_E7:
            if tok == _T_NAME:
                kw = buf[pos:nxt]
                if kw == b"SYSTEM":
                    self._rs = _RS_E4 if s == _RS_E2 else _RS_E9
                    return _R_ENTITY_NONE
                if kw == b"PUBLIC":
                    self._rs = _RS_E3 if s == _RS_E2 else _RS_E8
                    return _R_ENTITY_NONE
            elif tok == _T_LITERAL:
                self._rs = _RS_DC
                return _R_ENTITY_VALUE
        elif s == _RS_E3 or s == _RS_E8:
            if tok == _T_LITERAL:
                self._rs = _RS_E4 if s == _RS_E3 else _RS_E9
                return _R_ENTITY_PUBLIC_ID
        elif s == _RS_E4 or s == _RS_E9:
            if tok == _T_LITERAL:
                self._rs = _RS_E5 if s == _RS_E4 else _RS_E10
                return _R_ENTITY_SYSTEM_ID
        elif s == _RS_E5 or s == _RS_E10:
            if tok == _T_DECL_CLOSE:
                self._rs = self._top
                return _R_ENTITY_COMPLETE
            if s == _RS_E5 and tok == _T_NAME and buf[pos:nxt] == b"NDATA":
                self._rs = _RS_E6
                return _R_ENTITY_NONE
        elif s == _RS_E6:
            if tok == _T_NAME:
                self._rs = _RS_DC
                return _R_ENTITY_NOTATION_NAME
        return self._common(tok)

    def _attlist_role(self, s, tok, buf, pos, nxt):
        name = tok == _T_NAME or tok == _T_PREFIXED_NAME
        if s == _RS_A0:
            if name:
                self._rs = _RS_A1
                return _R_ATTLIST_ELEMENT_NAME
        elif s == _RS_A1:
            if tok == _T_DECL_CLOSE:
                self._rs = self._top
                return _R_ATTLIST_NONE
            if name:
                self._rs = _RS_A2
                return _R_ATTRIBUTE_NAME
        elif s == _RS_A2:
            if tok == _T_NAME:
                kw = buf[pos:nxt].decode("utf-8")
                if kw in _ATT_TYPES:
                    self._rs = _RS_A8
                    self._kwtype = kw
                    return _R_ATTRIBUTE_TYPE
                if kw == "NOTATION":
                    self._rs = _RS_A5
                    return _R_ATTLIST_NONE
            elif tok == _T_OPEN_PAREN:
                self._rs = _RS_A3
                return _R_ATTLIST_NONE
        elif s == _RS_A3:
            if tok == _T_NMTOKEN or name:
                self._rs = _RS_A4
                return _R_ATTRIBUTE_ENUM_VALUE
        elif s == _RS_A4 or s == _RS_A7:
            if tok == _T_CLOSE_PAREN:
                self._rs = _RS_A8
                return _R_ATTLIST_NONE
            if tok == _T_OR:
                self._rs = _RS_A3 if s == _RS_A4 else _RS_A6
                return _R_ATTLIST_NONE
        elif s == _RS_A5:
            if tok == _T_OPEN_PAREN:
                self._rs = _RS_A6
                return _R_ATTLIST_NONE
        elif s == _RS_A6:
            if tok == _T_NAME:
                self._rs = _RS_A7
                return _R_ATTRIBUTE_NOTATION_VALUE
        elif s == _RS_A8:
            if tok == _T_POUND_NAME:
                kw = buf[pos + 1:nxt]
                if kw == b"IMPLIED":
                    self._rs = _RS_A1
                    return _R_IMPLIED
                if kw == b"REQUIRED":
                    self._rs = _RS_A1
                    return _R_REQUIRED
                if kw == b"FIXED":
                    self._rs = _RS_A9
                    return _R_ATTLIST_NONE
            elif tok == _T_LITERAL:
                self._rs = _RS_A1
                return _R_DEFAULT
        elif s == _RS_A9:
            if tok == _T_LITERAL:
                self._rs = _RS_A1
                return _R_FIXED
        return self._common(tok)

    def _element_role(self, s, tok, buf, pos, nxt):
        name = tok == _T_NAME or tok == _T_PREFIXED_NAME
        self._role_none = _R_ELEMENT_NONE
        if s == _RS_EL0:
            if name:
                self._rs = _RS_EL1
                return _R_ELEMENT_NAME
        elif s == _RS_EL1:
            if tok == _T_NAME:
                kw = buf[pos:nxt]
                if kw == b"EMPTY":
                    self._rs = _RS_DC
                    return _R_CONTENT_EMPTY
                if kw == b"ANY":
                    self._rs = _RS_DC
                    return _R_CONTENT_ANY
            elif tok == _T_OPEN_PAREN:
                self._rs = _RS_EL2
                self._level = 1
                return _R_GROUP_OPEN
        elif s == _RS_EL2 or s == _RS_EL6:
            if s == _RS_EL2 and tok == _T_POUND_NAME and buf[pos + 1:nxt] == b"PCDATA":
                self._rs = _RS_EL3
                return _R_CONTENT_PCDATA
            if tok == _T_OPEN_PAREN:
                self._level += 1
                self._rs = _RS_EL6
                return _R_GROUP_OPEN
            if name or tok == _T_NAME_QUESTION or tok == _T_NAME_ASTERISK or \
                    tok == _T_NAME_PLUS:
                self._rs = _RS_EL7
                self._quant = _QUANT.get(tok, 0)
                return _R_CONTENT_ELEMENT
        elif s == _RS_EL3:
            if tok == _T_CLOSE_PAREN or tok == _T_CLOSE_PAREN_ASTERISK:
                self._rs = _RS_DC
                self._level = 0
                self._quant = 0 if tok == _T_CLOSE_PAREN else 2
                return _R_GROUP_CLOSE
            if tok == _T_OR:
                self._rs = _RS_EL4
                return _R_GROUP_CHOICE
        elif s == _RS_EL4:
            if name:
                self._rs = _RS_EL5
                self._quant = 0
                return _R_CONTENT_ELEMENT
        elif s == _RS_EL5:
            if tok == _T_CLOSE_PAREN_ASTERISK:
                self._rs = _RS_DC
                self._level = 0
                self._quant = 2
                return _R_GROUP_CLOSE
            if tok == _T_OR:
                self._rs = _RS_EL4
                return _R_GROUP_CHOICE
        elif s == _RS_EL7:
            if tok == _T_CLOSE_PAREN or tok == _T_CLOSE_PAREN_ASTERISK or \
                    tok == _T_CLOSE_PAREN_QUESTION or tok == _T_CLOSE_PAREN_PLUS:
                self._level -= 1
                if self._level == 0:
                    self._rs = _RS_DC
                self._quant = _QUANT.get(tok, 0)
                return _R_GROUP_CLOSE
            if tok == _T_COMMA:
                self._rs = _RS_EL6
                return _R_GROUP_SEQUENCE
            if tok == _T_OR:
                self._rs = _RS_EL6
                return _R_GROUP_CHOICE
        return self._common(tok)

    def _ptok(self, buf, pos, stop, bad):
        # Scans one prolog token, as Expat's prologTok does. Returns the token and the offset
        # after it, or the offset of the invalid byte for an invalid token.
        end = len(buf)
        if pos >= stop:
            if pos >= end:
                return (_T_NONE, pos)
            return self._edge(pos, bad)[:2]
        b = buf[pos]
        if b == 60:
            i = pos + 1
            if i >= stop:
                if i < end and 0xC0 <= buf[i] <= 0xF4:
                    return (_T_INSTANCE_START, pos)
                return self._edge(i, bad)[:2]
            b = buf[i]
            if b == 33:
                return self._scan_decl(buf, i + 1, stop, bad)
            if b == 63:
                return self._scan_pi(buf, i + 1, stop, bad)[:2]
            if b >= 0xC0 and b <= 0xF4 or self._cls[b] == 2:
                return (_T_INSTANCE_START, pos)
            return (_T_INVALID, i)
        if b == 32 or b == 10 or b == 9 or b == 13:
            if b == 13 and pos + 1 == end:
                return (-_T_PROLOG_S, end)
            i = pos + 1
            while i < stop:
                b = buf[i]
                if b == 32 or b == 10 or b == 9 or b == 13 and i + 1 != end:
                    i += 1
                    continue
                break
            return (_T_PROLOG_S, i)
        if b == 34 or b == 39:
            k = buf.find(b'"' if b == 34 else b"'", pos + 1, stop)
            if k < 0:
                return self._edge(stop, bad)[:2]
            i = k + 1
            if i >= end:
                return (-_T_LITERAL, i)
            b = buf[i]
            if b == 32 or b == 10 or b == 9 or b == 13 or b == 62 or b == 37 or b == 91:
                return (_T_LITERAL, i)
            return (_T_INVALID, i)
        if b == 37:
            i = pos + 1
            if i >= stop:
                return self._edge(i, bad)[:2]
            n = _start_len(buf, i, self._cls)
            if not n:
                b = buf[i]
                if b == 32 or b == 10 or b == 9 or b == 13 or b == 37:
                    return (_T_PERCENT, i)
                return (_T_INVALID, i)
            i = _name_end(buf, i + n, stop, self._cls)
            if i >= stop:
                return self._edge(i, bad)[:2]
            if buf[i] == 59:
                return (_T_PARAM_ENTITY_REF, i + 1)
            return (_T_INVALID, i)
        if b == 44:
            return (_T_COMMA, pos + 1)
        if b == 91:
            return (_T_OPEN_BRACKET, pos + 1)
        if b == 93:
            i = pos + 1
            if i >= end:
                return (-_T_CLOSE_BRACKET, i)
            if buf[i] == 93:
                if i + 2 > end:
                    return (_T_PARTIAL, i)
                if buf[i + 1] == 62:
                    return (_T_COND_SECT_CLOSE, i + 2)
            return (_T_CLOSE_BRACKET, i)
        if b == 40:
            return (_T_OPEN_PAREN, pos + 1)
        if b == 41:
            i = pos + 1
            if i >= end:
                return (-_T_CLOSE_PAREN, i)
            b = buf[i]
            if b == 42:
                return (_T_CLOSE_PAREN_ASTERISK, i + 1)
            if b == 63:
                return (_T_CLOSE_PAREN_QUESTION, i + 1)
            if b == 43:
                return (_T_CLOSE_PAREN_PLUS, i + 1)
            if b == 13 or b == 10 or b == 32 or b == 9 or b == 62 or b == 44 or b == 124 or \
                    b == 41:
                return (_T_CLOSE_PAREN, i)
            return (_T_INVALID, i)
        if b == 124:
            return (_T_OR, pos + 1)
        if b == 62:
            return (_T_DECL_CLOSE, pos + 1)
        if b == 35:
            i = pos + 1
            if i >= stop:
                return self._edge(i, bad)[:2]
            n = _start_len(buf, i, self._cls)
            if not n:
                return (_T_INVALID, i)
            i = _name_end(buf, i + n, stop, self._cls)
            if i >= stop:
                if i < end:
                    return self._edge(i, bad)[:2]
                return (-_T_POUND_NAME, i)
            b = buf[i]
            if b == 13 or b == 10 or b == 32 or b == 9 or b == 41 or b == 62 or b == 37 or \
                    b == 124:
                return (_T_POUND_NAME, i)
            return (_T_INVALID, i)
        return self._scan_pname(buf, pos, stop, bad)

    def _scan_pname(self, buf, pos, stop, bad):
        cls = self._cls
        end = len(buf)
        n = _start_len(buf, pos, cls)
        if n:
            tok = _T_NAME
        else:
            b = buf[pos]
            if 48 <= b <= 57 or b == 46 or b == 45 or b == 58:
                n = 1
            elif b >= 0xC0 and b < 0xF0:
                n = 2 if b < 0xE0 else 3
                if _name_end(buf, pos, pos + n, cls) != pos + n:
                    return (_T_INVALID, pos)
            else:
                return (_T_INVALID, pos)
            tok = _T_NMTOKEN
        i = pos + n
        while True:
            i = _name_end(buf, i, stop, cls)
            if i >= stop:
                if i < end:
                    return self._edge(i, bad)[:2]
                return (-tok, i)
            b = buf[i]
            if b == 62 or b == 41 or b == 44 or b == 124 or b == 91 or b == 37 or b == 32 or \
                    b == 10 or b == 9 or b == 13:
                return (tok, i)
            if b == 58:
                i += 1
                if tok == _T_NAME:
                    if i >= end:
                        return (_T_PARTIAL, i)
                    tok = _T_PREFIXED_NAME
                    if i >= stop or _name_end(buf, i, stop, cls) == i:
                        tok = _T_NMTOKEN
                elif tok == _T_PREFIXED_NAME:
                    tok = _T_NMTOKEN
                continue
            if b == 43 or b == 42 or b == 63:
                if tok == _T_NMTOKEN:
                    return (_T_INVALID, i)
                return (_NAME_SUFFIX[b], i + 1)
            return (_T_INVALID, i)

    def _scan_decl(self, buf, i, stop, bad):
        # Scans markup after `<!` in the prolog: a comment, a conditional section, or the
        # keyword that opens a declaration.
        if i >= stop:
            return self._edge_a(buf, i, bad)[:2]
        b = buf[i]
        if b == 45:
            return self._scan_comment(buf, i + 1, stop, bad)[:2]
        if b == 91:
            return (_T_COND_SECT_OPEN, i + 1)
        n = self._decl_char(buf, i, b)
        if not n:
            return (_T_INVALID, i)
        end = len(buf)
        while True:
            i += n
            if i >= stop:
                return self._edge_a(buf, i, bad)[:2]
            b = buf[i]
            if b == 37:
                if i + 2 > end:
                    return (_T_PARTIAL, i)
                c = buf[i + 1]
                if c == 32 or c == 10 or c == 9 or c == 13 or c == 37:
                    return (_T_INVALID, i)
                return (_T_DECL_OPEN, i)
            if b == 32 or b == 10 or b == 9 or b == 13:
                return (_T_DECL_OPEN, i)
            n = self._decl_char(buf, i, b)
            if not n:
                return (_T_INVALID, i)

    def _decl_char(self, buf, i, b):
        # Returns the length of a character a declaration keyword may hold at `i`, or zero.
        # In a one-byte encoding every name start character counts, as in Expat's tables.
        if 65 <= b <= 90 or 97 <= b <= 122 or b == 95 or b == 58 and not self._ns:
            return 1
        if b >= 0x80 and self._kind == 1:
            return _start_len(buf, i, self._cls)
        return 0

    def _prolog(self):
        # Reads prolog and DTD tokens, as Expat's doProlog does, until the root element starts
        # or the buffer ends inside a token. Internal parameter entities expand through
        # `frames`.
        buf = self.buf
        end = len(buf)
        bad = self._bad
        stop = min(bad, self._tail, end)
        final = self._final
        pos = self._pos
        base = self._base
        frames = None
        ref = -1
        try:
            while True:
                tok, nxt = self._ptok(buf, pos, stop, bad)
                if tok <= 0:
                    if frames:
                        if tok == _T_NONE:
                            between = frames[-1][6]
                            if between and self._rs != self._top:
                                raise _XErr(29, pos)
                            buf, end, stop, bad, pos, ref, between, ent = frames.pop()
                            ent.open = False
                            continue
                        if tok == _T_INVALID:
                            raise _XErr(4, nxt)
                        if tok == _T_PARTIAL or tok == _T_PARTIAL_CHAR:
                            raise _XErr(5, pos)
                        tok = -tok
                    else:
                        if tok == _T_INVALID:
                            raise _XErr(4, nxt)
                        if not final:
                            self._pos = pos
                            return True
                        if tok == _T_PARTIAL:
                            raise _XErr(5, pos)
                        if tok == _T_PARTIAL_CHAR:
                            raise _XErr(6, pos)
                        if tok == _T_NONE and self._odd:
                            raise _XErr(5, pos)
                        if tok == _T_NONE:
                            if self._st == 4:
                                if self._rs != self._top and self._rs != _RS_EX0:
                                    raise _XErr(29, pos)
                                self._pos = pos
                                return True
                            raise _XErr(3, pos)
                        tok = -tok
                if ref < 0:
                    self._ev = base + pos
                role = self._xmlrole(tok, buf, pos, nxt)
                act = self._do_role(role, tok, buf, pos, nxt, ref >= 0)
                if act is True:
                    if self._dslot is not None:
                        self._report_default(buf[pos:nxt], ref < 0)
                elif act is not False:
                    if act == 1:
                        self._pos = pos
                        self._st = 1
                        return False
                    if act == 2:
                        self._flush_pending()
                        buf = self.buf
                        end = len(buf)
                        bad = self._bad
                        stop = min(bad, self._tail, end)
                    elif act == 3:
                        nxt = self._ignore_sect(buf, nxt, stop, bad, final, ref >= 0)
                        if nxt < 0:
                            self._pos = pos
                            return True
                    else:
                        if frames is None:
                            frames = []
                        frames.append((buf, end, stop, bad, nxt, ref, role == _R_PARAM_ENTITY_REF,
                                       act))
                        act.open = True
                        if ref < 0:
                            ref = base + pos
                        if act.data is None:
                            act.data = act.value.encode("utf-8")
                        buf = act.data
                        end = stop = len(buf)
                        bad = _NO_BAD
                        pos = 0
                        continue
                pos = nxt
        except _XErr as err:
            err.pos = ref if ref >= 0 else base + err.pos
            raise

    def _ignore_sect(self, buf, i, stop, bad, final, inent):
        # Skips the body of an IGNORE section up to its matching `]]>`.
        depth = 1
        while True:
            a = buf.find(b"<![", i, stop)
            c = buf.find(b"]]>", i, stop)
            if c < 0:
                if inent or final:
                    raise _XErr(4 if stop == bad else 5, stop)
                return -1
            if 0 <= a < c:
                depth += 1
                i = a + 3
                continue
            depth -= 1
            i = c + 3
            if not depth:
                return i

    def _literal(self, buf, pos, nxt):
        return buf[pos + 1:nxt - 1].decode("utf-8")

    def _check_pubid(self, buf, pos, nxt):
        for i in range(pos + 1, nxt - 1):
            if buf[i] not in _PUBID:
                raise _XErr(32, i)

    def _ext_subset(self):
        dtd = self._dtd
        ent = dtd.param.get("#")
        if ent is None:
            ent = dtd.param["#"] = _Entity("#", True, False)
        return ent

    def _not_standalone(self):
        if not self._dtd.standalone and self.NotStandaloneHandler is not None:
            rc = self._rc(self._cb("NotStandaloneHandler", ()), "NotStandalone")
            if rc == 0:
                raise _XErr(22, self._ev - self._base if self._ev is not None else 0)

    def _load_subset(self, ent):
        # Asks the application for the external DTD subset. Returns whether it read it.
        dtd = self._dtd
        dtd.param_read = False
        rc = self._rc(self._cb("ExternalEntityRefHandler",
                                   (None, ent.base, ent.system, ent.public)),
                          "ExternalEntityRef")
        if rc == 0:
            raise _XErr(21, self._ev - self._base)
        return dtd.param_read

    def _do_role(self, role, tok, buf, pos, nxt, inent):
        # Carries out a prolog role. Returns whether the default handler receives the token,
        # or an action for `_prolog`.
        dtd = self._dtd
        if role == _R_NONE:
            return True
        if role == _R_ERROR:
            if tok == _T_PARAM_ENTITY_REF:
                raise _XErr(10, pos)
            if tok == _T_XML_DECL:
                raise _XErr(17, pos)
            raise _XErr(2, pos)
        if role == _R_PI:
            self._pi(buf, pos, nxt)
            return False
        if role == _R_COMMENT:
            if self.CommentHandler is not None:
                self._cb("CommentHandler", (_newlines(buf[pos + 4:nxt - 3].decode("utf-8")),))
            elif self._dslot is not None:
                self._default(buf[pos:nxt])
            return False
        if role == _R_XML_DECL or role == _R_TEXT_DECL:
            self._xml_decl(buf, pos, nxt, role == _R_TEXT_DECL)
            return 2
        if role == _R_INSTANCE_START:
            if self._foreign:
                had = dtd.has_param_refs
                dtd.has_param_refs = True
                if self._pe_parsing and self.ExternalEntityRefHandler is not None:
                    ent = self._ext_subset()
                    ent.base = self.base
                    if self._load_subset(ent):
                        self._not_standalone()
                    else:
                        dtd.has_param_refs = had
            return 1
        if role <= _R_DOCTYPE_CLOSE:
            return self._doctype_role(role, buf, pos, nxt)
        if role <= _R_ENTITY_NOTATION_NAME:
            return self._entity_decl_role(role, buf, pos, nxt, inent)
        if role <= _R_NOTATION_PUBLIC_ID:
            return self._notation_role(role, buf, pos, nxt)
        if role <= _R_FIXED:
            return self._attlist_decl_role(role, buf, pos, nxt)
        if role <= _R_CONTENT_ELEMENT:
            return self._element_decl_role(role, buf, pos, nxt)
        if role == _R_IGNORE_SECT:
            if self._dslot is not None:
                self._default(buf[pos:nxt])
            return 3
        return self._pe_ref(role, buf, pos, nxt, inent)

    def _doctype_role(self, role, buf, pos, nxt):
        dtd = self._dtd
        handler = self.StartDoctypeDeclHandler is not None
        if role == _R_DOCTYPE_NONE:
            return not handler
        if role == _R_DOCTYPE_NAME:
            self._dt_sys = None
            if handler:
                self._dt_name = buf[pos:nxt].decode("utf-8")
                self._dt_pub = None
                return False
            return True
        if role == _R_DOCTYPE_PUBLIC_ID:
            self._check_pubid(buf, pos, nxt)
            self._foreign = False
            self._decl_ent = self._ext_subset()
            dtd.has_param_refs = True
            pub = _public_id(self._literal(buf, pos, nxt))
            if dtd.keep:
                self._decl_ent.public = pub
            if handler:
                self._dt_pub = pub
                return False
            return True
        if role == _R_DOCTYPE_SYSTEM_ID:
            self._dt_sys = self._literal(buf, pos, nxt)
            if not self._pe_parsing:
                self._not_standalone()
            if self._decl_ent is None:
                self._decl_ent = self._ext_subset()
                self._decl_ent.public = None
            if dtd.keep:
                self._decl_ent.system = self._dt_sys
                self._decl_ent.base = self.base
            return not handler
        if role == _R_DOCTYPE_INTERNAL_SUBSET:
            if handler:
                self._cb("StartDoctypeDeclHandler", (self._intern(self._dt_name),
                         self._intern(self._dt_sys), self._intern(self._dt_pub), 1))
                self._dt_name = None
                return False
            return True
        hd = True
        if self._dt_name is not None:
            if handler:
                self._cb("StartDoctypeDeclHandler", (self._intern(self._dt_name),
                         self._intern(self._dt_sys), self._intern(self._dt_pub), 0))
                hd = False
            self._dt_name = None
        if self._dt_sys is not None or self._foreign:
            had = dtd.has_param_refs
            dtd.has_param_refs = True
            if self._pe_parsing and self.ExternalEntityRefHandler is not None:
                ent = self._ext_subset()
                if self._foreign:
                    ent.base = self.base
                if self._load_subset(ent):
                    self._not_standalone()
                elif self._dt_sys is None:
                    dtd.has_param_refs = had
            self._foreign = False
        self._decl_ent = None
        if self.EndDoctypeDeclHandler is not None:
            self._cb("EndDoctypeDeclHandler", ())
            hd = False
        return hd

    def _entity_decl_role(self, role, buf, pos, nxt, inent):
        dtd = self._dtd
        handler = self.EntityDeclHandler is not None
        if role == _R_ENTITY_NONE:
            return not (dtd.keep and handler)
        if role == _R_GENERAL_ENTITY_NAME or role == _R_PARAM_ENTITY_NAME:
            self._decl_ent = None
            if not dtd.keep:
                return True
            name = buf[pos:nxt].decode("utf-8")
            if role == _R_GENERAL_ENTITY_NAME:
                table = dtd.general
                if buf[pos:nxt] in _PREDEFINED:
                    return True
            else:
                table = dtd.param
            if name in table:
                return True
            ent = table[name] = _Entity(name, role == _R_PARAM_ENTITY_NAME,
                                        self._parent is None and not inent)
            self._decl_ent = ent
            return not handler
        ent = self._decl_ent
        if role == _R_ENTITY_VALUE:
            if not dtd.keep:
                return True
            out = []
            try:
                self._entity_value(buf, pos + 1, nxt - 1, inent, out)
                err = None
            except _XErr as e:
                err = e
                self._ev = self._base + e.pos if not inent else self._ev
            hd = True
            if ent is not None:
                ent.value = "".join(out)
                if handler:
                    self._cb("EntityDeclHandler", (self._intern(ent.name), int(ent.is_param),
                                                   ent.value, self._intern(self.base), None,
                                                   None, None))
                    hd = False
            if err is not None:
                raise err
            return hd
        if role == _R_ENTITY_PUBLIC_ID:
            self._check_pubid(buf, pos, nxt)
            if dtd.keep and ent is not None:
                ent.public = _public_id(self._literal(buf, pos, nxt))
                return not handler
            return True
        if not dtd.keep or ent is None:
            return True
        if role == _R_ENTITY_SYSTEM_ID:
            ent.system = self._literal(buf, pos, nxt)
            ent.base = self.base
            return not handler
        if role == _R_ENTITY_COMPLETE:
            if handler:
                self._cb("EntityDeclHandler", (self._intern(ent.name), int(ent.is_param), None,
                                               self._intern(ent.base), self._intern(ent.system),
                                               self._intern(ent.public), None))
                return False
            return True
        ent.notation = buf[pos:nxt].decode("utf-8")
        if self.UnparsedEntityDeclHandler is not None:
            self._cb("UnparsedEntityDeclHandler", (self._intern(ent.name),
                     self._intern(ent.base), self._intern(ent.system), self._intern(ent.public),
                     self._intern(ent.notation)))
            return False
        if handler:
            self._cb("EntityDeclHandler", (self._intern(ent.name), 0, None,
                     self._intern(ent.base), self._intern(ent.system), self._intern(ent.public),
                     self._intern(ent.notation)))
            return False
        return True

    def _notation_role(self, role, buf, pos, nxt):
        handler = self.NotationDeclHandler is not None
        if role == _R_NOTATION_NONE:
            return not handler
        if role == _R_NOTATION_NAME:
            self._decl_not_pub = None
            self._decl_not_name = None
            if handler:
                self._decl_not_name = buf[pos:nxt].decode("utf-8")
                return False
            return True
        if role == _R_NOTATION_PUBLIC_ID:
            self._check_pubid(buf, pos, nxt)
            if self._decl_not_name is not None:
                self._decl_not_pub = _public_id(self._literal(buf, pos, nxt))
                return False
            return True
        if role == _R_NOTATION_SYSTEM_ID:
            if self._decl_not_name is not None and handler:
                self._cb("NotationDeclHandler", (self._intern(self._decl_not_name),
                         self._intern(self.base), self._intern(self._literal(buf, pos, nxt)),
                         self._intern(self._decl_not_pub)))
                return False
            return True
        if self._decl_not_pub is not None and handler:
            self._cb("NotationDeclHandler", (self._intern(self._decl_not_name),
                     self._intern(self.base), None, self._intern(self._decl_not_pub)))
            return False
        return True

    def _attlist_decl_role(self, role, buf, pos, nxt):
        dtd = self._dtd
        handler = dtd.keep and self.AttlistDeclHandler is not None
        if role == _R_ATTLIST_NONE:
            return not handler
        if role == _R_ATTLIST_ELEMENT_NAME:
            self._decl_el = buf[pos:nxt].decode("utf-8")
            return not handler
        if role == _R_ATTRIBUTE_NAME:
            self._decl_att = buf[pos:nxt].decode("utf-8")
            self._decl_att_cdata = False
            self._decl_att_type = None
            self._decl_att_id = False
            return not handler
        if role == _R_ATTRIBUTE_TYPE:
            self._decl_att_cdata = self._kwtype == "CDATA"
            self._decl_att_id = self._kwtype == "ID"
            self._decl_att_type = self._kwtype
            return not handler
        if role == _R_ATTRIBUTE_ENUM_VALUE or role == _R_ATTRIBUTE_NOTATION_VALUE:
            if handler:
                t = self._decl_att_type
                if t is not None:
                    t += "|"
                elif role == _R_ATTRIBUTE_NOTATION_VALUE:
                    t = "NOTATION("
                else:
                    t = "("
                self._decl_att_type = t + buf[pos:nxt].decode("utf-8")
                return False
            return True
        if not dtd.keep:
            return True
        value = None
        if role == _R_DEFAULT or role == _R_FIXED:
            value = self._att_value(buf, pos + 1, nxt - 1, self._decl_att_cdata, pos, False,
                                    True)
        defs = dtd.atts.get(self._decl_el)
        if defs is None:
            defs = dtd.atts[self._decl_el] = []
        add = True
        if value is not None or self._decl_att_id:
            for d in defs:
                if d[0] == self._decl_att:
                    add = False
                    break
        if add:
            defs.append([self._decl_att, value, self._decl_att_cdata])
        t = self._decl_att_type
        if self.AttlistDeclHandler is not None and t is not None:
            if t[0] == "(" or t[:2] == "NO":
                t += ")"
            self._cb("AttlistDeclHandler", (self._intern(self._decl_el),
                     self._intern(self._decl_att), t, value,
                     int(role == _R_REQUIRED or role == _R_FIXED)))
            return False
        return True

    def _element_decl_role(self, role, buf, pos, nxt):
        handler = self.ElementDeclHandler is not None
        if role == _R_ELEMENT_NONE:
            return not handler
        if role == _R_ELEMENT_NAME:
            if handler:
                self._decl_el = buf[pos:nxt].decode("utf-8")
                self._in_eldecl = True
                self._model = []
                return False
            return True
        if role == _R_CONTENT_ANY or role == _R_CONTENT_EMPTY:
            if self._in_eldecl:
                self._in_eldecl = False
                if handler:
                    self._cb("ElementDeclHandler", (self._intern(self._decl_el),
                             (2 if role == _R_CONTENT_ANY else 1, 0, None, ())))
                    return False
            return True
        level = self._level
        if role == _R_GROUP_OPEN:
            del self._connectors[level:]
            while len(self._connectors) <= level:
                self._connectors.append(0)
            if self._in_eldecl:
                self._model.append([6, 0, None, []])
                return not handler
            return True
        if role == _R_GROUP_SEQUENCE or role == _R_GROUP_CHOICE:
            want = 44 if role == _R_GROUP_SEQUENCE else 124
            have = self._connectors[level]
            if have and have != want:
                raise _XErr(2, pos)
            if role == _R_GROUP_CHOICE and self._in_eldecl and not have and \
                    self._model[-1][0] != 3:
                self._model[-1][0] = 5
            self._connectors[level] = want
            return not (self._in_eldecl and handler)
        if role == _R_CONTENT_PCDATA:
            if self._in_eldecl:
                self._model[-1][0] = 3
                return not handler
            return True
        if role == _R_CONTENT_ELEMENT:
            if self._in_eldecl:
                end = nxt if self._quant == 0 else nxt - 1
                self._model[-1][3].append((4, self._quant, buf[pos:end].decode("utf-8"), ()))
                return not handler
            return True
        if not self._in_eldecl:
            return True
        group = self._model.pop()
        node = (group[0], self._quant, None, tuple(group[3]))
        if self._model:
            self._model[-1][3].append(node)
            return not handler
        self._in_eldecl = False
        if handler:
            self._cb("ElementDeclHandler", (self._intern(self._decl_el), node))
            return False
        return True

    def _pe_ref(self, role, buf, pos, nxt, inent):
        # Handles a reference to a parameter entity in the DTD.
        dtd = self._dtd
        dtd.has_param_refs = True
        if not self._pe_parsing:
            dtd.keep = dtd.standalone
        else:
            name = buf[pos + 1:nxt - 1].decode("utf-8")
            ent = dtd.param.get(name)
            if self._doc_entity and dtd.standalone and not inent:
                if ent is None:
                    raise _XErr(11, pos)
                if not ent.internal:
                    raise _XErr(24, pos)
            elif ent is None:
                dtd.keep = dtd.standalone
                if role == _R_PARAM_ENTITY_REF and self.SkippedEntityHandler is not None:
                    self._cb("SkippedEntityHandler", (self._intern(name), 1))
                    return False
                return True
            if ent.open:
                raise _XErr(12, pos)
            if ent.value is not None:
                return ent
            if self.ExternalEntityRefHandler is not None:
                dtd.param_read = False
                ent.open = True
                try:
                    rc = self._rc(self._cb("ExternalEntityRefHandler",
                                               (None, ent.base, ent.system, ent.public)),
                                      "ExternalEntityRef")
                finally:
                    ent.open = False
                if rc == 0:
                    raise _XErr(21, pos)
                if not dtd.param_read:
                    dtd.keep = dtd.standalone
                return False
            dtd.keep = dtd.standalone
            return True
        self._not_standalone()
        return True

    def _xml_decl(self, buf, pos, nxt, gen):
        # Parses an XML or text declaration, as Expat's processXmlDecl does.
        code = 31 if gen else 30
        end = nxt - 2
        version = None
        encoding = None
        encpos = 0
        standalone = -1
        r = _pseudo(buf, pos + 5, end, code)
        if r is None:
            raise _XErr(code, pos + 5)
        n0, n1, v0, v1, i = r
        name = buf[n0:n1]
        if name != b"version":
            if not gen:
                raise _XErr(code, n0)
        else:
            version = buf[v0:v1].decode("ascii")
            r = _pseudo(buf, i, end, code)
            if r is None:
                if gen:
                    raise _XErr(code, i)
            else:
                n0, n1, v0, v1, i = r
                name = buf[n0:n1]
        if r is not None and name == b"encoding":
            c = buf[v0]
            if not (65 <= c <= 90 or 97 <= c <= 122):
                raise _XErr(code, v0)
            encoding = buf[v0:v1].decode("ascii")
            encpos = v0
            r = _pseudo(buf, i, end, code)
            if r is not None:
                n0, n1, v0, v1, i = r
                name = buf[n0:n1]
        if r is not None:
            if name != b"standalone" or gen:
                raise _XErr(code, n0)
            value = buf[v0:v1]
            if value == b"yes":
                standalone = 1
            elif value == b"no":
                standalone = 0
            else:
                raise _XErr(code, v0)
            while i < end and buf[i] in _SPACE:
                i += 1
            if i != end:
                raise _XErr(code, i)
        if gen and encoding is None:
            raise _XErr(code, i)
        if not gen and standalone == 1:
            self._dtd.standalone = True
            if self._pe_parsing == 1:
                self._pe_parsing = 0
        if self.XmlDeclHandler is not None:
            self._cb("XmlDeclHandler", (version, encoding, standalone))
        elif self._dslot is not None:
            self._default(buf[pos:nxt])
        if encoding is not None:
            self._switch_encoding(encoding, encpos)

    def _entity_value(self, buf, i, e, inent, out):
        # Collects the replacement text of an entity value literal in `out`, as Expat's
        # storeEntityValue does: character references expand and general references stay.
        dtd = self._dtd
        while i < e:
            k = e
            for ch in (b"&", b"%", b"\r", b"\n"):
                j = buf.find(ch, i, k)
                if j >= 0:
                    k = j
            if k > i:
                out.append(buf[i:k].decode("utf-8"))
                i = k
                continue
            b = buf[i]
            if b == 13:
                out.append("\n")
                i += 2 if i + 1 < e and buf[i + 1] == 10 else 1
            elif b == 10:
                out.append("\n")
                i += 1
            elif b == 38:
                tok, nx = self._scan_ref(buf, i + 1, e, _NO_BAD)
                if tok == _T_INVALID and nx < e:
                    raise _XErr(4, nx)
                if tok <= 0:
                    raise _XErr(4, i)
                if buf[i + 1] == 35:
                    n = _char_ref(buf[i:nx])
                    if n < 0:
                        raise _XErr(14, i)
                    out.append(chr(n))
                else:
                    out.append(buf[i:nx].decode("utf-8"))
                i = nx
            else:
                j = i + 1
                n = _start_len(buf, j, self._cls) if j < e else 0
                if not n:
                    raise _XErr(4, j) if j < e else _XErr(4, i)
                j = _name_end(buf, j + n, e, self._cls)
                if j >= e:
                    raise _XErr(4, i)
                if buf[j] != 59:
                    raise _XErr(4, j)
                if self._doc_entity and not inent:
                    raise _XErr(10, i)
                ent = dtd.param.get(buf[i + 1:j].decode("utf-8"))
                if ent is not None and ent.value is not None:
                    out.append(ent.value)
                elif ent is None:
                    dtd.keep = dtd.standalone
                i = j + 1

    def _epilog(self):
        # Reads what follows the root element: white space, comments, and processing
        # instructions.
        buf = self.buf
        end = len(buf)
        bad = self._bad
        stop = min(bad, self._tail, end)
        pos = self._pos
        base = self._base
        try:
            while True:
                tok, nxt = self._ptok(buf, pos, stop, bad)
                self._ev = base + pos
                if tok == -_T_PROLOG_S:
                    if self._dslot is not None:
                        self._report_default(buf[pos:end], True)
                    self._pos = end
                    if self._final:
                        # Expat leaves the position at the start of a trailing carriage return.
                        self._evfix = base + pos
                    return True
                if tok == _T_NONE:
                    if self._odd and self._final:
                        raise _XErr(5, pos)
                    self._pos = pos
                    return True
                if tok == _T_PROLOG_S:
                    if self._dslot is not None:
                        self._report_default(buf[pos:nxt], True)
                elif tok == _T_PI:
                    self._pi(buf, pos, nxt)
                elif tok == _T_COMMENT:
                    if self.CommentHandler is not None:
                        self._cb("CommentHandler",
                                 (_newlines(buf[pos + 4:nxt - 3].decode("utf-8")),))
                    elif self._dslot is not None:
                        self._default(buf[pos:nxt])
                elif tok == _T_INVALID:
                    raise _XErr(4, nxt)
                elif tok == _T_PARTIAL or tok == _T_PARTIAL_CHAR:
                    if not self._final:
                        self._pos = pos
                        return True
                    raise _XErr(5 if tok == _T_PARTIAL else 6, pos)
                else:
                    raise _XErr(9, pos)
                pos = nxt
        except _XErr as err:
            err.pos += base
            raise

    def _ext_start(self):
        # Reads the optional text declaration of an external parsed entity, then starts its
        # content.
        buf = self.buf
        pos = self._pos
        end = len(buf)
        if pos >= end and not self._final:
            return True
        if pos < end and buf[pos] == 60:
            bad = self._bad
            stop = min(bad, self._tail, end)
            tok, nxt, ne, atts = self._scan_lt(buf, pos, stop, bad)
            if tok == _T_PARTIAL and not self._final:
                return True
            if tok == _T_XML_DECL:
                self._ev = self._base + pos
                try:
                    self._xml_decl(buf, pos, nxt, True)
                except _XErr as err:
                    err.pos += self._base
                    raise
                self._pos = nxt
                self._flush_pending()
        self._st = 1
        return False


def _pseudo(buf, i, end, code):
    # Parses one pseudo-attribute of an XML declaration, as Expat's parsePseudoAttribute
    # does. Returns None when only white space remains.
    if i == end:
        return None
    if buf[i] not in _SPACE:
        raise _XErr(code, i)
    i += 1
    while i < end and buf[i] in _SPACE:
        i += 1
    if i == end:
        return None
    n0 = i
    while True:
        if i >= end or buf[i] >= 128:
            raise _XErr(code, i)
        c = buf[i]
        if c == 61:
            n1 = i
            break
        if c in _SPACE:
            n1 = i
            i += 1
            while i < end and buf[i] in _SPACE:
                i += 1
            if i >= end or buf[i] != 61:
                raise _XErr(code, i)
            break
        i += 1
    if n1 == n0:
        raise _XErr(code, i)
    i += 1
    while i < end and buf[i] in _SPACE:
        i += 1
    if i >= end or buf[i] != 34 and buf[i] != 39:
        raise _XErr(code, i)
    q = buf[i]
    i += 1
    v0 = i
    while True:
        if i >= end:
            raise _XErr(code, i)
        c = buf[i]
        if c == q:
            break
        if not (97 <= c <= 122 or 65 <= c <= 90 or 48 <= c <= 57 or c == 46 or c == 45 or
                c == 95):
            raise _XErr(code, i)
        i += 1
    return (n0, n1, v0, i, i + 1)


# The states of the prolog machine, named after the functions of Expat's xmlrole.c.
(_RS_P0, _RS_P1, _RS_P2, _RS_DT0, _RS_DT1, _RS_DT2, _RS_DT3, _RS_DT4, _RS_DT5, _RS_IS,
 _RS_E0, _RS_E1, _RS_E2, _RS_E3, _RS_E4, _RS_E5, _RS_E6, _RS_E7, _RS_E8, _RS_E9, _RS_E10,
 _RS_N0, _RS_N1, _RS_N2, _RS_N3, _RS_N4, _RS_A0, _RS_A1, _RS_A2, _RS_A3, _RS_A4, _RS_A5,
 _RS_A6, _RS_A7, _RS_A8, _RS_A9, _RS_EL0, _RS_EL1, _RS_EL2, _RS_EL3, _RS_EL4, _RS_EL5, _RS_EL6,
 _RS_EL7, _RS_DC, _RS_ERR, _RS_EX0, _RS_EX1, _RS_CS0, _RS_CS1, _RS_CS2) = range(51)
# The roles of prolog tokens, grouped by declaration in the order `_do_role` tests them.
_R_ERROR = -1
(_R_NONE, _R_PI, _R_COMMENT, _R_XML_DECL, _R_TEXT_DECL, _R_INSTANCE_START, _R_DOCTYPE_NONE,
 _R_DOCTYPE_NAME, _R_DOCTYPE_SYSTEM_ID, _R_DOCTYPE_PUBLIC_ID, _R_DOCTYPE_INTERNAL_SUBSET,
 _R_DOCTYPE_CLOSE, _R_ENTITY_NONE, _R_GENERAL_ENTITY_NAME, _R_PARAM_ENTITY_NAME,
 _R_ENTITY_VALUE, _R_ENTITY_SYSTEM_ID, _R_ENTITY_PUBLIC_ID, _R_ENTITY_COMPLETE,
 _R_ENTITY_NOTATION_NAME, _R_NOTATION_NONE, _R_NOTATION_NAME, _R_NOTATION_SYSTEM_ID,
 _R_NOTATION_NO_SYSTEM_ID, _R_NOTATION_PUBLIC_ID, _R_ATTLIST_NONE, _R_ATTLIST_ELEMENT_NAME,
 _R_ATTRIBUTE_NAME, _R_ATTRIBUTE_TYPE, _R_ATTRIBUTE_ENUM_VALUE, _R_ATTRIBUTE_NOTATION_VALUE,
 _R_IMPLIED, _R_REQUIRED, _R_DEFAULT, _R_FIXED, _R_ELEMENT_NONE, _R_ELEMENT_NAME,
 _R_CONTENT_ANY, _R_CONTENT_EMPTY, _R_CONTENT_PCDATA, _R_GROUP_OPEN, _R_GROUP_CLOSE,
 _R_GROUP_CHOICE, _R_GROUP_SEQUENCE, _R_CONTENT_ELEMENT, _R_IGNORE_SECT, _R_PARAM_ENTITY_REF,
 _R_INNER_PARAM_ENTITY_REF) = range(48)
