// phantom/tools/relay_test.mjs — proves the MIZZE-route mechanics on a desk:
// hold window, ghost rewrite, and panel-driven state, over real UDP sockets.
//
// The relay must already be running (see test-relay.ps1):
//   node relay.js --listen 127.0.0.1:9000 --dest 127.0.0.1:9999 --panel ... --key ...
//
//   node relay_test.mjs [panelUrl] [relayPort] [gamePort] [key]

import dgram from 'node:dgram'
import crypto from 'node:crypto'
import { createHmac } from 'node:crypto'

const PANEL = (process.argv[2] || 'http://127.0.0.1:8098').replace(/\/+$/, '')
const RELAY_PORT = Number(process.argv[3] || 9000)
const GAME_PORT = Number(process.argv[4] || 9999)
const KEY = (process.argv[5] || 'PHNT-999S-6KWE-76TV-5').toUpperCase()
const DEV = 'relaytestdevice01'

const GHOST_OPCODE = 42
const YAW_OFF = 5
const HIDE_OFF = 9

let pass = 0
let fail = 0
const check = (name, cond, detail = '') => {
  if (cond) { pass++; console.log(`  ok   ${name}${detail ? '  ' + detail : ''}`) }
  else { fail++; console.log(`  FAIL ${name}  ${detail}`) }
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

// ------------------------------------------------------------------ panel control
let cookie = ''
let kh = ''
let secret = ''
let skew = 0

async function auth() {
  const r = await fetch(`${PANEL}/x/a`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ k: KEY, d: DEV }),
  })
  const ff = (r.headers.getSetCookie?.() ?? []).find((c) => c.startsWith('ff_sess='))
  if (ff) cookie = ff.split(';')[0]
  const j = await r.json()
  if (!j.ok) throw new Error(`auth: ${j.reason ?? j.error}`)
  kh = j.key_hash
  secret = j.sess_secret
  skew = (j.srv_ts ?? 0) - Math.floor(Date.now() / 1000)
}

async function setState(patch) {
  const path = '/x/f'
  const qs = Object.entries(patch).map(([k, v]) => `${k}=${encodeURIComponent(v)}`).join('&')
  const ts = Math.floor(Date.now() / 1000) + skew
  const nonce = crypto.randomBytes(12).toString('hex')
  const sig = createHmac('sha256', secret).update(`${ts}|${nonce}|${path}|${kh}`, 'utf8').digest('hex')
  const r = await fetch(`${PANEL}${path}?${qs}`, {
    headers: { cookie, 'x-ff-ts': String(ts), 'x-ff-nonce': nonce, 'x-ff-sig': sig, 'x-ff-key': KEY },
  })
  const j = await r.json()
  if (!j.ok) throw new Error(`setState: ${j.error ?? j.reason}`)
  return j
}

// ------------------------------------------------------------------ fake game
const seen = []
const game = dgram.createSocket('udp4')
game.on('message', (buf, rinfo) => {
  seen.push({ at: Date.now(), buf: Buffer.from(buf) })
  game.send(Buffer.from('pong'), rinfo.port, rinfo.address)
})
await new Promise((r) => game.bind(GAME_PORT, '127.0.0.1', r))

// ------------------------------------------------------------------ client side
const client = dgram.createSocket('udp4')
client.on('message', () => { })
await new Promise((r) => client.bind(0, '127.0.0.1', r))

function ghostPacket(yaw, hide = 1) {
  const b = Buffer.alloc(16)
  b[0] = GHOST_OPCODE
  b.writeFloatLE(yaw, YAW_OFF)
  b[HIDE_OFF] = hide
  return b
}

async function rtt(packet) {
  const t0 = Date.now()
  const got = new Promise((resolve) => client.once('message', () => resolve(Date.now() - t0)))
  client.send(packet, RELAY_PORT, '127.0.0.1')
  const waited = await Promise.race([got, sleep(3000).then(() => -1)])
  return waited
}

console.log(`relay test  panel=${PANEL}  relay=:${RELAY_PORT}  game=:${GAME_PORT}`)
await auth()
await setState({ mode: 'off', ghost_mode: 'off', aim_silent: 0 })
await sleep(600)   // let the relay poll pick up the reset

// 1. pass-through: no hold, no rewrite
seen.length = 0
const plain = await rtt(ghostPacket(10, 1))
await sleep(120)
check('pass-through latency', plain >= 0 && plain < 150, `${plain}ms`)
check('pass-through untouched', seen.length > 0 && Math.abs(seen.at(-1).buf.readFloatLE(YAW_OFF) - 10) < 0.01,
  `yaw=${seen.at(-1)?.buf.readFloatLE(YAW_OFF)}`)

// 2. ghost: yaw shifted, visibility byte cleared
await setState({ ghost_mode: 'on', ghost_yaw: 90, ghost_hide: 1 })
await sleep(3400)  // relay polls every 3 s
seen.length = 0
await rtt(ghostPacket(10, 1))
await sleep(120)
const ghosted = seen.at(-1)?.buf
check('ghost rewrote yaw (+90)', ghosted && Math.abs(ghosted.readFloatLE(YAW_OFF) - 100) < 0.01,
  `yaw=${ghosted?.readFloatLE(YAW_OFF)}`)
check('ghost cleared visibility byte', ghosted && ghosted[HIDE_OFF] === 0, `hide=${ghosted?.[HIDE_OFF]}`)

// 3. wrap-around: 175 + 90 must land on -95, not 265
await setState({ ghost_yaw: 90 })
await sleep(3400)
seen.length = 0
await rtt(ghostPacket(175, 1))
await sleep(120)
const wrapped = seen.at(-1)?.buf.readFloatLE(YAW_OFF)
check('ghost yaw wraps at 180', wrapped !== undefined && Math.abs(wrapped - -95) < 0.01, `yaw=${wrapped}`)

// 4. freeze: hold window shows up as latency
await setState({ ghost_mode: 'off', mode: 'freeze', hold: 400 })
await sleep(3400)
const held = await rtt(ghostPacket(10, 1))
check('freeze holds ~hold_ms', held >= 380 && held <= 900, `${held}ms`)

// 5. release: back to pass-through
await setState({ mode: 'off' })
await sleep(3400)
const released = await rtt(ghostPacket(10, 1))
check('freeze release restores latency', released >= 0 && released < 150, `${released}ms`)

client.close()
game.close()
console.log(`\n${pass} passed, ${fail} failed`)
process.exitCode = fail === 0 ? 0 : 1
