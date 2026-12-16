/** The complete manual, with a fixed index on wide screens. @module */
import { createFileRoute } from '@tanstack/react-router'
import { useEffect, useId, useState } from 'react'
import * as Manual from '../Manual.js'
import { SearchDialog } from '../SearchDialog.js'
import { layout } from '../zyzz.config.js'

/** The single browser route includes every section, even without JavaScript. */
export const Route = createFileRoute('/')({ component: Page })

const chapters = __CHAPTERS__.map((chapter, i) => ({
  ...chapter,
  number: String(i + 1).padStart(2, '0'),
}))
const numbers = new Map(chapters.map((chapter) => [chapter.id, chapter]))

function Page() {
  useEffect(trackReadingPosition, [])
  return (
    <article id="start" aria-label="zembed manual">
      <div {...layout()}>
        <div className="rail">
          <img src="/zembed.svg" width="480" height="100" alt="" />
          <nav aria-label="Contents">
            {__NAV__.map(({ group, items }) => (
              <div key={group}>
                <small>{group}</small>
                {items.map((item) => {
                  if (item.planned !== undefined)
                    return (
                      <p key={item.planned} className="planned" aria-disabled="true">
                        <span>🚧</span>
                        {item.planned}
                      </p>
                    )
                  const { number, title } = numbers.get(item.id)!
                  return (
                    <a key={item.id} href={`#${item.id}`}>
                      <span>{number}</span>
                      {title}
                    </a>
                  )
                })}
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
                  typeof block !== 'string' ? (
                    <Example key={i} samples={block} />
                  ) : (
                    <div
                      key={i}
                      className="prose"
                      dangerouslySetInnerHTML={{ __html: block }}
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
        <a href={Manual.repository}>zembed on GitHub</a>
        <a href="/manual.md">Markdown</a>
        <a href="/llms.txt">llms.txt</a>
        <a href="#start">Back to top ↑</a>
      </footer>
    </article>
  )
}

const languages: Record<string, string> = {
  rust: 'Rust',
  swift: 'Swift',
  ts: 'TypeScript',
  zig: 'Zig',
}

function Example(props: {
  samples: readonly { language: string; code: string; html: string }[]
}) {
  const id = useId()
  const [active, select] = useState(0)
  const { samples } = props
  const [label, setLabel] = useState('Copy')
  async function copy() {
    try {
      await navigator.clipboard.writeText(samples[active]!.code)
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
      {samples.length > 1 && (
        <div role="tablist" aria-label="Host language">
          {samples.map((sample, i) => (
            <button
              key={sample.language}
              role="tab"
              id={`${id}-${i}`}
              aria-selected={active === i}
              aria-controls={`${id}-code-${i}`}
              tabIndex={active === i ? 0 : -1}
              onClick={() => select(i)}
              onKeyDown={(event) => {
                const count = samples.length
                const next = {
                  ArrowLeft: (i + count - 1) % count,
                  ArrowRight: (i + 1) % count,
                  End: count - 1,
                  Home: 0,
                }[event.key]
                if (typeof next !== 'number') return
                event.preventDefault()
                select(next)
                document.getElementById(`${id}-${next}`)?.focus()
              }}
            >
              {languages[sample.language]}
            </button>
          ))}
        </div>
      )}
      {samples.map((sample, i) => (
        <pre
          key={sample.language}
          hidden={active !== i}
          id={`${id}-code-${i}`}
          role={samples.length > 1 ? 'tabpanel' : undefined}
          aria-labelledby={samples.length > 1 ? `${id}-${i}` : undefined}
        >
          <code dangerouslySetInnerHTML={{ __html: sample.html }} />
        </pre>
      ))}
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
