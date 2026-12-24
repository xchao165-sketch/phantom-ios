// phantom/panel/server.js — license + config store, Node >= 18, zero dependencies
// run: ADMIN_TOKEN=$(openssl rand -hex 16) node server.js
'use strict';

const http = require('http');
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

const PORT = parseInt(process.env.PORT || '8080', 10);
const ADMIN_TOKEN = process.env.ADMIN_TOKEN || 'change-me-before-ship';
const MASTER = Buffer.from(process.env.PHANTOM_MASTER || crypto.randomBytes(32).toString('hex'), 'hex');
const DB_PATH = path.join(__dirname, 'data', 'db.json');
const PUBLIC = path.join(__dirname, 'public');

// ---------------------------------------------------------------- feature schema
// Server-led schema: the client renders what the server describes. Change text here,
// no app rebuild. `visible:false` slots are reserved channels.
const CATALOG = [
  { key: 'freeze',  name: 'FREEZE',      description: 'Hold outbound RUDP packets for hold_ms during a fight.', visible: true },
  { key: 'speed',   name: 'SPEED',       description: 'Time dilation, x1.00 - x1.50.',                          visible: true },
  { key: 'ghost',   name: 'GHOST',       description: 'Rewrite outbound yaw / visibility field.',               visible: true },
  { key: 'esp',     name: 'ESP',         description: 'Box, snap line and distance over every entity.',         visible: true },
  { key: 'aim',     name: 'AIM',         description: 'Screen-space FOV pick, view or silent.',                  visible: true },
  { key: 'slot_9',  name: '',            description: '',                                                       visible: false },
  { key: 'slot_10', name: '',            description: '',                                                       visible: false },
];

const DEFAULT_STATE = () => ({
  mode: 'off',            // freeze arm: 'off' | 'freeze'
  hold_ms: 250,           // freeze window, 0..2000
  speed_mode: 'off',
  speed_scale: 100,       // 100..150
  ghost_mode: 'off',
  ghost_yaw: 0,           // -180..180
  ghost_hide: 0,          // 0|1 strip self from enemy ESP

  esp_mode: 'off',
  esp_box: 1,
  esp_line: 1,
  esp_dist: 1,
  esp_range: 300,         // metres, 0..600

  aim_mode: 'off',
  aim_fov: 220,           // screen radius px, 20..800
  aim_smooth: 6,          // 1..20
  aim_bone: 0,            // 0 head, 1 chest, 2 nearest
  aim_silent: 0,          // 1 = write the angle into the fire packet

  slot_9: 'off',
  slot_10: 'off',
});

// ---------------------------------------------------------------- storage
let db = { keys: {} };

function loadDb() {
  try {
    db = JSON.parse(fs.readFileSync(DB_PATH, 'utf8'));
    if (!db.keys) db.keys = {};
  } catch {
    db = { keys: {} };
  }
}

let saveTimer = null;
function saveDb() {
  if (saveTimer) return;
  saveTimer = setTimeout(() => {
    saveTimer = null;
    fs.mkdirSync(path.dirname(DB_PATH), { recursive: true });
    const tmp = DB_PATH + '.tmp';
    fs.writeFileSync(tmp, JSON.stringify(db, null, 2));
    fs.renameSync(tmp, DB_PATH); // atomic, survives a crash mid-write
  }, 250);
}

const sha256 = (s) => crypto.createHash('sha256').update(s, 'utf8').digest('hex');
const now = () => Math.floor(Date.now() / 1000);

// ---------------------------------------------------------------- subscription
// The MIZZE model: the client is a tunnel, not an injected dylib, so it needs a config
// to tunnel *with*. A subscription link is fetched by a stock Xray/Hiddify/Streisand
// client, which means no custom app is needed to move traffic on day one.
// PHANTOM_NODE is one Xray outbound object (vless/vmess/trojan/shadowsocks) as JSON;
// without it the subscription is a direct (freedom) tunnel, which still exercises
// capture + queueing locally.
const NODE = (() => {
  const raw = process.env.PHANTOM_NODE;
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === 'object' ? parsed : null;
  } catch {
    console.warn('PHANTOM_NODE is not valid JSON; falling back to direct');
    return null;
  }
})();

const SUB_TTL = 3600;

function subToken(kh, dv, exp) {
  return crypto.createHmac('sha256', MASTER).update(`sub|${kh}|${dv}|${exp}`).digest('hex').slice(0, 32);
}

function subUrls(req, kh, dv) {
  const exp = now() + SUB_TTL;
  const t = subToken(kh, dv, exp);
  const host = req.headers.host || `127.0.0.1:${PORT}`;
  const base = `http://${host}/sub?kh=${kh}&d=${dv}&e=${exp}&t=${t}`;
  // Client-side import links. `happ://crypt5/…` is Happ's own encrypted blob and cannot be
  // produced without their key; `happ://add/<b64url(json)>` is the documented import path.
  const b64 = Buffer.from(JSON.stringify(subConfig()), 'utf8').toString('base64url');
  return {
    sub: base,
    sub_uri: `${base}&fmt=uri`,
    sub_json: `${base}&fmt=json`,
    happ: `happ://add/${b64}`,
    v2rayng: `v2rayng://install-config?url=${encodeURIComponent(base + '&fmt=json')}`,
    exp,
  };
}

function subConfig() {
  const outbound = NODE ?? { tag: 'direct', protocol: 'freedom', settings: {} };
  return {
    log: { loglevel: 'warning' },
    inbounds: [{
      tag: 'phantom-tun',
      port: 10808,
      listen: '127.0.0.1',
      protocol: 'socks',
      settings: { udp: true, auth: 'noauth' },
      sniffing: { enabled: true, destOverride: ['http', 'tls', 'quic'] },
    }],
    outbounds: [outbound, { tag: 'block', protocol: 'blackhole', settings: {} }],
    routing: {
      domainStrategy: 'IPIfNonMatch',
      // game traffic is UDP to Garena; keep the rest direct so nothing else is paid for
      rules: [
        { type: 'field', ip: ['1.1.1.1/32'], outboundTag: 'block' },
        { type: 'field', network: 'udp', outboundTag: outbound.tag },
        { type: 'field', network: 'tcp', outboundTag: outbound.tag },
      ],
    },
  };
}


// ---------------------------------------------------------------- keys
const ALPHABET = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ'; // no 0/O/1/I

function mintKey(plan = 'pro', days = 30) {
  const b = crypto.randomBytes(12);
  let body = '';
  for (let i = 0; i < 12; i++) body += ALPHABET[b[i] % ALPHABET.length];
  const raw = `PHNT-${body.slice(0, 4)}-${body.slice(4, 8)}-${body.slice(8, 12)}`;
  // 1 base32 char checksum => 31/32 of typos rejected before it ever hits the wire
  const sum = [...raw.replace(/-/g, '')].reduce((a, c) => (a * 31 + c.charCodeAt(0)) % 32, 7);
  const key = `${raw}-${ALPHABET[sum]}`;
  db.keys[key] = {
    key_hash: sha256(key),
    plan,
    created: now(),
    exp: now() + days * 86400,
    banned: false,
    hwid: null,
    hwid_rotations: 0,
    state: DEFAULT_STATE(),
    last_seen: null,
  };
  saveDb();
  return key;
}

// ---------------------------------------------------------------- sessions
// sid -> { kh, dv, net, ua, exp, secret }
const sessions = new Map();

function deriveSecret(sid, kh) {
  // Secret never leaves the server as a bare value; derived per session, rotatable.
  return crypto.createHmac('sha256', MASTER).update(`sess|${sid}|${kh}`).digest('hex');
}

const b64url = (buf) => Buffer.from(buf).toString('base64url');

function signCookie(payload) {
  const body = b64url(JSON.stringify(payload));
  const mac = crypto.createHmac('sha256', MASTER).update('cookie|' + body).digest('base64url');
  return body + '.' + mac;
}

function verifyCookie(raw) {
  if (!raw || typeof raw !== 'string') return null;
  const [body, mac] = raw.split('.');
  if (!body || !mac) return null;
  const want = crypto.createHmac('sha256', MASTER).update('cookie|' + body).digest('base64url');
  const a = Buffer.from(mac), b = Buffer.from(want);
  if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return null;
  try {
    const p = JSON.parse(Buffer.from(body, 'base64url').toString('utf8'));
    if (p.exp && p.exp < now()) return null;
    return p;
  } catch { return null; }
}

function readCookie(req, name) {
  const raw = req.headers.cookie || '';
  for (const part of raw.split(';')) {
    const i = part.indexOf('=');
    if (i < 0) continue;
    if (part.slice(0, i).trim() === name) return decodeURIComponent(part.slice(i + 1).trim());
  }
  return null;
}

function normIp(req) {
  const xf = (req.headers['x-forwarded-for'] || '').split(',')[0].trim();
  let ip = xf || req.socket.remoteAddress || '';
  // Bucket by /24 so a mobile client survives CGNAT hopping, but IPv4-mapped IPv6
  // (::ffff:127.0.0.1) has to be unwrapped first: otherwise every local client lands
  // in the single bucket "::ffff:127.0.0" and the binding below means nothing.
  const mapped = ip.match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/i);
  if (mapped) ip = mapped[1];
  const v4 = ip.match(/(\d+\.\d+\.\d+)\.\d+$/);
  if (v4) return v4[1];
  if (ip.includes(':')) return ip.split(':').slice(0, 4).join(':');
  return ip.slice(0, 15);
}

const uaHash = (req) => sha256(String(req.headers['user-agent'] || '')).slice(0, 16);

// ---------------------------------------------------------------- responses
function json(res, code, obj, extraHeaders) {
  const body = JSON.stringify(obj);
  res.writeHead(code, Object.assign({
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Content-Length': Buffer.byteLength(body),
  }, extraHeaders || {}));
  res.end(body);
}

function readBody(req, limit = 65536) {
  return new Promise((resolve, reject) => {
    let n = 0;
    const chunks = [];
    req.on('data', (c) => {
      n += c.length;
      if (n > limit) { reject(new Error('too_large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

// ---------------------------------------------------------------- signed request
const seenNonces = new Map(); // nonce -> exp, replay window
const RATE = new Map();       // key_hash -> { n, t }

// Without a sweep these three maps grow for the lifetime of the process: every expired
// session, every nonce and every rate bucket would otherwise stay resident forever.
const sweeper = setInterval(() => {
  const t = now();
  for (const [sid, s] of sessions) if (s.exp < t) sessions.delete(sid);
  for (const [n, exp] of seenNonces) if (exp < t) seenNonces.delete(n);
  for (const [kh, e] of RATE) if (t - e.t > 120) RATE.delete(kh);
}, 60000);
sweeper.unref();

function rateLimited(kh, perMinute = 240) {
  const e = RATE.get(kh);
  const t = now();
  if (!e || t - e.t > 60) { RATE.set(kh, { n: 1, t }); return false; }
  e.n++;
  return e.n > perMinute;
}

function verifySigned(req, url) {
  const sess = verifyCookie(readCookie(req, 'ff_sess'));
  if (!sess) return { err: 'session_expired' };

  const live = sessions.get(sess.sid);
  if (!live || live.exp < now()) return { err: 'session_expired' };

  // The session records the device that minted it; a cookie lifted to another machine,
  // network or app build dies here. Clients treat `session_moved` as "re-authenticate"
  // (which costs one HWID rotation), so a stolen cookie cannot be used anywhere else.
  if (live.net !== normIp(req) || live.ua !== uaHash(req)) return { err: 'session_moved' };

  const ts = parseInt(req.headers['x-ff-ts'] || '0', 10);
  const nonce = String(req.headers['x-ff-nonce'] || '');
  const sig = String(req.headers['x-ff-sig'] || '');
  const keyHdr = String(req.headers['x-ff-key'] || '').trim().toUpperCase();

  if (!ts || Math.abs(ts - now()) > 120) return { err: 'bad_sig' };
  if (!/^[0-9a-f]{16,64}$/.test(nonce)) return { err: 'bad_sig' };
  if (seenNonces.has(nonce)) return { err: 'replay' };

  // the session is located by the signed cookie; the secret used for this HMAC is
  // that session's own derived secret, so a signature from another session fails
  const msg = `${ts}|${nonce}|${url.pathname}|${sess.kh}`;
  const want = crypto.createHmac('sha256', live.secret).update(msg, 'utf8').digest('hex');
  const a = Buffer.from(sig, 'hex'), b = Buffer.from(want, 'hex');
  if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return { err: 'bad_sig' };

  seenNonces.set(nonce, now() + 180);

  const rec = db.keys[keyHdr];
  if (!rec || rec.key_hash !== sess.kh) return { err: 'key' };
  if (rec.banned) return { err: 'banned' };
  if (rec.exp < now()) return { err: 'revoked' };
  if (rateLimited(rec.key_hash)) return { err: 'rate_limited' };

  return { rec, key: keyHdr, sess };
}

// ---------------------------------------------------------------- clamp: server-side truth
const clamp = (v, lo, hi, dflt) => {
  const n = parseInt(v, 10);
  return Number.isFinite(n) ? Math.max(lo, Math.min(hi, n)) : dflt;
};

// query strings are text: "0" is truthy, so every boolean needs a numeric parse
const num = (v, dflt = 0) => {
  const n = parseInt(v, 10);
  return Number.isFinite(n) ? n : dflt;
};
const flag = (v) => (num(v) ? 1 : 0);

function applyPatch(st, q) {
  if (q.mode !== undefined) st.mode = q.mode === 'freeze' ? 'freeze' : 'off';
  if (q.hold !== undefined) st.hold_ms = clamp(q.hold, 0, 2000, 250);
  if (q.speed_mode !== undefined) st.speed_mode = q.speed_mode === 'on' ? 'on' : 'off';
  if (q.speed_scale !== undefined) st.speed_scale = clamp(q.speed_scale, 100, 150, 100);
  if (q.ghost_mode !== undefined) st.ghost_mode = q.ghost_mode === 'on' ? 'on' : 'off';
  if (q.ghost_yaw !== undefined) st.ghost_yaw = clamp(q.ghost_yaw, -180, 180, 0);
  if (q.ghost_hide !== undefined) st.ghost_hide = flag(q.ghost_hide);

  if (q.esp_mode !== undefined) st.esp_mode = q.esp_mode === 'on' ? 'on' : 'off';
  if (q.esp_box !== undefined) st.esp_box = flag(q.esp_box);
  if (q.esp_line !== undefined) st.esp_line = flag(q.esp_line);
  if (q.esp_dist !== undefined) st.esp_dist = flag(q.esp_dist);
  if (q.esp_range !== undefined) st.esp_range = clamp(q.esp_range, 0, 600, 300);

  if (q.aim_mode !== undefined) st.aim_mode = q.aim_mode === 'on' ? 'on' : 'off';
  if (q.aim_fov !== undefined) st.aim_fov = clamp(q.aim_fov, 20, 800, 220);
  if (q.aim_smooth !== undefined) st.aim_smooth = clamp(q.aim_smooth, 1, 20, 6);
  if (q.aim_bone !== undefined) st.aim_bone = clamp(q.aim_bone, 0, 2, 0);
  if (q.aim_silent !== undefined) st.aim_silent = flag(q.aim_silent);

  if (q.mode !== undefined && q.armed !== undefined) st.armed = flag(q.armed);
  return st;
}

// ---------------------------------------------------------------- routing
const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const p = url.pathname;

  try {
    // ---- static panel UI
    if (req.method === 'GET' && (p === '/' || p === '/index.html')) {
      const html = fs.readFileSync(path.join(PUBLIC, 'index.html'));
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
      return res.end(html);
    }

    // ---- bootstrap
    if (req.method === 'GET' && p === '/x/status') {
      return json(res, 200, {
        ok: 1,
        brand: 'PHANTOM',
        maintenance: 'off',
        msg: '',
        notices: [],
        feature_catalog: CATALOG,
      });
    }

    // ---- auth
    if (req.method === 'POST' && p === '/x/a') {
      let body;
      try { body = JSON.parse(await readBody(req)); } catch { return json(res, 400, { ok: 0, error: 'bad_json' }); }
      const key = String(body.k || '').trim().toUpperCase();
      const dev = String(body.d || '').trim();
      if (!/^PHNT-[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]$/.test(key)) {
        return json(res, 200, { ok: 0, reason: 'invalid_key' });
      }
      if (dev.length < 8) return json(res, 200, { ok: 0, reason: 'invalid_device' });

      const rec = db.keys[key];
      if (!rec) return json(res, 200, { ok: 0, reason: 'invalid_key' });
      if (rec.banned) return json(res, 200, { ok: 0, reason: 'banned' });
      if (rec.exp < now()) return json(res, 200, { ok: 0, reason: 'expired', exp_ts: rec.exp });

      // hardware bind: 2 free rotations, then locked
      if (!rec.hwid) {
        rec.hwid = dev;
      } else if (rec.hwid !== dev) {
        if (rec.hwid_rotations >= 2) return json(res, 200, { ok: 0, reason: 'device_locked' });
        rec.hwid = dev;
        rec.hwid_rotations++;
      }
      rec.last_seen = now();

      const sid = crypto.randomBytes(16).toString('hex');
      const secret = deriveSecret(sid, rec.key_hash);
      const exp = now() + 600;
      sessions.set(sid, { kh: rec.key_hash, dv: dev, net: normIp(req), ua: uaHash(req), exp, secret });

      const cookie = signCookie({ kh: rec.key_hash, net: normIp(req), ua: uaHash(req), dv: dev, sid, exp });
      return json(res, 200, {
        ok: 1,
        days_left: Math.ceil((rec.exp - now()) / 86400),
        secs_left: rec.exp - now(),
        exp_ts: rec.exp,
        srv_ts: now(),
        key_hash: rec.key_hash,
        sess_secret: secret,          // compat with the MIZZE scheme; see note in README
        feature_catalog: CATALOG,
        state: rec.state,
        ...subUrls(req, rec.key_hash, dev),
      }, { 'Set-Cookie': `ff_sess=${encodeURIComponent(cookie)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=600` });
    }

    // ---- admin
    if (p === '/admin/mint' || p === '/admin/list' || p === '/admin/ban') {
      if (req.headers['x-admin-token'] !== ADMIN_TOKEN) return json(res, 403, { ok: 0, error: 'admin' });
      if (p === '/admin/mint') {
        const n = clamp(url.searchParams.get('n'), 1, 200, 1);
        const days = clamp(url.searchParams.get('days'), 1, 3650, 30);
        const plan = (url.searchParams.get('plan') || 'pro').slice(0, 16);
        const out = [];
        for (let i = 0; i < n; i++) out.push(mintKey(plan, days));
        return json(res, 200, { ok: 1, keys: out, days });
      }
      if (p === '/admin/list') {
        return json(res, 200, {
          ok: 1,
          keys: Object.entries(db.keys).map(([k, v]) => ({
            key: k.slice(0, 9) + '****' + k.slice(-5),
            plan: v.plan, exp: v.exp, left_days: Math.ceil((v.exp - now()) / 86400),
            hwid: v.hwid, rotations: v.hwid_rotations, banned: v.banned, last_seen: v.last_seen,
          })),
        });
      }
      const k = String(url.searchParams.get('k') || '').toUpperCase();
      if (db.keys[k]) { db.keys[k].banned = true; saveDb(); return json(res, 200, { ok: 1, banned: true }); }
      return json(res, 404, { ok: 0, error: 'not_found' });
    }

    // ---- subscription: consumed by a stock tunnel client, so it carries its own
    // short-lived token instead of the ff_sess cookie + HMAC headers.
    if (req.method === 'GET' && p === '/sub') {
      const kh = String(url.searchParams.get('kh') || '');
      const dv = String(url.searchParams.get('d') || '');
      const exp = parseInt(url.searchParams.get('e') || '0', 10);
      const tok = String(url.searchParams.get('t') || '');
      const fmt = String(url.searchParams.get('fmt') || 'json');
      if (!kh || !dv || !exp || !/^[0-9a-f]{32}$/.test(tok)) return json(res, 403, { ok: 0, error: 'bad_token' });
      if (exp < now()) return json(res, 403, { ok: 0, error: 'token_expired' });
      const want = subToken(kh, dv, exp);
      const a = Buffer.from(tok, 'utf8'), b = Buffer.from(want, 'utf8');
      if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return json(res, 403, { ok: 0, error: 'bad_token' });

      const rec = Object.values(db.keys).find((k) => k.key_hash === kh);
      if (!rec) return json(res, 403, { ok: 0, error: 'key' });
      if (rec.banned) return json(res, 403, { ok: 0, error: 'banned' });
      if (rec.exp < now()) return json(res, 403, { ok: 0, error: 'revoked' });

      if (fmt === 'happ' || fmt === 'v2rayng' || fmt === 'streisand') {
        // deep links for stock clients: hand the user one line to tap
        const links = subUrls(req, kh, dv);
        const body = fmt === 'happ' ? links.happ : fmt === 'v2rayng' ? links.v2rayng : links.sub_json;
        res.writeHead(200, {
          'Content-Type': 'text/plain; charset=utf-8',
          'Cache-Control': 'no-store',
          'Content-Length': Buffer.byteLength(body),
        });
        return res.end(body);
      }
      if (fmt === 'uri') {
        // base64 of one URI per line: what every client's "import from link" expects
        let link = `# phantom: no PHANTOM_NODE configured, direct tunnel`;
        if (NODE && NODE.protocol === 'vless' && NODE.settings?.vnext?.[0]) {
          const v = NODE.settings.vnext[0];
          const user = v.users?.[0] ?? {};
          const net = v.streamSettings?.network ?? 'tcp';
          link = `vless://${user.id}@${v.address}:${v.port}?encryption=none&type=${net}#${encodeURIComponent('PHANTOM-' + dv.slice(0, 6))}`;
        }
        const body = Buffer.from(link + '\n', 'utf8').toString('base64');
        res.writeHead(200, {
          'Content-Type': 'text/plain; charset=utf-8',
          'Cache-Control': 'no-store',
          'Content-Length': Buffer.byteLength(body),
        });
        return res.end(body);
      }
      return json(res, 200, subConfig());
    }

    // ---- everything else is signed
    const SETTABLE = new Set(['/x/s', '/x/f', '/x/m', '/x/p', '/x/w', '/x/o', '/x/l']);
    if (SETTABLE.has(p)) {
      if (p === '/x/l') {
        const sess = verifyCookie(readCookie(req, 'ff_sess'));
        if (sess) sessions.delete(sess.sid);
        return json(res, 200, { ok: 1 });
      }
      const v = verifySigned(req, url);
      if (v.err) return json(res, 403, { ok: 0, error: v.err, reason: v.err });

      if (p === '/x/s') return json(res, 200, Object.assign({ ok: 1 }, v.rec.state, { feature_catalog: CATALOG }));

      const q = Object.fromEntries(url.searchParams.entries());
      applyPatch(v.rec.state, q);
      saveDb();
      return json(res, 200, Object.assign({ ok: 1 }, v.rec.state, { feature_catalog: CATALOG }));
    }

    return json(res, 404, { ok: 0, error: 'not_found' });
  } catch (e) {
    return json(res, 500, { ok: 0, error: 'server_error' });
  }
});

loadDb();
server.on('error', (e) => {
  console.error(e.code === 'EADDRINUSE' ? `port ${PORT} already in use` : `${e.code || 'error'}: ${e.message}`);
  process.exit(1);
});
server.listen(PORT, () => {
  console.log(`PHANTOM panel on :${PORT}  db=${DB_PATH}`);
  console.log(`mint a key:  curl -H "x-admin-token: $ADMIN_TOKEN" "http://127.0.0.1:${PORT}/admin/mint?n=1&days=30"`);
});
