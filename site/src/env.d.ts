/** Build-time data from the manual. @module */
declare const __CHAPTERS__: readonly {
  group: string
  blocks: readonly (string | readonly { language: string; code: string }[])[]
  id: string
  margin: string
  title: string
}[]
declare const __INDEX__: ReturnType<import('minisearch').default['toJSON']>
