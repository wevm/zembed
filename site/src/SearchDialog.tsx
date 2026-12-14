/** Keyboard and pointer access to the full-text index. @module */
import type MiniSearch from 'minisearch'
import { useEffect, useRef, useState } from 'react'
import type * as Search from './Search.js'

/** Load the index on the first search. */
export function SearchDialog() {
  const dialog = useRef<HTMLDialogElement>(null)
  const [index, setIndex] = useState<MiniSearch<Search.Document>>()
  const [failed, setFailed] = useState(false)
  const [query, setQuery] = useState('')
  const [selected, select] = useState(0)
  const results = index?.search(query.trim()).slice(0, 10) ?? []

  useEffect(() => {
    function toggle(event: KeyboardEvent) {
      if (!(event.metaKey || event.ctrlKey) || event.key.toLowerCase() !== 'k') return
      event.preventDefault()
      if (dialog.current?.open) dialog.current.close()
      else dialog.current?.showModal()
    }
    document.addEventListener('keydown', toggle)
    return () => document.removeEventListener('keydown', toggle)
  }, [])

  return (
    <>
      <button aria-keyshortcuts="Meta+K Control+K" onClick={() => dialog.current?.showModal()}>
        Search <kbd>⌘K</kbd>
      </button>
      <dialog
        ref={dialog}
        aria-label="Search manual"
        onClose={() => {
          setQuery('')
          select(0)
        }}
        onClick={(event) => {
          if (event.target === dialog.current) dialog.current.close()
        }}
      >
        <div>
          <div className="line">
            <input
              type="search"
              autoFocus
              aria-label="Search manual"
              placeholder="Search manual"
              onFocus={async () => {
                if (index) return
                setFailed(false)
                try {
                  const search = await import('./Search.js')
                  setIndex(search.create())
                } catch {
                  setFailed(true)
                }
              }}
              value={query}
              onChange={(event) => {
                setQuery(event.target.value)
                dialog.current?.scrollTo(0, 0)
                select(0)
              }}
              onKeyDown={(event) => {
                if (event.key === 'Escape') {
                  event.preventDefault()
                  dialog.current?.close()
                  return
                }
                if (!results.length) return
                if (event.key === 'Enter') document.getElementById(`hit-${selected}`)?.click()
                if (!['ArrowDown', 'ArrowUp'].includes(event.key)) return
                event.preventDefault()
                const step = event.key === 'ArrowDown' ? 1 : -1
                const next = (selected + step + results.length) % results.length
                select(next)
                document.getElementById(`hit-${next}`)?.scrollIntoView({ block: 'nearest' })
              }}
            />
            <button onClick={() => dialog.current?.close()}>Close</button>
          </div>
          {failed && <p role="status">Search unavailable. Try the browser’s Find command.</p>}
          {!index && !failed && <p role="status">Loading search…</p>}
          {index && query.trim() && !results.length && <p role="status">No matching sections.</p>}
          {results.map((result, i) => (
            <a
              key={result.href}
              href={result.href}
              id={`hit-${i}`}
              aria-current={i === selected}
              onMouseMove={() => select(i)}
              onClick={() => dialog.current?.close()}
            >
              <small>{result.titles.join(' / ')}</small>
              {highlight(result.title, result.terms)}
              <span>{highlight(snippet(result.text, result.terms), result.terms)}</span>
            </a>
          ))}
        </div>
      </dialog>
    </>
  )
}

function highlight(text: string, terms: readonly string[]) {
  // Search.tokenize emits only letters and numbers.
  const pattern = new RegExp(`(${terms.join('|')})`, 'gi')
  return text.split(pattern).map((part, i) => (i % 2 ? <mark key={i}>{part}</mark> : part))
}

function snippet(text: string, terms: readonly string[]) {
  const lower = text.toLowerCase()
  const first = Math.min(...terms.map((term) => lower.indexOf(term)).filter((i) => i >= 0))
  const start = Number.isFinite(first) ? Math.max(0, first - 36) : 0
  const end = start + 130
  return `${start ? '…' : ''}${text.slice(start, end)}${end < text.length ? '…' : ''}`
}
