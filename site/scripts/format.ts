/**
 * Formats the TypeScript, Zig and Rust examples in the manual and the root README with each
 * language's formatter. Swift examples keep their text, since Linux CI has no Swift formatter, but
 * their highlights get the same check.
 * Pass `--check` to list unformatted chapters and exit 1 instead of writing.
 * @module
 */
import * as childProcess from 'node:child_process'
import * as fs from 'node:fs'
import * as path from 'node:path'

const check = process.argv.includes('--check')
const site = path.resolve(import.meta.dirname, '..')
const directory = path.join(site, 'src/content')
const oxfmt = path.join(site, 'node_modules/.bin/oxfmt')
/** Line widths: the manual's column shows about 70 monospace characters, GitHub about 100. */
const styles = {
  manual: { config: path.join(import.meta.dirname, 'snippets.oxfmtrc.json'), width: 68 },
  readme: { config: path.join(import.meta.dirname, 'readme.oxfmtrc.json'), width: 100 },
} as const

function run(command: string, args: readonly string[], input: string) {
  const result = childProcess.spawnSync(command, args, { encoding: 'utf8', input })
  if (result.error) throw result.error
  return result.status === 0 ? result.stdout : undefined
}

/** Formats a fragment inside a function body, then removes the wrapper and its indent. */
function wrapped(code: string, open: string, format: (source: string) => string | undefined) {
  // Indent the body first, so string contents that the formatter keeps lose only that indent.
  const body = code.replace(/^(?=.)/gm, '    ')
  const output = format(`${open}\n${body}\n}\n`)
  if (output === undefined) return undefined
  const lines = output.trimEnd().split('\n')
  return lines
    .slice(1, -1)
    .map((line) => line.replace(/^ {4}/, ''))
    .join('\n')
}

function format(language: string, code: string, style: (typeof styles)[keyof typeof styles]) {
  if (language === 'ts')
    return run(oxfmt, ['-c', style.config, '--stdin-filepath', 'example.ts'], code)?.trimEnd()
  if (language === 'zig') {
    const zig = (source: string) => run('zig', ['fmt', '--stdin'], source)
    return wrapped(code, 'fn example() void {', zig) ?? zig(code)?.trimEnd()
  }
  if (language === 'rust') {
    const options = ['--edition', '2024', '--config', `max_width=${style.width + 4}`]
    const rust = (source: string) => run('rustfmt', options, source)
    return wrapped(code, 'async fn example() {', rust)
  }
  return code
}

const notation = /\/\/ \[!code highlight(?::(\d+))?\]/

/** Returns the first highlight whose lines leave a bracket or a template literal open. */
function unclosed(code: string) {
  const lines = code.split('\n')
  for (const [index, line] of lines.entries()) {
    const match = notation.exec(line)
    if (!match) continue
    const start = line.trimStart().startsWith('// [!code') ? index + 1 : index
    const covered = lines
      .slice(start, start + Number(match[1] ?? 1))
      // Zig multiline string lines and quoted strings hold guest code, not brackets.
      .filter((entry) => !entry.trimStart().startsWith('\\\\'))
      .map((entry) => entry.replace(notation, '').replace(/'[^'\n]*'|"[^"\n]*"/g, ''))
      .join('\n')
    const depth = [...covered].reduce((sum, char) => {
      if ('([{'.includes(char)) return sum + 1
      if (')]}'.includes(char)) return sum - 1
      return sum
    }, 0)
    const ticks = [...covered].filter((char) => char === '`').length
    if (depth !== 0 || ticks % 2 !== 0) return `'${line.trim().slice(0, 40)}'`
  }
  return undefined
}

const failures: string[] = []
// The README shows the same examples as the manual, so it follows the same format.
const files = [
  ...fs
    .readdirSync(directory)
    .filter((name) => name.endsWith('.md'))
    .sort()
    .map((name) => path.join(directory, name)),
  path.join(site, '../README.md'),
]
for (const file of files) {
  const source = fs.readFileSync(file, 'utf8')
  const style = file.endsWith('README.md') ? styles.readme : styles.manual
  const output = source.replace(/^```(ts|zig|rust|swift)\n([\s\S]*?)\n```$/gm, (fence, language, code) => {
    const formatted = format(language, code, style)
    if (formatted === undefined) {
      failures.push(`${path.relative(site, file)}: ${language} example does not parse`)
      return fence
    }
    const open = unclosed(formatted)
    if (open !== undefined)
      failures.push(`${path.relative(site, file)}: highlight stops inside a statement at ${open}`)
    return `\`\`\`${language}\n${formatted}\n\`\`\``
  })
  if (output === source) continue
  if (check) failures.push(`${path.relative(site, file)}: run pnpm format`)
  else fs.writeFileSync(file, output)
}

for (const failure of failures) process.stderr.write(`${failure}\n`)
process.exitCode = failures.length > 0 ? 1 : 0
