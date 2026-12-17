/** Ready-made storage for `fs({ backend })` and `fs({ mounts })`. @module */
import type { Backend, Repository } from '../Files.js'
import * as Abi from '../internal/Abi.js'
import type * as Live from '../Live.js'

/**
 * A GitHub repository, read-only, that the sandbox serves itself. `Sandbox.create` pins the
 * ref's commit and loads the file list with one recursive Git Trees call, so listings stay
 * synchronous. Each file loads on its first read from the pinned commit, checked against its
 * blob SHA. Edits stay in the private tree, and `changes` reports the commit as `version`.
 * @example
 * ```ts
 * // Read a repository's README through a mount.
 * import { Sandbox } from 'zembed'
 * import { github } from 'zembed/backends'
 * import { fs } from 'zembed/tools'
 *
 * await using sandbox = await Sandbox.create({
 *   tools: [fs({ mounts: { '/repo': github({ owner: 'wevm', repo: 'viem' }) } })],
 * })
 * await sandbox.fs.readFile('/repo/README.md', 'utf8')
 * ```
 */
export function github(options: github.Options): Backend {
  const { owner, repo } = options
  if (typeof owner !== 'string' || !owner || typeof repo !== 'string' || !repo)
    throw new TypeError('github() takes an owner and a repo')
  const refuse = () => {
    throw new Error('the sandbox serves this repository')
  }
  return { list: refuse, read: refuse, repository: { ...options }, stat: refuse }
}

/** Options of `github`. */
export declare namespace github {
  /** The repository and how to reach it. */
  type Options = Repository
}

/**
 * A live mount over an outside worker that owns its files, revisions and effect journal. Guest
 * calls never reach it. `sandbox.fs.claim(mount)` returns a session whose effects carry stable
 * IDs, so a retry returns the saved reply instead of running the effect again.
 * @example
 * ```ts
 * // Append to a workspace file through a claim.
 * import { Sandbox } from 'zembed'
 * import { live } from 'zembed/backends'
 * import { fs } from 'zembed/tools'
 *
 * await using sandbox = await Sandbox.create({
 *   tools: [fs({ mounts: { '/w': live({ maxBytes: 1024, worker }) } })],
 * })
 * const session = await sandbox.fs.claim('/w')
 * await session.execute({ bytes: new TextEncoder().encode('A'), id: 'a', op: 'append', path: '/w/log' })
 * ```
 */
export function live(options: Live.Options): Backend {
  const { binding, maxBytes, worker } = options
  if (
    (binding !== undefined && (!binding || typeof binding !== 'object')) ||
    !worker ||
    typeof worker !== 'object'
  )
    throw new TypeError('live() takes a worker and an optional binding')
  if (!Number.isInteger(maxBytes) || maxBytes <= 0 || maxBytes > Abi.bounds.maxLiveBytes)
    throw new TypeError('live() takes a positive maxBytes of at most 16 MiB')
  const refuse = () => {
    throw new Error('only a claim reaches a live mount')
  }
  return { list: refuse, live: { ...options }, read: refuse, stat: refuse }
}

/** Options of `live`. */
export declare namespace live {
  /** The worker, its expected binding and the byte cap. */
  type Options = Live.Options
}
