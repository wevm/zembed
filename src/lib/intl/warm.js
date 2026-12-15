// Parse the English date patterns while recording the image, so each cell starts with them.
// The polyfill otherwise parses every pattern of a locale on its first DateTimeFormat.
new Intl.DateTimeFormat('en-US', { timeZone: 'UTC' }).format(0)
new Date(0).toLocaleString('en-US', { timeZone: 'UTC' })
