/** Renders the user manual document. @module */
import { createRootRoute, HeadContent, Scripts } from '@tanstack/react-router'
import * as Manual from '../Manual.js'

/** Shared document and discovery links. */
export const Route = createRootRoute({
  head: () => ({
    links: [
      { href: '/manual.md', rel: 'alternate', type: 'text/markdown' },
      { href: '/llms.txt', rel: 'alternate', type: 'text/plain' },
      { href: '/book.ttf.woff2', as: 'font', crossOrigin: 'anonymous', rel: 'preload' },
    ],
    meta: [
      { charSet: 'utf-8' },
      { content: 'width=device-width, initial-scale=1', name: 'viewport' },
      { title: 'zembed user manual' },
      { content: Manual.description, name: 'description' },
      { content: 'zembed user manual', property: 'og:title' },
      { content: Manual.description, property: 'og:description' },
    ],
  }),
  notFoundComponent: () => (
    <p>
      Section not found. <a href="/">Open the manual</a>.
    </p>
  ),
  shellComponent: (props) => (
    <html lang="en">
      <head>
        <HeadContent />
      </head>
      <body>
        {props.children}
        <Scripts />
      </body>
    </html>
  ),
})
