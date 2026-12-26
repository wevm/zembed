/** Exercises the built Worker via the preview server. @module */
import * as assert from 'node:assert/strict'
import { after, test } from 'node:test'
import { preview } from 'vite'

const server = await preview({ preview: { host: '127.0.0.1', port: 0 } })
after(() => server.close())
const origin = new URL(server.resolvedUrls!.local[0]!).origin

test('the HTML, directory and full manual share every chapter in reading order', async () => {
  const html = await (await fetch(origin)).text()
  const index = await (await fetch(`${origin}/llms.txt`)).text()
  const full = await (await fetch(`${origin}/llms-full.txt`)).text()
  const ids = [...html.matchAll(/<section id="([\w-]+)"/g)].map((match) => match[1])
  assert.deepEqual(ids.slice(0, 7), ['why', 'install', 'concepts', 'hands', 'comparison', 'benchmarks', 'faq'])
  assert.match(full, /Runtime\.create\(/)
  assert.match(full, /runtime\.market\.price\(\)/)
  assert.match(full, /runtime\.fs\.writeText\(/)
  assert.match(full, /\w+\.revoke\(\)/)
  assert.doesNotMatch(full, /(?:Os|Sandbox)\.create\(|javascript\(\{\s*tools\b/)
  assert.equal(new Set(ids).size, ids.length)
  // Shiki marks highlighted lines in the HTML, and agents never read the notation.
  assert.match(html, /<span class="row highlighted">/)
  assert.doesNotMatch(html, /\[!code /)
  assert.doesNotMatch(full, /\[!code /)
  const titles = [...html.matchAll(/<h2>([^<]+)<\/h2>/g)].map((match) => match[1])
  const labels = [...html.matchAll(/<\/span>([^<]+)<\/a>/g)].map((match) => match[1])
  assert.deepEqual(labels, titles)
  assert.equal(titles.length, ids.length)
  assert.deepEqual([...index.matchAll(/^- \[([^\]]+)\]/gm)].map((m) => m[1]), titles)
  const groups = [...html.matchAll(/role="tablist"(.*?)<\/div>/gs)]
  // Tabs keep the host order. The chapter loop below decides which pages may drop a host.
  for (const group of groups) {
    const tabs = [...group[1]!.matchAll(/>(\w+)<\/button>/g)].map((m) => m[1]!)
    assert.deepEqual(tabs, ['TypeScript', 'Zig', 'Rust', 'Swift'].filter((t) => tabs.includes(t)))
    assert.ok(tabs.length >= 3, tabs.join())
  }
  const paths = [...index.matchAll(/\]\(([^)]+\.md)\)/g)].map((match) => match[1]!)
  assert.deepEqual(
    paths,
    ids.map((id) => `${origin}/docs/${id}.md`),
  )

  let offset = 0
  let tabbed = 0
  for (const path of paths) {
    const response = await fetch(path)
    assert.match(response.headers.get('content-type')!, /^text\/markdown/)
    const chapter = await response.text()
    assert.match(chapter, /^# /)
    assert.doesNotMatch(chapter, /\]\(#/)
    for (const link of chapter.matchAll(/\]\(([^)]+)\)/g)) {
      if (link[1]!.startsWith(`${origin}/docs/`)) assert.ok(paths.includes(link[1]!), link[1])
    }
    // Every example has TypeScript, Zig, Rust and Swift tabs. Only an SDK's own page shows one
    // language.
    const id = /([\w-]+)\.md$/.exec(path)![1]!
    for (const run of examples(chapter)) {
      if (run.every((language) => !['rust', 'swift', 'ts', 'zig'].includes(language))) continue
      if (id.endsWith('-sdk') && run.length === 1) continue
      // Intl's built-in locales exist only on native hosts, and Swift builds no setup image.
      if (id === 'intl' && run.length === 3) {
        assert.deepEqual(run, ['ts', 'zig', 'rust', 'swift'].filter((l) => run.includes(l)), id)
        tabbed++
        continue
      }
      assert.deepEqual(run, ['ts', 'zig', 'rust', 'swift'], id)
      tabbed++
    }
    const start = full.indexOf(chapter, offset)
    assert.ok(start >= offset, path)
    offset = start + chapter.length
  }
  assert.equal(groups.length, tabbed)
})

/** Lists each run of adjacent code fences by language, in reading order. */
function examples(chapter: string) {
  const runs: string[][] = []
  let end = -1
  for (const fence of chapter.matchAll(/^```(\w*)\n[\s\S]*?^```$/gm)) {
    const adjacent = end >= 0 && chapter.slice(end, fence.index).trim() === ''
    if (adjacent) runs.at(-1)!.push(fence[1]!)
    else runs.push([fence[1]!])
    end = fence.index + fence[0].length
  }
  return runs
}

test('browsers land at the section and agents receive Markdown', async () => {
  const url = `${origin}/docs/snapshots`
  const browser = await fetch(url, { redirect: 'manual' })
  assert.equal(browser.headers.get('location'), '/#snapshots')
  for (const agent of ['curl/8', 'ClaudeBot', 'GPTBot']) {
    const response = await fetch(url, { headers: { 'user-agent': agent } })
    assert.match(response.headers.get('vary')!, /Accept, User-Agent/i)
    assert.match(await response.text(), /^# Checkpoints and snapshots/)
  }
  const headers = { accept: 'text/plain;q=0.9,text/html;q=0.6' }
  const head = await fetch(url, { headers, method: 'HEAD' })
  assert.match(head.headers.get('content-type')!, /^text\/plain/)
  assert.equal(await head.text(), '')
  for (const agent of ['Slackbot', 'Googlebot']) {
    const response = await fetch(origin, { headers: { ...headers, 'user-agent': agent } })
    assert.match(response.headers.get('content-type')!, /^text\/html/)
  }
  assert.equal((await fetch(`${origin}/docs/missing.md`)).status, 404)
  // A merged section's old URL serves the section that absorbed it.
  const merged = await fetch(`${origin}/docs/cancellation`, { redirect: 'manual' })
  assert.equal(merged.headers.get('location'), '/#limits')
  assert.match(await (await fetch(`${origin}/docs/timers.md`)).text(), /^# Run JavaScript/)
  // The chapter's old URL still serves it.
  assert.match(await (await fetch(`${origin}/docs/sandbox.md`)).text(), /^# Create a runtime/)
})
