// Offline read-only check, no Matter import, network or state write.
import { join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { EndpointId, SecretKey } from '@number0/iroh'
import { trusted } from './authorize.js'
import { readPrivate } from './files.js'
import { valid, enabled, rooms, windows, initial } from './schedule.js'
import { restore, active } from './actions.js'
const root = process.env.MINI_CONTROLLER, dir = join(root, 'lighting')
const check = ok => { if (!ok) throw Error('Stopped for private review') }
const ids = trusted(dir)
check(ids.length && new Set(ids).size === ids.length &&
  ids.every(id => EndpointId.fromString(id).toString() === id))
const key = JSON.parse(readPrivate(join(dir, 'identity.json')))
check(/^[a-f0-9]{64}$/.test(key) && SecretKey.fromBytes(Buffer.from(key, 'hex')).public())
const map = JSON.parse(readPrivate(join(root, 'rooms.json')))
const peers = rooms.map(({id}) => map[id]?.peer)
check(peers.every(Boolean) && new Set(peers).size === rooms.length)
const db = new DatabaseSync(join(dir, 'schedule-intent.sqlite'), {readOnly:true})
try {
  db.exec('BEGIN')
  const row = db.prepare('SELECT id, revision, committed FROM checkpoint WHERE slot=1').get()
  const raw = readPrivate(join(dir, 'schedule.json'))
  const saved = raw === null ? null : JSON.parse(raw)
  check(row?.id === null && row.revision === null && (saved?.checkpoint ?? null) === row.committed)
  const data = saved === null ? {revision:0,schedule:initial,savedAt:Date.now(),run:null} : saved
  check(data && valid(data.schedule) && Number.isSafeInteger(data.revision) &&
    data.revision >= 0 && Number.isSafeInteger(data.savedAt))
  const state = restore(data), now = Date.now()
  // Expired non-inFlight jobs are failed by the reviewed scheduler before it renders.
  const idle = !Object.values(state.jobs).some(j => (active(j) && j.endAt > now) || j.inFlight) &&
    !state.receipts.some(r => r.uncertain) &&
    !windows(state.schedule, now).some(({start,end}) => start <= now + 600000 && end > now)
  process.stdout.write(JSON.stringify([ids.length, state.schedule.roomIds.length, enabled(state.schedule), idle]))
} finally { db.close() }
