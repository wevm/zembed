/** Compiles the manual and its search index from the same chapters. @module */
import * as fs from 'node:fs'
import { cloudflare } from '@cloudflare/vite-plugin'
import { tanstackStart } from '@tanstack/react-start/plugin/vite'
import react from '@vitejs/plugin-react'
import { marked } from 'marked'
import MiniSearch from 'minisearch'
import * as Ondine from 'ondine/compiler'
import { defineConfig, type ViteDevServer } from 'vite'
import { zyzz } from 'zyzz/vite'
import contents from './src/contents.json' with { type: 'json' }
import * as Highlight from './src/Highlight.js'
import * as Manual from './src/Manual.js'
import * as Search from './src/Search.js'

export default defineConfig(async () => {
  const highlight = await Highlight.create()
  const index = new MiniSearch<Search.Document>(Search.options)
  const nav = Object.entries(contents).map(([group, entries]) => ({
    group,
    items: entries.map((entry) => (typeof entry === 'string' ? { id: entry } : entry)),
  }))
  const chapters = Object.entries(contents).flatMap(([group, entries]) =>
    entries.filter((entry) => typeof entry === 'string').map((id) => {
      const source = fs.readFileSync(`src/content/${id}.md`, 'utf8')
      const match = /^# (.+)\n\n([\s\S]+)\n\n> (.+)\n>\n> (.+)\n?$/.exec(source)
      const [, title, body, heading, note] = match ?? []
      if (!title || !body || !heading || !note)
        throw new Error(`${id}.md needs a heading, body and final margin note.`)
      const blocks: (string | { language: string; code: string; html: string }[])[] = []
      for (const token of marked.lexer(body)) {
        if (token.type === 'space') continue
        if (token.type !== 'code') {
          blocks.push(marked.parser([token]))
          continue
        }
        // Ondine compiles each diagram once, and agents read its Mermaid source instead.
        if (token.lang === 'mermaid') {
          const { svg } = Ondine.render(token.text, {
            fontSize: 14,
            idPrefix: `${id}-${blocks.length}-`,
            maxWidth: 640,
          })
          blocks.push(`<figure class="diagram">${svg}</figure>`)
          continue
        }
        const previous = blocks.at(-1)
        const language = token.lang ?? ''
        const html = highlight(language, token.text)
        const sample = { code: Manual.plain(token.text), html, language }
        if (Array.isArray(previous)) previous.push(sample)
        else blocks.push([sample])
      }
      const margin = marked.parseInline(`${heading} ${note}`, { async: false })
      const text = `${Manual.plain(body)} ${note}`
        .replace(/```\w*|`/g, '')
        .replace(/\[([^\]]+)\]\([^)]+\)/g, '$1')
        .replace(/\s+/g, ' ')
      index.add({ href: `#${id}`, text, title, titles: [group] })
      return { blocks, group, id, margin, title }
    }),
  )

  return {
    define: {
      __CHAPTERS__: JSON.stringify(chapters),
      __INDEX__: JSON.stringify(index),
      __NAV__: JSON.stringify(nav),
    },
    plugins: [
      zyzz(),
      cloudflare({ viteEnvironment: { name: 'ssr' } }),
      {
        name: 'manual',
        configureServer(server: ViteDevServer) {
          server.watcher.on('change', (path: string) => {
            if (path.endsWith('.md')) return server.restart()
          })
        },
      },
      tanstackStart({ server: { entry: './entry.server.ts' } }),
      react(),
    ],
  }
})
