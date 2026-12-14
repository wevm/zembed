/** @module Check file URL round trips. */

export function url(check) {
  check(`const { fileURLToPath, pathToFileURL } = require('url')
    const url = pathToFileURL('/a b/#?')
    text([url.href, fileURLToPath(url)])`, '["file:///a%20b/%23%3F","/a b/#?"]')
}
