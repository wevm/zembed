/** The complete manual, with a fixed index on wide screens. @module */
import { createFileRoute } from '@tanstack/react-router'
import { useEffect, useState } from 'react'
import * as Manual from '../Manual.js'
import { SearchDialog } from '../SearchDialog.js'
import { layout } from '../zyzz.config.js'

/** The single browser route includes every section, even without JavaScript. */
export const Route = createFileRoute('/')({ component: Page })

const chapters = __CHAPTERS__.map((chapter, i) => ({
  ...chapter,
  number: String(i + 1).padStart(2, '0'),
}))
const groups = Object.groupBy(chapters, (chapter) => chapter.group)

function Page() {
  useEffect(trackReadingPosition, [])
  return (
    <article id="start" aria-label="zembed manual">
      <div {...layout()}>
        <div className="rail">
          <img src="/zembed.svg" width="480" height="100" alt="" />
          <nav aria-label="Contents">
            {Object.entries(groups).map(([name, entries]) => (
              <div key={name}>
                <small>{name}</small>
                {entries?.map(({ id, label, number }) => (
                  <a key={id} href={`#${id}`}>
                    <span>{number}</span>
                    {label}
                  </a>
                ))}
              </div>
            ))}
          </nav>
        </div>
        <main>
          <header>
            <span>zembed</span>
            <SearchDialog />
            <span>User manual</span>
          </header>
          <h1>
            <img src="/zembed.svg" width="480" height="100" alt="zembed" />
          </h1>
          <p className="lead">{Manual.description}</p>
          {chapters.map(({ blocks, group, id, margin, number, title }) => (
            <section id={id} key={id}>
              <div>
                <div className="line">
                  <a href={`#${id}`}>{number} / {group}</a>
                  <Actions id={id} />
                </div>
                <h2>{title}</h2>
                {blocks.map((block, i) =>
                  block.code ? (
                    <Example key={i} code={block.code} />
                  ) : (
                    <div
                      key={i}
                      className="prose"
                      dangerouslySetInnerHTML={{ __html: block.html }}
                    />
                  ),
                )}
              </div>
              <aside>
                <div dangerouslySetInnerHTML={{ __html: margin }} />
              </aside>
            </section>
          ))}
        </main>
      </div>
      <footer>
        <a href={`${Manual.repository}/tree/f602298`}>zembed / f602298</a>
        <a href="/manual.md">Markdown</a>
        <a href="/llms.txt">llms.txt</a>
        <a href="#start">Back to top ↑</a>
      </footer>
    </article>
  )
}

function Example(props: { code: string }) {
  const [label, setLabel] = useState('Copy')
  async function copy() {
    try {
      await navigator.clipboard.writeText(props.code)
      setLabel('Copied')
    } catch {
      setLabel('Copy failed')
    }
  }
  return (
    <div className="example">
      <button onClick={copy} onBlur={() => setLabel('Copy')} aria-live="polite">
        {label}
      </button>
      <pre>
        <code>{props.code}</code>
      </pre>
    </div>
  )
}

function Actions(props: { id: string }) {
  const [label, setLabel] = useState('Copy Markdown')
  const path = `/docs/${props.id}.md`

  async function copy() {
    try {
      const response = await fetch(path)
      if (!response.ok) throw new Error('Markdown unavailable')
      await navigator.clipboard.writeText(await response.text())
      setLabel('Copied')
    } catch {
      setLabel('Copy failed')
    }
  }

  return (
    <details
      onToggle={(event) => {
        if (!event.currentTarget.open) setLabel('Copy Markdown')
      }}
    >
      <summary aria-label={`Section options: ${props.id}`}>•••</summary>
      <div>
        <button onClick={copy} aria-live="polite">
          {label}
        </button>
        <a href={path}>View Markdown</a>
        <a href={`${Manual.repository}/edit/main/site/src/content/${props.id}.md`}>Edit section</a>
        <a href={`${Manual.repository}/issues/new?title=Manual%3A%20${props.id}`}>Report issue</a>
      </div>
    </details>
  )
}

function trackReadingPosition() {
  const rail = document.querySelector('.rail')!
  const logo = document.querySelector('h1 img')!
  const nav = document.querySelector('nav')!
  const links = [...nav.querySelectorAll('a')]
  const sections = [...document.querySelectorAll('section')]
  const mobile = matchMedia('(max-width:650px)')
  function mark() {
    rail.classList.toggle('branded', !mobile.matches && logo.getBoundingClientRect().bottom <= 0)
    const end = document.documentElement.scrollHeight - scrollY - innerHeight < 2
    const target = sections.findIndex(
      (section) => `#${section.id}` === location.hash && section.getBoundingClientRect().top >= -1,
    )
    const current = end
      ? target >= 0
        ? target
        : sections.length - 1
      : Math.max(
          0,
          sections.findLastIndex((section) => section.getBoundingClientRect().top <= 65),
        )
    const active = mobile.matches ? undefined : links[current]
    if (active?.hasAttribute('aria-current')) return
    nav.querySelector('[aria-current]')?.removeAttribute('aria-current')
    if (!active) return
    active.setAttribute('aria-current', 'location')
    const rect = active.getBoundingClientRect()
    const box = nav.getBoundingClientRect()
    if (rect.bottom > box.bottom - 22 || rect.top < box.top + 24)
      nav.scrollTop += rect.top - box.top - box.height / 2
  }

  const events = new AbortController()
  const options = { signal: events.signal }
  for (const event of ['scroll', 'resize', 'hashchange'])
    window.addEventListener(event, mark, options)
  document.addEventListener(
    'click',
    (event) => {
      const menu = document.querySelector('details[open]')
      if (!menu?.contains(event.target as Node)) menu?.removeAttribute('open')
    },
    options,
  )
  document.addEventListener(
    'keydown',
    (event) => {
      if (event.key === 'Escape') document.querySelector('details[open]')?.removeAttribute('open')
    },
    options,
  )
  mark()
  return () => events.abort()
}
