// Unofficial Minis adaptation of MicroTerm and TinyARM by xlab (Apache-2.0); not an official release of either project. See licenses/NOTICE.md.
// Patched 2026-12-27 (v1.0.3): JIT stays on; tail call masked in tinyarm-jit.js (Probe 20 finding). Files served from mickeu/OpenMinis.
// A computer with no server: Alpine Linux (arm64) in an emulator (TinyARM and
// the workers of MicroTerm, Apache-2.0) inside this computer's browser page
// on the phone. The system is Alpine's own root file system, downloaded from
// Alpine (or from the address the user gives) at the first start; its packages
// come from the same place. The emulator, the kernel and the small program
// that runs the commands are in the folder files/ beside this file.
//
// - Commands run at the same time, each with its own stdout and stderr, and
//   stopping one ends everything it started.
// - The disk is in the browser's storage for this computer, so what is
//   installed stays. When the browser is closed for being idle the running
//   machine is saved as well, and the next command goes on from there.
// - The machine's kernel mounts the phone's folders itself, over 9P: the page
//   hands the messages to the app (minis.files). Network disks, and everything
//   with an older app or older emulator files, come over WebDAV instead.
// - The phone's commands and network, and WebDAV, come through host.phone.connect:
//   the machine has no network card, its connections, datagrams and pings
//   are made by the phone.

const PAGE = "<!doctype html><meta charset=\"utf-8\"><script>\n// The page the machine runs in. The emulator and its disk are workers; this\n// passes bytes between them and the provider (provider.js).\nconst enc = new TextEncoder(), dec = new TextDecoder();\nconst sleep = ms => new Promise(ok => setTimeout(ok, ms));\nconst b64 = u8 => u8.toBase64 ? u8.toBase64() : btoa(Array.from(u8, c => String.fromCharCode(c)).join(''));\nconst un64 = s => Uint8Array.fromBase64 ? Uint8Array.fromBase64(s) : Uint8Array.from(atob(s), c => c.charCodeAt(0));\nfunction join(list) { const r = new Uint8Array(list.reduce((n, u) => n + u.length, 0)); let at = 0; for (const u of list) { r.set(u, at); at += u.length; } return r; }\n\n// ---- the emulator's console pipe: lines \"\\x1eMTMUX1|kind|channel|payload\"\nconst RING = 1 << 20, PORT = 64;\nlet vm = null, ring, ringCtl, consoleTail = '', saved = null, stopped = null;\nconst events = { up: null, mode: null };\nconst once = name => new Promise(ok => { events[name] = ok; });\n\nfunction feed(line) {\n  const p = enc.encode('\\x1eMTMUX1|' + line + '\\n');\n  let w = Atomics.load(ringCtl, 1);\n  for (const b of p) { ring[w] = b; w = (w + 1) % ring.length; }\n  Atomics.store(ringCtl, 1, w);\n  Atomics.notify(ringCtl, 1);\n}\nconst HEX = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, '0'));\nfunction toPort(u8) {\n  for (let i = 0; i < u8.length; i += 16384) {\n    let s = '';\n    for (const b of u8.subarray(i, i + 16384)) s += HEX[b];\n    feed('I|' + PORT + '|' + s);\n  }\n}\nconst nibble = c => c < 58 ? c - 48 : (c | 32) - 87;\nlet lineParts = [];\nfunction fromVM(u8) {\n  let from = 0;\n  for (;;) {\n    const nl = u8.indexOf(10, from);\n    if (nl < 0) { if (from < u8.length) lineParts.push(u8.subarray(from)); return; }\n    lineParts.push(u8.subarray(from, nl));\n    from = nl + 1;\n    let line = lineParts[0];\n    if (lineParts.length > 1) {\n      line = new Uint8Array(lineParts.reduce((n, p) => n + p.length, 0));\n      let at = 0;\n      for (const p of lineParts) { line.set(p, at); at += p.length; }\n    }\n    lineParts = [];\n    onLine(line);\n  }\n}\nconst HEAD = enc.encode('\\x1eMTMUX1|D|');\nfunction onLine(l) {\n  if (l.length < HEAD.length || HEAD.some((b, i) => l[i] !== b)) return;\n  let i = HEAD.length, ch = 0;\n  while (l[i] !== 124) ch = ch * 10 + l[i++] - 48;\n  i++;\n  const n = (l.length - i) >> 1, out = new Uint8Array(n);\n  for (let k = 0; k < n; k++, i += 2) out[k] = nibble(l[i]) << 4 | nibble(l[i + 1]);\n  if (ch === PORT) return fromPort(out);\n  const text = dec.decode(out);\n  if (ch === 1) { if (text.includes('minis-agent up') && events.up) events.up(); } else consoleTail = (consoleTail + text).slice(-3000);\n}\n\n// ---- streams\nconst OPEN = 1, DATA = 2, ERR = 3, EOF = 4, CLOSE = 5, ACK = 6, RESET = 7, HELLO = 8, SIZE = 9, WINDOW = 256 << 10;\nconst PIPE = 128 << 10; // the emulator keeps no more than 256 KB for the machine to read\nlet streams = new Map(), nextId = 1, pipeRoom = PIPE, sendQueue = [], hello = null, buf = new Uint8Array(0);\n\nfunction pump() {\n  while (sendQueue.length && pipeRoom > 0) { const f = sendQueue.shift(); pipeRoom -= f.length; toPort(f); }\n}\nfunction frame(type, id, payload = new Uint8Array(0)) {\n  const f = new Uint8Array(9 + payload.length), v = new DataView(f.buffer);\n  v.setUint8(0, type); v.setUint32(1, id, true); v.setUint32(5, payload.length, true);\n  f.set(payload, 9);\n  sendQueue.push(f);\n  pump();\n}\nfunction ack(id, n) { const p = new Uint8Array(4); new DataView(p.buffer).setUint32(0, n, true); frame(ACK, id, p); }\nfunction fromPort(u8) {\n  if (buf.length) { const b = new Uint8Array(buf.length + u8.length); b.set(buf); b.set(u8, buf.length); buf = b; } else buf = u8;\n  let at = 0;\n  while (buf.length - at >= 9) {\n    const v = new DataView(buf.buffer, buf.byteOffset + at), n = v.getUint32(5, true);\n    if (buf.length - at < 9 + n) break;\n    onFrame(v.getUint8(0), v.getUint32(1, true), buf.slice(at + 9, at + 9 + n));\n    at += 9 + n;\n  }\n  buf = buf.slice(at);\n}\nfunction onFrame(type, id, p) {\n  if (type === HELLO) { if (hello) hello(JSON.parse(dec.decode(p))); return; }\n  if (type === OPEN) return phoneStream(id);\n  if (type === ACK && id === 0) { pipeRoom += new DataView(p.buffer).getUint32(0, true); return pump(); }\n  const s = streams.get(id);\n  if (!s) return;\n  if (type === ACK) { s.room += new DataView(p.buffer).getUint32(0, true); s.wake.splice(0).forEach(f => f()); }\n  else if (type === CLOSE) { streams.delete(id); s.gone = true; s.wake.splice(0).forEach(f => f()); s.on(CLOSE, p); }\n  else s.on(type, p);\n}\nfunction stream(id, on) { const s = { id, on, room: WINDOW, wake: [], gone: false }; streams.set(id, s); return s; }\n// One after another to the provider, which answers when it has room.\nfunction poster(channel, s) {\n  let last = Promise.resolve();\n  return (value, size) => {\n    last = last.then(async () => {\n      for (let i = 0; !await minis.post(channel, value) && i < 400; i++) await sleep(25); // it listens in a moment\n      if (size && !s.gone) ack(s.id, size);\n    });\n    return last;\n  };\n}\n\n// The machine connects to the phone's entry: the provider does it.\nfunction phoneStream(id) {\n  const s = stream(id, (type, p) => {\n    if (type === DATA) post({ d: b64(p) }, p.length);\n    else if (type === EOF) post({ end: true });\n    else if (type === CLOSE) post({ close: true });\n  });\n  const post = poster('p' + id, s);\n  minis.post('phone', id);\n}\nasync function send(s, u8) {\n  for (let i = 0; i < u8.length;) {\n    while (s.room <= 0 && !s.gone) await new Promise(ok => s.wake.push(ok));\n    if (s.gone) return false;\n    const n = Math.min(u8.length - i, s.room, 16384);\n    s.room -= n;\n    frame(DATA, s.id, u8.subarray(i, i + n));\n    i += n;\n  }\n  return true;\n}\nasync function fromPhone({ s: id, d, end, close }) {\n  const s = streams.get(id);\n  if (!s) return false;\n  if (d && !await send(s, un64(d))) return false;\n  if (end) frame(EOF, id);\n  if (close) { frame(CLOSE, id); streams.delete(id); s.gone = true; }\n  return true;\n}\n\n// ---- the phone's folders: the machine's kernel mounts them itself (9P). The\n// emulator gives us each message, the app answers it, and the answer goes back\n// through shared memory, whenever it is ready.\nconst FILES = 4 << 20, EIO = 5;\nconst FILE_CHANGES = new Set([14, 16, 18, 26, 72, 76, 118]); // create, symlink, mknod, setattr, mkdir, unlink, write\nlet filesOn = false, filesAt, filesRing, answers = [], quietFiles = [], allowed = new Map();\nfunction p9(kind, tag, numbers) { // a message of 32-bit numbers\n  const u = new Uint8Array(7 + 4 * numbers.length), v = new DataView(u.buffer);\n  v.setUint32(0, u.length, true); u[4] = kind; v.setUint16(5, tag, true);\n  numbers.forEach((n, i) => v.setUint32(7 + 4 * i, n, true));\n  return u;\n}\nfunction parts(u8) { // several messages in a row\n  const r = [], v = new DataView(u8.buffer, u8.byteOffset);\n  for (let at = 0; at < u8.length; at += r.at(-1).length) r.push(u8.subarray(at, at + v.getUint32(at, true)));\n  return r;\n}\nfunction sendQuiet() {\n  if (quietFiles.length) minis.files.message(b64(join(quietFiles.splice(0)))).catch(() => {});\n}\nasync function openFiles(state) {\n  if (!minis.files) return null; // an older app\n  try { await minis.files.open(state); } catch (e) { console.warn('phone folders:', e.message); return null; }\n  const sab = new SharedArrayBuffer(8 + FILES), link = new MessageChannel();\n  filesAt = new Int32Array(sab, 0, 2); filesRing = new Uint8Array(sab, 8);\n  // `quiet`: the worker has answered it itself. Those go with the next message.\n  link.port1.onmessage = async ({ data: { message, quiet } }) => {\n    const u8 = new Uint8Array(message), v = new DataView(message);\n    if (quiet) {\n      if (quietFiles.push(u8) === 1) setTimeout(sendQuiet, 5);\n      return;\n    }\n    const before = quietFiles.splice(0), list = [...before, u8];\n    // The machine asks for the attributes of every name it looks up, and again\n    // after a change: ask along.\n    const walk = u8[4] === 110;\n    if (walk ? u8.length > 17 : FILE_CHANGES.has(u8[4])) list.push(p9(24, 0xfffe, [v.getUint32(walk ? 11 : 7, true), 0x7ff, 0]));\n    let answer;\n    try {\n      const r = parts(un64(await minis.files.message(b64(join(list))))).slice(before.length);\n      answer = r[1] && r[1][4] === 25 ? join([r[1], r[0]]) : r[0];\n    } catch (e) { answer = p9(7, v.getUint16(5, true), [EIO]); }\n    answers.push(answer);\n    if (answers.length === 1) deliver();\n  };\n  filesOn = true;\n  return { sab, port: link.port2, kept: !!state };\n}\nfunction deliver() {\n  while (answers.length) {\n    const u8 = answers[0], w = Atomics.load(filesAt, 1), used = (w - Atomics.load(filesAt, 0) + FILES) % FILES;\n    if (used + u8.length >= FILES) return setTimeout(deliver, 1);\n    const first = Math.min(u8.length, FILES - w);\n    filesRing.set(u8.subarray(0, first), w);\n    filesRing.set(u8.subarray(first), 0);\n    Atomics.store(filesAt, 1, (w + u8.length) % FILES);\n    Atomics.notify(filesAt, 1);\n    answers.shift();\n  }\n}\n// Opens a chat's folders to the machine: its token does.\nfunction allowFiles(token) {\n  if (!filesOn || !token) return false;\n  if (!allowed.has(token)) {\n    const p = minis.files.allow(token).then(() => true, e => { console.warn('phone folders:', e.message); allowed.delete(token); return false; });\n    allowed.set(token, p);\n  }\n  return allowed.get(token);\n}\n\n// ---- commands\nconst jobs = new Map();\nasync function run({ id, request }) {\n  const no = nextId; nextId += 2;\n  let exit = null;\n  const s = stream(no, (type, p) => {\n    if (type === DATA) post({ o: b64(p) }, p.length);\n    else if (type === ERR) post({ e: b64(p) }, p.length);\n    else if (type === EOF) exit = JSON.parse(dec.decode(p)).exit;\n    else if (type === CLOSE) { jobs.delete(id); post(exit === null ? { failed: dec.decode(p) || 'the machine stopped' } : { x: exit }); }\n  });\n  const post = poster(id, s);\n  jobs.set(id, s);\n  commands = request.commands || []; // the agent keeps the phone's commands of the last request\n  const direct = await allowFiles(request.filesToken);\n  if (s.gone) return; // stopped meanwhile\n  frame(OPEN, no, enc.encode(JSON.stringify({ k: 'exec', time: Date.now(), ...request, direct })));\n}\n// A terminal: `d` is what was typed, base64. false: it is over.\nasync function input({ id, d }) { const s = jobs.get(id); return s ? send(s, un64(d)) : false; }\nfunction resize({ id, cols, rows }) {\n  const s = jobs.get(id), p = new Uint8Array(4), v = new DataView(p.buffer);\n  v.setUint16(0, cols, true); v.setUint16(2, rows, true);\n  if (s) frame(SIZE, s.id, p);\n}\nfunction stop(id) {\n  const s = jobs.get(id);\n  if (s) { frame(CLOSE, s.id, enc.encode('stopped')); streams.delete(s.id); s.gone = true; jobs.delete(id); }\n}\n\n// ---- how busy the machine is\nlet ticks = null, figures = null, asked = 0, commands = [];\nfunction stats() {\n  if (!jobs.size) return null; // not while it starts or is being saved\n  const since = performance.now() - asked;\n  if (figures && since < 1000) return figures; // two views may ask\n  if (since > 10000) ticks = null;\n  asked = performance.now();\n  const first = ticks ? '' : 'head -n 1 /proc/stat; sleep 0.3; ';\n  return figures = new Promise((ok, no) => {\n    const num = nextId; nextId += 2;\n    let text = '';\n    const s = stream(num, (type, p) => {\n      if (type === DATA) { text += dec.decode(p); ack(s.id, p.length); }\n      else if (type === CLOSE) { try { ok(readStats(text)); } catch (e) { no(e); } }\n    });\n    frame(OPEN, num, enc.encode(JSON.stringify({ k: 'exec', time: Date.now(), chat: 'stats', env: {}, commands, command: first + 'head -n 1 /proc/stat; cat /proc/meminfo; stat -f -c \"disk %S %b %f\" /' })));\n  });\n}\nfunction readStats(text) {\n  const kb = k => 1024 * new RegExp('^' + k + ': +([0-9]+)', 'm').exec(text)[1];\n  // user nice system idle iowait irq softirq steal (guest is part of user)\n  let was;\n  for (const [, line] of text.matchAll(/^cpu +(.*)$/mg)) {\n    const cpu = line.split(' ').map(Number);\n    was = ticks;\n    ticks = { all: cpu.slice(0, 8).reduce((a, b) => a + b, 0), idle: cpu[3] + cpu[4] };\n  }\n  const [size, blocks, free] = /^disk (.*)$/m.exec(text)[1].split(' ').map(Number), total = kb('MemTotal');\n  return {\n    cpu: was && ticks.all > was.all ? 100 * (1 - (ticks.idle - was.idle) / (ticks.all - was.all)) : undefined,\n    memoryUsed: total - kb('MemAvailable'), memoryTotal: total, diskUsed: size * (blocks - free), diskTotal: size * blocks\n  };\n}\n\n// ---- the machine\nasync function greet(ms) {\n  const until = performance.now() + ms;\n  while (performance.now() < until) {\n    const answer = new Promise(ok => { hello = ok; });\n    sendQueue = []; pipeRoom = PIPE; buf = new Uint8Array(0);\n    frame(RESET, 0, enc.encode(JSON.stringify({ time: Date.now() })));\n    const h = await Promise.race([answer, sleep(1500)]);\n    if (h) { hello = null; pipeRoom = PIPE; return h; }\n  }\n  return null;\n}\n\n// A new disk has no system: the root file system goes to the machine, which\n// unpacks it.\nasync function installSystem(repositories, noSystem) {\n  if (noSystem) throw new Error(noSystem);\n  const r = await fetch('system.tar.gz');\n  if (!r.ok) {\n    const why = await r.text();\n    throw new Error('the system could not be downloaded: ' + r.status + (/</.test(why) ? '' : ' ' + why.slice(0, 300)));\n  }\n  const no = nextId; nextId += 2;\n  let done;\n  const over = new Promise((ok, no) => { done = { ok, no }; });\n  over.catch(() => {});\n  let exit = null;\n  const s = stream(no, (type, p) => {\n    if (type === EOF) exit = 0;\n    else if (type === CLOSE) exit === 0 ? done.ok() : done.no(new Error(dec.decode(p) || 'the machine stopped'));\n  });\n  frame(OPEN, no, enc.encode(JSON.stringify({ k: 'system', time: Date.now(), repositories })));\n  // No more bytes than were checked: the answer ends with an error when the sum is wrong.\n  const all = new Uint8Array(await r.arrayBuffer());\n  if (await send(s, all)) frame(EOF, no);\n  await over;\n  return all.length;\n}\n\n// The emulator's cores ask for this.\nlet collectedAt = 0;\nnew BroadcastChannel('collect').onmessage = () => {\n  if (performance.now() - collectedAt < 1000) return;\n  collectedAt = performance.now();\n  try { for (let i = 0; i < 32; i++) new ArrayBuffer(128 << 20).transfer(0); } catch {}\n};\n\nasync function boot({ manifest, cores, memoryMB, diskMB, repositories, noSystem }) {\n  const t0 = performance.now(), notes = [];\n  if (!self.crossOriginIsolated) throw new Error('the page is not isolated: no shared memory');\n  if (navigator.storage.persist) await navigator.storage.persist().catch(() => {});\n  const diskCtl = new SharedArrayBuffer(64), diskData = new SharedArrayBuffer(2 << 20), link = new MessageChannel();\n  const disk = new Worker('opfs-disk-worker.js');\n  const ready = await new Promise((ok, no) => {\n    disk.onerror = e => no(new Error('disk worker: ' + e.message));\n    disk.onmessage = e => e.data.type === 'ready' ? ok(e.data) : e.data.type === 'error' && no(new Error('disk: ' + e.data.error));\n    disk.postMessage({ type: 'init', packId: manifest.id, targetBytes: diskMB * 1048576, isIOS: true, ctrlSab: diskCtl, payloadSab: diskData,\n      templateUrl: new URL('microterm-ext4-template.mtsparse.gz', location.href).href, opPort: link.port1 }, [link.port1]);\n  });\n  disk.onmessage = e => { if (e.data.type === 'io-error') { notes.push('disk ' + e.data.op + ' at ' + e.data.offset + ': ' + e.data.error); console.error(notes.at(-1)); } };\n\n  const input = new SharedArrayBuffer(8 + RING);\n  ringCtl = new Int32Array(input, 0, 2); ring = new Uint8Array(input, 8);\n  const up = once('up'), mode = once('mode');\n  let failed;\n  const dead = new Promise((_, no) => { failed = no; });\n  dead.catch(() => {});\n  vm = new Worker('microterm-worker.js');\n  vm.onerror = e => failed(new Error('emulator: ' + e.message));\n  vm.onmessage = ({ data: m }) => {\n    if (m.type === 'stdout') fromVM(new Uint8Array(m.buffer));\n    else if (m.type === 'stderr') notes.push(dec.decode(new Uint8Array(m.buffer)).slice(0, 300));\n    else if (m.type === 'vm-boot-mode') events.mode(m);\n    else if (m.type === 'snapshot-saved') { if (saved) saved(m); }\n    else if (m.type === 'worker-debug' && m.level !== 'info') notes.push(m.event + ' ' + JSON.stringify(m.details).slice(0, 300));\n    else if (m.type === 'status' && (m.status === 'error' || m.status === 'exit')) {\n      stopped = m.detail || m.status;\n      failed(new Error(stopped + '\\n' + notes.slice(-5).join('\\n') + '\\n' + consoleTail.slice(-600)));\n      for (const [id, s] of streams) { streams.delete(id); s.gone = true; s.on(CLOSE, enc.encode('the machine stopped')); }\n    }\n  };\n  // A saved machine that ends the page while it is brought back (iOS does that when\n  // it takes too much memory) would do so at every start: this one is without it.\n  if (localStorage.getItem('starting')) {\n    localStorage.removeItem('files');\n    await navigator.storage.getDirectory().then(d => d.removeEntry('microterm-snapshots', { recursive: true }))\n      .then(() => notes.push('the saved machine did not come back: started anew'), () => {}); // there may be none\n  }\n  localStorage.setItem('starting', '1');\n  const kept = localStorage.getItem('files');\n  localStorage.removeItem('files'); // of the saved machine, for this start only\n  const phoneFiles = await openFiles(kept || '');\n  // The emulator's one memory has the machine's in it and up to 512 MB for its own\n  // use (it takes 170 MB with 4 cores, 300 MB with 8). Not said to be iOS, or the machine would get 384 MB.\n  vm.postMessage({\n    type: 'boot', wasmUrl: 'tinyarm.wasm', packBaseUrl: new URL('.', location.href).href, manifest, env: [], enableNet: false, jitEnabled: true, isIOS: false, guestRamMiB: memoryMB, maxMemoryPages: (memoryMB + 512) * 16,\n    args: ['-config', '/pack/config', '-console-channel', '1', ...(cores > 1 ? ['-smp', String(cores)] : [])], stdinBuffer: input,\n    dataDisk: { ctrlSab: diskCtl, payloadSab: diskData, sizeBytes: ready.sizeBytes, opPort: link.port2 }, phoneFiles\n  }, phoneFiles ? [link.port2, phoneFiles.port] : [link.port2]);\n  const how = await Promise.race([mode, dead]), t1 = performance.now();\n  let h = how.resumedFromSnapshot ? await Promise.race([greet(6000), dead]) : null;\n  if (!h) {\n    if (!how.resumedFromSnapshot) await Promise.race([up, dead, sleep(120000)]);\n    feed('O|' + PORT + '|minis');\n    h = await Promise.race([greet(20000), dead]);\n  }\n  if (!h) throw new Error('the machine did not start: ' + notes.slice(-5).join('\\n') + '\\n' + consoleTail.slice(-600));\n  localStorage.removeItem('starting');\n  const t2 = performance.now();\n  let system;\n  if (h.system === false) system = { bytes: await Promise.race([installSystem(repositories, noSystem), dead]), ms: Math.round(performance.now() - t2) };\n  return { version: h.version, system, resumed: how.resumedFromSnapshot, prepare: Math.round(t1 - t0), boot: Math.round(t2 - t1), diskMB: Math.round(ready.sizeBytes / 1048576), safeMode: h.safeMode, notes };\n}\nlet booting = null;\nconst start = arg => booting = booting || boot(arg);\n\n// Closed for being idle: the whole machine is saved, and goes on from there.\n// Should that fail, the disk is still good: the next start boots from it.\nminis.onsuspend = async () => {\n  if (!booting || jobs.size || stopped) return;\n  await booting;\n  const no = nextId; nextId += 2;\n  const synced = await Promise.race([new Promise(ok => { stream(no, t => { if (t === CLOSE) ok(true); }); frame(OPEN, no, enc.encode('{\"k\":\"sync\"}')); }), sleep(3000)]);\n  const t = performance.now(), done = new Promise(ok => { saved = ok; });\n  feed('S|0|/snap/snapshot.bin');\n  const r = await Promise.race([done, sleep(6000)]);\n  // The files its kernel holds, by their numbers: it stands still now. Without\n  // them it does not go on: the next start is a new one.\n  if (r && r.ok && filesOn) { await sleep(20); sendQuiet(); localStorage.setItem('files', await minis.files.state()); }\n  return { synced: !!synced, ok: !!(r && r.ok), ms: Math.round(performance.now() - t), bytes: r && r.snapshotBytes };\n};\n</script>\n";
const ENTRY = 'http://127.0.0.1:7080';
const ALPINE = 'https://dl-cdn.alpinelinux.org/alpine/v3.25/releases/aarch64/alpine-minirootfs-3.25.1-aarch64.tar.gz';
// The disk's largest size; it takes what is written. The number of files grows
// with it. 64 GB is the most its file system can grow to. An older, smaller disk is
// enlarged at the next cold start and can never be made smaller again.
const DISK_MB = 65536;
const KEPT = { signal: null }; // the page's, not a command's

class MicroTermForMinis extends ComputerProvider {
  static id = 'io.github.xwl2256-commits.microterm-for-minis';
  static name = 'MicroTerm for Minis (unofficial)';
  static version = '1.0.3';
  static api = 1;
  static description = 'Alpine Linux in an emulator on this iPhone. The first start downloads about 14 MB plus Alpine, the first command some tools.';
  static browser = true;
  static prestart = true;   // the default: started when a chat on it opens
  static icon = 'emulator';
  static system = {
    platform: 'linux', arch: 'arm64', shell: '/bin/bash', home: '/root', packageManager: 'apk',
    notes: 'It is an emulated computer with 1 GB of memory (or less, see `free -m`): slower than a real one, so prefer `apk add` over compiling. It starts as a small Alpine with bash and curl; add python3, git and the like with `apk add`. '
      + 'Installed packages and files stay. TCP, UDP and ping (also traceroute) go out through the phone and only while a command is running; there is no QUIC (HTTP/3), no multicast, and nothing can connect to it from outside. '
      + 'It is paused some minutes after the last command, with everything that runs in the background.'
  };
  static fields = [
    { key: 'system', type: 'text', label: 'Alpine System', required: true, default: ALPINE, help: 'A root file system for arm64 (.tar.gz) from Alpine or a mirror. Used once, for a new computer; its packages come from the same place.' },
    { key: 'source', type: 'text', label: 'Emulator Files', required: true, default: 'https://raw.githubusercontent.com/mickeu/OpenMinis/main/computer-providers/microterm-for-minis', help: 'The address of the folder with files.json. Needed for the first start only.' },
    { key: 'cores', type: 'number', label: 'CPU Cores', default: 4 },
    { key: 'memory', type: 'number', label: 'Memory (GB)', default: 1, help: 'From 0.5 to 1. The emulator needs some more on top. With too much for this phone, iOS ends the computer when it fills its memory.' }
  ];
  static capabilities = {
    phoneFiles: true, phoneCommands: true, phoneNetwork: 'proxy', stop: true, persistentDisk: true,
    background: { reason: 'the machine is paused some minutes after the last command' }
  };
  // Eight downloads at once through the emulated network time out; four work.
  static mcp = {
    stdio: true, http: true, sse: true, libc: 'musl',
    runtimes: { python3: 'install', uvx: 'install', npx: 'install' },
    install: true, daemon: { maxSeconds: 120 },
    limits: { servers: 2, memoryMB: 900, downloads: 4 },
    notes: 'The first use of a server takes about a minute. Packages without musl wheels cannot be installed.'
  };

  // The emulator's files: asked for once, and again by a test of the computer.
  async listing(config, fresh) {
    const base = config.source.replace(/\/+$/, '');
    const kept = host.store.get('files');
    if (kept && kept.base === base && !fresh) return kept;
    const r = await host.fetch(base + '/files.json');
    if (!r.ok) throw new Error(base + '/files.json answered ' + r.status);
    const got = Object.assign({ base }, r.json);
    host.store.set('files', got);
    return got;
  }

  // The root file system and its packages' addresses. Alpine and its mirrors
  // have the checksum beside each file.
  async system(config) {
    const url = String(config.system || ALPINE).trim();
    if (!/^https?:\/\//.test(url)) throw new Error('Alpine System is not a web address: ' + url);
    const at = /^(.*\/(?:v\d+\.\d+|edge))\/releases\/[^/]+\/[^/]+$/.exec(url);
    const repositories = at ? [at[1] + '/main', at[1] + '/community'] : [];
    const file = { url, keep: false };
    if (host.store.get('installed')) return { file, repositories }; // not downloaded again
    const r = await host.fetch(url + '.sha256').catch(() => null);
    const sum = r && r.ok && /^\s*([0-9a-f]{64})\b/i.exec(r.text);
    if (sum) file.sha256 = sum[1].toLowerCase();
    // Only a new disk needs it, so this is no error yet.
    else if (url === ALPINE) return { file, repositories, problem: 'Alpine cannot be reached: ' + (r ? 'its checksum answered ' + r.status : 'no answer') };
    else console.warn('no checksum beside', url);
    return { file, repositories };
  }

  async machine(config, signal, fresh) {
    if (!host.phone) throw new Error('this version of the app is too old for this file');
    const list = await this.listing(config, fresh).catch(e => {
      const kept = host.store.get('files');
      if (!kept) throw new Error('the emulator files cannot be reached: ' + e.message);
      return kept;
    });
    const files = {}, system = await this.system(config);
    if (!system.problem) files['system.tar.gz'] = system.file;
    for (const name of Object.keys(list.files)) {
      // The machine's own image goes to its storage at the first start.
      files[name] = { url: list.base + '/files/' + name, sha256: list.files[name].sha256, keep: !name.startsWith('rootfs-') };
    }
    const page = await host.browser.open({ html: PAGE, files, idleSeconds: 300, phoneFiles: true });
    if (!page.reused) this.servePhone(page).catch(e => console.warn('phone connections:', e.message));
    const cores = Math.min(Math.max(Math.trunc(config.cores || 4), 1), 8);
    // iOS ends a page of about 3 GB. A setting from when more was allowed counts as 1 GB.
    const memoryMB = Math.round(Math.min(Math.max((+config.memory || 1) * 1024, 512), 1024));
    let how;
    try {
      how = await page.evaluate('start(arg)', { manifest: list.manifest, cores, memoryMB, diskMB: DISK_MB, repositories: system.repositories, noSystem: system.problem }, { timeout: 290000, signal });
    } catch (e) {
      if (!signal || !signal.aborted) await page.close();
      throw e;
    }
    this.page = page;
    this.agent = how.version || 1;
    if (!page.reused) console.log('machine ready', JSON.stringify(how));
    if (how.system) host.store.set('installed', system.file.url);
    if (how.safeMode) console.warn('the disk could not be used: nothing written now will stay');
    return page;
  }

  // Starts the machine, or finds it running.
  connect(ctx, fresh) { return this.machine(ctx.config, ctx.signal, fresh); }

  // The machine's connections to the phone's entry, for as long as the page lives.
  async servePhone(page) {
    for await (const id of await page.messages('phone', KEPT)) {
      this.join(page, id).catch(e => page.evaluate('fromPhone(arg)', { s: id, close: true }, KEPT).catch(() => {}));
    }
  }

  async join(page, id) {
    const [out, conn] = await Promise.all([page.messages('p' + id, KEPT), host.phone.connect()]);
    const down = (async () => {
      for await (const d of conn) if (!await page.evaluate('fromPhone(arg)', { s: id, d }, { timeout: 86400000, signal: null })) return;
      await page.evaluate('fromPhone(arg)', { s: id, end: true }, KEPT);
    })();
    // Never left half open: whoever waits for the rest would wait forever.
    down.catch(e => { console.warn('phone connection:', e.message); page.evaluate('fromPhone(arg)', { s: id, close: true }, KEPT).catch(() => {}); conn.close(); });
    try {
      for await (const m of out) {
        if (m.d) await conn.write(m.d);
        else if (m.end) await conn.end();
        else break;
      }
    } finally { await conn.close(); }
  }

  // What a command or a terminal gets, for the program in the machine.
  request(req, ctx) {
    const phone = ctx.phone, env = Object.assign({}, req.env, phone.env(ENTRY));
    const request = {
      env, chat: req.session,
      filesToken: phone.files.allowed ? phone.files.token : '', readOnly: phone.files.allowed ? phone.files.readOnly : [],
      webdavOnly: phone.files.allowed ? phone.files.webdavOnly || [] : [],
      commands: phone.commands.allowed ? phone.commands.names : [],
      networkToken: phone.network.allowed ? new URL(env.MINIS_PHONE_PROXY).password : ''
    };
    delete env.MINIS_PHONE_PROXY; // every connection goes that way by itself
    return request;
  }

  async *exec(req, ctx) {
    const page = await this.connect(ctx);
    if (ctx.signal.aborted) return;
    const request = Object.assign(this.request(req, ctx), { command: req.command });
    const id = host.uuid(), output = await page.messages(id);
    ctx.signal.addEventListener('abort', () => { page.evaluate('stop(arg)', id, KEPT).catch(() => {}); output.return(); });
    await page.evaluate('run(arg)', { id, request });
    for await (const m of output) {
      if (m.o !== undefined) yield { stdout: m.o, base64: true };
      else if (m.e !== undefined) yield { stderr: m.e, base64: true };
      else if (m.failed !== undefined) throw new Error(m.failed);
      else { yield { exit: m.x }; return; }
    }
  }

  // The computer's screen: bash on a terminal, until it is closed.
  async terminal(req, ctx) {
    const page = await this.connect(ctx);
    if (this.agent < 2) throw new Error('the emulator files are of an older version, without a terminal');
    const id = host.uuid(), output = await page.messages(id, { signal: ctx.signal });
    const request = Object.assign(this.request(req, ctx), { terminal: true, cols: req.cols, rows: req.rows });
    await page.evaluate('run(arg)', { id, request }, KEPT);
    return {
      async *[Symbol.asyncIterator]() {
        for await (const m of output) {
          if (m.o !== undefined || m.e !== undefined) yield { stdout: m.o !== undefined ? m.o : m.e, base64: true };
          else if (m.failed !== undefined) throw new Error(m.failed);
          else { yield { exit: m.x }; return; }
        }
      },
      write: d => page.evaluate('input(arg)', { id, d }, { timeout: 86400000, signal: null }),
      resize: (cols, rows) => page.evaluate('resize(arg)', { id, cols, rows }, KEPT),
      close: () => page.evaluate('stop(arg)', id, KEPT)
    };
  }

  // Every few seconds while the app shows a running command.
  async stats(ctx) {
    if (!this.page || !await this.page.alive()) return null;
    return this.page.evaluate('stats()', null, { timeout: 3000, signal: ctx.signal });
  }

  async describe(ctx) {
    const page = await this.connect(ctx, true);
    const id = host.uuid(), output = await page.messages(id);
    await page.evaluate('run(arg)', { id, request: { plain: true, command: '. /etc/os-release; echo "$PRETTY_NAME"; echo "$VERSION_ID"', env: {}, chat: 'setup' } });
    let text = '';
    for await (const m of output) {
      if (m.o !== undefined) text += host.base64.decode(m.o);
      else if (m.failed !== undefined) throw new Error(m.failed);
      else if (m.x !== undefined) break;
    }
    const [os, version] = text.split('\n');
    return { os, version };
  }
}
registerComputerProvider(MicroTermForMinis);
