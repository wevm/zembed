/**
 * Sample fresh Linux processes in rotation. Run from the root with Node and a C compiler:
 * `node tests/sdk/transfer-metrics.ts <zig-exe> <rust-exe> <ts-script> <worker-exe>`.
 * Each round sends one host's snapshot unchanged to all three readers.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'

const [zig, rust, ts, worker] = process.argv.slice(2).map((file) => path.resolve(file))
assert.equal(process.platform, 'linux')
assert.ok(
  zig && rust && ts && worker && process.argv.length === 6,
  'Usage: node tests/sdk/transfer-metrics.ts <zig-exe> <rust-exe> <ts-script> <worker-exe>',
)

const hosts = [
  { name: 'zig', command: [zig] },
  { name: 'rust', command: [rust] },
  { name: 'ts', command: [process.execPath, ts] },
]
const limits = {
  env: { ...process.env, LC_ALL: 'C', TRANSFER_LIVE: undefined },
  killSignal: 'SIGKILL',
  maxBuffer: 32 << 20,
  timeout: 15_000,
} as const
const rounds = 9
const source = `text(await tools.calculate() + '/' + await tools.read())`
const workerCommand = [worker, 'calculate']

// Node lacks wait4. Fork from a small launcher to avoid a Node-sized RSS floor.
// GNU time rounds CPU to centiseconds, longer than a native call.
const launcher = `
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __x86_64__
#include <x86intrin.h>
#endif

static unsigned long long ticks(void) {
#ifdef __x86_64__
    _mm_lfence();
    return __rdtsc();
#else
    return 0;
#endif
}

static long long ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) _exit(1);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

int main(int argc, char **argv) {
    int status;
    struct rusage usage;
    long long start = ns();
    unsigned long long before = ticks();
    pid_t pid = fork();
    if (pid < 0) return 1;
    if (!pid) {
        alarm(10);
        execv(argv[1], argv + 1);
        perror(argv[1]);
        _exit(1);
    }
    if (wait4(pid, &status, 0, &usage) != pid || status != 0) return 1;
    unsigned long long duration = ticks() - before;
    fprintf(stderr, "%lld %lld %ld %llu %ld %ld\\n", ns() - start,
        (usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000000LL
        + usage.ru_utime.tv_usec + usage.ru_stime.tv_usec, usage.ru_maxrss,
        duration, usage.ru_minflt, usage.ru_majflt);
}
`

const perfArgs = ['stat', '-x', ';', '-e', 'cycles:u,instructions:u', '--']
const probe = child.spawnSync('perf', [...perfArgs, '/bin/true'], limits)
const perfError =
  probe.error?.message ?? (probe.status === 0 ? null : probe.stderr.toString().trim())

function sample(command: readonly string[], options: sample.Options) {
  const { input, name, round, timer } = options
  const measured = child.spawnSync(timer, command, { ...limits, input })
  if (measured.error) throw measured.error
  const line = measured.stderr.toString().trim()
  assert.equal(measured.status, 0, `${name} failed: ${line}`)
  assert.match(line, /^\d+( \d+){5}$/)
  const [elapsedNs, cpuUs, peakRssKiB, ticks, minorFaults, majorFaults] = line
    .split(' ')
    .map(Number)
  const output = measured.stdout
  assert.ok(output.length > 0, name)
  if (options.expect) assert.ok(output.equals(Buffer.from(options.expect)), name)

  const tscTicks = ticks || null
  return {
    output,
    row: {
      round,
      name,
      elapsedNs,
      cpuUs,
      peakRssKiB,
      bytes: output.length,
      tscTicks,
      minorFaults,
      majorFaults,
    },
  }
}

declare namespace sample {
  type Options = {
    expect?: string
    input?: Buffer
    name: string
    round: number
    timer: string
  }
}

function measure(timer: string) {
  const samples: ReturnType<typeof sample>['row'][] = []
  const counters: Record<string, string> = {}
  const writers: string[] = []

  // Repeat each command under perf outside the timing runs. Keep unsupported events explicit.
  function run(command: readonly string[], options: Omit<sample.Options, 'timer'>) {
    const { output, row } = sample(command, { ...options, timer })
    if (options.round > 0) samples.push(row)
    if (options.round === 0 && perfError === null) {
      const stat = child.spawnSync('perf', [...perfArgs, ...command], {
        ...limits,
        input: options.input,
      })
      if (stat.error) throw stat.error
      assert.equal(stat.status, 0, stat.stderr.toString())
      assert.ok(stat.stdout.length > 0)
      if (options.expect) assert.ok(stat.stdout.equals(output))
      counters[row.name] = stat.stderr.toString().trim()
    }
    return output
  }

  for (let round = 0; round <= rounds; round++) {
    const offset = round % hosts.length
    const order = [...hosts.slice(offset), ...hosts.slice(0, offset)]
    if (round > 0) writers.push(order[0]!.name)
    const snapshots = order.map((host) =>
      run([...host.command, 'start', source], {
        name: `${host.name}.start`,
        round,
      }),
    )
    const reply = run(workerCommand, { expect: '42', name: 'worker.calculate', round })
    // Rotate readers independently of the writer to balance the nine pairs.
    const first = Math.floor(round / hosts.length) % hosts.length
    for (const host of [...hosts.slice(first), ...hosts.slice(0, first)]) {
      run([...host.command, 'resume', reply.toString(), '42B'], {
        expect: '42/42B',
        input: snapshots[0]!,
        name: `${host.name}.resume`,
        round,
      })
    }
  }
  assert.equal(writers.length, rounds)
  assert.equal(samples.length, rounds * (hosts.length * 2 + 1))
  return { counters, samples, writers }
}

const dir = fs.mkdtempSync('.transfer-')
try {
  const timer = path.resolve(dir, 'timer')
  child.execFileSync('cc', ['-O2', '-x', 'c', '-', '-o', timer], { ...limits, input: launcher })
  const report = measure(timer)
  const cpu = os.cpus()
  const metadata = {
    arch: os.arch(),
    cpu: cpu[0]?.model,
    logicalCpus: cpu.length,
    available: os.availableParallelism(),
    kernel: os.release(),
    memoryBytes: os.totalmem(),
    node: process.version,
    files: [
      zig,
      rust,
      ts,
      worker,
      process.execPath,
      'bindings/ts/dist/internal/zembed-cell.wasm',
    ].map((file) => ({
      file: path.relative(process.cwd(), file),
      bytes: fs.statSync(file).size,
    })),
    perfArgs,
    perfError,
    rounds,
    source,
    warmups: 1,
  }
  process.stdout.write(JSON.stringify({ metadata, ...report }, null, 2) + '\n')
} finally {
  fs.rmSync(dir, { force: true, recursive: true })
}
