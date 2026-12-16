/**
 * Translates the prelude's grouped JSON reports into a stream of cell effects.
 * @module
 */
import * as Errors from '../Errors.js'
import type { Call, CellEvent, Json, Log, Output, State } from '../Cell.js'

type Report = {
  calls?: readonly { id: number; input: string; omitted?: true; timer?: boolean; tool: string }[]
  cleared?: readonly number[]
  error?: string
  logs?: readonly Log[]
  messages?: readonly { data: string; name: string }[]
  notices?: readonly string[]
  order?: string
  output?: readonly (
    | { type: 'audio'; audio_url: string }
    | { type: 'text'; text: string }
    | {
        type: 'image'
        image_url: string
        detail: Extract<Output, { type: 'image' }>['detail']
      }
  )[]
  stores?: readonly { key: string; value: string }[]
  /** JSON text of a finished run's value. */
  value?: string
  yield?: boolean
}

function output(item: NonNullable<Report['output']>[number]): Output {
  if (item.type === 'text') return item
  if (item.type === 'audio') return { dataUrl: item.audio_url, type: 'audio' }
  return { dataUrl: item.image_url, detail: item.detail, type: 'image' }
}

function events(report: Report): CellEvent[] {
  const groups = {
    c: (report.calls ?? []).map((call): Call => {
      if (!call.timer)
        return {
          id: call.id,
          input: JSON.parse(call.input),
          name: call.tool,
          ...(call.omitted && { omitted: true }),
          type: 'tool',
        }
      const delayMs = Number(call.input)
      if (!Number.isInteger(delayMs) || delayMs < 0 || delayMs > 0xffffffff)
        throw new Errors.HostError('timer-limit', 'Invalid timer delay.')
      return { delayMs, id: call.id, type: 'timer' }
    }),
    o: (report.output ?? []).map(output),
    s: (report.stores ?? []).map((entry): CellEvent => ({
      key: entry.key,
      type: 'store',
      value: JSON.parse(entry.value),
    })),
    t: (report.cleared ?? []).map((id): CellEvent => ({ id, type: 'timer-cleared' })),
    m: (report.messages ?? []).map((message): CellEvent => ({
      data: JSON.parse(message.data),
      name: message.name,
      type: 'message',
    })),
    l: (report.logs ?? []).map((line): CellEvent => ({
      level: line.level,
      text: line.text,
      type: 'log',
    })),
    n: (report.notices ?? []).map((text): CellEvent => ({ text, type: 'notice' })),
    y: report.yield ? [{ type: 'yield' } as const] : [],
  }
  if (report.order === undefined) {
    if (
      !groups.o.length &&
      !groups.s.length &&
      !groups.t.length &&
      !groups.m.length &&
      !groups.l.length &&
      !groups.n.length &&
      !groups.y.length
    )
      return groups.c
    return Object.values(groups).flat()
  }

  const indices = { c: 0, l: 0, m: 0, n: 0, o: 0, s: 0, t: 0, y: 0 }
  const result: CellEvent[] = []
  for (const code of report.order) {
    if (code === 'y') {
      result.push({ type: 'yield' })
      continue
    }
    const key = code as keyof typeof groups
    const event = groups[key]?.[indices[key]++]
    if (!event) throw new Errors.HostError('invalid-report', 'Invalid event order.')
    result.push(event)
  }
  for (const key of ['c', 'l', 'm', 'n', 'o', 's', 't'] as const) {
    if (indices[key] !== groups[key].length)
      throw new Errors.HostError('invalid-report', 'Missing event.')
  }
  return result
}

/** Only a wait keeps calls live. A pause has no new report and keeps earlier calls. */
export function read(pending: Map<number, Call>, options: { code: number; json: string }): State {
  const status = (['waiting', 'ok', 'failed', 'paused'] as const)[options.code]
  if (!status) throw new Errors.HostError('invalid-report', 'Invalid cell status.')
  if (status === 'paused') return { events: [], pending: [...pending.values()], status }

  const report = JSON.parse(options.json) as Report
  const batch = events(report)
  for (const item of batch) {
    if (item.type === 'tool' || item.type === 'timer') pending.set(item.id, item)
    if (item.type === 'timer-cleared') pending.delete(item.id)
  }
  if (status !== 'waiting') pending.clear()
  const state = { events: batch, pending: [...pending.values()] }
  if (status === 'ok' && report.value !== undefined)
    return { ...state, status, value: JSON.parse(report.value) as Json }
  if (status !== 'failed') return { ...state, status }
  if (typeof report.error !== 'string')
    throw new Errors.HostError('invalid-report', 'Missing error.')

  const stack = report.error.indexOf('\n    at ')
  const error =
    stack < 0
      ? { message: report.error }
      : { message: report.error.slice(0, stack), stack: report.error }
  return { ...state, error, status }
}
