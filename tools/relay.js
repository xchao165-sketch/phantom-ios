// phantom/tools/relay.js — the MIZZE route without a device: a UDP relay that sits
// between the game and its server, applies the panel's config, and holds/rewrites
// packets on the wire. This is the same state machine netgate.mm implements inside
// the process, and the same one a NEPacketTunnelProvider would implement on iOS --
// running it here proves the mechanics before any signing/entitlement is spent.
//
//   node relay.js --listen 127.0.0.1:9000 --dest 127.0.0.1:9999 \
//        --panel http://127.0.0.1:8098 --key PHNT-XXXX-XXXX-XXXX-X --rules rules.json
//
// Panel state drove everything: freeze = mode:freeze + hold_ms, ghost = ghost_mode +
// ghost_yaw/ghost_hide, silent = aim_silent (angles come from --aim here, because
// there is no ESP without a process inside the game).

'use strict'

const dgram = require('dgram')
const crypto = require('crypto')
const fs = require('fs')

function args() {
  const out = { listen: '127.0.0.1:9000', dest: '127.0.0.1:9999', poll: 3000, verbose: false }
  const argv = process.argv.slice(2)
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]
    const take = () => argv[++i]
    if (a === '--listen') out.listen = take()
    else if (a === '--dest') out.dest = take()
    else if (a === '--panel') out.panel = take().replace(/\/+$/, '')
    else if (a === '--key') out.key = take().toUpperCase()
    else if (a === '--dev') out.dev = take()
    else if (a === '--rules') out.rules = take()
    else if (a === '--aim') out.aim = take().split(',').map(Number)
    else if (a === '--poll') out.poll = Number(take())
    else if (a === '--verbose') out.verbose = true
    else if (a === '--help' || a === '-h') { usage(); process.exit(0) }
    else { console.error(`unknown arg: ${a}`); usage(); process.exit(2) }
  }
  return out
}

function usage() {
  console.log(`usage: node relay.js --listen host:port --dest host:port [--panel URL --key KEY]
       [--rules rules.json] [--aim yaw,pitch] [--poll ms] [--verbose]`)
}

const hostPort = (s) => {
  const i = s.lastIndexOf(':')
  return { host: s.slice(0, i), port: Number(s.slice(i + 1)) }
}

// ------------------------------------------------------------------ panel client
const sha256 = (s) => crypto.createHash('sha256').update(s, 'utf8').digest('hex')

class PanelClient {
  constructor(base, key, dev) {
    this.base = base
    this.key = key
    this.dev = dev
    this.cookie = ''
    this.kh = ''
    this.secret = ''
    this.skew = 0
    this.state = { mode: 'off', hold_ms: 0, ghost_mode: 'off', ghost_yaw: 0, ghost_hide: 0, aim_silent: 0 }
  }

  async auth() {
    const r = await fetch(`${this.base}/x/a`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ k: this.key, d: this.dev }),
    })
    const set = r.headers.getSetCookie?.() ?? []
    const ff = set.find((c) => c.startsWith('ff_sess='))
    if (ff) this.cookie = ff.split(';')[0]
    const j = await r.json()
    if (!j.ok) throw new Error(`auth failed: ${j.reason ?? j.error}`)
    this.kh = j.key_hash
    this.secret = j.sess_secret
    this.skew = (j.srv_ts ?? 0) - Math.floor(Date.now() / 1000)
  }

  async pull() {
    const path = '/x/s'
    const ts = Math.floor(Date.now() / 1000) + this.skew
    const nonce = crypto.randomBytes(12).toString('hex')
    const sig = crypto.createHmac('sha256', this.secret).update(`${ts}|${nonce}|${path}|${this.kh}`, 'utf8').digest('hex')
    const r = await fetch(this.base + path, {
      headers: {
        cookie: this.cookie,
        'x-ff-ts': String(ts),
        'x-ff-nonce': nonce,
        'x-ff-sig': sig,
        'x-ff-key': this.key,
      },
    })
    const j = await r.json()
    if (!j.ok) {
      if (['session_expired', 'bad_sig', 'replay', 'session_moved'].includes(j.error)) await this.auth()
      return this.state
    }
    this.state = j
    return j
  }
}

// ------------------------------------------------------------------ wire rules
// rules.json: { "ghost": {"opcode":42,"yaw_off":5,"hide_off":9},
//               "silent": {"opcode":49,"yaw_off":6,"pitch_off":10,"radians":0} }
function loadRules(path) {
  if (!path) return null
  const r = JSON.parse(fs.readFileSync(path, 'utf8'))
  return {
    ghost: { opcode: 0x2a, yaw_off: 5, hide_off: 9, ...(r.ghost ?? {}) },
    silent: { opcode: 0x31, yaw_off: 6, pitch_off: 10, radians: 0, ...(r.silent ?? {}) },
  }
}

const wrap180 = (v) => { let x = v; while (x > 180) x -= 360; while (x < -180) x += 360; return x }

function applyRules(buf, st, rules, aim) {
  if (!rules || buf.length < 2) return { buf, rewritten: null }
  let out = buf
  const copy = () => { if (out === buf) out = Buffer.from(buf) }

  if (buf[0] === rules.ghost.opcode) {
    if (st.ghost_mode === 'on' && rules.ghost.yaw_off + 4 <= buf.length) {
      copy()
      const yaw = wrap180(out.readFloatLE(rules.ghost.yaw_off) + Number(st.ghost_yaw ?? 0))
      out.writeFloatLE(yaw, rules.ghost.yaw_off)
      if (st.ghost_hide && rules.ghost.hide_off < out.length) out[rules.ghost.hide_off] = 0
      return { buf: out, rewritten: 'ghost' }
    }
  }

  if (buf[0] === rules.silent.opcode && Number(st.aim_silent) === 1 && aim && aim.length === 2) {
    copy()
    const k = rules.silent.radians ? Math.PI / 180 : 1
    if (rules.silent.yaw_off + 4 <= out.length) out.writeFloatLE(aim[0] * k, rules.silent.yaw_off)
    if (rules.silent.pitch_off + 4 <= out.length) out.writeFloatLE(aim[1] * k, rules.silent.pitch_off)
    return { buf: out, rewritten: 'silent' }
  }
  return { buf, rewritten: null }
}

// ------------------------------------------------------------------ relay
async function main() {
  const opt = args()
  const listen = hostPort(opt.listen)
  const dest = hostPort(opt.dest)
  const rules = loadRules(opt.rules)

  let panel = null
  if (opt.panel && opt.key) {
    panel = new PanelClient(opt.panel, opt.key, opt.dev ?? sha256(require('os').hostname()).slice(0, 16))
    await panel.auth()
    await panel.pull()
    console.log(`panel: ${opt.panel}  key=${opt.key}  state=${panel.state.mode}/${panel.state.hold_ms}ms`)
    setInterval(() => { panel.pull().catch((e) => console.error('poll:', e.message)) }, opt.poll).unref()
  } else {
    console.log('no panel: relay is transparent (pass-through)')
  }

  const front = dgram.createSocket('udp4')
  const back = dgram.createSocket('udp4')
  let clientAddr = null
  let clientPort = 0

  // hold queue: entries flush when due, cap keeps a stuck game from eating memory
  const queue = []
  const MAX_ITEMS = 512
  const MAX_BYTES = 2 * 1024 * 1024
  let qbytes = 0
  const stats = { in: 0, out: 0, held: 0, rewritten: 0, dropped: 0, maxLatency: 0 }

  const flush = () => {
    const t = Date.now()
    while (queue.length && queue[0].due <= t) {
      const it = queue.shift()
      qbytes -= it.buf.length
      back.send(it.buf, it.port, it.host)
      stats.out++
    }
  }
  setInterval(flush, 1).unref()

  front.on('message', (buf, rinfo) => {
    stats.in++
    clientAddr = rinfo.address
    clientPort = rinfo.port
    const st = panel ? panel.state : { mode: 'off', hold_ms: 0 }
    const { buf: shaped, rewritten } = applyRules(buf, st, rules, opt.aim)
    if (rewritten) stats.rewritten++

    const hold = st.mode === 'freeze' ? Math.max(0, Math.min(2000, Number(st.hold_ms) || 0)) : 0
    if (hold === 0) {
      back.send(shaped, dest.port, dest.host)
      stats.out++
      return
    }
    queue.push({ buf: shaped, due: Date.now() + hold, port: dest.port, host: dest.host })
    qbytes += shaped.length
    stats.held++
    if (qbytes - shaped.length + shaped.length > 0) stats.maxLatency = Math.max(stats.maxLatency, hold)
    while ((queue.length > MAX_ITEMS || qbytes > MAX_BYTES) && queue.length) {
      const it = queue.shift()
      qbytes -= it.buf.length
      back.send(it.buf, it.port, it.host)
      stats.dropped++
    }
  })

  back.on('message', (buf) => {
    if (!clientAddr) return
    front.send(buf, clientPort, clientAddr)
  })

  front.bind(listen.port, listen.host, () => {
    console.log(`relay ${listen.host}:${listen.port} -> ${dest.host}:${dest.port}`)
  })

  setInterval(() => {
    if (opt.verbose) console.log('stats', JSON.stringify(stats))
  }, 1000).unref()

  process.on('SIGUSR2', () => console.log('stats', JSON.stringify(stats)))
  const shutdown = () => {
    console.log('stats', JSON.stringify(stats))
    try { front.close(); back.close() } catch { }
    process.exit(0)
  }
  process.on('SIGINT', shutdown)
  process.on('SIGTERM', shutdown)

  // test hook: expose live stats on stdout for the harness
  if (process.env.PHANTOM_RELAY_STATS === '1') {
    setInterval(() => process.stdout.write(`STATS ${JSON.stringify(stats)} ${JSON.stringify(panel ? panel.state : {})}\n`), 500).unref()
  }
}

main().catch((e) => { console.error(e); process.exit(1) })
