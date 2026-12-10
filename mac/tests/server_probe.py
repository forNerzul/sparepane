# Live regression probe for the host server, protocol v4 (S5/S6; review findings R3-001, R3-002, R4-002 still apply).
#
# The python `cryptography` package is not available, so P-256 ECDH and AES-GCM go through the host binary's own helper mode
# (TD_CRYPTO_HELPER=1, stdin/stdout, see CryptoHelper.swift); SHA-256, HMAC and HKDF are Python standard library (an independent
# implementation of the key schedule). No pip dependencies.
#
# Usage:
#   TD_IDENTITY_MEMORY=1 TD_PAIR=1 TD_PAIR_FILE=<file> TD_SYNTHETIC=1 TD_PORT=<port> .build/release/TabletHost &
#   python3 -I tests/server_probe.py <port> <host pid> .build/release/TabletHost <file>      (exit 0 = all checks pass)
# TD_IDENTITY_MEMORY keeps the host identity and paired list in memory so the probe never touches the real Keychain.

import socket, struct, sys, time, os, subprocess, hmac, hashlib
PORT = int(sys.argv[1]); PID = int(sys.argv[2]); HOST_BIN = sys.argv[3]; PAIR_FILE = sys.argv[4]
fails = []
def chk(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (" " + str(detail) if detail else ""))
    if not ok: fails.append(name)
def alive():
    try: os.kill(PID, 0); return True
    except OSError: return False

# ---------- crypto glue
helper = subprocess.Popen([HOST_BIN], env=dict(os.environ, TD_CRYPTO_HELPER="1"), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
def hcall(line):
    helper.stdin.write(line + "\n"); helper.stdin.flush(); r = helper.stdout.readline().strip()
    if r == "ERR" or not r: raise ValueError("helper: " + line.split()[0])
    return r
def keygen(): a, b = hcall("keygen").split(); return bytes.fromhex(a), bytes.fromhex(b)
def ecdh(priv, pub): return bytes.fromhex(hcall("ecdh %s %s" % (priv.hex(), pub.hex())))
def hkdf(ikm, salt, info, n):
    prk = hmac.new(salt, ikm, hashlib.sha256).digest(); out = t = b""; i = 1
    while len(out) < n: t = hmac.new(prk, t + info + bytes([i]), hashlib.sha256).digest(); out += t; i += 1
    return out[:n]

import re, base64, urllib.parse
uri = open(PAIR_FILE).read().strip()
q = urllib.parse.parse_qs(urllib.parse.urlparse(uri).query)
def b64u(s): return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
HS_PUB = b64u(q["k"][0]); SECRET = b64u(q["s"][0])
assert uri.startswith("sparepane://pair?v=4&h=127.0.0.1&p=%d&" % PORT) and len(HS_PUB) == 65 and len(SECRET) == 32
CS_PRIV, CS_PUB = keygen()   # the probe's tablet identity

class Sess:
    def __init__(s, sock, k_c2h, k_h2c): s.sock = sock; s.kc = k_c2h; s.kh = k_h2c; s.sc = 0; s.rc = 0
    def send_record(s, plain, tamper=False, skip=0):
        s.sc += skip
        ct = bytes.fromhex(hcall("seal %s %s %s" % (s.kc.hex(), (b"C2H\0" + struct.pack(">Q", s.sc)).hex(), plain.hex()))); s.sc += 1
        if tamper: ct = bytes([ct[0] ^ 1]) + ct[1:]
        s.sock.sendall(struct.pack(">I", len(ct)) + ct)
    def recv_record(s, timeout=3):
        h = recvn(s.sock, 4, timeout)
        if len(h) < 4: return None
        n = struct.unpack(">I", h)[0]
        if n > (16 << 20) + 16 or n < 17: return b"BAD"
        ct = recvn(s.sock, n, timeout)
        if len(ct) < n: return None
        try: p = bytes.fromhex(hcall("open %s %s %s" % (s.kh.hex(), (b"H2C\0" + struct.pack(">Q", s.rc)).hex(), ct.hex())))
        except ValueError: return b"BAD"
        s.rc += 1; return p
    def close(s): s.sock.close()

def conn():
    return socket.create_connection(("127.0.0.1", PORT), timeout=3)
def recvn(s, n, timeout=3):
    s.settimeout(timeout); b = b""
    while len(b) < n:
        try: c = s.recv(n - len(b))
        except (socket.timeout, ConnectionResetError): return b
        if not c: return b
        b += c
    return b
def client_hello(mode, ce_pub, cs_pub, ver=5, w=1280, h=800, mm=(1720, 1080)): return b"SPNE" + struct.pack(">HHHB", ver, w, h, mode) + ce_pub + cs_pub + struct.pack(">HH", *mm)

def handshake(s, mode=0, cs=None, secret=None, hs_pub=None, confirm_tweak=None, send_confirm=True, delay=0):
    """Runs the client side. Returns (Sess|None, stage) where stage says how far it got: 'ok', 'no-host-hello', 'no-host-confirm'."""
    cs_priv, cs_pub = cs or (CS_PRIV, CS_PUB)
    ce_priv, ce_pub = keygen()
    ch = client_hello(mode, ce_pub, cs_pub); s.sendall(ch)
    hh = recvn(s, 71, 4)
    if len(hh) != 71 or hh[:6] != b"SPNE\x00\x05": return None, "no-host-hello"
    th = hashlib.sha256(ch + hh).digest(); he = hh[6:]
    ikm = ecdh(ce_priv, he) + ecdh(cs_priv, he) + ecdh(ce_priv, hs_pub or HS_PUB) + (secret if mode == 1 else b"")
    okm = hkdf(ikm, th, b"sparepane v4", 128)
    conf = hmac.new(okm[64:96], th, hashlib.sha256).digest()
    if confirm_tweak: conf = confirm_tweak(conf)
    if not send_confirm: return None, "held"
    if delay: time.sleep(delay)
    try: s.sendall(conf)
    except OSError: return None, "closed-before-confirm"
    hc = recvn(s, 32, 4)
    if len(hc) != 32: return None, "no-host-confirm"
    if not hmac.compare_digest(hc, hmac.new(okm[96:128], th, hashlib.sha256).digest()): return None, "bad-host-confirm"
    return Sess(s, okm[:32], okm[32:64]), "ok"

def good():
    s = conn(); sess, stage = handshake(s)
    if not sess: return s, False
    h = sess.recv_record()
    ok = h is not None and len(h) == 10 and h[:4] == b"TDSP" and struct.unpack(">HHH", h[4:10]) == (3, 1280, 800)
    sess.send_record(b"\x0b")
    return sess, ok

order = []
def read_packets(sess, dur):
    end = time.time() + dur; n = {1: 0, 2: 0, 3: 0, 4: 0}; key = 0; order.clear()
    while time.time() < end:
        p = sess.recv_record(max(0.05, end - time.time() + 1))
        if p is None: return n, key, "eof"
        if p == b"BAD" or not p: return n, key, "bad"
        t = p[0]; order.append(t)
        if t in (1, 2):
            if len(p) < 14: return n, key, "bad"
            f, pts, ln = struct.unpack(">BQI", p[1:14])
            if ln != len(p) - 14: return n, key, "bad"
            key += (t == 2 and f & 1)
        elif t == 3:
            if len(p) != 6 or p[1] > 1: return n, key, "bad"
        elif t == 4:
            if len(p) < 13: return n, key, "bad"
            w, h, hx, hy, ln = struct.unpack(">HHHHI", p[1:13])
            if not (0 < w <= 256 and 0 < h <= 256 and hx < w and hy < h and ln == w * h * 4 and len(p) == 13 + ln): return n, key, "bad"
        else: return n, key, "bad"
        n[t] += 1
    return n, key, "ok"

def drain(s, timeout=4):
    """Reads until EOF. Returns (bytes received, reached EOF)."""
    s.settimeout(timeout); data = b""; end = time.time() + timeout
    while time.time() < end:
        try:
            c = s.recv(65536)
            if not c: return data, True
            data += c
        except ConnectionResetError: return data, True
        except socket.timeout: return data, False
    return data, False
def expect_eof(s, timeout=3): return drain(s, timeout)[1]
def rst_close(s):
    s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)); s.close()
def raw(x): return x.sock if isinstance(x, Sess) else x

# ---------- Phase P: pairing (mode 1) with the single-use secret
rs = conn(); r_sess, stage = handshake(rs, mode=1, secret=SECRET)
chk("P: pairing handshake with the URI secret succeeds", r_sess is not None, stage)
h = r_sess.recv_record() if r_sess else None
chk("P: first record after pairing is the v3 stream-size hello 1280x800", h is not None and h[:4] == b"TDSP" and struct.unpack(">HHH", h[4:10]) == (3, 1280, 800), h)
if r_sess: r_sess.close()
s2 = conn(); sess2, stage = handshake(s2, mode=1, secret=SECRET, cs=keygen())
chk("P: the same secret cannot pair a second tablet (burned)", sess2 is None, stage)
d, eof = drain(s2, 3); chk("P: ...and the host sends nothing more and closes", d == b"" and eof, d[:8])
s2.close()
s3 = conn(); sess3, stage = handshake(s3, mode=1, secret=os.urandom(32), cs=keygen())
chk("P: wrong pairing secret rejected", sess3 is None, stage); s3.close()

# ---------- Phase A
c, ok = good(); chk("A: paired client authenticates; host hello v3 1280x800 inside the first record", ok)
n, key, st = read_packets(c, 1.5); chk("A: frames flow (config first, keyframe)", n[1] >= 1 and n[2] >= 30 and key >= 1 and st == "ok", (n, key, st))
chk("A: cursor image then position right after the hello, before any video", order[:2] == [4, 3], order[:6])
chk("A: cursor packets well formed (image + position seen)", n[3] >= 1 and n[4] >= 1, n)
cur = c
# a raw capture of a record stream must not contain the plaintext markers (records are encrypted)
# ---------- Phase B: 50 replacements, 20 bad peers interleaved, some RST closes
bad_kinds = ["silent", "badconfirm", "garbage", "rst", "halfhello", "v3hello", "unknown", "wrongsecret"]
bads = []; repl_ok = 0; old_eof = 0; rst_clients = 0
for i in range(50):
    if i % 5 == 2 and len(bads) < 20:
        for k in range(2 if len(bads) < 19 else 1):
            kind = bad_kinds[len(bads) % len(bad_kinds)]; b = conn(); info = None
            if kind == "badconfirm": info = handshake(b, mode=0, confirm_tweak=lambda c: bytes([c[0] ^ 1]) + c[1:])[1]
            elif kind == "garbage": b.sendall(os.urandom(145))
            elif kind == "rst": b.sendall(client_hello(0, keygen()[1], CS_PUB)[:50]); rst_close(b); b = None
            elif kind == "halfhello": b.sendall(client_hello(0, keygen()[1], CS_PUB)[:100])
            elif kind == "v3hello": b.sendall(b"TDSP" + struct.pack(">HHHB", 3, 1280, 800, 32) + b"x" * 32)
            elif kind == "unknown": info = handshake(b, mode=0, cs=keygen())[1]       # crypto-valid but not paired
            elif kind == "wrongsecret": info = handshake(b, mode=1, secret=os.urandom(32), cs=keygen())[1]
            bads.append((kind, b))
    nc, ok = good()
    if ok: repl_ok += 1
    if expect_eof(raw(cur), 3): old_eof += 1
    raw(cur).close()
    if i % 10 == 9:
        r, ok2 = good(); time.sleep(0.05); rst_close(raw(r)); rst_clients += 1
        expect_eof(raw(nc), 3); raw(nc).close()
        nc, ok = good()
    cur = nc
    read_packets(cur, 0.03)
chk("B: 50 good replacements got the host hello record", repl_ok == 50, repl_ok)
chk("B: every replaced client got EOF (shutdown by host)", old_eof == 50, old_eof)
chk("B: host alive after replacements + RST clients", alive(), rst_clients)
n, key, st = read_packets(cur, 1.5); chk("B: current client still receives frames", n[2] >= 30 and st == "ok", (n, key, st))
res = []
for kind, b in bads:
    if b is None: res.append((kind, True)); continue
    d, eof = drain(b, 4.5)
    # a peer that never authenticated receives nothing at all (silent/garbage/half/v3) or at most the 71-byte host hello
    res.append((kind, eof and (d == b"" or (len(d) == 0))))
    b.close()
chk("B: 20 bad peers never got a record or host confirm (closed)", len(bads) == 20 and all(r for _, r in res), res)
n, key, st = read_packets(cur, 1.0); chk("B: current client undisturbed by bad peers (incl. crypto-valid unpaired ones)", n[2] >= 20 and st == "ok", (n, key, st))

# ---------- Phase E: what an unauthenticated peer can receive
def before_auth(name, fn, expect_host_hello, wait=4.5):
    b = conn(); fn(b); d, eof = drain(b, wait); b.close()
    allowed = (d == b"") if not expect_host_hello else (d == b"" or (len(d) == 71 and d[:6] == b"SPNE\x00\x05"))
    chk("E: nothing beyond %s before auth: %s" % ("the host hello" if expect_host_hello else "silence", name), allowed and eof, (len(d), eof))
before_auth("silent peer", lambda b: None, False)
before_auth("half hello", lambda b: b.sendall(client_hello(0, keygen()[1], CS_PUB)[:100]), False)
before_auth("garbage 145 bytes", lambda b: b.sendall(os.urandom(145)), False)
before_auth("v3 hello (old client)", lambda b: b.sendall(b"TDSP" + struct.pack(">HHHB", 3, 1280, 800, 4) + b"tokn"), False)
before_auth("v4 magic with version 3", lambda b: b.sendall(client_hello(0, keygen()[1], CS_PUB, ver=3)), False)
before_auth("mode 2", lambda b: b.sendall(client_hello(2, keygen()[1], CS_PUB)), False)
before_auth("point not on the curve", lambda b: b.sendall(b"SPNE" + struct.pack(">HHHB", 5, 1280, 800, 0) + b"\x04" + os.urandom(64) + CS_PUB + struct.pack(">HH", 1720, 1080)), False)
before_auth("valid hello, no confirm", lambda b: b.sendall(client_hello(0, keygen()[1], CS_PUB)), True)
before_auth("valid hello, zero confirm", lambda b: (b.sendall(client_hello(0, keygen()[1], CS_PUB)), recvn(b, 71, 3), b.sendall(bytes(32))), True)
before_auth("unpaired client in mode 0", lambda b: handshake(b, mode=0, cs=keygen()), True)
before_auth("paired key presented without its private key", lambda b: handshake(b, mode=0, cs=(keygen()[0], CS_PUB)), True)
before_auth("mode 1 with a wrong secret", lambda b: handshake(b, mode=1, secret=os.urandom(32), cs=keygen()), True)
before_auth("mode 1 with the burned secret", lambda b: handshake(b, mode=1, secret=SECRET, cs=keygen()), True)
before_auth("client that pinned a different host key", lambda b: handshake(b, mode=0, hs_pub=keygen()[1]), True)
# drip hello: one byte at a time must not extend the 3 s hello deadline (closed by ~3.5 s, nothing received)
bd = conn(); t0 = time.time(); got = b""; closed_at = None; hello_bytes = client_hello(0, keygen()[1], CS_PUB)
for i in range(145):
    try: bd.sendall(hello_bytes[i:i + 1])
    except OSError: closed_at = time.time() - t0; break
    bd.settimeout(0.3)
    try:
        c = bd.recv(4096)
        if not c: closed_at = time.time() - t0; break
        got += c
    except socket.timeout: pass
    except ConnectionResetError: closed_at = time.time() - t0; break
    if time.time() - t0 > 6: break
bd.close()
chk("E: drip-fed hello is closed by ~3.5 s and nothing is received", closed_at is not None and closed_at < 3.8 and got == b"", (closed_at, len(got)))
# late confirm: a valid handshake whose confirm arrives after the 3 s deadline gets 0 bytes (no host confirm)
bl = conn(); t0 = time.time(); sess_l, stage_l = handshake(bl, mode=0, delay=3.5); dl, eofl = drain(bl, 1); bl.close()
chk("E: confirm sent after 3.5 s gets 0 bytes (no host confirm)", sess_l is None and stage_l in ("no-host-confirm", "closed-before-confirm") and dl == b"", (stage_l, len(dl)))
# replay of a recorded valid client hello + confirm on a new connection
b1 = conn(); ch = client_hello(0, keygen()[1], CS_PUB)
# (a recorded exchange: the host's fresh ephemeral key changes th, so the old confirm must fail)
ce_priv, ce_pub = keygen(); ch = client_hello(0, ce_pub, CS_PUB); b1.sendall(ch); hh = recvn(b1, 71, 4)
th = hashlib.sha256(ch + hh).digest()
okm = hkdf(ecdh(ce_priv, hh[6:]) + ecdh(CS_PRIV, hh[6:]) + ecdh(ce_priv, HS_PUB), th, b"sparepane v4", 128)
recorded_confirm = hmac.new(okm[64:96], th, hashlib.sha256).digest(); b1.close()
b2 = conn(); b2.sendall(ch); hh2 = recvn(b2, 71, 4); b2.sendall(recorded_confirm); d, eof = drain(b2, 4); b2.close()
chk("E: replayed hello + confirm (fresh host ephemeral) rejected, nothing sent", len(hh2) == 71 and hh2 != hh and d == b"" and eof, (len(d), eof))
n, key, st = read_packets(cur, 1.0); chk("E: current client undisturbed", n[2] >= 20 and st == "ok", (n, key, st))

# ---------- Phase F: record layer abuse by an authenticated client drops only that client
def abuse(name, fn):
    global cur
    t, ok = good(); expect_eof(raw(cur), 3); raw(cur).close(); cur = t
    fn(t); chk("F: " + name + ": client dropped", expect_eof(raw(t), 3)); t.close()
    chk("F: host alive after " + name, alive())
    cur, ok = good()
abuse("tampered record", lambda t: t.send_record(b"\x0b", tamper=True))
abuse("counter gap", lambda t: t.send_record(b"\x0b", skip=1))
abuse("replayed counter", lambda t: (t.send_record(b"\x0b"), setattr(t, "sc", t.sc - 1), t.send_record(b"\x0b")))
abuse("oversized record length", lambda t: t.sock.sendall(struct.pack(">I", 1 << 20) + b"\0" * 64))
abuse("zero-length record", lambda t: t.sock.sendall(struct.pack(">I", 0)))
abuse("unknown packet type", lambda t: t.send_record(b"\x63"))
abuse("malformed touch packet", lambda t: t.send_record(bytes([10, 0, 0, 1, 0])))
abuse("plaintext (unencrypted) v3 touch bytes", lambda t: t.sock.sendall(bytes([10, 0, 0, 1, 0, 1, 0, 2])))
n, key, st = read_packets(cur, 1.0); chk("F: fresh client streams after the abuse", n[2] >= 20 and st == "ok", (n, key, st))

# ---------- Phase C: eviction: 12 silent peers then a good client must get in fast
sil = [conn() for _ in range(12)]; time.sleep(0.2)
t0 = time.time(); nc, ok = good(); dt = time.time() - t0
chk("C: good client admitted past 12 silent peers", ok and dt < 1.0, round(dt, 3))
chk("C: previous client shut down", expect_eof(raw(cur), 3)); raw(cur).close(); cur = nc
evicted = sum(1 for x in sil if drain(x, 0.5) == (b"", True))
chk("C: oldest silent peers evicted (>=4 closed quickly)", evicted >= 4, evicted)
for x in sil: x.close()
n, key, st = read_packets(cur, 1.0); chk("C: frames flow", n[2] >= 20 and st == "ok", (n, key, st))
# ---------- Phase D: RST storm of authenticated clients while frames flow
for i in range(20):
    r, ok = good(); read_packets(r, 0.02); rst_close(raw(r))
time.sleep(0.5)
chk("D: host alive after 20 authenticated RST closes mid-stream", alive())
f, ok = good(); n, key, st = read_packets(f, 1.5); chk("D: final client streams", ok and n[2] >= 30 and st == "ok", (n, key, st))
f.close(); time.sleep(0.5)
helper.stdin.close()
print("FAILS", len(fails), fails)
sys.exit(1 if fails else 0)
