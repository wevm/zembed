/** Serves the continuous manual to browsers and individual Markdown chapters to agents. @module */
import { createStartHandler, defaultStreamHandler } from '@tanstack/react-start/server'
import contents from './contents.json'
import * as Manual from './Manual.js'
import { negotiate } from './Negotiation.js'

const handle = createStartHandler(defaultStreamHandler)
const files = import.meta.glob<string>('./content/*.md', {
  eager: true,
  import: 'default',
  query: '?raw',
})
/** Merged sections keep their old URLs and serve the section that absorbed them. */
const moved: Record<string, string> = {
  bytes: 'inputs',
  cancellation: 'limits',
  clocks: 'environment',
  imports: 'guest-tools',
  'install-tools': 'tools',
  sandbox: 'runtime',
  'session-events': 'messages',
  storage: 'sessions',
  timers: 'javascript',
}
const intro = `# zembed\n\n> ${Manual.description}\n\n`
const chapters = (entries: readonly (string | { planned: string })[]) =>
  entries.filter((entry) => typeof entry === 'string')

function markdown(id: string, origin: string) {
  return Manual.plain(files[`./content/${id}.md`]!).replace(
    /\]\(#([\w-]+)\)/g,
    `](${origin}/docs/$1.md)`,
  ).replace(/\]\(\/(?=[\w-]+\.svg\))/g, `](${origin}/`)
}

function directory(origin: string) {
  return (
    intro +
    `[Full manual](${origin}/llms-full.txt)\n\n` +
    Object.entries(contents)
      .filter(([, entries]) => chapters(entries).length > 0)
      .map(
        ([title, entries]) =>
          `## ${title}\n\n` +
          chapters(entries)
            .map((id) => {
              const heading = files[`./content/${id}.md`]!.split('\n', 1)[0]!.slice(2)
              return `- [${heading}](${origin}/docs/${id}.md)`
            })
            .join('\n'),
      )
      .join('\n\n') +
    '\n'
  )
}

/** Dispatches read requests before TanStack renders the document. */
export default {
  async fetch(request: Request, options?: Parameters<typeof handle>[1]) {
    if (!['GET', 'HEAD'].includes(request.method)) return handle(request, options)
    const { origin, pathname } = new URL(request.url)
    const text = (body: string, type = 'text/plain', canonical = '/') =>
      new Response(request.method === 'HEAD' ? null : body, {
        headers: {
          'Content-Type': `${type}; charset=utf-8`,
          Link: `<${origin}${canonical}>; rel="canonical"`,
          Vary: 'Accept, User-Agent',
        },
      })

    if (pathname === '/robots.txt')
      return text(`User-agent: *\nAllow: /\nSitemap: ${origin}/sitemap.xml\n`)
    if (pathname === '/sitemap.xml')
      return text(
        `<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"><url><loc>${origin}/</loc></url></urlset>`,
        'application/xml',
      )
    if (pathname === '/llms.txt') return text(directory(origin))
    if (pathname === '/llms-full.txt' || pathname === '/manual.md') {
      return text(
        intro + chapters(Object.values(contents).flat()).map((id) => markdown(id, origin)).join('\n---\n\n'),
        pathname.endsWith('.md') ? 'text/markdown' : 'text/plain',
      )
    }

    const { preview, search, type } = negotiate(request)
    const preferred = preview || search ? undefined : type
    const requested = /^\/docs\/([\w-]+)(?:\.md|\/)?$/.exec(pathname)?.[1]
    const id = requested && Object.hasOwn(moved, requested) ? moved[requested] : requested
    if (id && Object.hasOwn(files, `./content/${id}.md`)) {
      const explicit = pathname.endsWith('.md') && !preview
      if (explicit || preferred)
        return text(markdown(id, origin), explicit ? 'text/markdown' : preferred, `/#${id}`)
      return new Response(null, {
        status: 302,
        headers: { Location: `/#${id}`, Vary: 'Accept, User-Agent' },
      })
    }
    if (['/', '/docs', '/docs/'].includes(pathname) && preferred)
      return text(directory(origin), preferred)
    if (pathname === '/docs' || pathname === '/docs/') return Response.redirect(`${origin}/`, 302)

    const headers = new Headers(request.headers)
    headers.set('accept', 'text/html')
    const result = await handle(new Request(request, { headers }), options)
    const response = new Response(request.method === 'HEAD' ? null : result.body, result)
    response.headers.append('Vary', 'Accept, User-Agent')
    return response
  },
}
