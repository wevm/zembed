/** Highlights the manual's examples at build time with Shiki, in the colors of the page. @module */
import json from '@shikijs/langs/json'
import rust from '@shikijs/langs/rust'
import shellscript from '@shikijs/langs/shellscript'
import swift from '@shikijs/langs/swift'
import typescript from '@shikijs/langs/typescript'
import zig from '@shikijs/langs/zig'
import {
  transformerNotationHighlight,
  transformerNotationWordHighlight,
} from '@shikijs/transformers'
import { createHighlighterCore, type ThemeRegistration } from 'shiki/core'
import { createJavaScriptRegexEngine } from 'shiki/engine/javascript'

/** Ink on paper: the accent marks keywords, and quiet tones mark everything else. */
const paper: ThemeRegistration = {
  name: 'zembed-paper',
  type: 'light',
  colors: { 'editor.background': '#fffef7', 'editor.foreground': '#22231f' },
  settings: [
    { settings: { foreground: '#22231f' } },
    { scope: ['comment', 'punctuation.definition.comment'], settings: { foreground: '#8b897e' } },
    {
      scope: ['keyword', 'storage', 'keyword.operator.new', 'keyword.operator.expression'],
      settings: { foreground: '#974424' },
    },
    { scope: ['string', 'string.template', 'string.quoted'], settings: { foreground: '#5d6b32' } },
    {
      scope: ['constant.numeric', 'constant.language', 'constant.character.escape'],
      settings: { foreground: '#a0611a' },
    },
    {
      scope: ['entity.name.function', 'support.function', 'meta.function-call'],
      settings: { foreground: '#2f5466' },
    },
    {
      scope: ['entity.name.type', 'support.type', 'entity.name.class', 'support.class'],
      settings: { foreground: '#7a5a30' },
    },
    {
      scope: ['punctuation', 'keyword.operator', 'meta.brace'],
      settings: { foreground: '#66665e' },
    },
  ],
}

const languages: Record<string, string> = {
  rust: 'rust',
  sh: 'shellscript',
  swift: 'swift',
  ts: 'typescript',
}

/** Creates the highlighter once per build. */
export async function create() {
  const highlighter = await createHighlighterCore({
    engine: createJavaScriptRegexEngine(),
    langs: [json, rust, shellscript, swift, typescript, zig],
    themes: [paper],
  })
  const transformers = [
    transformerNotationHighlight({ matchAlgorithm: 'v3' }),
    transformerNotationWordHighlight({ matchAlgorithm: 'v3' }),
  ]
  /** Returns the lines of one example as HTML for the inside of its `code` element. */
  return (language: string, code: string) => {
    const lang = languages[language] ?? (language || 'text')
    const html = highlighter.codeToHtml(code, { lang, theme: 'zembed-paper', transformers })
    // The page already styles `.line` as a section's label row.
    return /<code>([\s\S]*)<\/code>/.exec(html)![1]!.replace(/class="line\b/g, 'class="row')
  }
}
