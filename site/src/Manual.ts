/** Shared metadata for the browser and agent representations. @module */
export const description =
  'Embed a sandbox for agents in an application. It runs any code an agent writes, within the ' +
  'files, tools and limits the application grants.'

/** The repository that owns the manual. */
export const repository = 'https://github.com/wevm/zembed'

/**
 * Removes Shiki notation comments, such as `// [!code highlight]`, from an example or chapter.
 * A line that holds only a notation disappears. Copied code and Markdown never show them.
 */
export function plain(source: string) {
  return source
    .replace(/^[ \t]*\/\/ \[!code [^\]\n]+\][ \t]*\n/gm, '')
    .replace(/[ \t]*\/\/ \[!code [^\]\n]+\]/g, '')
}
