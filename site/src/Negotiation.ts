/** Representation precedence from wevm/ondine at 51ba8db, site/src/entry.server.ts. @module */

/** Match link previews, crawlers, and explicit media preferences. */
export function negotiate(request: Request) {
  const agent = request.headers.get('user-agent') ?? ''
  const preview = [
    'Discordbot',
    'Embedly',
    'Facebot',
    'Iframely',
    'LinkedInBot',
    'Pinterestbot',
    'Slackbot',
    'Slurp',
    'TelegramBot',
    'Twitterbot',
    'WhatsApp',
    'facebookexternalhit',
  ].some((value) => agent.includes(value))
  const search = ['Googlebot', 'Bingbot', 'Amazonbot', 'Applebot', 'DuckAssistBot', 'YouBot'].some(
    (value) => agent.includes(value),
  )
  const terminal = ['curl/', 'Wget/', 'HTTPie/', 'httpie-go/', 'xh/'].some((value) =>
    agent.includes(value),
  )
  const ai = [
    'GPTBot',
    'OAI-SearchBot',
    'ChatGPT-User',
    'anthropic-ai',
    'ClaudeBot',
    'claude-web',
    'PerplexityBot',
    'Perplexity-User',
    'Google-Extended',
    'FacebookBot',
    'meta-externalagent',
    'Bytespider',
    'cohere-ai',
    'AI2Bot',
    'CCBot',
    'Diffbot',
    'omgili',
    'Timpibot',
    'MistralAI-User',
    'GoogleAgent-Mariner',
  ].some((value) => agent.includes(value))

  const ranges = (request.headers.get('accept') ?? '').split(',').map((range) => {
    const [type, ...parameters] = range.trim().toLowerCase().split(';')
    const parameter = parameters.find((value) => value.trim().startsWith('q='))
    const q = parameter?.trim().slice(2).trim()
    return {
      type: type?.trim(),
      quality: (() => {
        if (q === undefined) return 1
        if (/^(?:0(?:\.\d{0,3})?|1(?:\.0{0,3})?)$/.test(q)) return Number(q)
        return 0
      })(),
    }
  })
  const quality = (type: string) => {
    for (const candidate of [type, 'text/*', '*/*']) {
      const matches = ranges.filter((range) => range.type === candidate)
      if (matches.length) return Math.max(...matches.map((range) => range.quality))
    }
    return 0
  }

  // A text type counts only when named outright and ranked at least as high as HTML. Ties favor Markdown.
  const accepted = (['text/markdown', 'text/plain'] as const)
    .filter(
      (type) =>
        ranges.some((range) => range.type === type) &&
        quality(type) > 0 &&
        quality(type) >= quality('text/html'),
    )
    .sort((a, b) => quality(b) - quality(a))[0]
  const type = accepted ?? (ai || terminal ? 'text/markdown' : undefined)

  return { preview, search, type }
}
