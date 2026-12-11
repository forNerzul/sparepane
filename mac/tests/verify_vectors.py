# Independent check of docs/protocol-v4-vectors.json (S5): recomputes every value with pure-Python P-256, HKDF, HMAC and AES-256-GCM
# (no third-party packages, no CryptoKit), so the vectors are not merely the host agreeing with itself.
# Usage: python3 -I mac/tests/verify_vectors.py docs/protocol-v4-vectors.json   (exit 0 = all match)
import hashlib, hmac, json, struct, sys

P = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff
A = P - 3
B = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b
N = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551
G = (0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296, 0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5)

def add(p, q):
    if p is None: return q
    if q is None: return p
    if p[0] == q[0] and (p[1] + q[1]) % P == 0: return None
    l = (3 * p[0] * p[0] + A) * pow(2 * p[1], -1, P) % P if p == q else (q[1] - p[1]) * pow(q[0] - p[0], -1, P) % P
    x = (l * l - p[0] - q[0]) % P
    return (x, (l * (p[0] - x) - p[1]) % P)

def mul(k, pt):
    r = None
    while k:
        if k & 1: r = add(r, pt)
        pt = add(pt, pt); k >>= 1
    return r

def pub(priv): x, y = mul(int.from_bytes(priv, "big"), G); return b"\x04" + x.to_bytes(32, "big") + y.to_bytes(32, "big")
def ecdh(priv, pb):
    assert pb[0] == 4; x, y = int.from_bytes(pb[1:33], "big"), int.from_bytes(pb[33:], "big")
    assert (y * y - (x ** 3 + A * x + B)) % P == 0
    return mul(int.from_bytes(priv, "big"), (x, y))[0].to_bytes(32, "big")

def hkdf(ikm, salt, info, n):
    prk = hmac.new(salt, ikm, hashlib.sha256).digest(); out = t = b""; i = 1
    while len(out) < n: t = hmac.new(prk, t + info + bytes([i]), hashlib.sha256).digest(); out += t; i += 1
    return out[:n]

# --- AES-256 + GCM (textbook, slow, test only)
def _sbox():
    s = [0] * 256; p = q = 1
    while True:
        p = p ^ ((p << 1) & 0xff) ^ (0x1b if p & 0x80 else 0)
        q ^= q << 1; q ^= q << 2; q ^= q << 4; q &= 0xff
        if q & 0x80: q ^= 0x09
        x = q ^ (q << 1 | q >> 7) & 0xff ^ (q << 2 | q >> 6) & 0xff ^ (q << 3 | q >> 5) & 0xff ^ (q << 4 | q >> 4) & 0xff
        s[p] = (x ^ 0x63) & 0xff
        if p == 1: break
    s[0] = 0x63; return s
SB = _sbox()
def xt(a): return ((a << 1) ^ 0x1b) & 0xff if a & 0x80 else a << 1
def expand(key):
    w = [list(key[i:i + 4]) for i in range(0, 32, 4)]; rc = 1
    for i in range(8, 60):
        t = list(w[i - 1])
        if i % 8 == 0: t = [SB[t[1]] ^ rc, SB[t[2]], SB[t[3]], SB[t[0]]]; rc = xt(rc)
        elif i % 8 == 4: t = [SB[b] for b in t]
        w.append([a ^ b for a, b in zip(w[i - 8], t)])
    return [sum(w[4 * r:4 * r + 4], []) for r in range(15)]
def aes_block(rk, blk):
    s = [a ^ b for a, b in zip(blk, rk[0])]
    for r in range(1, 15):
        s = [SB[b] for b in s]
        s = [s[(i + 4 * (i % 4)) % 16] for i in range(16)]  # ShiftRows (column-major)
        if r < 14:
            o = []
            for c in range(4):
                a = s[4 * c:4 * c + 4]; t = a[0] ^ a[1] ^ a[2] ^ a[3]
                o += [a[i] ^ t ^ xt(a[i] ^ a[(i + 1) % 4]) for i in range(4)]
            s = o
        s = [a ^ b for a, b in zip(s, rk[r])]
    return bytes(s)
def gmul(x, y):
    z = 0
    for i in range(128):
        if (y >> (127 - i)) & 1: z ^= x
        x = (x >> 1) ^ (0xe1 << 120) if x & 1 else x >> 1
    return z
def gcm_seal(key, nonce12, plain):
    rk = expand(key); H = int.from_bytes(aes_block(rk, bytes(16)), "big")
    j0 = nonce12 + b"\x00\x00\x00\x01"; ct = b""
    for i in range(0, len(plain), 16):
        ctr = nonce12 + struct.pack(">I", 2 + i // 16); ks = aes_block(rk, ctr)
        ct += bytes(a ^ b for a, b in zip(plain[i:i + 16], ks))
    y = 0
    for blk in [ct[i:i + 16].ljust(16, b"\0") for i in range(0, len(ct), 16)] + [struct.pack(">QQ", 0, len(ct) * 8)]:
        y = gmul(y ^ int.from_bytes(blk, "big"), H)
    tag = (y ^ int.from_bytes(aes_block(rk, j0), "big")).to_bytes(16, "big")
    return ct + tag

def main(path):
    v = json.load(open(path)); fails = 0
    def chk(name, got, want):
        nonlocal fails
        ok = got == want; fails += not ok; print(("PASS " if ok else "FAIL ") + name + ("" if ok else f"\n  got  {got}\n  want {want}"))
    k = {n: bytes.fromhex(h) for n, h in v["keys"].items()}
    for n in ("ce", "cs", "he", "hs"): chk(f"{n} public key from private", pub(k[n + "_priv"]).hex(), k[n + "_pub"].hex())
    for c in v["cases"]:
        nm = c["name"]
        ch = b"SPNE" + struct.pack(">HHHB", v["version"], v["width"], v["height"], c["mode"]) + k["ce_pub"] + k["cs_pub"] + struct.pack(">HH", v["width_mm10"], v["height_mm10"])
        hh = b"SPNE" + struct.pack(">H", v["version"]) + k["he_pub"]
        chk(nm + ": client hello", c["client_hello"], ch.hex()); chk(nm + ": host hello", c["host_hello"], hh.hex())
        th = hashlib.sha256(ch + hh).digest(); chk(nm + ": th", c["th"], th.hex())
        e = [ecdh(k["ce_priv"], k["he_pub"]), ecdh(k["cs_priv"], k["he_pub"]), ecdh(k["ce_priv"], k["hs_pub"])]
        assert e == [ecdh(k["he_priv"], k["ce_pub"]), ecdh(k["he_priv"], k["cs_pub"]), ecdh(k["hs_priv"], k["ce_pub"])]  # both sides agree
        ikm = b"".join(e) + (bytes.fromhex(c["pairing_secret"]) if c["mode"] == 1 else b"")
        chk(nm + ": ikm", c["ikm"], ikm.hex())
        okm = hkdf(ikm, th, b"sparepane v4", 128); chk(nm + ": okm", c["okm"], okm.hex())
        kc2h, kh2c, kcc, kch = okm[:32], okm[32:64], okm[64:96], okm[96:]
        chk(nm + ": hmac_client", c["hmac_client"], hmac.new(kcc, th, hashlib.sha256).hexdigest())
        chk(nm + ": hmac_host", c["hmac_host"], hmac.new(kch, th, hashlib.sha256).hexdigest())
        for lst, key, d in (("c2h_records", kc2h, b"C2H\0"), ("h2c_records", kh2c, b"H2C\0")):
            for r in c[lst]:
                nonce = d + struct.pack(">Q", r["counter"]); ct = gcm_seal(key, nonce, bytes.fromhex(r["plaintext"]))
                chk(f"{nm}: {lst}[{r['counter']}] nonce", r["nonce"], nonce.hex())
                chk(f"{nm}: {lst}[{r['counter']}] ciphertext_tag", r["ciphertext_tag"], ct.hex())
                chk(f"{nm}: {lst}[{r['counter']}] wire", r["wire"], (struct.pack(">I", len(ct)) + ct).hex())
    print("FAILS", fails); sys.exit(1 if fails else 0)

main(sys.argv[1])
