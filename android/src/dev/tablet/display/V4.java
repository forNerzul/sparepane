package dev.tablet.display;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.security.AlgorithmParameters;
import java.security.GeneralSecurityException;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.PublicKey;
import java.security.interfaces.ECPrivateKey;
import java.security.interfaces.ECPublicKey;
import java.security.spec.ECGenParameterSpec;
import java.security.spec.ECParameterSpec;
import java.security.spec.ECPoint;
import java.security.spec.ECPrivateKeySpec;
import java.security.spec.ECPublicKeySpec;
import java.util.Arrays;

import javax.crypto.Cipher;
import javax.crypto.KeyAgreement;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * Protocol v5 (the key schedule keeps the "v4" names; docs/PROTOCOL.md, spec S5) client side: P-256 keys, handshake, HKDF, AES-256-GCM records.
 * Platform crypto only; no android.* dependency so the plain-JVM self-test (android/test.sh) runs the same code.
 */
public final class V4 {
    private V4() {}

    public static final int VERSION = 5;
    public static final int CLIENT_HELLO_LEN = 4 + 2 + 2 + 2 + 1 + 65 + 65 + 2 + 2;   // 145
    public static final int HOST_HELLO_LEN = 4 + 2 + 65;                       // 71
    public static final int CONFIRM_LEN = 32;
    public static final int TAG_LEN = 16;
    /** Largest record the host sends (16 MiB payload + tag); bounds our allocation. */
    public static final int MAX_RECORD = 16 * 1024 * 1024 + 16;

    private static final BigInteger P = new BigInteger("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff", 16);
    private static final BigInteger B = new BigInteger("5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b", 16);
    private static final BigInteger N = new BigInteger("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551", 16);
    private static final byte[] INFO = "sparepane v4".getBytes(StandardCharsets.US_ASCII);

    // ---- P-256 keys -------------------------------------------------------------------------------------------

    /** A P-256 key: the private half is only ever used through ECDH; {@code pub} is the 65-byte uncompressed point. */
    public static final class Key {
        public final PrivateKey priv;
        public final byte[] pub;
        /** 32-byte big-endian scalar, for the tablet's own app-private storage (never logged). */
        public final byte[] scalar;
        Key(PrivateKey priv, byte[] pub, byte[] scalar) { this.priv = priv; this.pub = pub; this.scalar = scalar; }
    }

    private static ECParameterSpec params() throws GeneralSecurityException {
        AlgorithmParameters ap = AlgorithmParameters.getInstance("EC");
        ap.init(new ECGenParameterSpec("secp256r1"));
        return ap.getParameterSpec(ECParameterSpec.class);
    }

    public static Key generateKey() throws GeneralSecurityException {
        KeyPairGenerator g = KeyPairGenerator.getInstance("EC");
        g.initialize(new ECGenParameterSpec("secp256r1"));
        KeyPair kp = g.generateKeyPair();
        ECPrivateKey sk = (ECPrivateKey) kp.getPrivate();
        ECPublicKey pk = (ECPublicKey) kp.getPublic();
        return new Key(sk, encodePoint(pk.getW()), fixed(sk.getS(), 32));
    }

    private static final BigInteger GX = new BigInteger("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296", 16);
    private static final BigInteger GY = new BigInteger("4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5", 16);

    /** Affine addition on P-256 (a = -3); null is the point at infinity. */
    private static BigInteger[] add(BigInteger[] p, BigInteger[] q) {
        if (p == null) return q;
        if (q == null) return p;
        BigInteger lambda;
        if (p[0].equals(q[0])) {
            if (!p[1].equals(q[1]) || p[1].signum() == 0) return null;
            lambda = p[0].multiply(p[0]).multiply(BigInteger.valueOf(3)).subtract(BigInteger.valueOf(3))
                    .multiply(p[1].shiftLeft(1).modInverse(P)).mod(P);
        } else {
            lambda = q[1].subtract(p[1]).multiply(q[0].subtract(p[0]).mod(P).modInverse(P)).mod(P);
        }
        BigInteger x = lambda.multiply(lambda).subtract(p[0]).subtract(q[0]).mod(P);
        BigInteger y = lambda.multiply(p[0].subtract(x)).subtract(p[1]).mod(P);
        return new BigInteger[] {x, y};
    }

    /** scalar * G as a 65-byte uncompressed point (scalar in [1, N-1]). Not constant time: used only to check our own stored key. */
    static byte[] publicFromScalar(BigInteger s) {
        BigInteger[] acc = null, base = {GX, GY};
        for (int i = 0; i < s.bitLength(); i++) {
            if (s.testBit(i)) acc = add(acc, base);
            base = add(base, base);
        }
        return encodePoint(new ECPoint(acc[0], acc[1]));
    }

    /** Rebuilds a key from its stored scalar and public point (the point must be on the curve and equal scalar*G). */
    public static Key keyFromScalar(byte[] scalar, byte[] pub) throws GeneralSecurityException {
        if (scalar == null || scalar.length != 32) throw new GeneralSecurityException("bad scalar length");
        BigInteger s = new BigInteger(1, scalar);
        if (s.signum() == 0 || s.compareTo(N) >= 0) throw new GeneralSecurityException("scalar out of range");
        decodePoint(pub);
        if (!MessageDigest.isEqual(publicFromScalar(s), pub)) throw new GeneralSecurityException("public key does not match scalar");
        PrivateKey priv = KeyFactory.getInstance("EC").generatePrivate(new ECPrivateKeySpec(s, params()));
        return new Key(priv, pub.clone(), scalar.clone());
    }

    /** True when {@code pub} is a 65-byte uncompressed point on P-256 (coordinates < p, y^2 = x^3 - 3x + b). */
    public static boolean isValidPoint(byte[] pub) {
        try { decodePoint(pub); return true; } catch (GeneralSecurityException e) { return false; }
    }

    static ECPoint decodePoint(byte[] pub) throws GeneralSecurityException {
        if (pub == null || pub.length != 65 || pub[0] != 4) throw new GeneralSecurityException("not an uncompressed P-256 point");
        BigInteger x = new BigInteger(1, Arrays.copyOfRange(pub, 1, 33));
        BigInteger y = new BigInteger(1, Arrays.copyOfRange(pub, 33, 65));
        if (x.compareTo(P) >= 0 || y.compareTo(P) >= 0) throw new GeneralSecurityException("coordinate out of range");
        BigInteger lhs = y.multiply(y).mod(P);
        BigInteger rhs = x.multiply(x).mod(P).multiply(x).subtract(x.multiply(BigInteger.valueOf(3))).add(B).mod(P);
        if (!lhs.equals(rhs)) throw new GeneralSecurityException("point not on curve");
        return new ECPoint(x, y);
    }

    static byte[] encodePoint(ECPoint w) {
        byte[] out = new byte[65];
        out[0] = 4;
        System.arraycopy(fixed(w.getAffineX(), 32), 0, out, 1, 32);
        System.arraycopy(fixed(w.getAffineY(), 32), 0, out, 33, 32);
        return out;
    }

    private static byte[] fixed(BigInteger v, int len) {
        byte[] b = v.toByteArray();
        byte[] out = new byte[len];
        if (b.length > len) System.arraycopy(b, b.length - len, out, 0, len);       // strip sign byte
        else System.arraycopy(b, 0, out, len - b.length, b.length);
        return out;
    }

    /** ECDH shared secret: the 32-byte X coordinate. */
    static byte[] ecdh(PrivateKey priv, byte[] peerPub) throws GeneralSecurityException {
        ECPoint w = decodePoint(peerPub);
        PublicKey pk = KeyFactory.getInstance("EC").generatePublic(new ECPublicKeySpec(w, params()));
        KeyAgreement ka = KeyAgreement.getInstance("ECDH");
        ka.init(priv);
        ka.doPhase(pk, true);
        byte[] z = ka.generateSecret();
        if (z.length != 32) throw new GeneralSecurityException("unexpected ECDH length " + z.length);
        return z;
    }

    // ---- KDF / MAC --------------------------------------------------------------------------------------------

    public static byte[] sha256(byte[]... parts) throws GeneralSecurityException {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        for (byte[] p : parts) md.update(p);
        return md.digest();
    }

    public static byte[] hmac(byte[] macKey, byte[]... parts) throws GeneralSecurityException {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(macKey, "HmacSHA256"));
        for (byte[] p : parts) mac.update(p);
        return mac.doFinal();
    }

    /** HKDF-SHA256 (RFC 5869) built on HMAC. */
    public static byte[] hkdf(byte[] salt, byte[] ikm, byte[] info, int length) throws GeneralSecurityException {
        byte[] prk = hmac(salt, ikm);
        ByteArrayOutputStream okm = new ByteArrayOutputStream();
        byte[] t = new byte[0];
        for (int i = 1; okm.size() < length; i++) {
            t = hmac(prk, t, info, new byte[] {(byte) i});
            okm.write(t, 0, t.length);
        }
        return Arrays.copyOf(okm.toByteArray(), length);
    }

    // ---- Handshake --------------------------------------------------------------------------------------------

    /** The host side was refused; the message never contains key material. */
    public static final class HandshakeException extends IOException {
        public HandshakeException(String m) { super(m); }
    }

    /**
     * One client handshake. Usage: {@link #clientHello()} then send; {@link #onHostHello(byte[])}; {@link #clientConfirm()}
     * then send; {@link #verifyHostConfirm(byte[])}; then {@link #sender()} / {@link #receiver()} for the records.
     */
    public static final class Handshake {
        private final int width, height, widthMM10, heightMM10, mode;
        private final Key ce, cs;
        private final byte[] hs, secret;
        private byte[] clientHello, th, kcC, kcH, kC2h, kH2c;
        public long ecdhNanos;

        /**
         * @param widthMM10 physical panel size in tenths of a mm, landscape (width = long side); 0 = unknown
         * @param mode 0 = paired, 1 = pairing (then {@code secret} is the 32-byte pairing secret).
         */
        public Handshake(int width, int height, int widthMM10, int heightMM10, int mode, Key ce, Key cs, byte[] hs, byte[] secret) throws GeneralSecurityException {
            if (mode != 0 && mode != 1) throw new GeneralSecurityException("bad mode");
            if (mode == 1 && (secret == null || secret.length != 32)) throw new GeneralSecurityException("bad pairing secret");
            if (width < 1 || width > 0xffff || height < 1 || height > 0xffff) throw new GeneralSecurityException("bad size");
            if (widthMM10 < 0 || widthMM10 > 0xffff || heightMM10 < 0 || heightMM10 > 0xffff) throw new GeneralSecurityException("bad physical size");
            decodePoint(hs);
            this.width = width; this.height = height; this.widthMM10 = widthMM10; this.heightMM10 = heightMM10; this.mode = mode;
            this.ce = ce; this.cs = cs; this.hs = hs.clone(); this.secret = mode == 1 ? secret.clone() : null;
        }

        public byte[] clientHello() {
            if (clientHello == null) {
                byte[] h = new byte[CLIENT_HELLO_LEN];
                h[0] = 'S'; h[1] = 'P'; h[2] = 'N'; h[3] = 'E';
                h[4] = 0; h[5] = VERSION;
                h[6] = (byte) (width >> 8); h[7] = (byte) width;
                h[8] = (byte) (height >> 8); h[9] = (byte) height;
                h[10] = (byte) mode;
                System.arraycopy(ce.pub, 0, h, 11, 65);
                System.arraycopy(cs.pub, 0, h, 76, 65);
                h[141] = (byte) (widthMM10 >> 8); h[142] = (byte) widthMM10;
                h[143] = (byte) (heightMM10 >> 8); h[144] = (byte) heightMM10;
                clientHello = h;
            }
            return clientHello.clone();
        }

        public void onHostHello(byte[] hostHello) throws IOException, GeneralSecurityException {
            if (clientHello == null) throw new IllegalStateException("hello not built");
            if (hostHello.length != HOST_HELLO_LEN) throw new HandshakeException("bad host hello length");
            if (hostHello[0] != 'S' || hostHello[1] != 'P' || hostHello[2] != 'N' || hostHello[3] != 'E')
                throw new HandshakeException("bad host hello magic");
            if (hostHello[4] != 0 || hostHello[5] != VERSION) throw new HandshakeException("unsupported host version");
            byte[] he = Arrays.copyOfRange(hostHello, 6, 71);
            if (!isValidPoint(he)) throw new HandshakeException("host ephemeral key not on curve");
            th = sha256(clientHello, hostHello);
            long t0 = System.nanoTime();
            byte[] z1 = ecdh(ce.priv, he), z2 = ecdh(cs.priv, he), z3 = ecdh(ce.priv, hs);
            ecdhNanos = System.nanoTime() - t0;
            byte[] ikm = new byte[mode == 1 ? 128 : 96];
            System.arraycopy(z1, 0, ikm, 0, 32);
            System.arraycopy(z2, 0, ikm, 32, 32);
            System.arraycopy(z3, 0, ikm, 64, 32);
            if (mode == 1) System.arraycopy(secret, 0, ikm, 96, 32);
            byte[] okm = hkdf(th, ikm, INFO, 128);
            Arrays.fill(ikm, (byte) 0);
            kC2h = Arrays.copyOfRange(okm, 0, 32);
            kH2c = Arrays.copyOfRange(okm, 32, 64);
            kcC = Arrays.copyOfRange(okm, 64, 96);
            kcH = Arrays.copyOfRange(okm, 96, 128);
            Arrays.fill(okm, (byte) 0);
        }

        public byte[] th() { return th == null ? null : th.clone(); }
        public byte[] kC2h() { return kC2h.clone(); }
        public byte[] kH2c() { return kH2c.clone(); }
        public byte[] kcC() { return kcC.clone(); }
        public byte[] kcH() { return kcH.clone(); }

        public byte[] clientConfirm() throws GeneralSecurityException {
            if (th == null) throw new IllegalStateException("host hello not processed");
            return hmac(kcC, th);
        }

        /** Constant-time check of the host's confirm: proves the host holds the pinned {@code hs} (and the secret). */
        public void verifyHostConfirm(byte[] confirm) throws GeneralSecurityException, HandshakeException {
            if (th == null) throw new IllegalStateException("host hello not processed");
            if (confirm == null || confirm.length != CONFIRM_LEN || !MessageDigest.isEqual(hmac(kcH, th), confirm))
                throw new HandshakeException("host confirm rejected");
        }

        public Records sender() { return new Records(kC2h, "C2H\0"); }
        public Records receiver() { return new Records(kH2c, "H2C\0"); }
    }

    // ---- Records ----------------------------------------------------------------------------------------------

    /** One direction of the record layer: AES-256-GCM, nonce = direction + u64 counter (never sent), no AAD. */
    public static final class Records {
        private final SecretKeySpec aesKey;
        private final byte[] dir;
        private long counter;      // never wraps: the connection is closed at 2^64 - 1
        private boolean exhausted;

        public Records(byte[] aes, String direction) {
            this.aesKey = new SecretKeySpec(aes, "AES");
            this.dir = direction.getBytes(StandardCharsets.ISO_8859_1);
        }

        public long counter() { return counter; }

        byte[] nonce(long c) {
            byte[] n = new byte[12];
            System.arraycopy(dir, 0, n, 0, 4);
            for (int i = 0; i < 8; i++) n[4 + i] = (byte) (c >>> (56 - 8 * i));
            return n;
        }

        private void checkCounter() throws IOException {
            if (exhausted || counter == -1L) { exhausted = true; throw new IOException("record counter exhausted"); }
        }

        /** Returns ciphertext + tag for the next record. */
        public byte[] seal(byte[] plaintext) throws IOException, GeneralSecurityException {
            checkCounter();
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, aesKey, new GCMParameterSpec(128, nonce(counter)));
            byte[] out = c.doFinal(plaintext);
            counter++;
            return out;
        }

        /** Wire form: u32 length, ciphertext, tag. */
        public byte[] sealFramed(byte[] plaintext) throws IOException, GeneralSecurityException {
            byte[] ct = seal(plaintext);
            byte[] out = new byte[4 + ct.length];
            out[0] = (byte) (ct.length >>> 24); out[1] = (byte) (ct.length >>> 16);
            out[2] = (byte) (ct.length >>> 8); out[3] = (byte) ct.length;
            System.arraycopy(ct, 0, out, 4, ct.length);
            return out;
        }

        /**
         * Decrypts the next record. A failed tag (tampering, replay, reordered or dropped record = counter gap)
         * throws and does not advance the counter; the caller must close the connection.
         */
        public byte[] open(byte[] ciphertextAndTag) throws IOException, GeneralSecurityException {
            checkCounter();
            if (ciphertextAndTag.length < TAG_LEN || ciphertextAndTag.length > MAX_RECORD)
                throw new IOException("bad record length " + ciphertextAndTag.length);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, aesKey, new GCMParameterSpec(128, nonce(counter)));
            byte[] pt = c.doFinal(ciphertextAndTag);   // AEADBadTagException on failure
            counter++;
            return pt;
        }
    }
}
