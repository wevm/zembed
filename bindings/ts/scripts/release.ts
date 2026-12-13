/**
 * Prepare one shared SDK tag from commits since the last release.
 * @module
 */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs/promises'
import { Inflectors, infinitives } from 'en-inflectors'

const root = new URL('../../../', import.meta.url)
const changelog = new URL('CHANGELOG.md', root)

function git(...args: string[]) {
  return Child.execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim()
}

function past(word: string) {
  // The inflector treats some regular verbs ending in -ate as forms of eat.
  if (word.endsWith('ate')) return `${word}d`
  return new Inflectors(word).toPast()
}

function bullet(subject: string) {
  const sentence = subject
    .replace(/^[a-z]+/i, (word) => past(word.toLowerCase()))
    .replace(/\band ([a-z]+) (?=\S+ \S+)/g, (phrase, word: string) => {
      if (!Object.hasOwn(infinitives, word) && !word.endsWith('ate')) return phrase
      return `and ${past(word)} `
    })
  return `- ${sentence.charAt(0).toUpperCase()}${sentence.slice(1).replace(/[.!]+$/, '')}.`
}

function plan() {
  // The release commit is a child of the verified push, never a commit on main.
  const tags = git('tag', '--sort=-version:refname', '--list', 'v*')
  const tag = tags.split('\n').find((name) => /^v\d+\.\d+\.\d+$/.test(name))
  if (tag && git('rev-list', '-1', 'HEAD', '--not', tag) === '') return
  const previous = tag?.slice(1) ?? '0.0.0'
  const subjects = git('log', '--format=%s', tag ? `${tag}..HEAD` : 'HEAD')
  if (!subjects) return

  const breaking: string[] = []
  const features: string[] = []
  const fixes: string[] = []
  const maintenance: string[] = []
  for (const line of subjects.split('\n')) {
    if (line.startsWith('Merge ')) continue
    const match = /^([\w-]+)(?:\([^)]+\))?(!)?:\s+(.+)$/.exec(line)
    const note = bullet(match?.[3] ?? line)
    if (match?.[2]) breaking.push(note)
    else if (match?.[1] === 'feat' || match?.[1] === 'perf') features.push(note)
    else if (match?.[1] === 'fix') fixes.push(note)
    else maintenance.push(note)
  }

  const [major, minor, patch] = previous.split('.')
  const version = breaking.length
    ? `${major}.${Number(minor) + 1}.0`
    : `${major}.${minor}.${Number(patch) + 1}`
  const sections = { Features: features, Fixes: fixes, 'Breaking changes': breaking }
  const notes = []
  for (const [title, items] of Object.entries(sections)) {
    if (items.length) notes.push(`### ${title}\n\n${items.join('\n')}`)
  }
  return { tag, version, notes: notes.join('\n\n') || maintenance.join('\n') }
}

const release = plan()
if (release) {
  const { tag, version, notes } = release
  const entry = `## ${version}\n\n${notes}`.trimEnd()
  process.stdout.write(`${entry}\n`)
  if (process.argv.includes('--write')) {
    const text = tag
      ? `${git('show', `${tag}:CHANGELOG.md`)}\n`
      : await Fs.readFile(changelog, 'utf8')
    Child.execFileSync(process.execPath, ['bindings/ts/scripts/version.ts', version], { cwd: root })
    await Fs.writeFile(
      changelog,
      text.replace('# Changelog\n', () => `# Changelog\n\n${entry}\n`),
    )
    if (process.env.GITHUB_OUTPUT)
      await Fs.appendFile(process.env.GITHUB_OUTPUT, `publish=v${version}\n`)
  }
}
