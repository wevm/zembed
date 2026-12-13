/** Build-time data from the manual. @module */
declare const __CHAPTERS__: readonly {
  group: string
  blocks: readonly { code: string; html: string }[]
  id: string
  label: string
  margin: string
  title: string
}[]
declare const __INDEX__: ReturnType<import('minisearch').default['toJSON']>
