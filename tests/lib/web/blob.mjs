/** @module Check Blob reads, response copies and streams. */
import { wpt } from '../harness/wpt.mjs'

export function blob(check) {
  wpt(check, 'FileAPI/blob/Blob-array-buffer', 5)
  wpt(check, 'FileAPI/blob/Blob-bytes', 5)
  wpt(check, 'FileAPI/blob/Blob-text', 16)
  check(`const blob = new Blob(['abc', 'def'], {type:'TEXT/PLAIN'})
    const response = new Response(blob.slice(1, -1))
    const copy = response.clone()
    text([blob.type, await response.text(), response.bodyUsed, await copy.text()])`,
    '["text/plain","bcde",true,"bcde"]')
  check(`const stream = new ReadableStream({start(c) { c.enqueue(7); c.close() }})
    const reader = stream.getReader()
    text([stream.locked, (await reader.read()).value, (await reader.read()).done])`,
    '[true,7,true]')
}
