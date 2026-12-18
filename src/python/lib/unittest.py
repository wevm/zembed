"""A lean stand-in for CPython 3.14's `unittest`: test cases, skips, suites, a loader, a text
runner and `main`, trimmed from `Lib/unittest` (PSF license).

The real package gives way to this module when a directory on `sys.path` holds it, as the
regression suite's library does. This module keeps the order and the output of CPython's
loader and text runner: test methods in sorted order, one character per test on stderr, then
the summary line and the verdict.
"""
import sys

__all__ = ["TestCase", "TestSuite", "TestLoader", "TestResult", "TextTestRunner",
           "TextTestResult", "SkipTest", "skip", "skipIf", "skipUnless", "expectedFailure",
           "main", "defaultTestLoader"]

_SEP1 = "=" * 70
_SEP2 = "-" * 70


class SkipTest(Exception):
    """Raise this exception in a test to skip it."""


def skip(reason):
    """Unconditionally skip a test."""
    def decorator(item):
        if isinstance(item, type) and issubclass(item, TestCase):
            item.__unittest_skip__ = True
            item.__unittest_skip_why__ = reason
            return item

        def skip_wrapper(*args, **kwargs):
            raise SkipTest(reason)
        skip_wrapper.__name__ = getattr(item, "__name__", "skip_wrapper")
        skip_wrapper.__unittest_skip__ = True
        skip_wrapper.__unittest_skip_why__ = reason
        return skip_wrapper
    if callable(reason) and not isinstance(reason, str):
        item, reason = reason, ""
        return decorator(item)
    return decorator


def _id(obj):
    return obj


def skipIf(condition, reason):
    """Skip a test if the condition is true."""
    return skip(reason) if condition else _id


def skipUnless(condition, reason):
    """Skip a test unless the condition is true."""
    return skip(reason) if not condition else _id


def expectedFailure(test_item):
    test_item.__unittest_expecting_failure__ = True
    return test_item


class _Outcome:
    def __init__(self, result):
        self.result = result
        self.success = True
        self.expecting_failure = False


class _AssertRaisesContext:
    def __init__(self, expected, test_case, regex=None, msg=None):
        self.expected = expected
        self.test_case = test_case
        self.regex = regex
        self.msg = msg
        self.exception = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, tb):
        if exc_type is None:
            name = getattr(self.expected, "__name__", str(self.expected))
            self.test_case.fail(self.test_case._formatMessage(self.msg, "%s not raised" % name))
        if not issubclass(exc_type, self.expected):
            return False
        self.exception = exc_value.with_traceback(None)
        if self.regex is not None:
            import re
            if not re.search(self.regex, str(exc_value)):
                self.test_case.fail(self.test_case._formatMessage(
                    self.msg, '"%s" does not match "%s"' % (self.regex, str(exc_value))))
        return True


class _SubTest:
    def __init__(self, case):
        self.case = case

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, tb):
        return False


class TestCase:
    """A class whose instances are single test cases."""

    failureException = AssertionError
    longMessage = True
    maxDiff = 80 * 8

    def __init__(self, methodName="runTest"):
        self._testMethodName = methodName
        self._cleanups = []
        if methodName != "runTest" and not hasattr(self, methodName):
            raise ValueError("no such test method in %s: %s" % (self.__class__, methodName))

    @classmethod
    def setUpClass(cls):
        "Hook method for setting up class fixture before running tests in the class."

    @classmethod
    def tearDownClass(cls):
        "Hook method for deconstructing the class fixture after running all tests in the class."

    def setUp(self):
        "Hook method for setting up the test fixture before exercising it."

    def tearDown(self):
        "Hook method for deconstructing the test fixture after testing it."

    def addCleanup(self, function, /, *args, **kwargs):
        self._cleanups.append((function, args, kwargs))

    def doCleanups(self):
        while self._cleanups:
            function, args, kwargs = self._cleanups.pop()
            function(*args, **kwargs)

    def countTestCases(self):
        return 1

    def id(self):
        return "%s.%s.%s" % (self.__class__.__module__, self.__class__.__qualname__,
                             self._testMethodName)

    def __str__(self):
        return "%s (%s.%s.%s)" % (self._testMethodName, self.__class__.__module__,
                                  self.__class__.__qualname__, self._testMethodName)

    def __repr__(self):
        return "<%s.%s testMethod=%s>" % (self.__class__.__module__,
                                          self.__class__.__qualname__, self._testMethodName)

    def shortDescription(self):
        doc = getattr(self, self._testMethodName).__doc__
        return doc.strip().split("\n")[0].strip() if doc else None

    def subTest(self, msg=None, **params):
        return _SubTest(self)

    def skipTest(self, reason):
        """Skip this test."""
        raise SkipTest(reason)

    def __call__(self, *args, **kwds):
        return self.run(*args, **kwds)

    def run(self, result=None):
        if result is None:
            result = TestResult()
        result.startTest(self)
        try:
            method = getattr(self, self._testMethodName)
            cls_skip = getattr(self.__class__, "__unittest_skip__", False)
            if cls_skip or getattr(method, "__unittest_skip__", False):
                why = (getattr(self.__class__, "__unittest_skip_why__", "")
                       or getattr(method, "__unittest_skip_why__", ""))
                result.addSkip(self, why)
                return result
            expecting = getattr(method, "__unittest_expecting_failure__", False)
            if self._step(result, self.setUp, False):
                ok = self._step(result, method, expecting)
                ok = self._step(result, self.tearDown, False) and ok
                ok = self._step(result, self.doCleanups, False) and ok
                if ok:
                    if expecting:
                        result.addUnexpectedSuccess(self)
                    else:
                        result.addSuccess(self)
        finally:
            result.stopTest(self)
        return result

    def _step(self, result, function, expecting):
        # Runs one step and records its failure. Returns whether the test may count as a pass.
        try:
            function()
        except SkipTest as e:
            result.addSkip(self, str(e))
            return False
        except KeyboardInterrupt:
            raise
        except self.failureException as e:
            if expecting:
                result.addExpectedFailure(self, (type(e), e, e.__traceback__))
            else:
                result.addFailure(self, (type(e), e, e.__traceback__))
            return False
        except BaseException as e:
            if expecting:
                result.addExpectedFailure(self, (type(e), e, e.__traceback__))
            else:
                result.addError(self, (type(e), e, e.__traceback__))
            return False
        return True

    def debug(self):
        self.setUp()
        getattr(self, self._testMethodName)()
        self.tearDown()
        self.doCleanups()

    def fail(self, msg=None):
        """Fail immediately, with the given message."""
        raise self.failureException(msg)

    def _formatMessage(self, msg, standardMsg):
        if not self.longMessage:
            return msg or standardMsg
        if msg is None:
            return standardMsg
        return "%s : %s" % (standardMsg, msg)

    def assertTrue(self, expr, msg=None):
        if not expr:
            self.fail(self._formatMessage(msg, "%r is not true" % (expr,)))

    def assertFalse(self, expr, msg=None):
        if expr:
            self.fail(self._formatMessage(msg, "%r is not false" % (expr,)))

    def assertEqual(self, first, second, msg=None):
        if not first == second:
            self.fail(self._formatMessage(msg, "%r != %r" % (first, second)))

    def assertNotEqual(self, first, second, msg=None):
        if not first != second:
            self.fail(self._formatMessage(msg, "%r == %r" % (first, second)))

    def assertAlmostEqual(self, first, second, places=None, msg=None, delta=None):
        if first == second:
            return
        diff = abs(first - second)
        if delta is not None:
            if diff <= delta:
                return
            standard = "%r != %r within %r delta (%r difference)" % (first, second, delta, diff)
        else:
            places = 7 if places is None else places
            if round(diff, places) == 0:
                return
            standard = "%r != %r within %r places (%r difference)" % (first, second, places,
                                                                       diff)
        self.fail(self._formatMessage(msg, standard))

    def assertNotAlmostEqual(self, first, second, places=None, msg=None, delta=None):
        diff = abs(first - second)
        if delta is not None:
            if not first == second and diff > delta:
                return
        elif not first == second and round(diff, 7 if places is None else places) != 0:
            return
        self.fail(self._formatMessage(msg, "%r == %r" % (first, second)))

    def assertIs(self, expr1, expr2, msg=None):
        if expr1 is not expr2:
            self.fail(self._formatMessage(msg, "%r is not %r" % (expr1, expr2)))

    def assertIsNot(self, expr1, expr2, msg=None):
        if expr1 is expr2:
            self.fail(self._formatMessage(msg, "unexpectedly identical: %r" % (expr1,)))

    def assertIsNone(self, obj, msg=None):
        if obj is not None:
            self.fail(self._formatMessage(msg, "%r is not None" % (obj,)))

    def assertIsNotNone(self, obj, msg=None):
        if obj is None:
            self.fail(self._formatMessage(msg, "unexpectedly None"))

    def assertIn(self, member, container, msg=None):
        if member not in container:
            self.fail(self._formatMessage(msg, "%r not found in %r" % (member, container)))

    def assertNotIn(self, member, container, msg=None):
        if member in container:
            self.fail(self._formatMessage(msg, "%r unexpectedly found in %r"
                                          % (member, container)))

    def assertIsInstance(self, obj, cls, msg=None):
        if not isinstance(obj, cls):
            self.fail(self._formatMessage(msg, "%r is not an instance of %r" % (obj, cls)))

    def assertNotIsInstance(self, obj, cls, msg=None):
        if isinstance(obj, cls):
            self.fail(self._formatMessage(msg, "%r is an instance of %r" % (obj, cls)))

    def assertGreater(self, a, b, msg=None):
        if not a > b:
            self.fail(self._formatMessage(msg, "%r not greater than %r" % (a, b)))

    def assertGreaterEqual(self, a, b, msg=None):
        if not a >= b:
            self.fail(self._formatMessage(msg, "%r not greater than or equal to %r" % (a, b)))

    def assertLess(self, a, b, msg=None):
        if not a < b:
            self.fail(self._formatMessage(msg, "%r not less than %r" % (a, b)))

    def assertLessEqual(self, a, b, msg=None):
        if not a <= b:
            self.fail(self._formatMessage(msg, "%r not less than or equal to %r" % (a, b)))

    def assertCountEqual(self, first, second, msg=None):
        a = list(first)
        b = list(second)
        for x in a:
            if x not in b:
                break
            b.remove(x)
        else:
            if not b:
                return
        self.fail(self._formatMessage(msg, "Element counts were not equal"))

    def assertSequenceEqual(self, seq1, seq2, msg=None, seq_type=None):
        self.assertEqual(seq1, seq2, msg)

    assertListEqual = assertTupleEqual = assertDictEqual = assertSetEqual = assertEqual
    assertMultiLineEqual = assertEqual

    def assertRaises(self, expected_exception, *args, **kwargs):
        context = _AssertRaisesContext(expected_exception, self, msg=kwargs.pop("msg", None))
        if not args:
            return context
        callable_obj, args = args[0], args[1:]
        with context:
            callable_obj(*args, **kwargs)

    def assertRaisesRegex(self, expected_exception, expected_regex, *args, **kwargs):
        context = _AssertRaisesContext(expected_exception, self, expected_regex,
                                       kwargs.pop("msg", None))
        if not args:
            return context
        callable_obj, args = args[0], args[1:]
        with context:
            callable_obj(*args, **kwargs)

    def assertRegex(self, text, expected_regex, msg=None):
        import re
        if not re.search(expected_regex, text):
            self.fail(self._formatMessage(msg, "Regex didn't match: %r not found in %r"
                                          % (expected_regex, text)))


class FunctionTestCase(TestCase):
    """A test case that wraps a test function."""

    def __init__(self, testFunc, setUp=None, tearDown=None, description=None):
        super().__init__()
        self._setUpFunc = setUp
        self._tearDownFunc = tearDown
        self._testFunc = testFunc
        self._description = description

    def setUp(self):
        if self._setUpFunc is not None:
            self._setUpFunc()

    def tearDown(self):
        if self._tearDownFunc is not None:
            self._tearDownFunc()

    def runTest(self):
        self._testFunc()

    def id(self):
        return self._testFunc.__name__


class TestSuite:
    """A composite test that runs its tests in order and each class's fixture once."""

    def __init__(self, tests=()):
        self._tests = []
        self.addTests(tests)

    def __iter__(self):
        return iter(self._tests)

    def countTestCases(self):
        return sum(t.countTestCases() for t in self._tests)

    def addTest(self, test):
        self._tests.append(test)

    def addTests(self, tests):
        for test in tests:
            self.addTest(test)

    def __call__(self, *args, **kwds):
        return self.run(*args, **kwds)

    def run(self, result):
        previous = None
        for test in self._flat():
            cls = test.__class__
            if cls is not previous:
                if previous is not None:
                    previous.tearDownClass()
                previous = cls
                if not getattr(cls, "__unittest_skip__", False):
                    cls.setUpClass()
            test(result)
        if previous is not None and not getattr(previous, "__unittest_skip__", False):
            previous.tearDownClass()
        return result

    def _flat(self):
        out = []
        stack = [iter(self._tests)]
        while stack:
            for test in stack[-1]:
                if isinstance(test, TestSuite):
                    stack.append(iter(test._tests))
                    break
                out.append(test)
            else:
                stack.pop()
        return out


class TestLoader:
    """Builds suites of the test methods of `TestCase` classes, sorted by name."""

    testMethodPrefix = "test"
    suiteClass = TestSuite

    def getTestCaseNames(self, testCaseClass):
        names = [n for n in dir(testCaseClass) if n.startswith(self.testMethodPrefix)
                 and callable(getattr(testCaseClass, n))]
        names.sort()
        return names

    def loadTestsFromTestCase(self, testCaseClass):
        names = self.getTestCaseNames(testCaseClass)
        if not names and hasattr(testCaseClass, "runTest"):
            names = ["runTest"]
        return self.suiteClass([testCaseClass(n) for n in names])

    def loadTestsFromModule(self, module, *, pattern=None):
        tests = []
        for name in dir(module):
            obj = getattr(module, name)
            if isinstance(obj, type) and issubclass(obj, TestCase):
                tests.append(self.loadTestsFromTestCase(obj))
        return self.suiteClass(tests)


defaultTestLoader = TestLoader()


class TestResult:
    """Holder for test result information."""

    def __init__(self, stream=None, descriptions=None, verbosity=None):
        self.failures = []
        self.errors = []
        self.testsRun = 0
        self.skipped = []
        self.expectedFailures = []
        self.unexpectedSuccesses = []
        self.shouldStop = False

    def startTest(self, test):
        self.testsRun += 1

    def stopTest(self, test):
        pass

    def _text(self, err):
        # The exception's last line, which CPython's traceback ends with.
        name = err[0].__qualname__
        module = err[0].__module__
        if module not in ("builtins", "__main__"):
            name = module + "." + name
        text = str(err[1])
        return "%s: %s\n" % (name, text) if text else name + "\n"

    def addError(self, test, err):
        self.errors.append((test, self._text(err)))

    def addFailure(self, test, err):
        self.failures.append((test, self._text(err)))

    def addSuccess(self, test):
        pass

    def addSkip(self, test, reason):
        self.skipped.append((test, reason))

    def addExpectedFailure(self, test, err):
        self.expectedFailures.append((test, self._text(err)))

    def addUnexpectedSuccess(self, test):
        self.unexpectedSuccesses.append(test)

    def wasSuccessful(self):
        return (len(self.failures) == len(self.errors) == 0
                and not self.unexpectedSuccesses)

    def stop(self):
        self.shouldStop = True


class TextTestResult(TestResult):
    """A test result that writes one character per test, as verbosity 1 does."""

    def __init__(self, stream, descriptions, verbosity):
        super().__init__(stream, descriptions, verbosity)
        self.stream = stream

    def _mark(self, c):
        self.stream.write(c)
        self.stream.flush()

    def addSuccess(self, test):
        self._mark(".")

    def addError(self, test, err):
        super().addError(test, err)
        self._mark("E")

    def addFailure(self, test, err):
        super().addFailure(test, err)
        self._mark("F")

    def addSkip(self, test, reason):
        super().addSkip(test, reason)
        self._mark("s")

    def addExpectedFailure(self, test, err):
        super().addExpectedFailure(test, err)
        self._mark("x")

    def addUnexpectedSuccess(self, test):
        super().addUnexpectedSuccess(test)
        self._mark("u")

    def printErrors(self):
        self.stream.write("\n")
        for flavour, errors in (("ERROR", self.errors), ("FAIL", self.failures)):
            for test, err in errors:
                self.stream.write("%s\n%s: %s\n%s\n%s\n" % (_SEP1, flavour, test, _SEP2, err))


class TextTestRunner:
    """A runner that writes results to a stream, stderr by default."""

    resultclass = TextTestResult

    def __init__(self, stream=None, descriptions=True, verbosity=1, failfast=False,
                 buffer=False, resultclass=None, warnings=None, **kwargs):
        self.stream = sys.stderr if stream is None else stream
        self.descriptions = descriptions
        self.verbosity = verbosity
        if resultclass is not None:
            self.resultclass = resultclass

    def run(self, test):
        result = self.resultclass(self.stream, self.descriptions, self.verbosity)
        start = _clock()
        test(result)
        elapsed = _clock() - start
        result.printErrors()
        run = result.testsRun
        self.stream.write("%s\nRan %d test%s in %.3fs\n\n" % (_SEP2, run, run != 1 and "s" or "",
                                                              elapsed))
        infos = []
        if not result.wasSuccessful():
            if result.failures:
                infos.append("failures=%d" % len(result.failures))
            if result.errors:
                infos.append("errors=%d" % len(result.errors))
            verdict = "FAILED"
        else:
            verdict = "NO TESTS RAN" if run == 0 and not result.skipped else "OK"
        if result.skipped:
            infos.append("skipped=%d" % len(result.skipped))
        if result.expectedFailures:
            infos.append("expected failures=%d" % len(result.expectedFailures))
        if result.unexpectedSuccesses:
            infos.append("unexpected successes=%d" % len(result.unexpectedSuccesses))
        self.stream.write(verdict + (" (%s)" % ", ".join(infos) if infos else "") + "\n")
        self.stream.flush()
        return result


def _clock():
    try:
        import time
        return time.perf_counter()
    except ImportError:
        return 0.0


class main:
    """Runs the tests of a module, `__main__` by default, and exits with their verdict."""

    def __init__(self, module="__main__", defaultTest=None, argv=None, testRunner=None,
                 testLoader=defaultTestLoader, exit=True, verbosity=1, **kwargs):
        if isinstance(module, str):
            module = sys.modules[module]
        self.module = module
        runner = testRunner if testRunner is not None else TextTestRunner(verbosity=verbosity)
        if isinstance(runner, type):
            runner = runner(verbosity=verbosity)
        self.result = runner.run(testLoader.loadTestsFromModule(module))
        if exit:
            sys.exit(not self.result.wasSuccessful())


TestProgram = main
