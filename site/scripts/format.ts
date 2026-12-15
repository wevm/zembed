/**
 * Formats the TypeScript, Zig and Rust examples in the manual with each language's formatter.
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
const config = path.join(import.meta.dirname, 'snippets.oxfmtrc.json')

/** Width of a formatted line. The manual's column shows about 70 monospace characters. */
const width = 68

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

function format(language: string, code: string) {
  if (language === 'ts')
    return run(oxfmt, ['-c', config, '--stdin-filepath', 'example.ts'], code)?.trimEnd()
  if (language === 'zig') {
    const zig = (source: string) => run('zig', ['fmt', '--stdin'], source)
    return wrapped(code, 'fn example() void {', zig) ?? zig(code)?.trimEnd()
  }
  if (language === 'rust') {
    const options = ['--edition', '2024', '--config', `max_width=${width + 4}`]
    const rust = (source: string) => run('rustfmt', options, source)
    return wrapped(code, 'async fn example() {', rust)
  }
  return code
}

const failures: string[] = []
for (const file of fs.readdirSync(directory).filter((name) => name.endsWith('.md')).sort()) {
  const source = fs.readFileSync(path.join(directory, file), 'utf8')
  const output = source.replace(/^```(ts|zig|rust)\n([\s\S]*?)\n```$/gm, (fence, language, code) => {
    const formatted = format(language, code)
    if (formatted === undefined) {
      failures.push(`${file}: ${language} example does not parse`)
      return fence
    }
    return `\`\`\`${language}\n${formatted}\n\`\`\``
  })
  if (output === source) continue
  if (check) failures.push(`${file}: run pnpm format`)
  else fs.writeFileSync(path.join(directory, file), output)
}

for (const failure of failures) process.stderr.write(`${failure}\n`)
process.exitCode = failures.length > 0 ? 1 : 0
