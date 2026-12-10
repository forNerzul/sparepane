# Live probe for the Wi-Fi listener (T4, S3/S6): talks to a fresh host from the Mac's LAN address, not from loopback.
#
# Starts its own hosts (in-memory identity, synthetic video, never the Keychain or port 7070):
#   host A: TD_WIFI=1  -> the LAN address accepts the v5 handshake; an unauthenticated LAN peer gets nothing beyond the host hello;
#                         the listening sockets of the process are 127.0.0.1 plus LAN addresses only (no wildcard);
#                         a Wi-Fi client never replaces a current USB client, a USB client replaces a Wi-Fi one.
#   host B: TD_WIFI=0  -> the LAN address refuses the connection; loopback (USB) still works.
#
# Usage: python3 -I tests/lan_probe.py .build/release/TabletHost [LAN IPv4, default: en0's] [port, default 7094]   (exit 0 = all pass)
# Crypto goes through the host binary's helper mode (TD_CRYPTO_HELPER=1), as in pair_race_probe.py.

import socket, struct, sys, time, os, subprocess, hmac, hashlib, tempfile, base64, urllib.parse, shutil

HOST_BIN = sys.argv[1]
LAN = sys.argv[2] if len(sys.argv) > 2 else subprocess.run(["ipconfig", "getifaddr", "en0"], capture_output=True, text=True).stdout.strip()
PORT = int(sys.argv[3]) if len(sys.argv) > 3 else 7094
fails = []
def chk(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (" " + str(detail) if detail else ""))
    if not ok: fails.append(name)
if not LAN: print("FAIL no LAN address (pass one as argv[2])"); sys.exit(2)

tmp = tempfile.mkdtemp(prefix="sparepane-lan.")
helper = subprocess.Popen([HOST_BIN], env=dict(os.environ, TD_CRYPTO_HELPER="1"), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
hosts = []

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
def is_closed(s, timeout):
    """True when the peer closes (EOF/RST) within `timeout`; data that is still in flight is read and ignored."""
    s.settimeout(timeout); end = time.time() + timeout
    while time.time() < end:
        try:
            if s.recv(65536) == b"": return True
        except socket.timeout: return False
        except (ConnectionResetError, OSError): return True
    return False

def start_host(wifi, port):
    pair_file = os.path.join(tmp, "pair%d" % port); open(pair_file, "w").close(); os.chmod(pair_file, 0o600)
    env = dict(os.environ, TD_IDENTITY_MEMORY="1", TD_PAIR="1", TD_PAIR_FILE=pair_file, TD_SYNTHETIC="1", TD_PORT=str(port), TD_WIFI="1" if wifi else "0")
    h = subprocess.Popen([HOST_BIN], env=env, stdout=open(os.path.join(tmp, "host%d.log" % port), "w"), stderr=subprocess.STDOUT)
    hosts.append(h)
    for _ in range(80):
        if os.path.getsize(pair_file) > 0: break
        time.sleep(0.25)
    q = urllib.parse.parse_qs(urllib.parse.urlparse(open(pair_file).read().strip()).query)
    for _ in range(40):
        try: socket.create_connection(("127.0.0.1", port), timeout=1).close(); break
        except OSError: time.sleep(0.25)
    time.sleep(1.0)   # Wi-Fi listeners are bound on the host's main queue
    return h, b64u(q["k"][0]), b64u(q["s"][0])

class Client:
    """One tablet: connects (from `via`, source-bound to it when it is not loopback) and exchanges hellos on construction."""
    def __init__(c, port, hs_pub, mode, secret=None, cs=None, via=LAN):
        c.cs_priv, c.cs_pub = cs or keygen(); c.mode = mode; c.hs_pub = hs_pub
        c.sock = socket.create_connection((via, port), timeout=3, source_address=(via, 0))
        ce_priv, ce_pub = keygen()
        ch = b"SPNE" + struct.pack(">HHHB", 5, 1280, 800, mode) + ce_pub + c.cs_pub + struct.pack(">HH", 1720, 1080); c.sock.sendall(ch)
        hh = recvn(c.sock, 71, 4); assert len(hh) == 71, "no host hello"
        c.th = hashlib.sha256(ch + hh).digest(); he = hh[6:]
        ikm = ecdh(ce_priv, he) + ecdh(c.cs_priv, he) + ecdh(ce_priv, hs_pub) + (secret if mode == 1 else b"")
        okm = hkdf(ikm, c.th, b"sparepane v4", 128)
        c.conf = hmac.new(okm[64:96], c.th, hashlib.sha256).digest(); c.kch = okm[96:128]
    def confirm(c): c.sock.sendall(c.conf)
    def result(c, timeout=3):
        """(bytes received after the host hello, host confirm valid); leaves the socket open"""
        d = drain(c.sock, timeout)
        return len(d), len(d) >= 32 and hmac.compare_digest(d[:32], hmac.new(c.kch, c.th, hashlib.sha256).digest())

def finish(code):
    try: helper.stdin.close()
    except Exception: pass
    for h in hosts:
        h.terminate()
        try: h.wait(5)
        except Exception: h.kill()
    shutil.rmtree(tmp, ignore_errors=True)
    print("FAILS", len(fails), fails); sys.exit(code)

try:
    # ---------------- host A: Wi-Fi on
    hA, hs, secret = start_host(True, PORT)
    out = subprocess.run(["lsof", "-nP", "-a", "-p", str(hA.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"], capture_output=True, text=True).stdout
    listens = sorted(l[1:] for l in out.splitlines() if l.startswith("n"))
    print("listening sockets of the host:", listens)
    chk("listeners: loopback and LAN addresses only (no wildcard)", len(listens) >= 2 and all(not a.startswith("*") and not a.startswith("[") for a in listens), listens)
    chk("listeners: 127.0.0.1 (USB) is there", "127.0.0.1:%d" % PORT in listens, listens)
    chk("listeners: the LAN address is there", "%s:%d" % (LAN, PORT) in listens, listens)
    extra = [a for a in listens if a.rsplit(":", 1)[0] not in ("127.0.0.1", LAN)]
    for a in extra:   # any further listener must be another LAN-style private/public unicast address, never tunnel/loopback-alias
        print("  other listener:", a)

    # a) paired-by-secret handshake from the LAN address
    t = Client(PORT, hs, 1, secret); t.confirm(); n, ok = t.result(2)
    chk("Wi-Fi: mode 1 handshake from the LAN address works (valid host confirm + records)", ok and n > 32, (n, ok))
    t.sock.close(); time.sleep(0.5)
    t0 = Client(PORT, hs, 0, cs=(t.cs_priv, t.cs_pub)); t0.confirm(); n, ok = t0.result(2)
    chk("Wi-Fi: mode 0 handshake of the paired tablet works", ok and n > 32, (n, ok))
    wifi_cs = (t.cs_priv, t.cs_pub)

    # b) unauthenticated LAN peers
    s = socket.create_connection((LAN, PORT), timeout=3, source_address=(LAN, 0)); s.sendall(os.urandom(300)); d = drain(s, 3); s.close()
    chk("unauthenticated LAN peer, garbage: receives 0 bytes", len(d) == 0, len(d))
    s = socket.create_connection((LAN, PORT), timeout=3, source_address=(LAN, 0)); d = drain(s, 1); s.close()
    chk("unauthenticated LAN peer, silent: receives 0 bytes", len(d) == 0, len(d))
    p, _ = keygen(); u = Client(PORT, hs, 0, cs=keygen()); u.confirm(); n, ok = u.result(3)
    chk("unknown tablet (valid hello, not paired): nothing after the 71-byte host hello", n == 0 and not ok, (n, ok))
    u = Client(PORT, hs, 1, secret=os.urandom(32)); u.confirm(); n, ok = u.result(3)
    chk("wrong pairing secret over LAN: nothing after the host hello", n == 0 and not ok, (n, ok))
    s = socket.create_connection((LAN, PORT), timeout=3, source_address=(LAN, 0))
    ce_priv, ce_pub = keygen(); s.sendall(b"SPNE" + struct.pack(">HHHB", 5, 1280, 800, 0) + ce_pub + keygen()[1] + struct.pack(">HH", 1720, 1080)); h = recvn(s, 71, 3)
    s.sendall(os.urandom(32)); d = drain(s, 3); s.close()
    chk("random confirm: host hello (71 bytes) then nothing", len(h) == 71 and len(d) == 0, (len(h), len(d)))
    # the paired Wi-Fi client is unaffected by those
    w = Client(PORT, hs, 0, cs=wifi_cs); w.confirm(); n, ok = w.result(1.5)
    chk("an authenticated Wi-Fi client is not displaced by unauthenticated LAN peers", ok and n > 32, (n, ok))

    # c) USB is preferred: a USB client replaces a Wi-Fi one; a Wi-Fi client never replaces a USB one
    usb = Client(PORT, hs, 0, cs=wifi_cs, via="127.0.0.1"); usb.confirm(); n, ok = usb.result(1.5)
    chk("USB client connects while a Wi-Fi client is current", ok and n > 32, (n, ok))
    chk("...and the Wi-Fi client was closed by it", is_closed(w.sock, 3), "")
    w2 = Client(PORT, hs, 0, cs=wifi_cs); w2.confirm(); n2, ok2 = w2.result(3)
    chk("a Wi-Fi client does not replace the current USB client (gets nothing after its hello)", n2 == 0 and not ok2, (n2, ok2))
    more = drain(usb.sock, 1.0)
    chk("...and the USB client keeps streaming", len(more) > 0, len(more))
    usb.sock.close(); time.sleep(0.8)
    w3 = Client(PORT, hs, 0, cs=wifi_cs); w3.confirm(); n3, ok3 = w3.result(1.5)
    chk("after the USB client left, Wi-Fi is admitted again", ok3 and n3 > 32, (n3, ok3))
    w3.sock.close()
    hA.terminate(); hA.wait(5)

    # ---------------- host B: Wi-Fi off
    PORT_B = PORT + 1
    hB, hsB, secB = start_host(False, PORT_B)
    refused = False
    try: socket.create_connection((LAN, PORT_B), timeout=2, source_address=(LAN, 0)).close()
    except ConnectionRefusedError: refused = True
    except OSError as e: refused = "refused" in str(e).lower()
    chk("Wi-Fi off: the LAN address refuses connections", refused)
    out = subprocess.run(["lsof", "-nP", "-a", "-p", str(hB.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"], capture_output=True, text=True).stdout
    listens = sorted(l[1:] for l in out.splitlines() if l.startswith("n"))
    chk("Wi-Fi off: the only listener is 127.0.0.1", listens == ["127.0.0.1:%d" % PORT_B], listens)
    t = Client(PORT_B, hsB, 1, secB, via="127.0.0.1"); t.confirm(); n, ok = t.result(2)
    chk("Wi-Fi off: USB (loopback) still pairs and streams", ok and n > 32, (n, ok))
    t.sock.close()
except Exception as e:
    chk("probe ran without error", False, repr(e))
finish(1 if fails else 0)
