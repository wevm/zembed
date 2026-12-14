/** Select numeric packages without granting file access, then save one private plot. @module */
import * as assert from 'node:assert/strict'
import { Os } from 'zembed/lite'
import { fs, python } from 'zembed/programs'

await using os = await Os.create({ programs: [python(), fs()] })
const compute = os.scope({ limits: { fuel: 100_000 }, programs: ['py'] })

const source = `import numpy as np
import pandas as pd

print(np.dot([2, 5], [6, 6]))

data = pd.DataFrame({'k': ['b', 'a', 'b'], 'v': [2, 7, 8]})
print(data.groupby('k').sum().to_dict())`

const result = await compute.py.exec({ packages: ['numpy', 'pandas'], source })
assert.equal(result.code, 0)
assert.equal(result.stdout, "42\n{'v': {'a': 7, 'b': 10}}\n")

// A call cannot raise its scope's fuel ceiling.
await assert.rejects(
  async () => compute.py.exec({ fuel: 100_001, source }),
  new Os.HostError('limit'),
)
assert.equal((await compute.py.exec({ source })).stderr, 'ModuleNotFoundError\n')

// Package access grants no access to files, sockets or processes.
for (const script of [
  "print(open('secret').read())",
  "import os\nprint(os.path.exists('secret'))",
  'import socket',
  'import subprocess',
]) {
  const refusal = await compute.py.exec({
    packages: ['numpy', 'pandas', 'matplotlib'],
    source: script,
  })
  assert.deepEqual(refusal, { code: 1, stderr: 'PermissionError\n', stdout: '' })
}

const plot = {
  packages: ['matplotlib'],
  source: `import matplotlib.pyplot as plt

plt.plot([0, 1, 2], [2, 5, 3])
plt.savefig('line.svg')`,
} as const

assert.equal((await compute.py.exec(plot)).stderr, 'PermissionError\n')

const writer = os.scope({ permissions: { write: ['/work/line.svg'] } })
assert.equal((await writer.py.exec(plot)).code, 0)
assert.match((await os.fs.readText({ path: 'line.svg' })).text, /^<svg /)

console.log(result.stdout.trimEnd())
