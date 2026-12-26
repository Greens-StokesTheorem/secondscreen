// Minimal raw WebSocket viewer for live-join measurements. Unlike the browser's
// built-in WebSocket it can stop replying to protocol pings (silent mode), which
// reproduces a half-dead client whose connection stays active on the server until
// the 8 s heartbeat timeout.
//
// Standalone use against an already-running host:
//   node bench/live-join-ws.mjs [wsPort] [code] [--wait-ms 1500] [--json out.json]
// Connects viewer A, lets the static stream settle, then connects viewer B and
// records B's frames (keyframe/P-frame sizes and arrival times).
import net from 'node:net';
import crypto from 'node:crypto';
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export class RawClient {
    constructor(label, { wsPort = 19788, host = '127.0.0.1', code = '123456',
                          width = 1194, height = 834, dpr = 2, ua = 'live-join-ws' } = {}) {
        this.label = label;
        this.host = host;
        this.wsPort = wsPort;
        this.code = code;
        this.width = width;
        this.height = height;
        this.dpr = dpr;
        this.ua = ua;
        this.frames = [];
        this.inits = [];
        this.messages = [];
        this.errors = [];
        this.closed = false;
        this.closedAt = null;
        this.lastFrameAt = 0;
        this.joinAt = 0;
        this.mutePongs = false;
        this.buffer = Buffer.alloc(0);
        this.handshakeDone = false;
        this.fragmentOpcode = null;
        this.fragmentParts = [];
        this.sockets = null;
    }

    rel(at) {
        return +(at - this.joinAt).toFixed(2);
    }

    async connect() {
        await new Promise((resolve, reject) => {
            const socket = net.connect({ host: this.host, port: this.wsPort });
            this.socket = socket;
            socket.setNoDelay(true);
            let settled = false;
            const fail = (err) => {
                if (settled) return;
                settled = true;
                reject(err instanceof Error ? err : new Error(String(err)));
            };
            socket.on('connect', () => {
                const key = crypto.randomBytes(16).toString('base64');
                socket.write(
                    `GET / HTTP/1.1\r\n` +
                    `Host: ${this.host}:${this.wsPort}\r\n` +
                    `Upgrade: websocket\r\n` +
                    `Connection: Upgrade\r\n` +
                    `Sec-WebSocket-Key: ${key}\r\n` +
                    `Sec-WebSocket-Version: 13\r\n\r\n`
                );
            });
            socket.on('data', (chunk) => {
                try {
                    this.buffer = Buffer.concat([this.buffer, chunk]);
                    if (!this.handshakeDone) {
                        const end = this.buffer.indexOf('\r\n\r\n');
                        if (end < 0) return;
                        const header = this.buffer.subarray(0, end).toString('latin1');
                        this.buffer = this.buffer.subarray(end + 4);
                        if (!/^HTTP\/1\.1 101/.test(header)) {
                            fail(new Error('WebSocket upgrade failed: ' + header.split('\r\n')[0]));
                            return;
                        }
                        this.handshakeDone = true;
                        this.joinAt = performance.now();
                        this.sendText({
                            type: 'join',
                            code: this.code,
                            passive: false,
                            width: this.width,
                            height: this.height,
                            dpr: this.dpr,
                            geometry: { width: this.width, height: this.height, dpr: this.dpr },
                            ua: this.ua,
                        });
                        if (!settled) { settled = true; resolve(); }
                    }
                    this.parseFrames();
                } catch (e) {
                    this.errors.push(String(e));
                }
            });
            socket.on('error', (err) => {
                this.errors.push(String(err));
                fail(err);
            });
            socket.on('close', () => {
                this.closed = true;
                this.closedAt = performance.now();
            });
        });
        return this;
    }

    sendFrame(opcode, payload = Buffer.alloc(0)) {
        if (!this.socket || this.socket.destroyed) return;
        const len = payload.length;
        let header;
        if (len < 126) {
            header = Buffer.from([0x80 | opcode, 0x80 | len]);
        } else if (len < 65536) {
            header = Buffer.alloc(4);
            header[0] = 0x80 | opcode;
            header[1] = 0x80 | 126;
            header.writeUInt16BE(len, 2);
        } else {
            header = Buffer.alloc(10);
            header[0] = 0x80 | opcode;
            header[1] = 0x80 | 127;
            header.writeBigUInt64BE(BigInt(len), 2);
        }
        const mask = crypto.randomBytes(4);
        const masked = Buffer.allocUnsafe(payload.length);
        for (let i = 0; i < payload.length; i++) masked[i] = payload[i] ^ mask[i & 3];
        try { this.socket.write(Buffer.concat([header, mask, masked])); } catch (e) { this.errors.push(String(e)); }
    }

    sendText(obj) {
        this.sendFrame(0x1, Buffer.from(JSON.stringify(obj)));
    }

    parseFrames() {
        for (;;) {
            const buf = this.buffer;
            if (buf.length < 2) return;
            const b0 = buf[0];
            const b1 = buf[1];
            const fin = (b0 & 0x80) !== 0;
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) !== 0;
            let len = b1 & 0x7f;
            let off = 2;
            if (len === 126) {
                if (buf.length < 4) return;
                len = buf.readUInt16BE(2);
                off = 4;
            } else if (len === 127) {
                if (buf.length < 10) return;
                len = Number(buf.readBigUInt64BE(2));
                off = 10;
            }
            let mask = null;
            if (masked) {
                if (buf.length < off + 4) return;
                mask = buf.subarray(off, off + 4);
                off += 4;
            }
            if (buf.length < off + len) return;
            const payload = Buffer.from(buf.subarray(off, off + len));
            if (mask) for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
            this.buffer = buf.subarray(off + len);
            this.handleFrame(fin, opcode, payload);
        }
    }

    handleFrame(fin, opcode, payload) {
        if (opcode === 0x8) {
            this.closed = true;
            this.closedAt = performance.now();
            try { this.socket.end(); } catch {}
            return;
        }
        if (opcode === 0x9) {
            if (!this.mutePongs) this.sendFrame(0xA, payload);
            return;
        }
        if (opcode === 0xA) return;
        if (opcode === 0x0) {
            this.fragmentParts.push(payload);
            if (!fin) return;
            payload = Buffer.concat(this.fragmentParts);
            opcode = this.fragmentOpcode;
            this.fragmentParts = [];
            this.fragmentOpcode = null;
        } else if (!fin) {
            this.fragmentOpcode = opcode;
            this.fragmentParts = [payload];
            return;
        }
        const at = performance.now();
        if (opcode === 0x1) {
            const text = payload.toString('utf8');
            let msg = null;
            try { msg = JSON.parse(text); } catch {}
            if (msg) {
                this.messages.push({ t: this.rel(at), type: msg.type, ...(msg.type === 'error' ? { message: msg.message } : {}) });
                if (msg.type === 'error') this.errors.push('server error: ' + msg.message);
            }
            return;
        }
        if (opcode !== 0x2) return;
        if (payload.length < 2) return;
        const tag = payload[0];
        if (tag === 0x02) {
            const codecLen = payload[1];
            const codec = payload.subarray(2, 2 + codecLen).toString('ascii');
            this.inits.push({ t: this.rel(at), size: payload.length, codec });
            return;
        }
        if (tag !== 0x03) return;
        const key = payload[1] === 1;
        const ev = { t: this.rel(at), key, size: payload.length };
        this.frames.push(ev);
        if (this.frames.length > 6000) this.frames.splice(0, this.frames.length - 6000);
        this.lastFrameAt = at;
        if (key) this.keys = (this.keys || 0) + 1;
    }

    stats(upTo = null) {
        const frames = upTo == null ? this.frames : this.frames.filter((f) => f.t <= upTo);
        const keys = frames.filter((f) => f.key);
        return {
            label: this.label,
            frames: frames.length,
            keys: keys.length,
            bytes: frames.reduce((sum, f) => sum + f.size, 0),
            keyBytes: keys.reduce((sum, f) => sum + f.size, 0),
            initMs: this.inits.length ? this.inits[0].t : null,
            initCount: this.inits.length,
            firstFrameMs: frames.length ? frames[0].t : null,
            firstKeyMs: keys.length ? keys[0].t : null,
            closed: this.closed,
            closedAfterJoinMs: this.closedAt != null && this.joinAt ? this.rel(this.closedAt) : null,
            errors: this.errors,
            frameEvents: frames,
        };
    }

    async waitFor(predicate, timeoutMs = 3000, intervalMs = 5) {
        const deadline = performance.now() + timeoutMs;
        while (performance.now() < deadline) {
            if (predicate(this)) return true;
            await sleep(intervalMs);
        }
        return false;
    }

    waitForInitAndFrames(count = 1, timeoutMs = 3000) {
        return this.waitFor((c) => c.inits.length > 0 && c.frames.length >= count, timeoutMs);
    }

    async waitQuiet(quietMs = 600, timeoutMs = 4000) {
        const start = performance.now();
        while (performance.now() - start < timeoutMs) {
            const last = this.lastFrameAt || this.joinAt;
            if (performance.now() - last >= quietMs) return true;
            await sleep(30);
        }
        return false;
    }

    close() {
        try {
            if (this.socket && !this.socket.destroyed) {
                this.sendFrame(0x8, Buffer.alloc(0));
                this.socket.end();
                setTimeout(() => { try { this.socket.destroy(); } catch {} }, 100);
            }
        } catch {}
    }

    destroy() {
        try { this.socket?.destroy(); } catch {}
    }
}

async function standalone() {
    const args = process.argv.slice(2).filter((a) => !a.startsWith('--'));
    const wsPort = Number(args[0] || 19788);
    const code = args[1] || '123456';
    const waitIdx = process.argv.indexOf('--wait-ms');
    const waitMs = Number(waitIdx >= 0 ? process.argv[waitIdx + 1] : 1500);
    const jsonIdx = process.argv.indexOf('--json');
    const jsonOut = jsonIdx >= 0 ? process.argv[jsonIdx + 1] : null;
    const a = new RawClient('A', { wsPort, code });
    const b = new RawClient('B', { wsPort, code });
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(1, 3000))) throw new Error('viewer A got no stream');
        await a.waitQuiet(700, 4000);
        const aBefore = a.frames.length;
        await b.connect();
        await b.waitForInitAndFrames(1, 3000);
        await sleep(waitMs);
        const out = {
            wsPort, waitMs,
            a: { ...a.stats(), framesBeforeB: aBefore },
            b: b.stats(),
        };
        console.log(JSON.stringify(out, null, 2));
        if (jsonOut) fs.writeFileSync(jsonOut, JSON.stringify(out, null, 2));
    } finally {
        a.close(); b.close();
        await sleep(80);
        a.destroy(); b.destroy();
    }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    standalone().catch((e) => { console.error(e); process.exit(1); });
}
