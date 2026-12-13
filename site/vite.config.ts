/** Compiles the manual and its search index from the same chapters. @module */
import * as fs from 'node:fs'
import { cloudflare } from '@cloudflare/vite-plugin'
import { tanstackStart } from '@tanstack/react-start/plugin/vite'
import react from '@vitejs/plugin-react'
import { marked } from 'marked'
import MiniSearch from 'minisearch'
import { defineConfig } from 'vite'
import { zyzz } from 'zyzz/vite'
import contents from './src/contents.json' with { type: 'json' }
import * as Search from './src/Search.js'

export default defineConfig(() => {
  const index = new MiniSearch<Search.Document>(Search.options)
  const chapters = Object.entries(contents).flatMap(([group, entries]) =>
    Object.entries(entries).map(([id, label]) => {
      const source = fs.readFileSync(`src/content/${id}.md`, 'utf8')
      const match = /^# (.+)\n\n([\s\S]+)\n\n> (.+)\n>\n> (.+)\n?$/.exec(source)
      const [, title, body, heading, note] = match ?? []
      if (!title || !body || !heading || !note)
        throw new Error(`${id}.md needs a heading, body and final margin note.`)
      const blocks = marked.lexer(body).flatMap((token) => {
        if (token.type === 'space') return []
        if (token.type === 'code') return [{ code: token.text, html: '' }]
        return [{ code: '', html: marked.parser([token]) }]
      })
      const margin = marked.parseInline(`${heading} ${note}`, { async: false })
      const text = `${body} ${note}`
        .replace(/```\w*|`/g, '')
        .replace(/\[([^\]]+)\]\([^)]+\)/g, '$1')
        .replace(/\s+/g, ' ')
      index.add({ href: `#${id}`, text, title, titles: [group, label] })
      return { blocks, group, id, label, margin, title }
    }),
  )

  return {
    define: { __CHAPTERS__: JSON.stringify(chapters), __INDEX__: JSON.stringify(index) },
    plugins: [
      zyzz(),
      cloudflare({ viteEnvironment: { name: 'ssr' } }),
      {
        name: 'manual',
        configureServer(server) {
          server.watcher.on('change', (path) => {
            if (path.endsWith('.md')) return server.restart()
          })
        },
      },
      tanstackStart({ server: { entry: './entry.server.ts' } }),
      react(),
    ],
  }
})
