// phantom/tools/frida_find_fields.js
// Derive the ghost constants (opcode + yaw offset + visibility byte) for one
// specific game build. Offsets are per build: re-run this after every game
// update, and only after a build you are allowed to instrument.
//
// usage:
//   frida -U -f com.example.game -l frida_find_fields.js --no-pause
// then in the REPL:
//   scan()          -> live datagram table (opcode, len, head)
//   track()         -> report float offsets that move when you rotate the camera
//   watch(0x2a)     -> pin one opcode, print every change
//   hook('sendto')  -> also catch the wrapper the game actually calls

'use strict';

const MAXLOG = 400;
let tracking = false;
let lastByOp = new Map();
let seen = new Map();
let pinned = null;
// "opcode|offset" -> how many sane yaw-sized moves were observed there
const hits = new Map();
let hideOff = null;

function hexdump(buf, n) {
    let s = '';
    for (let i = 0; i < Math.min(n, buf.length); i++) {
        s += buf[i].toString(16).padStart(2, '0') + (i % 8 === 7 ? ' ' : '');
    }
    return s.trim();
}

function plausibleYaw(f) {
    return Number.isFinite(f) && Math.abs(f) >= 0.01 && Math.abs(f) <= 180.0;
}

function floatsIn(buf) {
    const out = [];
    for (let off = 0; off + 4 <= buf.length && off < 64; off++) {
        const f = buf.readFloatLE(off);
        if (plausibleYaw(f)) out.push([off, f]);
    }
    return out;
}

function onDatagram(fd, buf) {
    if (buf.length < 2) return;
    const op = buf[0];
    const key = op;

    if (!seen.has(key)) {
        seen.set(key, { count: 0, len: buf.length, head: hexdump(buf, 24) });
    }
    const s = seen.get(key);
    s.count++;
    s.len = buf.length;
    s.head = hexdump(buf, 24);

    if (pinned !== null && op === pinned) {
        console.log(`op=0x${op.toString(16)} len=${buf.length} ${hexdump(buf, 32)}`);
    }

    if (tracking) {
        const prev = lastByOp.get(key);
        if (prev && prev.length === buf.length) {
            const a = floatsIn(prev), b = floatsIn(buf);
            for (const [off, v1] of a) {
                const hit = b.find(([o]) => o === off);
                if (hit && Math.abs(hit[1] - v1) > 0.05 && Math.abs(hit[1] - v1) < 45) {
                    // an offset whose float moved a sane yaw amount in one tick
                    console.log(`CANDIDATE op=0x${op.toString(16)} off=${off} ${v1.toFixed(2)} -> ${hit[1].toFixed(2)}`);
                    const k = `${op}|${off}`;
                    hits.set(k, (hits.get(k) ?? 0) + 1);
                }
            }
        }
        lastByOp.set(key, Buffer.from(buf));
    }
}

function install(name) {
    const addr = Module.getExportByName(null, name);
    Interceptor.attach(addr, {
        onEnter(args) {
            this.fd = args[0].toInt32();
            this.buf = args[1];
            this.len = args[2].toInt32();
        },
        onLeave() {
            if (!this.len || this.len > 2048 || this.len < 2) return;
            try { onDatagram(this.fd, this.buf.readByteArray(this.len)); } catch (e) {}
        },
    });
}

globalThis.scan = () => {
    const rows = [...seen.entries()].sort((a, b) => b[1].count - a[1].count);
    for (const [op, s] of rows) {
        console.log(`op=0x${op.toString(16).padStart(2, '0')} n=${String(s.count).padStart(5)} len=${s.len}  ${s.head}`);
    }
    return rows.length;
};

globalThis.track = () => {
    tracking = !tracking;
    lastByOp = new Map();
    console.log(tracking ? 'tracking on -- rotate the camera slowly, stand still' : 'tracking off');
};

globalThis.watch = (op) => { pinned = op; console.log(`pinned 0x${op.toString(16)}`); };

// A byte that flips between exactly 0 and 1 while you hide/show is the visibility
// field; call this once you know which opcode carries it.
globalThis.sethide = (off) => { hideOff = off; console.log(`hide offset = ${off} (0x${off.toString(16)})`); };

// Ranked candidates from the last track() session, best first.
globalThis.cands = () => [...hits.entries()]
    .map(([k, n]) => { const [op, off] = k.split('|').map(Number); return { op, off, n }; })
    .sort((a, b) => b.n - a.n);

// The exact blob netgate.mm reads out of NSUserDefaults[@"ph_net"].
// ghost_* comes from the top yaw candidate; silent_* is the fire opcode, which you
// still have to pin by hand (watch() the packet that goes out on the shot frame).
globalThis.report = (opts = {}) => {
    const ranked = cands();
    const ghost = opts.ghost_opcode !== undefined
        ? { op: opts.ghost_opcode, off: opts.ghost_yaw_off ?? 5 }
        : (ranked[0] ?? { op: 0x2a, off: 5 });
    const silent = opts.silent_opcode !== undefined
        ? { op: opts.silent_opcode, off: opts.silent_yaw_off ?? 6, pitch: opts.silent_pitch_off ?? 10 }
        : { op: 0x31, off: 6, pitch: 10 };
    const out = {
        ghost_opcode: ghost.op,
        ghost_yaw_off: ghost.off,
        ghost_hide_off: hideOff ?? 9,
        silent_opcode: silent.op,
        silent_yaw_off: silent.off,
        silent_pitch_off: silent.pitch,
        silent_radians: 0,
    };
    if (ranked.length === 0) {
        console.log('// no track() hits yet: run track(), rotate the camera 90 deg, then report()');
    }
    console.log(JSON.stringify(out));
    return out;
};

// Write the blob straight into the game's defaults so netgate.mm picks it up on the
// next config poll -- no rebuild, no manual paste.
globalThis.commit = (blob) => {
    const obj = blob ?? report();
    const raw = JSON.stringify(obj);
    try {
        const d = ObjC.classes.NSUserDefaults.standardUserDefaults();
        d.setObject_forKey_(raw, 'ph_net');
        d.synchronize();
        console.log(`committed ph_net = ${raw}`);
        return true;
    } catch (e) {
        console.log(`commit failed (${e}); paste it by hand:\n${raw}`);
        return false;
    }
};

globalThis.hook = (name) => { install(name); console.log(`hooked ${name}`); };

install('sendto');
install('sendmsg');
console.log('[phantom] hooked sendto/sendmsg. try: scan() | track() | watch(0x2a)');
