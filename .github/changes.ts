/**
 * Compare the inputs to Verify both before checks and under the release lock.
 * @module
 */
import * as Child from 'node:child_process'

function git(...args: string[]) {
  return Child.execFileSync('git', args, { encoding: 'utf8' })
}

// The trace check reads spec chapters. Test fixtures can have any extension.
const metadata = [
  ':(exclude,glob)*.md',
  ':(exclude,glob)bench/*.csv',
  ':(exclude,glob)bench/*.md',
  ':(exclude,glob)bench/charts/*.png',
  ':!bench/measurements.txt',
  ':(exclude,glob)bindings/*/AGENTS.md',
  ':(exclude,glob)docs/**/*.md',
  ':!.agents/uphill/rules.md',
  ':!.github/assets',
  ':!.gitignore',
  ':(exclude,glob)LICENSE-*',
]

// Only the coordinated version edits from bindings/ts/scripts/version.ts count as metadata.
const manifests = [
  ['bindings/ts/package.json', /^  "version": "(\d+\.\d+\.\d+)",$/m],
  ['bindings/rust/Cargo.toml', /^version = "(\d+\.\d+\.\d+)"$/m],
  ['build.zig.zon', /^    \.version = "(\d+\.\d+\.\d+)",$/m],
  ['Cargo.lock', /^name = "zembed"\nversion = "(\d+\.\d+\.\d+)"$/m],
] as const

function changed(base: string, head: string) {
  const diff = git('diff', '--no-renames', '--raw', '-z', base, head, '--', ...metadata)
  if (!diff) return false

  const entries = diff.split('\0')
  if (entries.length !== manifests.length * 2 + 1) return true
  for (let i = 0; i < entries.length - 1; i += 2) {
    if (!entries[i]?.startsWith(':100644 100644 ')) return true
  }

  let version: string | undefined
  for (const [path, pattern] of manifests) {
    if (!entries.includes(path)) return true
    const before = git('show', `${base}:${path}`)
    const after = git('show', `${head}:${path}`)
    const next = pattern.exec(after)?.[1]
    if (!next || (version && next !== version)) return true
    version = next
    if (before.replace(pattern, (line, old: string) => line.replace(old, next)) !== after) return true
  }
  return false
}

const [, , base, head] = process.argv
if (!base || !head) throw new Error('Expected two Git revisions')
process.stdout.write(`changed=${changed(base, head)}\n`)
