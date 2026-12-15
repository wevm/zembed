/** Build-time data from the manual. @module */
declare const __CHAPTERS__: readonly {
  group: string
  blocks: readonly (string | readonly { language: string; code: string; html: string }[])[]
  id: string
  margin: string
  title: string
}[]
declare const __INDEX__: ReturnType<import('minisearch').default['toJSON']>
/** Sidebar groups in reading order. A planned item has a title and no chapter. */
declare const __NAV__: readonly {
  group: string
  items: readonly ({ id: string; planned?: never } | { id?: never; planned: string })[]
}[]
