package dev.tablet.display;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.Base64;
import java.util.List;
import java.util.Map;

/**
 * Plain-JVM self-test for the tablet's v4 logic: replays docs/protocol-v4-vectors.json (th, ECDH, okm, HMACs, records in
 * both directions) and checks tag failure, counter gap, hello validation, URI validation and the identity/pin store.
 * Run with android/test.sh (no device, no Android runtime). Usage: V4Test <vectors.json>
 */
public class V4Test {
    static int checks, failures;

    static void check(String what, boolean ok) {
        checks++;
        if (!ok) { failures++; System.out.println("FAIL: " + what); }
    }

    static void eq(String what, String expectedHex, byte[] actual) {
        check(what + " (expected " + expectedHex.substring(0, Math.min(16, expectedHex.length())) + "…, got "
                + (actual == null ? "null" : hex(actual).substring(0, Math.min(16, hex(actual).length() )) + "…") + ")",
                actual != null && hex(actual).equals(expectedHex));
    }

    interface Thrower { void run() throws Exception; }

    static void throwsAny(String what, Thrower t) {
        try { t.run(); check(what + " (no exception)", false); } catch (Exception e) { check(what, true); }
    }

    static String hex(byte[] b) {
        StringBuilder s = new StringBuilder();
        for (byte x : b) s.append(String.format("%02x", x));
        return s.toString();
    }

    static byte[] unhex(String h) {
        byte[] b = new byte[h.length() / 2];
        for (int i = 0; i < b.length; i++) b[i] = (byte) Integer.parseInt(h.substring(2 * i, 2 * i + 2), 16);
        return b;
    }

    static String b64(byte[] b) { return Base64.getUrlEncoder().withoutPadding().encodeToString(b); }

    public static void main(String[] args) throws Exception {
        String json = new String(Files.readAllBytes(new File(args[0]).toPath()), StandardCharsets.UTF_8);
        @SuppressWarnings("unchecked") Map<String, Object> v = (Map<String, Object>) new Json(json).value();
        @SuppressWarnings("unchecked") Map<String, Object> keys = (Map<String, Object>) v.get("keys");
        @SuppressWarnings("unchecked") List<Object> cases = (List<Object>) v.get("cases");
        int width = ((Number) v.get("width")).intValue(), height = ((Number) v.get("height")).intValue();
        int wmm = ((Number) v.get("width_mm10")).intValue(), hmm = ((Number) v.get("height_mm10")).intValue();
        check("vector file is protocol v5 with the Fire HD 8 physical size", ((Number) v.get("version")).intValue() == 5 && wmm == 1720 && hmm == 1080);
        check("vector file has cases", cases.size() >= 2);
        check("host key fingerprint equals the Mac's (hs_pub of the vectors)",
                Fingerprint.hex(unhex(s(keys, "hs_pub"))).equals("da35a142ef073d5a8b155a5bec3a7cdfc86c1cc3fd4fcd79ca7df849b6606b46"));
        check("fingerprint display equals the Mac's", Fingerprint.display(unhex(s(keys, "hs_pub"))).equals("DA35 A142 EF07 3D5A 8B15 5A5B EC3A 7CDF"));

        V4.Key ce = V4.keyFromScalar(unhex(s(keys, "ce_priv")), unhex(s(keys, "ce_pub")));
        V4.Key cs = V4.keyFromScalar(unhex(s(keys, "cs_priv")), unhex(s(keys, "cs_pub")));
        byte[] hsPub = unhex(s(keys, "hs_pub")), hePub = unhex(s(keys, "he_pub"));

        for (Object o : cases) {
            @SuppressWarnings("unchecked") Map<String, Object> c = (Map<String, Object>) o;
            String name = s(c, "name");
            int mode = ((Number) c.get("mode")).intValue();
            byte[] secret = mode == 1 ? unhex(s(c, "pairing_secret")) : null;
            V4.Handshake h = new V4.Handshake(width, height, wmm, hmm, mode, ce, cs, hsPub, secret);
            eq(name + ": client hello", s(c, "client_hello"), h.clientHello());
            byte[] hostHello = unhex(s(c, "host_hello"));
            h.onHostHello(hostHello);
            eq(name + ": th", s(c, "th"), h.th());
            eq(name + ": ECDH(ce,he)", s(c, "ecdh_ce_he"), V4.ecdh(ce.priv, hePub));
            eq(name + ": ECDH(cs,he)", s(c, "ecdh_cs_he"), V4.ecdh(cs.priv, hePub));
            eq(name + ": ECDH(ce,hs)", s(c, "ecdh_ce_hs"), V4.ecdh(ce.priv, hsPub));
            byte[] okm = V4.hkdf(h.th(), unhex(s(c, "ikm")), "sparepane v4".getBytes(StandardCharsets.US_ASCII), 128);
            eq(name + ": okm (HKDF)", s(c, "okm"), okm);
            eq(name + ": k_c2h", s(c, "k_c2h"), h.kC2h());
            eq(name + ": k_h2c", s(c, "k_h2c"), h.kH2c());
            eq(name + ": kc_c", s(c, "kc_c"), h.kcC());
            eq(name + ": kc_h", s(c, "kc_h"), h.kcH());
            eq(name + ": client confirm", s(c, "hmac_client"), h.clientConfirm());
            h.verifyHostConfirm(unhex(s(c, "hmac_host")));
            check(name + ": host confirm accepted", true);
            byte[] bad = unhex(s(c, "hmac_host")); bad[31] ^= 1;
            throwsAny(name + ": flipped host confirm rejected", () -> h.verifyHostConfirm(bad));
            throwsAny(name + ": short host confirm rejected", () -> h.verifyHostConfirm(Arrays.copyOf(bad, 31)));

            @SuppressWarnings("unchecked") List<Object> c2h = (List<Object>) c.get("c2h_records");
            V4.Records tx = h.sender();
            for (Object r : c2h) {
                @SuppressWarnings("unchecked") Map<String, Object> rec = (Map<String, Object>) r;
                long n = ((Number) rec.get("counter")).longValue();
                check(name + ": c2h counter " + n, tx.counter() == n);
                eq(name + ": c2h nonce " + n, s(rec, "nonce"), tx.nonce(n));
                eq(name + ": c2h wire " + n, s(rec, "wire"), tx.sealFramed(unhex(s(rec, "plaintext"))));
            }
            @SuppressWarnings("unchecked") List<Object> h2c = (List<Object>) c.get("h2c_records");
            V4.Records rx = h.receiver();
            for (Object r : h2c) {
                @SuppressWarnings("unchecked") Map<String, Object> rec = (Map<String, Object>) r;
                byte[] wire = unhex(s(rec, "wire"));
                int len = ((wire[0] & 0xff) << 24) | ((wire[1] & 0xff) << 16) | ((wire[2] & 0xff) << 8) | (wire[3] & 0xff);
                check(name + ": h2c length prefix", len == wire.length - 4);
                eq(name + ": h2c plaintext " + rec.get("counter"), s(rec, "plaintext"), rx.open(Arrays.copyOfRange(wire, 4, wire.length)));
            }

            // Tag failure: any flipped bit is rejected and does not advance the counter; the genuine record still opens.
            V4.Records rx2 = h.receiver();
            @SuppressWarnings("unchecked") byte[] first = unhex(s((Map<String, Object>) h2c.get(0), "ciphertext_tag"));
            byte[] tampered = first.clone(); tampered[0] ^= 0x80;
            throwsAny(name + ": tampered ciphertext rejected", () -> rx2.open(tampered));
            byte[] tagBad = first.clone(); tagBad[tagBad.length - 1] ^= 1;
            throwsAny(name + ": tampered tag rejected", () -> rx2.open(tagBad));
            check(name + ": counter unchanged after failure", rx2.counter() == 0);
            rx2.open(first);
            check(name + ": genuine record opens after failures", rx2.counter() == 1);
            throwsAny(name + ": replayed record rejected", () -> rx2.open(first));

            // Counter gap: record 1 offered while the receiver still expects 0 (and the reverse: a duplicate of 0 at 1).
            V4.Records rx3 = h.receiver();
            @SuppressWarnings("unchecked") byte[] second = unhex(s((Map<String, Object>) h2c.get(1), "ciphertext_tag"));
            throwsAny(name + ": counter gap (dropped record) rejected", () -> rx3.open(second));
            // Wrong direction: a C2H record is not valid as H2C.
            @SuppressWarnings("unchecked") byte[] c2hFirst = unhex(s((Map<String, Object>) c2h.get(0), "ciphertext_tag"));
            throwsAny(name + ": wrong-direction record rejected", () -> h.receiver().open(c2hFirst));
            throwsAny(name + ": record shorter than a tag rejected", () -> h.receiver().open(new byte[15]));
        }

        // Mode 0 and mode 1 must give different keys (the pairing secret is mixed in).
        @SuppressWarnings("unchecked") Map<String, Object> c0 = (Map<String, Object>) cases.get(0), c1 = (Map<String, Object>) cases.get(1);
        check("modes derive different okm", !s(c0, "okm").equals(s(c1, "okm")));

        // Hello validation.
        V4.Handshake hv = new V4.Handshake(width, height, wmm, hmm, 0, ce, cs, hsPub, null);
        hv.clientHello();
        byte[] goodHello = unhex(s(c0, "host_hello"));
        byte[] badMagic = goodHello.clone(); badMagic[0] = 'X';
        byte[] badVersion = goodHello.clone(); badVersion[5] = 3;
        byte[] v4Host = goodHello.clone(); v4Host[5] = 4;
        byte[] offCurve = goodHello.clone(); offCurve[70] ^= 1;
        throwsAny("host hello with bad magic rejected", () -> hv.onHostHello(badMagic));
        throwsAny("host hello version 3 rejected", () -> hv.onHostHello(badVersion));
        throwsAny("host hello version 4 rejected", () -> hv.onHostHello(v4Host));
        check("client hello is 145 bytes, version 5, mm at 141..144", V4.CLIENT_HELLO_LEN == 145 && hv.clientHello().length == 145
                && hv.clientHello()[5] == 5 && hv.clientHello()[141] == (byte) (wmm >> 8) && hv.clientHello()[142] == (byte) wmm
                && hv.clientHello()[143] == (byte) (hmm >> 8) && hv.clientHello()[144] == (byte) hmm);
        throwsAny("physical size beyond u16 rejected", () -> new V4.Handshake(width, height, 70000, 0, 0, ce, cs, hsPub, null));
        check("unknown physical size (0,0) is carried as zeros", new V4.Handshake(width, height, 0, 0, 0, ce, cs, hsPub, null).clientHello()[142] == 0);
        throwsAny("host hello point off curve rejected", () -> hv.onHostHello(offCurve));
        throwsAny("host hello wrong length rejected", () -> hv.onHostHello(Arrays.copyOf(goodHello, 70)));
        throwsAny("mode 1 without secret rejected", () -> new V4.Handshake(width, height, wmm, hmm, 1, ce, cs, hsPub, null));
        throwsAny("pinned key off curve rejected", () -> new V4.Handshake(width, height, wmm, hmm, 0, ce, cs, offCurve(hsPub), null));
        // A host without the pinned hs cannot produce a confirm that verifies.
        V4.Key impostor = V4.generateKey();
        V4.Handshake hi = new V4.Handshake(width, height, wmm, hmm, 0, ce, cs, hsPub, null);
        hi.clientHello(); hi.onHostHello(goodHello);
        byte[] fake = V4.hmac(V4.hkdf(hi.th(), V4.ecdh(impostor.priv, ce.pub), new byte[0], 32), hi.th());
        throwsAny("confirm from a host without hs rejected", () -> hi.verifyHostConfirm(fake));

        // Random keys interoperate: a mirror host (he, hs private) derives the same keys as the client (ce, cs private).
        V4.Key hsK = V4.generateKey(), heK = V4.generateKey(), ce2 = V4.generateKey(), cs2 = V4.generateKey();
        byte[] sec = new byte[32]; new java.security.SecureRandom().nextBytes(sec);
        V4.Handshake hr = new V4.Handshake(1920, 1200, 0, 0, 1, ce2, cs2, hsK.pub, sec);
        byte[] chello = hr.clientHello();
        byte[] hhello = new byte[71];
        System.arraycopy(goodHello, 0, hhello, 0, 6); System.arraycopy(heK.pub, 0, hhello, 6, 65);
        hr.onHostHello(hhello);
        byte[] th = V4.sha256(chello, hhello);
        byte[] ikm = concat(V4.ecdh(heK.priv, ce2.pub), V4.ecdh(heK.priv, cs2.pub), V4.ecdh(hsK.priv, ce2.pub), sec);
        byte[] okm = V4.hkdf(th, ikm, "sparepane v4".getBytes(StandardCharsets.US_ASCII), 128);
        check("random keys: client and mirror host agree (th)", Arrays.equals(th, hr.th()));
        check("random keys: client and mirror host agree (kc_c)", Arrays.equals(Arrays.copyOfRange(okm, 64, 96), hr.kcC()));
        hr.verifyHostConfirm(V4.hmac(Arrays.copyOfRange(okm, 96, 128), th));
        check("random keys: mirror host confirm verifies", true);
        check("generated public key is a valid point", V4.isValidPoint(ce2.pub) && ce2.pub.length == 65);

        // RFC 5869 test case 1 (HKDF building block, independent of the protocol).
        byte[] okm1 = V4.hkdf(unhex("000102030405060708090a0b0c"), unhex("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"),
                unhex("f0f1f2f3f4f5f6f7f8f9"), 42);
        eq("RFC 5869 HKDF test case 1", "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865", okm1);

        regressionTests(width, height, ce, cs, hsPub, goodHello);
        pairingUriTests(hsPub);
        storeTests();
        inboxTests(hsPub);

        System.out.println(checks + " checks, " + failures + " failures");
        if (failures > 0) System.exit(1);
        System.out.println("OK");
    }

    /** Verifier regressions (e92e9a0 review): counter exhaustion, record bound, degenerate host key, scalar/point mismatch. */
    static void regressionTests(int width, int height, V4.Key ce, V4.Key cs, byte[] hsPub, byte[] goodHello) throws Exception {
        byte[] aes = new byte[32];
        V4.Records r = new V4.Records(aes, "H2C\0");
        java.lang.reflect.Field f = V4.Records.class.getDeclaredField("counter");
        f.setAccessible(true);
        f.setLong(r, -1L);   // 2^64 - 1
        throwsAny("seal at counter 2^64-1 rejected", () -> r.seal(new byte[1]));
        throwsAny("open at counter 2^64-1 rejected", () -> r.open(new byte[32]));
        check("counter did not wrap", r.counter() == -1L);
        V4.Records r2 = new V4.Records(aes, "H2C\0");
        f.setLong(r2, -2L);   // 2^64 - 2: the last usable record, then exhausted
        r2.seal(new byte[1]);
        throwsAny("seal after the last counter value rejected", () -> r2.seal(new byte[1]));
        throwsAny("record longer than MAX_RECORD rejected", () -> new V4.Records(aes, "H2C\0").open(new byte[V4.MAX_RECORD + 1]));

        byte[] zeroHe = goodHello.clone();
        Arrays.fill(zeroHe, 7, 71, (byte) 0);   // he = 04 || 0^64
        V4.Handshake hz = new V4.Handshake(width, height, 0, 0, 0, ce, cs, hsPub, null);
        hz.clientHello();
        throwsAny("host hello with he = 04||0^64 rejected", () -> hz.onHostHello(zeroHe));

        // Stored identity whose public key is not scalar*G.
        throwsAny("keyFromScalar rejects a pub that is not scalar*G", () -> V4.keyFromScalar(ce.scalar, cs.pub));
        V4.Key again = V4.keyFromScalar(ce.scalar, ce.pub);
        check("keyFromScalar accepts the matching pub", Arrays.equals(again.pub, ce.pub));
        File dir = Files.createTempDirectory("sparepane-mismatch").toFile();
        try {
            byte[] raw = concat(ce.scalar, cs.pub);   // valid point, wrong scalar
            Files.write(new File(dir, "identity.p256").toPath(), raw);
            PairingStore st = new PairingStore(dir);
            V4.Key got = st.identity();
            check("mismatched identity is regenerated", !Arrays.equals(got.pub, cs.pub) && !Arrays.equals(got.scalar, ce.scalar));
            check("regenerated identity is consistent", V4.keyFromScalar(got.scalar, got.pub) != null);
            check("regenerated identity is persisted", Arrays.equals(new PairingStore(dir).identity().pub, got.pub));
        } finally {
            deleteTree(dir);
        }
    }

    static byte[] offCurveOther(byte[] p) throws GeneralSecurityException { return V4.generateKey().pub; }

    static byte[] offCurve(byte[] p) { byte[] q = p.clone(); q[64] ^= 1; return q; }

    static byte[] concat(byte[]... parts) {
        int n = 0;
        for (byte[] p : parts) n += p.length;
        byte[] out = new byte[n];
        int o = 0;
        for (byte[] p : parts) { System.arraycopy(p, 0, out, o, p.length); o += p.length; }
        return out;
    }

    static String s(Map<String, Object> m, String k) {
        Object o = m.get(k);
        if (!(o instanceof String)) throw new IllegalStateException("missing " + k);
        return (String) o;
    }

    static void pairingUriTests(byte[] hsPub) {
        byte[] secret = new byte[32];
        for (int i = 0; i < 32; i++) secret[i] = (byte) (i + 1);
        String k = b64(hsPub), sec = b64(secret);
        String ok = "sparepane://pair?v=4&h=127.0.0.1&p=7070&n=My%20Mac&k=" + k + "&s=" + sec;
        PairingUri u = PairingUri.parse(ok);
        check("valid URI parses", u != null);
        if (u != null) {
            check("URI host/port/name", u.host.equals("127.0.0.1") && u.port == 7070 && u.name.equals("My Mac"));
            check("URI key and secret", Arrays.equals(u.hostKey, hsPub) && Arrays.equals(u.secret(), secret));
            check("toString hides the secret", !u.toString().contains(sec) && !u.toString().contains(hex(secret)));
        }
        check("URI without name uses a default", PairingUri.parse("sparepane://pair?v=4&h=10.0.0.5&p=1&k=" + k + "&s=" + sec) != null);
        check("UTF-8 percent name", "Léonie's Mac".equals(PairingUri.parse(
                "sparepane://pair?v=4&h=192.168.1.2&p=65535&n=L%C3%A9onie%27s%20Mac&k=" + k + "&s=" + sec).name));

        String base = "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec;
        String[][] bad = {
            {"null-ish scheme", "http://pair?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"wrong authority", "sparepane://other?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"version 3", "sparepane://pair?v=3&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"no version", "sparepane://pair?h=127.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"missing secret", "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + k},
            {"missing key", "sparepane://pair?v=4&h=127.0.0.1&p=7070&s=" + sec},
            {"unknown parameter", base + "&x=1"},
            {"duplicate parameter", base + "&p=7071"},
            {"empty query", "sparepane://pair?"},
            {"no query", "sparepane://pair"},
            {"short secret", "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + b64(Arrays.copyOf(secret, 31))},
            {"long secret", "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + b64(Arrays.copyOf(secret, 33))},
            {"padded base64", "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec + "="},
            {"standard base64 chars", "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec.replace('-', '+').replace('_', '/') + "+"},
            {"key off curve", "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + b64(offCurve(hsPub)) + "&s=" + sec},
            {"key compressed (33 bytes)", "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + b64(Arrays.copyOf(hsPub, 33)) + "&s=" + sec},
            {"key wrong prefix", "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + b64(withFirst(hsPub, 2)) + "&s=" + sec},
            {"port 0", "sparepane://pair?v=4&h=127.0.0.1&p=0&k=" + k + "&s=" + sec},
            {"port 65536", "sparepane://pair?v=4&h=127.0.0.1&p=65536&k=" + k + "&s=" + sec},
            {"port text", "sparepane://pair?v=4&h=127.0.0.1&p=abc&k=" + k + "&s=" + sec},
            {"port negative", "sparepane://pair?v=4&h=127.0.0.1&p=-1&k=" + k + "&s=" + sec},
            {"host octet 256", "sparepane://pair?v=4&h=256.1.1.1&p=7070&k=" + k + "&s=" + sec},
            {"host name not IPv4", "sparepane://pair?v=4&h=example.com&p=7070&k=" + k + "&s=" + sec},
            {"host 3 octets", "sparepane://pair?v=4&h=1.2.3&p=7070&k=" + k + "&s=" + sec},
            {"name bad percent", base + "&n=%zz"},
            {"name truncated percent", base + "&n=ab%2"},
            {"name invalid UTF-8", base + "&n=%ff%fe"},
            {"name control char", base + "&n=a%0Ab"},
            {"name raw space", base + "&n=a b"},
            {"name too long", base + "&n=" + "a".repeat(65)},
            {"uppercase scheme", "SPAREPANE://pair?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"mixed-case authority", "sparepane://Pair?v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"fragment", base + "#frag"},
            {"fragment in name", base + "&n=a#b"},
            {"trailing &", base + "&"},
            {"leading &", "sparepane://pair?&v=4&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"version 04", "sparepane://pair?v=04&h=127.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"leading-zero octet", "sparepane://pair?v=4&h=127.0.0.01&p=7070&k=" + k + "&s=" + sec},
            {"port with leading zero", "sparepane://pair?v=4&h=127.0.0.1&p=07070&k=" + k + "&s=" + sec},
            {"port 00001", "sparepane://pair?v=4&h=127.0.0.1&p=00001&k=" + k + "&s=" + sec},
            {"host 0.0.0.0", "sparepane://pair?v=4&h=0.0.0.0&p=7070&k=" + k + "&s=" + sec},
            {"host 0.1.2.3", "sparepane://pair?v=4&h=0.1.2.3&p=7070&k=" + k + "&s=" + sec},
            {"host broadcast", "sparepane://pair?v=4&h=255.255.255.255&p=7070&k=" + k + "&s=" + sec},
            {"host multicast 224.0.0.1", "sparepane://pair?v=4&h=224.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"host multicast 239.1.1.1", "sparepane://pair?v=4&h=239.1.1.1&p=7070&k=" + k + "&s=" + sec},
            {"host reserved 240.0.0.1", "sparepane://pair?v=4&h=240.0.0.1&p=7070&k=" + k + "&s=" + sec},
            {"oversized", base + "&n=" + "a".repeat(700)},
        };
        for (String[] b : bad) check("URI rejected: " + b[0], PairingUri.parse(b[1]) == null);
        check("null URI rejected", PairingUri.parse(null) == null);
        check("port 1 accepted", PairingUri.parse("sparepane://pair?v=4&h=127.0.0.1&p=1&k=" + k + "&s=" + sec) != null);
        check("LAN host accepted", PairingUri.parse("sparepane://pair?v=4&h=192.168.0.255&p=7070&k=" + k + "&s=" + sec) != null);
        check("host 223.255.255.254 accepted", PairingUri.parse("sparepane://pair?v=4&h=223.255.255.254&p=7070&k=" + k + "&s=" + sec) != null);
    }

    static void inboxTests(byte[] hsPub) {
        byte[] secret = new byte[32];
        for (int i = 0; i < 32; i++) secret[i] = (byte) (i + 9);
        String good = "sparepane://pair?v=4&h=127.0.0.1&p=7070&k=" + b64(hsPub) + "&s=" + b64(secret);
        check("inbox starts empty", PairingInbox.take(1000) == null);
        PairingInbox.offer(good, 1000);
        PairingInbox.Item i = PairingInbox.take(2000);
        check("inbox hands out the validated URI", i != null && i.uri != null && Arrays.equals(i.uri.secret(), secret));
        check("inbox delivers once", PairingInbox.take(2001) == null);
        PairingInbox.offer("sparepane://pair?v=3", 1000);
        PairingInbox.Item bad = PairingInbox.take(1001);
        check("inbox reports an invalid link (uri null)", bad != null && bad.uri == null);
        PairingInbox.offer(null, 1000);
        PairingInbox.Item nul = PairingInbox.take(1001);
        check("inbox reports a missing link as invalid", nul != null && nul.uri == null);
        PairingInbox.offer(good, 1000);
        PairingInbox.Item old = PairingInbox.take(1000 + PairingInbox.TTL_MS + 1);
        check("inbox does not hand out a link older than the TTL (it reports it as expired)", old != null && old.uri == null && old.expired);
        PairingInbox.offer(good, 1000);
        check("inbox keeps a link exactly at the TTL", PairingInbox.take(1000 + PairingInbox.TTL_MS) != null);
        PairingInbox.offer(good, 5000);
        PairingInbox.Item bk = PairingInbox.take(4000);
        check("inbox rejects a clock that went backwards (as expired)", bk != null && bk.uri == null && bk.expired);
        PairingInbox.offer(good, 1000);
        PairingInbox.offer("sparepane://pair?v=3", 1000);
        PairingInbox.Item last = PairingInbox.take(1001);
        check("a newer offer replaces an untaken one", last != null && last.uri == null);
        PairingUri u = PairingUri.parse(good);
        u.wipe();
        check("wipe zeroes the secret", Arrays.equals(u.secret(), new byte[32]) && Arrays.equals(u.hostKey, hsPub));
    }

    static byte[] withFirst(byte[] p, int b) { byte[] q = p.clone(); q[0] = (byte) b; return q; }

    static void storeTests() throws IOException, GeneralSecurityException {
        File dir = Files.createTempDirectory("sparepane-store").toFile();
        try {
            File sub = new File(dir, "files");
            PairingStore a = new PairingStore(sub);
            check("fresh store is unpaired", a.pinned() == null);
            V4.Key id = a.identity();
            check("identity generated", V4.isValidPoint(id.pub));
            PairingStore b = new PairingStore(sub);
            check("identity persists across instances", Arrays.equals(b.identity().pub, id.pub)
                    && Arrays.equals(b.identity().scalar, id.scalar));
            check("identity file is owner-only", !new File(sub, "identity.p256").canExecute()
                    && Files.getPosixFilePermissions(new File(sub, "identity.p256").toPath()).stream()
                        .noneMatch(p -> p.name().startsWith("GROUP") || p.name().startsWith("OTHERS")));
            byte[] hs = V4.generateKey().pub;
            b.savePinned(hs, "Mac de Léonie");
            PairingStore c = new PairingStore(sub);
            check("pin persists (key)", c.pinned() != null && Arrays.equals(c.pinned().hostKey, hs));
            check("pin persists (name)", c.pinned() != null && c.pinned().name.equals("Mac de Léonie"));
            throwsAny("pinning an off-curve key rejected", () -> c.savePinned(offCurve(hs), "x"));
            check("failed pin leaves the old pin", c.pinned() != null && Arrays.equals(c.pinned().hostKey, hs));
            Files.write(new File(sub, "host.pin").toPath(), "garbage\n".getBytes(StandardCharsets.UTF_8));
            check("malformed pin reads as unpaired", new PairingStore(sub).pinned() == null);
            b.savePinned(hs, "Mac");
            Files.write(new File(sub, "identity.p256").toPath(), new byte[10]);
            PairingStore d = new PairingStore(sub);
            V4.Key id2 = d.identity();
            check("malformed identity is regenerated", V4.isValidPoint(id2.pub) && !Arrays.equals(id2.pub, id.pub));
            check("regenerated identity drops the pin", d.pinned() == null);
            d.savePinned(hs, "Mac", "192.168.1.20", 7070);
            check("pin keeps the link's LAN address as the fallback", d.pinned() != null && "192.168.1.20".equals(d.pinned().host) && d.pinned().port == 7070
                    && Arrays.equals(new PairingStore(sub).pinned().hostKey, hs));
            d.savePinned(hs, "Mac", "127.0.0.1", 7070);
            check("a loopback address is never stored as a fallback", d.pinned() != null && d.pinned().host == null);
            d.savePinned(hs, "Mac");
            check("a pin without an address (old format) still reads", d.pinned() != null && d.pinned().host == null && d.pinned().name.equals("Mac"));
            d.updateEndpoint(hs, "192.168.1.77", 7071);
            check("updateEndpoint records the address that worked", "192.168.1.77".equals(d.pinned().host) && d.pinned().port == 7071 && d.pinned().name.equals("Mac"));
            d.updateEndpoint(offCurveOther(hs), "10.0.0.9", 7070);
            check("updateEndpoint ignores another key", "192.168.1.77".equals(d.pinned().host));
            Files.write(new File(sub, "host.pin").toPath(), (b64(hs) + "\n" + b64("M".getBytes(StandardCharsets.UTF_8)) + "\nnot-an-endpoint\n").getBytes(StandardCharsets.UTF_8));
            check("a malformed stored address is ignored, the pin stays", d.pinned() != null && d.pinned().host == null && Arrays.equals(d.pinned().hostKey, hs));
            d.savePinned(hs, "Mac");
            d.clearPinned();
            check("clearPinned unpairs", new PairingStore(sub).pinned() == null);
        } finally {
            deleteTree(dir);
        }
    }

    static void deleteTree(File f) {
        File[] kids = f.listFiles();
        if (kids != null) for (File k : kids) deleteTree(k);
        f.delete();
    }

    /** Minimal JSON reader (objects, arrays, strings, numbers, literals) for the vector file. */
    static final class Json {
        private final String t;
        private int i;
        Json(String t) { this.t = t; }

        Object value() {
            ws();
            char c = t.charAt(i);
            if (c == '{') {
                i++;
                Map<String, Object> m = new java.util.LinkedHashMap<>();
                ws();
                if (t.charAt(i) == '}') { i++; return m; }
                while (true) {
                    ws();
                    String k = str();
                    ws(); i++; // ':'
                    m.put(k, value());
                    ws();
                    if (t.charAt(i++) == '}') return m;
                }
            }
            if (c == '[') {
                i++;
                List<Object> l = new java.util.ArrayList<>();
                ws();
                if (t.charAt(i) == ']') { i++; return l; }
                while (true) {
                    l.add(value());
                    ws();
                    if (t.charAt(i++) == ']') return l;
                }
            }
            if (c == '"') return str();
            int s = i;
            while (i < t.length() && ",}] \n\r\t".indexOf(t.charAt(i)) < 0) i++;
            String lit = t.substring(s, i);
            if (lit.equals("true")) return Boolean.TRUE;
            if (lit.equals("false")) return Boolean.FALSE;
            if (lit.equals("null")) return null;
            return Long.parseLong(lit);
        }

        private String str() {
            i++; // opening quote
            StringBuilder b = new StringBuilder();
            while (t.charAt(i) != '"') {
                char c = t.charAt(i++);
                if (c == '\\') {
                    char n = t.charAt(i++);
                    if (n == 'u') { b.append((char) Integer.parseInt(t.substring(i, i + 4), 16)); i += 4; }
                    else b.append(n == 'n' ? '\n' : n == 't' ? '\t' : n);
                } else b.append(c);
            }
            i++;
            return b.toString();
        }

        private void ws() { while (i < t.length() && Character.isWhitespace(t.charAt(i))) i++; }
    }
}
