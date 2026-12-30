"""sims.py LIBRARY durability|budget FIRST COUNT [--trace]: script schedules over the C library.

LIBRARY is a shared library of include/zembed.h, which either engine builds:

  cc -shared -o zembed.so -Wl,--whole-archive libzembedcore.a -Wl,--no-whole-archive -lm -lpthread

tests/sim/durability.zig and tests/sim/budget.zig link the Zig SDK, which no other engine can
stand behind. This driver runs their shell and Python schedules, with the same sources, cuts and
expected results, on any library. It leaves out the schedules that refuse a store's commit, since
the C API opens only its own stores. `--trace` prints each wait and result, so the traces of two
libraries compare line by line.
"""
import ctypes as C
import json
import random
import struct
import sys

STATUS = {0: 'Ok', 5: 'Limit', 16: 'StaleSnapshot', 20: 'NotFound', 36: 'OwnershipLost', 53: 'Limit'}
STEPS = 2
CUTS = ['checkpoint', 'dispatch', 'send', 'reply', 'apply', 'resolve', 'none']
MOUNT = {'/main': b'A', '/d/keep': b'K'}


class Refused(Exception):
    """A call's status that is not 0."""


class Killed(Exception):
    """The Brain dies."""


class Str(C.Structure):
    _fields_ = [('ptr', C.c_char_p), ('len', C.c_size_t)]


class Buf(C.Structure):
    _fields_ = [('ptr', C.c_void_p), ('len', C.c_size_t)]

BACKEND = C.CFUNCTYPE(C.c_uint32, C.c_void_p, C.c_uint32, C.c_void_p, C.c_uint32, C.c_void_p, C.c_uint32, C.c_void_p)


class Host(C.Structure):
    _fields_ = [('size', C.c_uint32)] + [(name, C.c_void_p) for name in (
        'context', 'wall', 'monotonic', 'number', 'bytes', 'sync_tool')] + [
        ('backend', BACKEND), ('files', C.c_void_p), ('files_len', C.c_uint32)]


def text(value):
    data = value if isinstance(value, bytes) else value.encode()
    return Str(data, len(data))


def check(code):
    if code:
        raise Refused(STATUS.get(code, code))


def filled(call, *args):
    out = Buf()
    check(call(*args, C.byref(out)))
    data = C.string_at(out.ptr, out.len) if out.len else b''
    lib.zembed_free(out)
    return data


@BACKEND
def backend(_context, op, path, path_len, _arg, _arg_len, sink):
    """The read-only backend at revision A: /main at A, and /d holding `keep` at K."""
    path = C.string_at(path, path_len).split(b'\0')[0].decode()
    if op == 0 and path in MOUNT:
        reply = MOUNT[path]
    elif op == 2 and path == '/d':
        reply = b'\0keep\0'
    elif op == 2 and path == '/':
        reply = b'\0main\0\1d\0'
    elif op == 3 and path in MOUNT:
        reply = b'\0' + struct.pack('<Q', 1)
    elif op == 3 and path in ('/', '/d'):
        reply = b'\1' + struct.pack('<Q', 0)
    elif op == 7:
        reply = b'A'
    else:
        return 1
    C.memmove(lib.zembed_sink_reserve(sink, len(reply)), reply, len(reply))
    return 0

HOST = Host(size=C.sizeof(Host), backend=backend)
FS = {'type': 'fs', 'backend': False, 'mounts': [], 'readOnly': [], 'github': [], 'live': [],
      'liveBindings': [], 'liveBytes': []}
REPO = {**FS, 'mounts': ['/repo'], 'readOnly': [0]}
SCRIPTS = [{'type': 'sh'}, {'type': 'py'}]
JAVASCRIPT = {'type': 'javascript', 'typescript': False, 'lib': ['esnext'], 'limits': {}}


class Job:
    def __init__(self, raw):
        self.raw = raw

    def step(self):
        return json.loads(filled(lib.zembed_job_step, self.raw))

    def state(self):
        """Steps a cell until only the host's calls remain, and returns its state."""
        while True:
            step = self.step()
            if step['progress'] != 'slice':
                return json.loads(filled(lib.zembed_job_state, self.raw))

    def result(self, tools=None):
        """Runs an exec job to its end, answering each tool call from `tools`."""
        while True:
            step = self.step()
            for item in step.get('work') or []:
                reply = json.dumps(tools[item['name']](item))
                check(lib.zembed_job_settle(self.raw, item['token'], text(reply)))
            if step['progress'] == 'done':
                return step['result']

    def resolve(self, call, value):
        check(lib.zembed_job_resolve(self.raw, call, text(value), float('nan')))

    def checkpoint(self):
        return filled(lib.zembed_job_checkpoint, self.raw)

    def close(self):
        lib.zembed_job_release(self.raw)


class Box:
    """A runtime, or one of its views."""

    def __init__(self, raw):
        self.raw = raw

    @staticmethod
    def open(tools, store=None, restore=False, limits=None, **options):
        out = C.c_void_p()
        options.update(tools=tools, files=[], limits=limits or {}, env=[], lite=False, restore=restore)
        check(lib.zembed_runtime_open(text(json.dumps(options)), C.byref(HOST), store, C.byref(out)))
        return Box(out)

    def scope(self, fuel):
        out = C.c_void_p()
        check(lib.zembed_runtime_scope(self.raw, text(json.dumps({'limits': {'fuel': fuel}})), C.byref(out)))
        return Box(out)

    def fs(self, action, **fields):
        return json.loads(filled(lib.zembed_runtime_fs, self.raw, text(action), text(json.dumps(fields))) or b'null')

    def write(self, path, data):
        self.fs('writeFile', path=path, data=data)

    def read(self, path):
        """The file's text, or None when no file is there."""
        out = Str()
        code = lib.zembed_runtime_fs_read(self.raw, text(path), 0, 0xffffffff, None, C.byref(out))
        if STATUS.get(code) == 'NotFound':
            return None
        check(code)
        return C.string_at(out.ptr, out.len).decode()

    def begin(self, language, source):
        out = C.c_void_p()
        if language == 'sh':
            check(lib.zembed_runtime_sh(self.raw, text(source), C.byref(out)))
        elif language == 'py':
            check(lib.zembed_runtime_py(self.raw, text(source), text(''), C.byref(out)))
        else:
            check(lib.zembed_runtime_exec(self.raw, text(source), text('{}'), C.byref(out)))
        return Job(out)

    def exec(self, language, source, tools=None):
        job = self.begin(language, source)
        try:
            return job.result(tools)
        finally:
            job.close()

    def spawn(self, language, source, **options):
        out = C.c_void_p()
        options['language'] = language
        check(lib.zembed_runtime_spawn(self.raw, text(source), text(json.dumps(options)), C.byref(out)))
        return Job(out)

    def restore(self, language, checkpoint):
        out = C.c_void_p()
        check(lib.zembed_runtime_restore_checkpoint(self.raw, text(language), text(checkpoint), text(''), C.byref(out)))
        return Job(out)

    def close(self):
        lib.zembed_runtime_close(self.raw)
        lib.zembed_runtime_release(self.raw)

    def drop(self):
        lib.zembed_runtime_revoke(self.raw)
        lib.zembed_runtime_release(self.raw)


def memory():
    out = C.c_void_p()
    check(lib.zembed_store_open(None, bytes([7] * 32), C.byref(out)))
    return out


def expect(value, why):
    if not value:
        raise AssertionError(why)

BRAIN = {
    'sh': "echo brain > /repo/notes; printf w >> /work/log; hand build; hand test\n"
          "cd /repo; cat r1 r2 notes d/n /work/log",
    'py': "open('/repo/notes', 'w').write('brain')\n"
          "open('/work/log', 'a').write('w')\n"
          "a = tools.hand('build')\n"
          "b = tools.hand('test')\n"
          "read = lambda path: open('/repo/' + path).read()\n"
          "print(a + b + read('r1') + read('r2') + read('notes') + read('d/n') + open('/work/log').read())",
}
ANSWER = {'sh': '{"status":0,"stdout":"ok\\n"}', 'py': '"ok"'}
RESULT = {'sh': 'ok\nok\n12brain\nnw', 'py': 'okok12brainnw\n'}
AGAIN = {'sh': 'ok\nok\n12brain\nnww', 'py': 'okok12brainnww\n'}


class Hand:
    """The Hand's receipts by operation ID, which survive a Brain's kill."""

    def __init__(self):
        self.receipts = {}
        self.runs = 0

    def execute(self, operation, request, base):
        expect(operation, 'Unnamed')
        if operation in self.receipts:
            saved, changes = self.receipts[operation]
            expect(saved == request, 'Collision')
            return changes
        self.runs += 1
        box = Box.open([REPO], cwd='/repo')
        start = box.fs('changes', path='/repo')
        if base is not None:
            took = box.fs('apply', path='/repo', changes=base, base=start)
            expect(took['status'] == 'committed', 'HandConflict')
        if request == 'build':
            box.write('r1', '1')
            box.fs('rm', path='d', recursive=True)
            box.fs('mkdir', path='d')
            box.write('d/n', 'n')
        else:
            box.write('r2', '2')
        changes = box.fs('changes', path='/repo')
        box.close()
        self.receipts[operation] = (request, changes)
        return changes


class Brain:
    def __init__(self, language, stored):
        self.language = language
        self.store = memory() if stored else None
        self.created = False
        self.base = None
        self.steps = []
        self.done = None
        self.hand = Hand()

    def open(self):
        tools = SCRIPTS + [REPO]
        if self.store is None:
            return Box.open(tools, cwd='/repo')
        box = Box.open(tools, self.store, self.created)
        self.created = True
        return box

    def apply(self, box, reply):
        applied = box.fs('apply', path='/repo', changes=reply, base=self.base)
        expect(applied['status'] == 'committed', 'ApplyConflict')

    def landed(self, box, cell, call):
        """A stored Brain whose reply already landed steps only after the same apply repeats."""
        for repeat in range(2):
            try:
                cell.resolve(call, ANSWER[self.language])
            except Refused as why:
                expect(why.args[0] == 'StaleSnapshot', why)
            else:
                raise AssertionError('LandedUnchecked')
            if repeat == 0:
                empty = box.fs('apply', path='/repo', changes=EMPTY, base=EMPTY)
                expect(empty['status'] == 'committed' and not empty['paths'], 'ApplyConflict')

    def run(self, cut, at):
        box = self.open()
        cell = None
        try:
            if self.base is None:
                self.base = box.fs('changes', path='/repo')
            index = 0
            if self.steps:
                index = len(self.steps) - 1
                saved = self.steps[index]
                cell = box.restore(self.language, saved['checkpoint'])
                if saved['reply'] is not None:
                    if self.store is not None and saved['applied']:
                        self.landed(box, cell, saved['call'])
                    self.apply(box, saved['reply'])
                    cell.resolve(saved['call'], ANSWER[self.language])
                    index += 1
            else:
                cell = box.spawn(self.language, BRAIN[self.language], id='turn-1')
            while True:
                state = cell.state()
                if state['status'] != 'waiting':
                    break
                expect(len(state['pending']) == 1 and index < STEPS, 'WrongWait')
                call = state['pending'][0]
                here = cut if index == at else 'none'
                if index == len(self.steps):
                    data = cell.checkpoint()
                    if here == 'checkpoint':
                        raise Killed
                    self.steps.append(dict(checkpoint=data, call=call['id'], reply=None, applied=False))
                    note('journaled', call['operationId'], 'at call', call['id'], len(data), 'bytes')
                saved = self.steps[index]
                if here == 'dispatch':
                    raise Killed
                reply = self.hand.execute(call['operationId'], ['build', 'test'][index], self.base)
                if here == 'send':
                    raise Killed
                saved['reply'] = reply
                if here == 'reply':
                    raise Killed
                self.apply(box, reply)
                saved['applied'] = True
                if here == 'apply':
                    raise Killed
                cell.resolve(call['id'], ANSWER[self.language])
                if here == 'resolve':
                    raise Killed
                index += 1
            expect(index == STEPS, 'MissingWait')
            expect(box.read('/repo/d/keep') is None, 'DeletionLost')
            self.done = state['value']
        finally:
            if cell:
                cell.close()
            box.close()

EMPTY = {}


def cells(language, stored, cut, at):
    brain = Brain(language, stored)
    try:
        brain.run(cut, at)
    except Killed:
        note('killed at', cut, 'in step', at + 1)
        brain.run('none', 0)
    done = json.loads(brain.done) if isinstance(brain.done, str) else brain.done
    again = stored and cut == 'checkpoint' and at == 0
    note('result', json.dumps(done, sort_keys=True))
    want = (AGAIN if again else RESULT)[language]
    expect(done == {'exitCode': 0, 'stderr': '', 'stdout': want}, 'WrongResult')
    expect(brain.hand.runs == STEPS, 'DuplicateDispatch')

WAIT = {
    'sh': 'printf A > /work/a; printf B > /work/b; hand build',
    'py': "open('/work/a', 'w').write('A')\nopen('/work/b', 'w').write('B')\ntools.hand('build')",
}
SLICED = {
    'sh': 'printf A >> /work/log; i=0; while [ $i -lt 40000 ]; do i=$((i+1)); done; printf B >> /work/log',
    'py': "open('/work/log', 'a').write('A')\nfor i in range(3000000): pass\nopen('/work/log', 'a').write('B')",
}
APPEND = {'sh': 'printf S >> /work/log', 'py': "open('/work/log', 'a').write('S')"}
MINE = {
    'sh': 'printf N >> /work/log; cat /work/log',
    'py': "open('/work/log', 'a').write('N')\nprint(open('/work/log').read(), end='')",
}


def wait_committed(language):
    """A wait that reached the Brain left both files in the store."""
    store = memory()
    box = Box.open(SCRIPTS + [REPO], store)
    cell = box.spawn(language, WAIT[language], id='turn-1')
    state = cell.state()
    expect(state['status'] == 'waiting', 'NoWait')
    note('waits on', state['pending'][0]['operationId'])
    cell.close()
    box.close()
    box = Box.open(SCRIPTS + [REPO], store, True)
    expect((box.read('/work/a'), box.read('/work/b')) == ('A', 'B'), 'EarlyAcknowledgment')
    box.close()


def slice_killed(language):
    """No slice of an exec commits alone, and the rerun's result is durable."""
    store = memory()
    box = Box.open(SCRIPTS + [FS], store)
    job = box.begin(language, SLICED[language])
    for _ in range(3):
        expect(job.step()['progress'] == 'slice', 'ShortScript')
    job.close()
    box.close()
    box = Box.open(SCRIPTS + [FS], store, True)
    expect(box.read('/work/log') is None, 'HalfApplied')
    note('rerun', json.dumps(box.exec(language, SLICED[language]), sort_keys=True))
    box.close()
    box = Box.open(SCRIPTS + [FS], store, True)
    expect(box.read('/work/log') == 'AB', 'RepeatedAppend')
    box.close()


def stale(language):
    """A takeover fences the first owner, whose next exec commits nothing."""
    store = memory()
    old = Box.open(SCRIPTS + [FS], store)
    new = Box.open(SCRIPTS + [FS], store, True)
    try:
        old.exec(language, APPEND[language])
    except Refused as why:
        expect(why.args[0] == 'OwnershipLost', why)
    else:
        raise AssertionError('StaleCommitted')
    result = new.exec(language, MINE[language])
    note('new owner', json.dumps(result, sort_keys=True))
    expect(result['stdout'] == 'N', 'StaleEdit')
    old.close()
    new.close()


def durability(seed):
    brains = [(language, stored) for stored in (False, True) for language in ('sh', 'py')]
    extras = [wait_committed, slice_killed, stale]
    index = seed % (len(brains) * STEPS * len(CUTS) + 2 * len(extras))
    if index < len(brains) * STEPS * len(CUTS):
        language, stored = brains[index // (STEPS * len(CUTS))]
        cut, at = CUTS[index % len(CUTS)], index // len(CUTS) % STEPS
        note(language, 'stored' if stored else 'memory', 'killed at', cut, 'in step', at + 1)
        return cells(language, stored, cut, at)
    index -= len(brains) * STEPS * len(CUTS)
    note(('sh', 'py')[index % 2], extras[index // 2].__name__)
    extras[index // 2](('sh', 'py')[index % 2])

SIZES = [('sh', 10_000), ('sh', 25_000), ('sh', 60_000), ('py', 25_000), ('py', 70_000), ('py', 180_000)]
COSTS = []


def loop(size):
    language, rounds = SIZES[size]
    if language == 'sh':
        return f'i=0; while [ $i -lt {rounds} ]; do i=$((i+1)); done'
    return f'for i in range({rounds}): pass'


def ends_alone(box, size, fuel):
    view = box.scope(fuel)
    try:
        result = view.exec(SIZES[size][0], loop(size))
    except Refused as why:
        expect(why.args[0] == 'Limit', why)
        return False
    finally:
        view.drop()
    expect(result['exitCode'] == 0, 'Uncalibrated')
    return True


def calibrate(box):
    """Each size's exact cost: the least fuel with which it ends alone."""
    for size in range(len(SIZES)):
        low, high = 1_000, 4_000_000
        expect(not ends_alone(box, size, low) and ends_alone(box, size, high), 'Uncalibrated')
        while high - low > 1:
            mid = (low + high) // 2
            if ends_alone(box, size, mid):
                high = mid
            else:
                low = mid
        COSTS.append(high)
        note(*SIZES[size], 'costs', high)


def call(name):
    size = name % len(SIZES)
    return f"tools.{SIZES[size][0]}.exec({json.dumps(loop(size))}).then(() => 'L{name}', () => '')"


def fan(box, draw):
    out = ["const out = r => { for (const name of r.split(',')) if (name) text(name) }", f'out(await {call(0)})']
    following = len(SIZES)

    def name():
        nonlocal following
        following += len(SIZES)
        return following - len(SIZES) + draw.randrange(len(SIZES))

    for _ in range(draw.randint(2, 5)):
        count = draw.randint(1, 3)
        kind = draw.choice(['turn', 'siblings', 'child'])
        if kind == 'turn':
            out += [f'out(await {call(name())})' for _ in range(count)]
        elif kind == 'siblings':
            out.append('for (const r of await Promise.all([' + ','.join(call(name()) for _ in range(count + 1)) + '])) out(r)')
        else:
            source = '\n'.join(f'text(await {call(name())})' for _ in range(count))
            out.append(f"out(await tools.js.exec({json.dumps(source)}).then(r => r.status === 'ok' ? "
                       "r.output.map(o => o.text).join() : '', () => ''))")
    fuel = COSTS[0] * draw.randint(4, 12)
    view = box.scope(fuel)
    result = view.exec('js', '\n'.join(out))
    view.drop()
    expect(result['status'] in ('ok', 'limited'), result)
    names = [item['text'] for item in result['output']]
    spent = sum(COSTS[int(item[1:]) % len(SIZES)] - 1 for item in names)
    note('fan, fuel', fuel, result['status'], 'ended', *names)
    expect(spent < fuel, 'B1')
    expect('L0' in names, 'the first loop was refused')

CHAIN = """`import * as cell from 'zembed:cell'
const c = cell.context
const why = e => e.message
if (c.n > 0) {
  const r = await tools.js.exec(c.chain, { context: { ...c, n: c.n - 1 } })
  text(r.status === 'ok' ? r.output[0].text : r.status)
} else if (c.leaf === 'sh') text(await tools.sh.exec('echo ran').then(r => r.stdout.trim(), why))
else if (c.leaf === 'py') text(await tools.py.exec('print("ran")').then(r => r.stdout.trim(), why))
else text(await tools.hop.run().then(String, why))`"""


def hop(item):
    view = Box(C.c_void_p(item['view']))
    try:
        view.exec('sh', 'echo ran')
        return {'value': 'ran'}
    except Refused as why:
        return {'message': str(why)}
    finally:
        lib.zembed_runtime_release(view.raw)


def chain(box, draw):
    depth, leaf = draw.randint(12, 16), draw.choice(['sh', 'py', 'hop'])
    source = (f"const chain = {CHAIN}\nconst r = await tools.js.exec(chain, {{ context: {{ chain, n: {depth - 1}, "
              f"leaf: '{leaf}' }} }})\ntext(r.status === 'ok' ? r.output[0].text : r.status)")
    levels = 2 if leaf == 'hop' else 1
    want = 'limited' if depth == 16 else 'ran' if depth + levels <= 16 else 'Limit'
    result = box.exec('js', source, {'hop.run': hop})
    note('chain of', depth, 'cells,', leaf, 'leaf:', *[item['text'] for item in result['output']])
    expect([item['text'] for item in result['output']] == [want], want)


def shell(_box, draw):
    spent, out = 0, []
    for _ in range(draw.randint(1, 3)):
        size = draw.randrange(3, 6)
        out.append(f"python -c '{loop(size)}'; ")
        spent += COSTS[size] - 1
    size = draw.randrange(3)
    jobs = draw.randrange(3)
    out.append(f'({loop(size)}) & ' * jobs + 'wait; echo ended')
    spent += (COSTS[size] - 1) * jobs
    fuel = draw.randint(600_000, 2_400_000)
    owner = Box.open([FS] + SCRIPTS, limits={'fuel': fuel})
    cell = None
    try:
        cell = owner.spawn('sh', ''.join(out))
        state = cell.state()
        note('shell, fuel', fuel, 'of', spent, json.dumps(state, sort_keys=True))
        if state['status'] == 'ok':
            expect(spent < fuel, 'B1')
            expect('ended' in json.dumps(state['value']), 'Broken')
    except Refused as why:
        note('shell, fuel', fuel, 'of', spent, why)
        expect(why.args[0] == 'Limit', why)
    finally:
        if cell:
            cell.close()
        owner.close()


def budget(seed):
    global BOX
    if not COSTS:
        hop_tool = {'type': 'tool', 'name': 'hop', 'actions': [{'name': 'run'}]}
        BOX = Box.open([JAVASCRIPT, FS] + SCRIPTS + [hop_tool], limits={'fuel': 10_000_000_000})
        calibrate(BOX)
    [fan, chain, shell][seed % 3](BOX, random.Random(seed))


def note(*parts):
    if '--trace' in sys.argv:
        print(' ', *parts, flush=True)

if __name__ == '__main__':
    lib = C.CDLL(sys.argv[1])
    lib.zembed_sink_reserve.restype = C.c_void_p
    for function, types in {
            'zembed_free': [Buf], 'zembed_sink_reserve': [C.c_void_p, C.c_uint32],
            'zembed_runtime_open': [Str, C.c_void_p, C.c_void_p, C.c_void_p],
            'zembed_runtime_scope': [C.c_void_p, Str, C.c_void_p],
            'zembed_runtime_fs': [C.c_void_p, Str, Str, C.c_void_p],
            'zembed_runtime_fs_read': [C.c_void_p, Str, C.c_uint64, C.c_uint32, C.c_void_p, C.c_void_p],
            'zembed_runtime_sh': [C.c_void_p, Str, C.c_void_p],
            'zembed_runtime_py': [C.c_void_p, Str, Str, C.c_void_p],
            'zembed_runtime_exec': [C.c_void_p, Str, Str, C.c_void_p],
            'zembed_runtime_spawn': [C.c_void_p, Str, Str, C.c_void_p],
            'zembed_runtime_restore_checkpoint': [C.c_void_p, Str, Str, Str, C.c_void_p],
            'zembed_store_open': [C.c_char_p, C.c_char_p, C.c_void_p],
            'zembed_job_settle': [C.c_void_p, C.c_uint64, Str],
            'zembed_job_resolve': [C.c_void_p, C.c_uint32, Str, C.c_double]}.items():
        getattr(lib, function).argtypes = types
    for function in ('step', 'state', 'checkpoint'):
        getattr(lib, 'zembed_job_' + function).argtypes = [C.c_void_p, C.c_void_p]
    for function in ('job_release', 'runtime_close', 'runtime_release', 'runtime_revoke'):
        getattr(lib, 'zembed_' + function).argtypes = [C.c_void_p]
    run, first, count = {'durability': durability, 'budget': budget}[sys.argv[2]], int(sys.argv[3]), int(sys.argv[4])
    for seed in range(first, first + count):
        note('seed', seed)
        try:
            run(seed)
        except (AssertionError, Refused) as why:
            sys.exit(f'{sys.argv[2]}: seed {seed} failed with {why!r}')
    print(f'{sys.argv[2]}: {count} seeds from {first} end as the model says')
