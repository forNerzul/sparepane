# Live regression probe: two clients race on ONE pairing secret (protocol v4, S5: the host confirm is written only after the
# pairing commit, i.e. secret burned and client key stored). Starts its own fresh host (in-memory identity, synthetic video), so
# nothing touches the Keychain or port 7070.
#
# Usage: python3 -I tests/pair_race_probe.py .build/release/TabletHost [port, default 7092]      (exit 0 = all checks pass)
# Crypto goes through the host binary's helper mode (TD_CRYPTO_HELPER=1), as in server_probe.py.

import socket, struct, sys, time, os, subprocess, hmac, hashlib, tempfile, base64, urllib.parse, shutil
HOST_BIN = sys.argv[1]; PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 7092
fails = []
def chk(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (" " + str(detail) if detail else ""))
    if not ok: fails.append(name)

tmp = tempfile.mkdtemp(prefix="sparepane-race.")
pair_file = os.path.join(tmp, "pair")
open(pair_file, "w").close(); os.chmod(pair_file, 0o600)
host = subprocess.Popen([HOST_BIN], env=dict(os.environ, TD_IDENTITY_MEMORY="1", TD_PAIR="1", TD_PAIR_FILE=pair_file, TD_SYNTHETIC="1", TD_PORT=str(PORT)),
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
helper = subprocess.Popen([HOST_BIN], env=dict(os.environ, TD_CRYPTO_HELPER="1"), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
def finish(code):
    try: helper.stdin.close()
    except Exception: pass
    host.terminate()
    try: host.wait(5)
    except Exception: host.kill()
    shutil.rmtree(tmp, ignore_errors=True)
    print("FAILS", len(fails), fails); sys.exit(code)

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
def b64u(s): return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
def recvn(s, n, timeout):
    s.settimeout(timeout); b = b""
    while len(b) < n:
        try: c = s.recv(n - len(b))
        except (socket.timeout, ConnectionResetError): return b
        if not c: return b
        b += c
    return b
def drain(s, timeout):
    s.settimeout(timeout); data = b""; end = time.time() + timeout
    while time.time() < end:
        try:
            c = s.recv(65536)
            if not c: break
            data += c
        except (socket.timeout, ConnectionResetError): break
    return data

for _ in range(80):
    if os.path.getsize(pair_file) > 0: break
    time.sleep(0.25)
if os.path.getsize(pair_file) == 0: chk("host started and wrote the pairing URI", False); finish(1)
q = urllib.parse.parse_qs(urllib.parse.urlparse(open(pair_file).read().strip()).query)
HS_PUB = b64u(q["k"][0]); SECRET = b64u(q["s"][0])
for _ in range(40):
    try: socket.create_connection(("127.0.0.1", PORT), timeout=1).close(); break
    except OSError: time.sleep(0.25)

class Client:
    """One tablet: connects and exchanges hellos on construction; send_confirm() / read() finish the handshake."""
    def __init__(c, mode, secret=None, cs=None):
        c.cs_priv, c.cs_pub = cs or keygen(); c.mode = mode
        c.sock = socket.create_connection(("127.0.0.1", PORT), timeout=3)
        ce_priv, ce_pub = keygen()
        ch = b"SPNE" + struct.pack(">HHHB", 5, 1280, 800, mode) + ce_pub + c.cs_pub + struct.pack(">HH", 1720, 1080); c.sock.sendall(ch)
        hh = recvn(c.sock, 71, 4); assert len(hh) == 71, "no host hello"
        c.th = hashlib.sha256(ch + hh).digest(); he = hh[6:]
        ikm = ecdh(ce_priv, he) + ecdh(c.cs_priv, he) + ecdh(ce_priv, HS_PUB) + (secret if mode == 1 else b"")
        okm = hkdf(ikm, c.th, b"sparepane v4", 128)
        c.conf = hmac.new(okm[64:96], c.th, hashlib.sha256).digest(); c.kch = okm[96:128]
    def send_confirm(c): c.sock.sendall(c.conf)
    def read(c, timeout=3):
        """(total bytes received, host confirm valid, bytes after the confirm)"""
        d = drain(c.sock, timeout); c.sock.close()
        okc = len(d) >= 32 and hmac.compare_digest(d[:32], hmac.new(c.kch, c.th, hashlib.sha256).digest())
        return len(d), okc, max(0, len(d) - 32) if okc else len(d)

try:
    a, b = Client(1, SECRET), Client(1, SECRET)
    a.send_confirm(); b.send_confirm()          # both confirms in flight before either is answered
    ra, rb = a.read(), b.read()
    winners = [x for x in (ra, rb) if x[1]]
    chk("race: exactly one of the two clients receives a valid host confirm", len(winners) == 1, (ra, rb))
    losers = [x for x in (ra, rb) if not x[1]]
    chk("race: the loser receives 0 bytes", len(losers) == 1 and losers[0][0] == 0, (ra, rb))
    chk("race: exactly one client receives records (host hello) after its confirm", len(winners) == 1 and winners[0][2] > 0, (ra, rb))
    win, lose = (a, b) if ra[1] else (b, a)
    time.sleep(0.3)
    w0 = Client(0, cs=(win.cs_priv, win.cs_pub)); w0.send_confirm(); rw = w0.read(2)
    chk("mode 0 afterwards: the winner is accepted", rw[1] and rw[2] > 0, rw)
    l0 = Client(0, cs=(lose.cs_priv, lose.cs_pub)); l0.send_confirm(); rl = l0.read(4)
    chk("mode 0 afterwards: the loser is rejected (0 bytes after its hello)", rl[0] == 0, rl)
    s2 = Client(1, SECRET, cs=keygen()); s2.send_confirm(); r2 = s2.read(4)
    chk("burned secret cannot pair a third client", r2[0] == 0, r2)
except Exception as e:
    chk("probe ran without error", False, repr(e))
finish(1 if fails else 0)
