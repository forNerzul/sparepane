package dev.tablet.display;

import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import java.util.HashSet;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * A validated pairing URI (S4): {@code sparepane://pair?v=4&h=<IPv4>&p=<port>&n=<name>&k=<hs>&s=<secret>}.
 * Parsing is strict: exact (case-sensitive) scheme/authority, no fragment, only the known keys (each once), version 4, base64url without padding,
 * a 65-byte key that is on the curve, a 32-byte secret, a dotted-quad unicast IPv4 without leading zeros and a decimal port without leading zeros. Never logs or prints
 * the secret ({@link #toString()} hides it).
 */
public final class PairingUri {
    public static final String PREFIX = "sparepane://pair?";
    public static final int MAX_LENGTH = 600;
    private static final Pattern IPV4 = Pattern.compile("(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(\\.(25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)){3}");
    private static final Pattern B64URL = Pattern.compile("[A-Za-z0-9_-]+");
    private static final Pattern DIGITS = Pattern.compile("[1-9][0-9]{0,4}");

    public final String host;
    public final int port;
    public final String name;
    public final byte[] hostKey;
    private final byte[] secret;

    private PairingUri(String host, int port, String name, byte[] hostKey, byte[] secret) {
        this.host = host; this.port = port; this.name = name; this.hostKey = hostKey; this.secret = secret;
    }

    /** A copy of the one-time secret (32 bytes). */
    public byte[] secret() { return secret.clone(); }

    /** Zeroes the stored secret once pairing is over (the host key and name stay). */
    public void wipe() { java.util.Arrays.fill(secret, (byte) 0); }

    @Override
    public String toString() { return "PairingUri[" + host + ":" + port + ", " + name + ", secret hidden]"; }

    /** @return the parsed URI, or null when anything is off (the reason is deliberately not detailed). */
    public static PairingUri parse(String uri) {
        if (uri == null || uri.length() > MAX_LENGTH || !uri.startsWith(PREFIX)) return null;
        String query = uri.substring(PREFIX.length());
        Set<String> seen = new HashSet<>();
        String v = null, h = null, p = null, n = null, k = null, s = null;
        for (String pair : query.split("&", -1)) {
            int eq = pair.indexOf('=');
            if (eq < 1) return null;
            String key = pair.substring(0, eq), val = pair.substring(eq + 1);
            if (!seen.add(key)) return null;
            switch (key) {
                case "v": v = val; break;
                case "h": h = val; break;
                case "p": p = val; break;
                case "n": n = val; break;
                case "k": k = val; break;
                case "s": s = val; break;
                default: return null;
            }
        }
        if (!"4".equals(v) || h == null || p == null || k == null || s == null) return null;
        if (!IPV4.matcher(h).matches() || !DIGITS.matcher(p).matches() || !isUnicastHost(h)) return null;
        int port = Integer.parseInt(p);
        if (port < 1 || port > 65535) return null;
        byte[] key = b64(k, 65), secret = b64(s, 32);
        if (key == null || secret == null || !V4.isValidPoint(key)) return null;
        String name = n == null ? "Mac" : decodeName(n);
        if (name == null) return null;
        return new PairingUri(h, port, name.isEmpty() ? "Mac" : name, key, secret);
    }

    /** True for a dotted-quad unicast IPv4 as the link validation accepts it (no leading zeros, first octet 1 to 223). */
    static boolean isUnicastIpv4(String h) { return h != null && IPV4.matcher(h).matches() && isUnicastHost(h); }

    /** First octet 1..223: not 0.0.0.0/8 ("this host"), multicast (224/4), reserved (240/4) or the limited broadcast. */
    private static boolean isUnicastHost(String h) {
        int first = Integer.parseInt(h.substring(0, h.indexOf('.')));
        return first >= 1 && first <= 223;
    }

    private static byte[] b64(String s, int len) {
        if (!B64URL.matcher(s).matches()) return null;
        try {
            byte[] b = Base64.getUrlDecoder().decode(s);
            return b.length == len ? b : null;
        } catch (IllegalArgumentException e) {
            return null;
        }
    }

    /** Strict percent-decoding to UTF-8 (no '+' handling), at most 64 bytes, no control characters. */
    static String decodeName(String s) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c == '%') {
                if (i + 2 >= s.length()) return null;
                int hi = Character.digit(s.charAt(i + 1), 16), lo = Character.digit(s.charAt(i + 2), 16);
                if (hi < 0 || lo < 0) return null;
                out.write(hi * 16 + lo);
                i += 2;
            } else if (c > 0x7e || c < 0x21 || c == '#' || c == '?') {
                return null;     // must be percent-encoded
            } else {
                out.write(c);
            }
            if (out.size() > 64) return null;
        }
        try {
            String d = StandardCharsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(out.toByteArray())).toString();
            for (int i = 0; i < d.length(); i++) if (Character.isISOControl(d.charAt(i))) return null;
            return d;
        } catch (CharacterCodingException e) {
            return null;
        }
    }
}
