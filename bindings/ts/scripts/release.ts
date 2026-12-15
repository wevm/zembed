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

function bullet(subject: string, body = '') {
  const sentence = subject
    .replace(/^[a-z]+/i, (word) => past(word.toLowerCase()))
    .replace(/\band ([a-z]+) (?=\S+ \S+)/g, (phrase, word: string) => {
      if (!Object.hasOwn(infinitives, word) && !word.endsWith('ate')) return phrase
      return `and ${past(word)} `
    })
  const summary = `- ${sentence.charAt(0).toUpperCase()}${sentence.slice(1).replace(/[.!]+$/, '')}.`

  // Stop at the first prose so later checks stay out of the notes.
  const examples = /```[^\n]*\n[\s\S]*?^```$\n*/gmy
  const blocks = (body.match(examples) ?? []).map((block) =>
    block.trimEnd().replace(/^./gm, '  $&'),
  )
  return [summary, ...blocks].join('\n\n')
}

function plan() {
  // The release commit is a child of the verified push, never a commit on main.
  const tags = git('tag', '--sort=-version:refname', '--list', 'v*')
  const tag = tags.split('\n').find((name) => /^v\d+\.\d+\.\d+$/.test(name))
  if (tag && git('rev-list', '-1', 'HEAD', '--not', tag) === '') return
  const previous = tag?.slice(1) ?? '0.0.0'
  const log = git('log', '-z', '--format=%s%n%b', tag ? `${tag}..HEAD` : 'HEAD')
  if (!log) return

  const breaking: string[] = []
  const features: string[] = []
  const fixes: string[] = []
  const maintenance: string[] = []
  for (const commit of log.split('\0')) {
    if (!commit) continue
    const [line = '', ...body] = commit.split('\n')
    if (line.startsWith('Merge ')) continue
    const match = /^([\w-]+)(?:\([^)]+\))?(!)?:\s+(.+)$/.exec(line)
    const subject = match?.[3] ?? line
    if (match?.[2]) breaking.push(bullet(subject, body.join('\n')))
    else if (match?.[1] === 'feat' || match?.[1] === 'perf')
      features.push(bullet(subject, body.join('\n')))
    else if (match?.[1] === 'fix') fixes.push(bullet(subject))
    else maintenance.push(bullet(subject))
  }

  const [major, minor, patch] = previous.split('.')
  const version = breaking.length
    ? `${major}.${Number(minor) + 1}.0`
    : `${major}.${minor}.${Number(patch) + 1}`
  const sections = { Features: features, Fixes: fixes, 'Breaking changes': breaking }
  const notes = []
  for (const [title, items] of Object.entries(sections)) {
    const separator = items.some((item) => item.includes('\n')) ? '\n\n' : '\n'
    if (items.length) notes.push(`### ${title}\n\n${items.join(separator)}`)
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
