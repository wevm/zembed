/** @module Check headers, response bodies and host fetch requests. */
import { wpt } from '../harness/wpt.mjs'

export function fetch(check, withEntropy) {
  wpt(check, 'fetch/api/headers/headers-normalize', 3)
  check(`const h = new Headers([['X', 'z'], ['Set-Cookie', 'b=1'], ['x', 'a'], ['set-cookie', 'a=2']])
    text([...h])`, '[["set-cookie","b=1"],["set-cookie","a=2"],["x","z, a"]]')
  wpt(withEntropy, 'fetch/api/response/response-init-contenttype', 18)
  wpt(check, 'fetch/api/response/response-static-error', 2)
  wpt(check, 'fetch/api/response/response-static-json', 16)
  check(`for (const req of [new Request('http://example.org'),
      new Request('https://example.org', {method:'POST'}),
      new Request('https://example.org', {headers:{x:'1'}})]) {
      if (await fetch(req).then(() => true, () => false)) throw Error()
    }
    const res = await fetch('https://example.org/p#fragment')
    text([res.status, await res.text()])`, '[201,"ok"]', {
    call: { id: 1, input: '{"url":"https://example.org/p"}', tool: '__zembedFetch' },
    value: { body: 'ok', status: 201 },
  })
}
