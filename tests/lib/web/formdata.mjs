/** @module Check FormData and live iteration across Web collections. */
import { wpt } from '../harness/wpt.mjs'

export function formdata(check) {
  wpt(check, 'xhr/formdata/delete', 3)
  wpt(check, 'xhr/formdata/foreach', 4)
  wpt(check, 'xhr/formdata/get', 6)
  wpt(check, 'xhr/formdata/has', 3)
  wpt(check, 'xhr/formdata/set', 7)
  wpt(check, 'xhr/formdata/iteration', 3)
  check(`for (const C of [FormData, URLSearchParams, Headers]) {
    const list = new C()
    list.append('a', '1')
    list.append('b', '2')
    const keys = list.keys(), values = list.values(), entries = list.entries()
    keys.next(); values.next(); entries.next()
    list.delete('b')
    list.append('c', '3')
    list.set('c', '4')
    if (keys.next().value !== 'c' || values.next().value !== '4') throw Error(C.name)
    const pair = entries.next().value
    pair[1] = 'changed'
    if (list.get('c') !== '4' || !entries.next().done) throw Error(C.name)
    list.append('d', '5')
    if (entries.next().value[0] !== 'd') throw Error(C.name)
    const seen = []
    list.forEach((v, k) => { seen.push(k); list.delete('c') })
    if (seen.join() !== 'a,d') throw Error(C.name)
  }
  text('live')`, 'live')
}
