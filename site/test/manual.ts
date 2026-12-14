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
  assert.deepEqual(ids.slice(0, 4), ['install', 'why', 'faq', 'benchmarks'])
  assert.match(full, /Sandbox\.create\(/)
  assert.match(full, /sandbox\.market\.price\(\)/)
  assert.match(full, /sandbox\.fs\.writeText\(/)
  assert.match(full, /reader\.revoke\(\)/)
  assert.ok(ids.includes('migration'))
  assert.doesNotMatch(full, /(?:Os|Runtime)\.create\(|javascript\(\{\s*tools\b/)
  assert.equal(new Set(ids).size, ids.length)
  const titles = [...html.matchAll(/<h2>([^<]+)<\/h2>/g)].map((match) => match[1])
  const labels = [...html.matchAll(/<\/span>([^<]+)<\/a>/g)].map((match) => match[1])
  assert.deepEqual(labels, titles)
  assert.equal(titles.length, ids.length)
  assert.deepEqual([...index.matchAll(/^- \[([^\]]+)\]/gm)].map((m) => m[1]), titles)
  const groups = [...html.matchAll(/role="tablist"(.*?)<\/div>/gs)]
  assert.equal(groups.length, full.match(/^```js$/gm)?.length)
  for (const group of groups) {
    assert.deepEqual([...group[1]!.matchAll(/>(\w+)<\/button>/g)].map((m) => m[1]), [
      'JavaScript', 'Zig', 'Rust',
    ])
  }
  const paths = [...index.matchAll(/\]\(([^)]+\.md)\)/g)].map((match) => match[1]!)
  assert.deepEqual(
    paths,
    ids.map((id) => `${origin}/docs/${id}.md`),
  )

  let offset = 0
  for (const path of paths) {
    const response = await fetch(path)
    assert.match(response.headers.get('content-type')!, /^text\/markdown/)
    const chapter = await response.text()
    assert.match(chapter, /^# /)
    assert.doesNotMatch(chapter, /\]\(#/)
    for (const link of chapter.matchAll(/\]\(([^)]+)\)/g)) {
      if (link[1]!.startsWith(`${origin}/docs/`)) assert.ok(paths.includes(link[1]!), link[1])
    }
    const start = full.indexOf(chapter, offset)
    assert.ok(start >= offset, path)
    offset = start + chapter.length
  }
})

test('browsers land at the section and agents receive Markdown', async () => {
  const url = `${origin}/docs/restore`
  const browser = await fetch(url, { redirect: 'manual' })
  assert.equal(browser.headers.get('location'), '/#restore')
  for (const agent of ['curl/8', 'ClaudeBot', 'GPTBot']) {
    const response = await fetch(url, { headers: { 'user-agent': agent } })
    assert.match(response.headers.get('vary')!, /Accept, User-Agent/i)
    assert.match(await response.text(), /^# Restore/)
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
})
