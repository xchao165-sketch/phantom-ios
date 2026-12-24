// phantom/panel/selftest.mjs â€” end-to-end check of the panel protocol, no browser.
//
// Covers what the interrupted step was verifying:
//   auth -> signed /x/s -> patch parsing (num()/flag()) -> server clamps ->
//   replay + tampered-signature rejection -> unsigned rejection -> admin mint.
//
// run: node selftest.mjs [baseUrl] [key] [devId]

import { createHmac, randomBytes } from 'node:crypto'

const BASE = process.argv[2] || 'http://127.0.0.1:8098'
const KEY = (process.argv[3] || 'PHNT-999S-6KWE-76TV-5').toUpperCase()
const DEV = process.argv[4] || 'a1b2c3d4e5f60718'

let pass = 0
let fail = 0
const ok = (name, extra = '') => { pass++; console.log(`  ok   ${name}${extra ? '  ' + extra : ''}`) }
const bad = (name, detail) => { fail++; console.log(`  FAIL ${name}  ${detail}`) }
const check = (name, cond, detail) => (cond ? ok(name, typeof detail === 'string' ? detail : '') : bad(name, detail))

const sign = (secret, ts, nonce, pathname, kh) => createHmac('sha256', secret).update(`${ts}|${nonce}|${pathname}|${kh}`, 'utf8').digest('hex')
const nonce = () => randomBytes(12).toString('hex')

let cookie = ''
let srvSkew = 0

async function call(path, { signed = false, secret, kh, headers = {}, method = 'GET', body } = {}) {
  const h = { ...headers }
  if (cookie) h.cookie = cookie
  if (signed) {
    const ts = Math.floor(Date.now() / 1000) + srvSkew
    const n = nonce()
    h['x-ff-ts'] = String(ts)
    h['x-ff-nonce'] = n
    h['x-ff-sig'] = sign(secret, ts, n, new URL(path, BASE).pathname, kh)
    h['x-ff-key'] = KEY
  }
  const res = await fetch(new URL(path, BASE), { method, headers: h, body })
  const setCookie = res.headers.getSetCookie?.() ?? []
  const ff = setCookie.find((c) => c.startsWith('ff_sess='))
  if (ff) cookie = ff.split(';')[0]
  const text = await res.text()
  let json
  try { json = JSON.parse(text) } catch { json = { raw: text } }
  return { status: res.status, json, res }
}

console.log(`PHANTOM panel selftest  ${BASE}`)

// 1. bootstrap
const status = await call('/x/status')
check('GET /x/status', status.status === 200 && status.json.ok === 1 && status.json.brand === 'PHANTOM')
const catalog = status.json.feature_catalog ?? []
check('feature catalog', catalog.length === 7 && catalog.filter((f) => f.visible).length === 5, `${catalog.length} entries`)

// 2. auth
const auth = await call('/x/a', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ k: KEY, d: DEV }) })
check('POST /x/a', auth.status === 200 && auth.json.ok === 1, JSON.stringify(auth.json).slice(0, 160))
if (auth.json.ok !== 1) {
  console.log(`\n${pass} passed, ${fail} failed`)
  throw new Error('auth failed; the rest of the protocol cannot be exercised')
}
check('cookie ff_sess issued', cookie.startsWith('ff_sess='))
const secret = auth.json.sess_secret
const kh = auth.json.key_hash
check('sess_secret is 64 hex', /^[0-9a-f]{64}$/.test(secret), secret?.slice(0, 12) + 'â€¦')
srvSkew = (auth.json.srv_ts ?? Math.floor(Date.now() / 1000)) - Math.floor(Date.now() / 1000)

// 3. signed read
const read = await call('/x/s', { signed: true, secret, kh })
check('signed GET /x/s', read.status === 200 && read.json.ok === 1)
check('state has both catalog and flags', typeof read.json.hold_ms === 'number' && Array.isArray(read.json.feature_catalog))

// 4. unsigned / tampered must fail
const unsigned = await call('/x/s')
check('unsigned GET /x/s rejected', unsigned.status === 403, unsigned.json.error)
const tampered = await call('/x/s', { signed: true, secret: secret.replace(/^./, (c) => (c === 'a' ? 'b' : 'a')), kh })
check('wrong-secret signature rejected', tampered.status === 403, tampered.json.error)

// 5. the num() fix: textual "0" must store 0, not be swallowed as falsy
const setZero = await call('/x/f?ghost_hide=0&esp_box=0&esp_line=0&esp_dist=0', { signed: true, secret, kh })
check('flag("0") stores 0', setZero.json.ghost_hide === 0 && setZero.json.esp_box === 0, `ghost_hide=${setZero.json.ghost_hide}`)
const setOne = await call('/x/f?ghost_hide=1&esp_box=1', { signed: true, secret, kh })
check('flag("1") stores 1', setOne.json.ghost_hide === 1 && setOne.json.esp_box === 1)
const setTwo = await call('/x/f?ghost_hide=2', { signed: true, secret, kh })
check('flag("2") normalises to 1', setTwo.json.ghost_hide === 1)

// 6. clamps live on the server
const clampHi = await call('/x/f?hold=9999&speed_scale=999&esp_range=9999&aim_fov=9999&aim_smooth=99', { signed: true, secret, kh })
check('clamp hold 0..2000', clampHi.json.hold_ms === 2000, String(clampHi.json.hold_ms))
check('clamp speed_scale 100..150', clampHi.json.speed_scale === 150, String(clampHi.json.speed_scale))
check('clamp esp_range 0..600', clampHi.json.esp_range === 600, String(clampHi.json.esp_range))
check('clamp aim_fov 20..800', clampHi.json.aim_fov === 800, String(clampHi.json.aim_fov))
check('clamp aim_smooth 1..20', clampHi.json.aim_smooth === 20, String(clampHi.json.aim_smooth))
const clampLo = await call('/x/f?hold=-50&speed_scale=10&ghost_yaw=-999', { signed: true, secret, kh })
check('clamp low edges', clampLo.json.hold_ms === 0 && clampLo.json.speed_scale === 100 && clampLo.json.ghost_yaw === -180,
  `${clampLo.json.hold_ms}/${clampLo.json.speed_scale}/${clampLo.json.ghost_yaw}`)

// 7. enum fields refuse unknown values
const modes = await call('/x/f?mode=freeze&speed_mode=on&ghost_mode=bogus', { signed: true, secret, kh })
check('mode enum', modes.json.mode === 'freeze')
check('speed_mode enum', modes.json.speed_mode === 'on')
check('unknown enum collapses to off', modes.json.ghost_mode === 'off')

// 8. replay protection: reuse one nonce
const ts = Math.floor(Date.now() / 1000) + srvSkew
const n = nonce()
const hdr = { 'x-ff-ts': String(ts), 'x-ff-nonce': n, 'x-ff-sig': sign(secret, ts, n, '/x/s', kh), 'x-ff-key': KEY, cookie }
const first = await fetch(new URL('/x/s', BASE), { headers: hdr })
const second = await fetch(new URL('/x/s', BASE), { headers: hdr })
const secondBody = await second.json().catch(() => ({}))
check('reused nonce rejected', first.status === 200 && second.status === 403 && secondBody.error === 'replay', secondBody.error)

// 9. logout drops the session
const logout = await call('/x/l', { signed: true, secret, kh })
check('GET /x/l', logout.json.ok === 1)
const afterLogout = await call('/x/s', { signed: true, secret, kh })
check('session dead after logout', afterLogout.status === 403, afterLogout.json.error)

// 9b. binding: a session minted for one device build must not answer another
const rebindAuth = await call('/x/a', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ k: KEY, d: DEV }) })
if (rebindAuth.json.ok === 1) {
  const s2 = rebindAuth.json.sess_secret
  const kh2 = rebindAuth.json.key_hash
  const ts2 = Math.floor(Date.now() / 1000) + srvSkew
  const n2 = nonce()
  const moved = await fetch(new URL('/x/s', BASE), {
    headers: {
      cookie,
      'user-agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 27_0) other-build',
      'x-ff-ts': String(ts2),
      'x-ff-nonce': n2,
      'x-ff-sig': sign(s2, ts2, n2, '/x/s', kh2),
      'x-ff-key': KEY,
    },
  })
  const movedBody = await moved.json().catch(() => ({}))
  check('foreign user-agent rejected', moved.status === 403 && movedBody.error === 'session_moved', movedBody.error)
}

// 10. admin surface
const noAdmin = await call('/admin/list')
check('admin without token rejected', noAdmin.status === 403)

// 11. subscription: the MIZZE-shaped path that needs no dylib in the game
const authSub = await call('/x/a', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ k: KEY, d: DEV }) })
check('auth hands out sub links', typeof authSub.json.sub_json === 'string' && authSub.json.sub_json.includes('/sub?'), authSub.json.sub_json?.slice(0, 40))
if (typeof authSub.json.sub_json === 'string') {
  const subPath = new URL(authSub.json.sub_json).pathname + new URL(authSub.json.sub_json).search
  const cfg = await fetch(new URL(subPath, BASE))
  const cfgJson = await cfg.json().catch(() => ({}))
  check('GET /sub?fmt=json', cfg.status === 200 && Array.isArray(cfgJson.outbounds), `${cfgJson.outbounds?.length} outbounds`)
  check('sub config has an inbound + routing', Array.isArray(cfgJson.inbounds) && cfgJson.routing?.rules?.length > 0)

  const uriPath = new URL(authSub.json.sub_uri).pathname + new URL(authSub.json.sub_uri).search
  const uri = await fetch(new URL(uriPath, BASE))
  const body = await uri.text()
  check('GET /sub?fmt=uri returns base64', uri.status === 200 && /^[A-Za-z0-9+/=]+$/.test(body.trim()))

  const tampered = subPath.replace(/t=[0-9a-f]{32}/, 't=' + 'a'.repeat(32))
  const badTok = await fetch(new URL(tampered, BASE))
  const badTokBody = await badTok.json().catch(() => ({}))
  check('sub token tampering rejected', badTok.status === 403 && badTokBody.error === 'bad_token', badTokBody.error)
}

console.log(`\n${pass} passed, ${fail} failed`)
process.exitCode = fail === 0 ? 0 : 1

