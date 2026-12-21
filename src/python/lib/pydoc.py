"""Generate Python documentation in text for interactive use.

At the Python interactive prompt, calling help(thing) on a Python object
documents the object, and calling help() starts up an interactive
help session.

Ported from CPython 3.14's `Lib/pydoc.py` (PSF license) and trimmed to its text renderer.
It has no HTML renderer, no server and no pager: the machine has no terminal, so text goes
to `sys.stdout` as CPython's plain pager writes it. The parts of `inspect` it needs are
inlined, signatures come from code objects and `__text_signature__`, and a builtin's
docstring comes from the machine's table of CPython's. Topic and keyword pages need
`pydoc_data`, which the machine leaves out, so they print CPython's message for its absence.
A module of this name on `sys.path` replaces it."""

import builtins
import sys

__all__ = ['help']

_function_type = type(lambda: 0)
_builtin_type = type(len)
_method_descriptor_type = type(str.join)
_getset_type = type(int.real)
_module_type = type(sys)


class _C:
    def m(self):
        pass


_method_type = type(_C().m)
del _C

_hidden = {'__author__', '__builtins__', '__cached__', '__credits__', '__date__', '__doc__',
           '__file__', '__spec__', '__loader__', '__module__', '__name__', '__package__',
           '__path__', '__qualname__', '__slots__', '__version__', '__static_attributes__',
           '__firstlineno__', '__annotate_func__', '__annotations_cache__'}

# The help texts and the builtins' docstrings come from CPython 3.15, the version
# `sys.version_info` reports, so the help utility and its links name it.
_docs_version = '3.15'

# The marker of a parameter without a default.
_empty = object()

_slot_docs = {'__dict__': 'dictionary for instance variables',
              '__weakref__': 'list of weak references to the object'}


def _isclass(o):
    return isinstance(o, type)


def _isfunction(o):
    return isinstance(o, _function_type)


def _ismethod(o):
    return isinstance(o, _method_type)


def _isbuiltin(o):
    return isinstance(o, _builtin_type)


def _ismethoddescriptor(o):
    if isinstance(o, _method_descriptor_type):
        return True
    if _isclass(o) or _ismethod(o) or _isfunction(o) or isinstance(o, _getset_type):
        return False
    tp = type(o)
    return hasattr(tp, '__get__') and not hasattr(tp, '__set__')


def _isdatadescriptor(o):
    if isinstance(o, _getset_type):
        return True
    if _isclass(o) or _ismethod(o) or _isfunction(o):
        return False
    tp = type(o)
    return hasattr(tp, '__set__') or hasattr(tp, '__delete__')


def _isroutine(o):
    return (_isbuiltin(o) or _isfunction(o) or _ismethod(o)
            or _ismethoddescriptor(o))


def _isproperty(o):
    return isinstance(o, property) and not isinstance(o, _getset_type)


def cleandoc(doc):
    """Clean up indentation from docstrings."""
    lines = doc.expandtabs().split('\n')
    margin = sys.maxsize
    for line in lines[1:]:
        content = len(line.lstrip(' '))
        if content:
            margin = min(margin, len(line) - content)
    if lines:
        lines[0] = lines[0].lstrip(' ')
    if margin < sys.maxsize:
        for i in range(1, len(lines)):
            lines[i] = lines[i][margin:]
    while lines and not lines[-1]:
        lines.pop()
    while lines and not lines[0]:
        lines.pop(0)
    return '\n'.join(lines)


def _getowndoc(obj):
    """Get the documentation string for an object if it is not
    inherited from its class."""
    try:
        doc = object.__getattribute__(obj, '__doc__')
        if doc is None:
            return None
        if obj is not type:
            typedoc = type(obj).__doc__
            if isinstance(typedoc, str) and typedoc == doc:
                return None
        return doc
    except AttributeError:
        return None


def _finddoc(obj, cls=None):
    # The class whose bases may document `obj` under its name: the class the caller documents
    # for a function, since the machine keeps no `_sitebuiltins` module to look it up in.
    if _ismethod(obj):
        name = obj.__func__.__name__
        cls = obj.__self__ if _isclass(obj.__self__) else type(obj.__self__)
    elif _isfunction(obj):
        name = obj.__name__
        if cls is None:
            cls = sys.modules.get(obj.__module__)
            for part in obj.__qualname__.split('.')[:-1]:
                cls = getattr(cls, part, None)
        if not _isclass(cls) or getattr(cls, name, None) is not obj:
            return None
    elif _isbuiltin(obj) or _ismethoddescriptor(obj) or _isdatadescriptor(obj):
        name = getattr(obj, '__name__', None)
        cls = getattr(obj, '__objclass__', None)
        if cls is None:
            self = getattr(obj, '__self__', None)
            cls = self if _isclass(self) else type(self)
        if name is None or not hasattr(cls, name):
            return None
    else:
        return None
    for base in cls.__mro__:
        try:
            doc = _getowndoc(getattr(base, name))
        except AttributeError:
            continue
        if doc is not None:
            return doc
    return None


def _getdoc(obj, cls=None):
    doc = _getowndoc(obj)
    if doc is None:
        try:
            doc = _finddoc(obj, cls)
        except (AttributeError, TypeError):
            return None
    if not isinstance(doc, str):
        return None
    return cleandoc(doc)


def getdoc(object, cls=None):
    """Get the doc string or comments for an object."""
    result = (_getdoc(object, cls) or '').rstrip()
    head, sep, tail = result.partition('\n')
    if sep and not head.strip(' '):
        result = tail
    return result


def splitdoc(doc):
    """Split a doc string into a synopsis line (if any) and the rest."""
    lines = doc.strip().split('\n')
    if len(lines) == 1:
        return lines[0], ''
    elif len(lines) >= 2 and not lines[1].rstrip():
        return lines[0], '\n'.join(lines[2:])
    return '', '\n'.join(lines)


def _formatannotation(annotation, base_module=None):
    if isinstance(annotation, str):
        return annotation
    if isinstance(annotation, type):
        if annotation.__module__ in ('builtins', base_module):
            return annotation.__qualname__
        return annotation.__module__ + '.' + annotation.__qualname__
    return repr(annotation)


def _signature(func, skip):
    """The parameters of a Python function as text, without the first `skip` of them."""
    co = func.__code__
    names = co.co_varnames
    npos = co.co_argcount
    nkw = co.co_kwonlyargcount
    defaults = func.__defaults__ or ()
    kwdefaults = func.__kwdefaults__ or {}
    annotations = getattr(func, '__annotations__', None) or {}
    module = getattr(func, '__module__', None)

    def param(name, prefix='', default=_empty):
        text = prefix + name
        if name in annotations:
            text += ': ' + _formatannotation(annotations[name], module)
            if default is not _empty:
                text += ' = ' + repr(default)
        elif default is not _empty:
            text += '=' + repr(default)
        return text

    out = []
    first_default = npos - len(defaults)
    for i in range(npos):
        default = defaults[i - first_default] if i >= first_default else _empty
        out.append(param(names[i], '', default))
        if i + 1 == co.co_posonlyargcount:
            out.append('/')
    star = npos + nkw
    if co.co_flags & 4:
        out.append(param(names[star], '*'))
    elif nkw:
        out.append('*')
    for name in names[npos:npos + nkw]:
        out.append(param(name, '', kwdefaults.get(name, _empty)))
    if co.co_flags & 8:
        out.append(param(names[star + (1 if co.co_flags & 4 else 0)], '**'))
    del out[:skip]
    if out and out[0] == '/':
        del out[0]
    tail = ''
    if 'return' in annotations:
        tail = ' -> ' + _formatannotation(annotations['return'], module)
    return out, tail


def _split_params(text):
    """The top-level parameters of a text signature without its parentheses."""
    out = []
    depth = 0
    start = 0
    quote = ''
    for i, ch in enumerate(text):
        if quote:
            if ch == quote:
                quote = ''
        elif ch in '\'"':
            quote = ch
        elif ch in '([{':
            depth += 1
        elif ch in ')]}':
            depth -= 1
        elif ch == ',' and depth == 0:
            out.append(text[start:i].strip())
            start = i + 1
    if text[start:].strip():
        out.append(text[start:].strip())
    return out


def _getargspec(object, bound=False, argspec=None):
    """The signature of a routine or class as text, or None. A text signature in `argspec`
    stands in for the object's own."""
    name = getattr(object, '__name__', '')
    tail = ''
    if _ismethod(object):
        object = object.__func__
        bound = True
    if argspec is None and _isfunction(object):
        params, tail = _signature(object, 1 if bound else 0)
    elif _isclass(object) and not _native_class(object):
        params = []
        for base in object.__mro__[:-1]:
            init = base.__dict__.get('__init__')
            if _isfunction(init):
                params, tail = _signature(init, 1)
                tail = ''
                break
    else:
        argspec = argspec or getattr(object, '__text_signature__', None)
        if not argspec:
            return None
        # CPython evaluates the defaults of a text signature, of which only this one is a name.
        argspec = argspec.replace('=sys.maxsize', '=%d' % sys.maxsize)
        params = _split_params(argspec[1:argspec.rindex(')')])
        tail = argspec[argspec.rindex(')') + 1:]
        if params and params[0].startswith('$'):
            if bound or params[0] == '$module' or getattr(object, '__self__', None) is not None:
                del params[0]
                if params and params[0] == '/':
                    del params[0]
            else:
                params[0] = params[0][1:]
    rendered = '(%s)' % ', '.join(params)
    if name != '<lambda>' and len(rendered) > 80 - len(name):
        rendered = '(\n    %s\n)' % ',\n    '.join(params)
    return rendered + tail


def _native_class(cls):
    return not cls.__flags__ & (1 << 9)


def _tabledoc(cls, name, index):
    """Field `index` of the machine's record of CPython's `cls.name`, for a member that the
    machine writes in Python on a builtin class: 0 for the text signature, 1 for the doc."""
    if cls is None or not _native_class(cls):
        return None
    import _native
    return _native.prelude['_BuiltinDoc'].lookup(cls.__name__ + '.' + name, index)


def classname(object, modname):
    """Get a class name and qualify it with a module name if necessary."""
    name = object.__name__
    if object.__module__ != modname:
        name = object.__module__ + '.' + name
    return name


def parentname(object, modname):
    """Get a name of the enclosing class (qualified it with a module name
    if necessary) or module."""
    if '.' in object.__qualname__:
        name = object.__qualname__.rpartition('.')[0]
        if object.__module__ != modname and object.__module__ is not None:
            return object.__module__ + '.' + name
        return name
    if object.__module__ != modname:
        return object.__module__


def isdata(object):
    """Check if an object is of a type that probably means it's data."""
    return not (isinstance(object, _module_type) or _isclass(object) or _isroutine(object))


def cram(text, maxlen):
    """Omit part of a string if needed to make it fit in a maximum length."""
    if len(text) > maxlen:
        pre = max(0, (maxlen - 3) // 2)
        post = max(0, maxlen - 3 - pre)
        return text[:pre] + '...' + text[len(text) - post:]
    return text


def stripid(text):
    """Remove the hexadecimal id from a Python object representation."""
    head, sep, tail = text.rpartition(' at 0x')
    digits = tail.rstrip('>')
    if sep and 6 <= len(digits) <= 16 and digits != tail:
        if all(c in '0123456789abcdefABCDEF' for c in digits):
            return head + tail[len(digits):]
    return text


def _is_bound_method(fn):
    if _ismethod(fn):
        return True
    if _isbuiltin(fn):
        self = getattr(fn, '__self__', None)
        return not (isinstance(self, _module_type) or self is None)
    return False


def _split_list(s, predicate):
    yes = []
    no = []
    for x in s:
        (yes if predicate(x) else no).append(x)
    return yes, no


def visiblename(name, all=None, obj=None):
    """Decide whether to show documentation on a variable."""
    if name in _hidden:
        return 0
    if name.startswith('__') and name.endswith('__'):
        return 1
    if name.startswith('_') and hasattr(obj, '_fields'):
        return True
    if all is not None:
        return name in all
    return not name.startswith('_')


def _slot_descriptors(cls):
    """The `__dict__` and `__weakref__` descriptors CPython adds to a Python class, which the
    machine keeps out of its dict: a class gains each one that no base provides."""
    out = []
    if _native_class(cls) or '__slots__' in cls.__dict__:
        return out
    import _native
    for name, bit in (('__dict__', 1 << 9), ('__weakref__', 1 << 13)):
        if not any(_native.class_layout(base) & bit for base in cls.__mro__[1:]):
            out.append((name, 'data descriptor', cls, None))
    return out


def classify_class_attrs(object):
    """Each visible attribute of a class as (name, kind, defining class, value)."""
    results = []
    mro = object.__mro__
    for name in dir(object):
        if not visiblename(name, obj=object):
            continue
        homecls = None
        for base in mro:
            if name in base.__dict__:
                homecls = base
                dict_obj = base.__dict__[name]
                break
        if homecls is None:
            continue
        try:
            # A class's `__dict__` attribute is the mapping proxy, not its descriptor.
            obj = dict_obj if name == '__dict__' else getattr(object, name)
        except Exception:
            obj = dict_obj
        if isinstance(dict_obj, staticmethod):
            kind = 'static method'
            obj = dict_obj
        elif isinstance(dict_obj, classmethod):
            kind = 'class method'
            obj = dict_obj
        elif _isproperty(dict_obj):
            # A property the machine installs on a builtin class stands for CPython's getset.
            readonly = dict_obj.fset is None and not _native_class(homecls)
            kind = 'readonly property' if readonly else 'data descriptor'
            obj = dict_obj
        elif _isdatadescriptor(obj):
            kind = 'data descriptor'
        elif _isroutine(obj):
            kind = 'static method' if _is_bound_method(obj) else 'method'
        else:
            kind = 'data'
        results.append((name, kind, homecls, obj))
    names = {r[0] for r in results}
    for base in mro:
        for slot in _slot_descriptors(base):
            if slot[0] not in names:
                names.add(slot[0])
                results.append(slot)
    return results


def sort_attributes(attrs, object):
    'Sort the attrs list in-place by _fields and then alphabetically by name'
    fields = getattr(object, '_fields', [])
    try:
        field_order = {name: i - len(fields) for (i, name) in enumerate(fields)}
    except TypeError:
        field_order = {}
    attrs.sort(key=lambda attr: (field_order.get(attr[0], 0), attr[0]))


def _modulename(object):
    """The name of the module that defines `object`, or None."""
    if isinstance(object, _module_type):
        return object.__name__
    name = getattr(object, '__module__', None)
    if name is None and _isbuiltin(object) and getattr(object, '__self__', None) is None:
        # The machine's builtin functions carry no module, where CPython's name `builtins`.
        if getattr(builtins, object.__name__, None) is object:
            return 'builtins'
    return name if isinstance(name, str) else None


def _classtree(classes, modname):
    """The text of the class tree of `classes`, each class under its first listed base."""
    children = {}
    roots = []
    for c in classes:
        for parent in c.__bases__:
            children.setdefault(parent, [])
            if c not in children[parent]:
                children[parent].append(c)
            if parent in classes:
                break
        if not c.__bases__ and c not in roots:
            roots.append(c)
    for parent in children:
        if parent not in classes:
            roots.append(parent)
    order = lambda c: (c.__module__, c.__name__)
    lines = []
    stack = [(c, None, '') for c in sorted(roots, key=order, reverse=True)]
    while stack:
        c, parent, prefix = stack.pop()
        line = prefix + classname(c, modname)
        if c.__bases__ and c.__bases__ != (parent,):
            line += '(%s)' % ', '.join(classname(b, modname) for b in c.__bases__)
        lines.append(line + '\n')
        for sub in sorted(children.get(c, ()), key=order, reverse=True):
            stack.append((sub, c, prefix + '    '))
    return ''.join(lines)


def _builtin_subclasses(cls):
    """The names of the public classes of `builtins` that derive from `cls` directly."""
    return sorted((c.__name__ for c in vars(builtins).values()
                   if _isclass(c) and cls in c.__bases__ and not c.__name__.startswith('_')
                   and c.__module__ == 'builtins'), key=str.lower)


def _repr(x):
    """A short representation of a value, at most 100 characters. Containers print whole and
    then shorten, where CPython's `reprlib` shortens each level."""
    if isinstance(x, str):
        test = cram(x, 100)
        testrepr = repr(test)
        if '\\' in test and '\\' not in testrepr.replace(r'\\', ''):
            return 'r' + testrepr[0] + test + testrepr[0]
        return testrepr
    try:
        return cram(stripid(repr(x)), 100)
    except Exception:
        return '<%s instance>' % type(x).__name__


class TextDoc:
    """Formatter class for text documentation."""

    def repr(self, object):
        return _repr(object)

    def bold(self, text):
        """Format a string in bold by overstriking."""
        return ''.join(ch + '\b' + ch for ch in text)

    def indent(self, text, prefix='    '):
        """Indent text by prepending a given prefix to each line."""
        if not text:
            return ''
        return '\n'.join((prefix + line).rstrip() for line in text.split('\n'))

    def section(self, title, contents):
        """Format a section with a given heading."""
        return self.bold(title) + '\n' + self.indent(contents).rstrip() + '\n\n'

    def document(self, object, name=None, *args):
        """Generate documentation for an object."""
        args = (object, name) + args
        try:
            if isinstance(object, _module_type):
                return self.docmodule(*args)
            if _isclass(object):
                return self.docclass(*args)
            if _isroutine(object):
                return self.docroutine(*args)
        except AttributeError:
            pass
        if _isdatadescriptor(object):
            return self.docdata(*args)
        return self.docother(*args)

    def getdocloc(self, object):
        """The URL of a standard module's reference page, or None."""
        name = object.__name__
        if name in sys.builtin_module_names and name not in ('xml.etree',):
            return 'https://docs.python.org/%s/library/%s.html' % (_docs_version, name.lower())
        return None

    def docmodule(self, object, name=None, mod=None, *ignored):
        """Produce text documentation for a given module object."""
        name = object.__name__
        synop, desc = splitdoc(getdoc(object))
        result = self.section('NAME', name + (synop and ' - ' + synop))
        all = getattr(object, '__all__', None)
        docloc = self.getdocloc(object)
        if docloc is not None:
            result = result + self.section('MODULE REFERENCE', docloc + """

The following documentation is automatically generated from the Python
source files.  It may be incomplete, incorrect or include features that
are considered implementation detail and may vary between Python
implementations.  When in doubt, consult the module reference at the
location listed above.
""")
        if desc:
            result = result + self.section('DESCRIPTION', desc)
        classes = []
        funcs = []
        data = []
        submodules = []
        for key in sorted(dir(object)):
            try:
                value = getattr(object, key)
            except AttributeError:
                continue
            if isinstance(value, _module_type):
                if value.__name__.startswith(name + '.'):
                    submodules.append(key)
                continue
            if not visiblename(key, all, object):
                continue
            owned = all is not None or _modulename(value) in (None, name)
            if _isclass(value):
                if owned:
                    classes.append((key, value))
            elif _isroutine(value):
                if owned or _isbuiltin(value):
                    funcs.append((key, value))
            elif isdata(value):
                data.append((key, value))
        if submodules:
            result = result + self.section('SUBMODULES', '\n'.join(submodules))
        if classes:
            contents = [_classtree([value for key, value in classes], name)]
            for key, value in classes:
                contents.append(self.document(value, key, name))
            result = result + self.section('CLASSES', '\n'.join(contents))
        if funcs:
            contents = [self.document(value, key, name) for key, value in funcs]
            result = result + self.section('FUNCTIONS', '\n'.join(contents))
        if data:
            contents = [self.docother(value, key, name, maxlen=70) for key, value in data]
            result = result + self.section('DATA', '\n'.join(contents))
        for attr, title in (('__version__', 'VERSION'), ('__date__', 'DATE'),
                            ('__author__', 'AUTHOR'), ('__credits__', 'CREDITS')):
            if hasattr(object, attr):
                result = result + self.section(title, str(getattr(object, attr)))
        file = getattr(object, '__file__', None) or '(built-in)'
        return result + self.section('FILE', file)

    def docclass(self, object, name=None, mod=None, *ignored):
        """Produce text documentation for a given class object."""
        realname = object.__name__
        name = name or realname
        bases = object.__bases__

        def makename(c, m=object.__module__):
            return classname(c, m)

        if name == realname:
            title = 'class ' + self.bold(realname)
        else:
            title = self.bold(name) + ' = class ' + realname
        if bases:
            title = title + '(%s)' % ', '.join(map(makename, bases))

        contents = []
        push = contents.append
        argspec = _getargspec(object)
        if argspec and argspec != '()':
            push(name + argspec + '\n')
        doc = getdoc(object)
        if doc:
            push(doc + '\n')
        mro = list(object.__mro__)
        if len(mro) > 2:
            push("Method resolution order:")
            for base in mro:
                push('    ' + makename(base))
            push('')
        subclasses = _builtin_subclasses(object)
        if subclasses:
            push("Built-in subclasses:")
            for subclassname in subclasses[:4]:
                push('    ' + subclassname)
            if len(subclasses) > 4:
                push('    ... and ' + str(len(subclasses) - 4) + ' other subclasses')
            push('')

        contents.extend(self._docattrs(object, mro, mod))
        contents = '\n'.join(contents)
        if not contents:
            return title + '\n'
        return title + '\n' + self.indent(contents.rstrip(), ' |  ') + '\n'

    def _docattrs(self, object, mro, mod):
        """The sections of a class's attributes, one class of `mro` after another."""
        out = []
        attrs = classify_class_attrs(object)
        while attrs:
            thisclass = mro.pop(0) if mro else attrs[0][2]
            attrs, inherited = _split_list(attrs, lambda t: t[2] is thisclass)
            if object is not builtins.object and thisclass is builtins.object:
                attrs = inherited
                continue
            elif thisclass is object:
                tag = "defined here"
            else:
                tag = "inherited from %s" % classname(thisclass, object.__module__)
            sort_attributes(attrs, object)
            for label, kind in (('Methods', 'method'), ('Class methods', 'class method'),
                                ('Static methods', 'static method'),
                                ('Readonly properties', 'readonly property'),
                                ('Data descriptors', 'data descriptor'),
                                ('Data and other attributes', 'data')):
                ok, attrs = _split_list(attrs, lambda t: t[1] == kind)
                if ok:
                    if out:
                        out.append('-' * 70)
                    out.append('%s %s:\n' % (label, tag))
                    out.extend(self._docattr(object, mod, attr) for attr in ok)
            assert attrs == []
            attrs = inherited
        return out

    def _docattr(self, object, mod, attr):
        """The documentation of one attribute of a class."""
        name, kind, homecls, value = attr
        if kind in ('readonly property', 'data descriptor'):
            return self.docdata(value, name, mod, homecls)
        if kind == 'data':
            return self.docother(getattr(object, name), name, mod, maxlen=70,
                                 doc=getdoc(value)) + '\n'
        try:
            value = getattr(object, name)
        except Exception:
            return self.docdata(value, name, mod)
        return self.document(value, name, mod, object, homecls)

    def formatvalue(self, object):
        """Format an argument default value as text."""
        return '=' + self.repr(object)

    def docroutine(self, object, name=None, mod=None, cl=None, homecls=None):
        """Produce text documentation for a function or method object."""
        realname = object.__name__
        name = name or realname
        if homecls is None:
            homecls = cl
        note = ''
        skipdocs = False
        imfunc = None
        bound = False
        if _is_bound_method(object):
            imself = object.__self__
            if imself is cl:
                imfunc = getattr(object, '__func__', None)
            elif _isclass(imself):
                note = ' class method of %s' % classname(imself, mod)
            else:
                note = ' method of %s instance' % classname(imself.__class__, mod)
        elif _ismethoddescriptor(object):
            objclass = getattr(object, '__objclass__', None)
            if objclass is not None:
                if cl is None:
                    note = ' unbound %s method' % classname(objclass, mod)
                elif objclass is not homecls:
                    note = ' from ' + classname(objclass, mod)
        else:
            imfunc = object
            # A builtin class's static method stands for CPython's, which is bound to the class.
            bound = _isbuiltin(object) and cl is not None and name == '__new__'
        table_sig = None
        if _isfunction(getattr(object, '__func__', object)):
            table_sig = _tabledoc(homecls, realname, 0)
        if _isfunction(imfunc) and table_sig is None and homecls is not None and (
                imfunc.__module__ != homecls.__module__ or
                imfunc.__qualname__ != homecls.__qualname__ + '.' + realname):
            pname = parentname(imfunc, mod)
            if pname:
                note = ' from %s' % pname
        code = getattr(getattr(object, '__func__', object), '__code__', None)
        asyncqualifier = 'async ' if code is not None and code.co_flags & 0x280 else ''
        if name == realname:
            title = self.bold(realname)
        else:
            if cl is not None and cl.__dict__.get(realname, []) is object:
                skipdocs = True
                if note.startswith(' from '):
                    note = ''
            title = self.bold(name) + ' = ' + realname
        argspec = _getargspec(object, bound, table_sig)
        if argspec and realname == '<lambda>':
            title = self.bold(name) + ' lambda '
            if not getattr(object, '__annotations__', None):
                argspec = argspec[1:-1]
        decl = asyncqualifier + title + (argspec or '(...)') + note
        if skipdocs:
            return decl + '\n'
        doc = getdoc(object, homecls) or cleandoc(_tabledoc(homecls, realname, 1) or '')
        return decl + '\n' + (doc and self.indent(doc).rstrip() + '\n')

    def docdata(self, object, name=None, mod=None, cl=None, *ignored):
        """Produce text documentation for a data descriptor."""
        results = []
        if name:
            results.append(self.bold(name) + '\n')
        doc = _slot_docs[name] if object is None else getdoc(object)
        doc = doc or cleandoc(_tabledoc(cl, name, 1) or '')
        if doc:
            results.append(self.indent(doc) + '\n')
        return ''.join(results)

    docproperty = docdata

    def docother(self, object, name=None, mod=None, parent=None, *ignored,
                 maxlen=None, doc=None):
        """Produce text documentation for a data object."""
        repr = self.repr(object)
        if maxlen:
            line = (name and name + ' = ' or '') + repr
            chop = maxlen - len(line)
            if chop < 0:
                repr = repr[:chop] + '...'
        line = (name and self.bold(name) + ' = ' or '') + repr
        if not doc:
            doc = getdoc(object)
        if doc:
            line += '\n' + self.indent(str(doc)) + '\n'
        return line


class _PlainTextDoc(TextDoc):
    """Subclass of TextDoc which overrides string styling"""
    def bold(self, text):
        return text


def plain(text):
    """Remove boldface formatting from text."""
    parts = text.split('\b')
    return ''.join(part[:-1] for part in parts[:-1]) + parts[-1]


def pager(text, title=''):
    """Write text to standard output, as CPython's pager does without a terminal."""
    sys.stdout.write(plain(text))


def describe(thing):
    """Produce a short description of the given thing."""
    if isinstance(thing, _module_type):
        if thing.__name__ in sys.builtin_module_names:
            return 'built-in module ' + thing.__name__
        if hasattr(thing, '__path__'):
            return 'package ' + thing.__name__
        return 'module ' + thing.__name__
    if _isbuiltin(thing):
        return 'built-in function ' + thing.__name__
    if isinstance(thing, _getset_type):
        return 'getset descriptor %s.%s.%s' % (
            thing.__objclass__.__module__, thing.__objclass__.__name__, thing.__name__)
    if _isclass(thing):
        return 'class ' + thing.__name__
    if _isfunction(thing):
        return 'function ' + thing.__name__
    if _ismethod(thing):
        return 'method ' + thing.__name__
    if _ismethoddescriptor(thing):
        try:
            return 'method descriptor ' + thing.__name__
        except AttributeError:
            pass
    return type(thing).__name__


def locate(path, forceload=0):
    """Locate an object by name or dotted path, importing as necessary."""
    parts = [part for part in path.split('.') if part]
    module, n = None, 0
    while n < len(parts):
        try:
            nextmodule = __import__('.'.join(parts[:n + 1]))
            nextmodule = sys.modules['.'.join(parts[:n + 1])]
        except ImportError as err:
            if err.name != '.'.join(parts[:n + 1]):
                raise
            break
        module, n = nextmodule, n + 1
    object = module if module else builtins
    for part in parts[n:]:
        try:
            object = getattr(object, part)
        except AttributeError:
            return None
    return object


text = TextDoc()
plaintext = _PlainTextDoc()


def resolve(thing, forceload=0):
    """Given an object or a path to an object, get the object and its name."""
    if isinstance(thing, str):
        object = locate(thing, forceload)
        if object is None:
            raise ImportError('''\
No Python documentation found for %r.
Use help() to get the interactive help utility.
Use help(str) for help on the str class.''' % thing)
        return object, thing
    name = getattr(thing, '__name__', None)
    return thing, name if isinstance(name, str) else None


def render_doc(thing, title='Python Library Documentation: %s', forceload=0,
               renderer=None):
    """Render text documentation, given an object or a path to an object."""
    if renderer is None:
        renderer = text
    object, name = resolve(thing, forceload)
    desc = describe(object)
    module = _modulename(object)
    if name and '.' in name:
        desc += ' in ' + name[:name.rfind('.')]
    elif module and not isinstance(object, _module_type):
        desc += ' in module ' + module
    if not (isinstance(object, _module_type) or _isclass(object) or _isroutine(object)
            or _isdatadescriptor(object) or _getdoc(object)):
        if hasattr(object, '__origin__'):
            object = object.__origin__
        else:
            object = type(object)
            desc += ' object'
    return title % desc + '\n\n' + renderer.document(object, name)


def doc(thing, title='Python Library Documentation: %s', forceload=0,
        output=None, is_cli=False):
    """Display text documentation, given an object or a path to an object."""
    if output is None:
        try:
            pager(render_doc(thing, title, forceload))
        except ImportError as exc:
            if is_cli:
                raise
            print(exc)
    else:
        try:
            s = render_doc(thing, title, forceload, plaintext)
        except ImportError as exc:
            s = str(exc)
        output.write(s)


def _introdoc():
    ver = _docs_version
    return f'''\
Welcome to Python {ver}'s help utility! If this is your first time using
Python, you should definitely check out the tutorial at
https://docs.python.org/{ver}/tutorial/.

Enter the name of any module, keyword, or topic to get help on writing
Python programs and using Python modules.  To get a list of available
modules, keywords, symbols, or topics, enter "modules", "keywords",
"symbols", or "topics".

You can use the following keyboard shortcuts at the main interpreter prompt.
F1: enter interactive help, F2: enter history browsing mode, F3: enter paste
mode (press again to exit).

Each module also comes with a one-line summary of what it does; to list
the modules whose name or summary contain a given string such as "spam",
enter "modules spam".

To quit this help utility and return to the interpreter,
enter "q", "quit" or "exit".
'''


class Helper:
    """The interactive help utility, whose topic pages need the absent `pydoc_data`."""

    keywords = dict.fromkeys(
        'False None True and as assert async await break case class continue def del elif '
        'else except finally for from global if import in is lambda match nonlocal not or '
        'pass raise return try while with yield'.split())

    def __init__(self, input=None, output=None):
        self._input = input
        self._output = output

    @property
    def input(self):
        return self._input or sys.stdin

    @property
    def output(self):
        return self._output or sys.stdout

    def __repr__(self):
        return '<%s.%s instance>' % (self.__class__.__module__, self.__class__.__qualname__)

    _GoInteractive = object()

    def __call__(self, request=_GoInteractive):
        if request is not self._GoInteractive:
            try:
                self.help(request)
            except ImportError as err:
                self.output.write(f'{err}\n')
        else:
            self.intro()
            self.interact()
            self.output.write('''
You are now leaving help and returning to the Python interpreter.
If you want to ask for help on a particular object directly from the
interpreter, you can type "help(object)".  Executing "help('string')"
has the same effect as typing a particular string at the help> prompt.
''')

    def interact(self):
        self.output.write('\n')
        while True:
            try:
                request = self.getline('help> ')
            except (KeyboardInterrupt, EOFError):
                break
            request = request.strip()
            if not request:
                continue
            if (len(request) > 2 and request[0] == request[-1] in ("'", '"')
                    and request[0] not in request[1:-1]):
                request = request[1:-1]
            if request.lower() in ('q', 'quit', 'exit'):
                break
            if request == 'help':
                self.intro()
            else:
                self.help(request)

    def getline(self, prompt):
        """Read one line, using input() when appropriate."""
        if self.input is sys.stdin:
            return input(prompt)
        self.output.write(prompt)
        self.output.flush()
        line = self.input.readline()
        if not line:
            raise EOFError
        return line

    def help(self, request, is_cli=False):
        if isinstance(request, str):
            request = request.strip()
            if request == 'keywords':
                self.output.write('''
Here is a list of the Python keywords.  Enter any keyword to get more help.

''')
                self.list(self.keywords.keys())
            elif request in ('symbols', 'topics'):
                self.showtopic(request)
            elif request == 'modules':
                self.listmodules()
            elif request in ['True', 'False', 'None']:
                doc(eval(request), 'Help on %s:', output=self._output, is_cli=is_cli)
            elif request in self.keywords or request.isupper():
                self.showtopic(request)
            elif request:
                doc(request, 'Help on %s:', output=self._output, is_cli=is_cli)
            else:
                doc(str, 'Help on %s:', output=self._output, is_cli=is_cli)
        elif isinstance(request, Helper):
            self()
        else:
            doc(request, 'Help on %s:', output=self._output, is_cli=is_cli)
        self.output.write('\n')

    def intro(self):
        self.output.write(_introdoc())

    def list(self, items, columns=4, width=80):
        items = sorted(items)
        colw = width // columns
        rows = (len(items) + columns - 1) // columns
        for row in range(rows):
            for col in range(columns):
                i = col * rows + row
                if i < len(items):
                    self.output.write(items[i])
                    if col < columns - 1:
                        self.output.write(' ' + ' ' * (colw - 1 - len(items[i])))
            self.output.write('\n')

    def showtopic(self, topic, more_xrefs=''):
        self.output.write('''
Sorry, topic and keyword documentation is not available because the
module "pydoc_data.topics" could not be found.
''')

    def listmodules(self, key=''):
        self.output.write('''
Please wait a moment while I gather a list of all available modules...

''')
        names = {name.partition('.')[0] for name in sys.builtin_module_names}
        self.list(names | {'builtins', 'sys'})
        self.output.write('''
Enter any module name to get more help.  Or, type "modules spam" to search
for modules whose name or summary contain the string "spam".
''')


help = Helper()
