package dev.tablet.display;

import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;

/**
 * Fingerprint of a host static key: SHA-256 of the 65-byte uncompressed point. The Mac advertises it as the {@code fp} Bonjour TXT
 * value (64 lowercase hex characters) so the tablet picks the advertisement of the Mac it is paired with; it is also what the user
 * compares when asked to confirm replacing a pairing. It only selects what to try: trust comes from the handshake under the pinned key.
 */
final class Fingerprint {
    private Fingerprint() {}

    static String hex(byte[] publicKey) {
        try {
            byte[] d = MessageDigest.getInstance("SHA-256").digest(publicKey);
            StringBuilder s = new StringBuilder(64);
            for (byte b : d) s.append(String.format("%02x", b & 0xff));
            return s.toString();
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    /** First 16 bytes in groups of four hex digits, upper case: "DA35 A142 EF07 3D5A 8B15 5A5B EC3A 7CDF" (same as the Mac shows). */
    static String display(byte[] publicKey) {
        String h = hex(publicKey).substring(0, 32).toUpperCase(java.util.Locale.ROOT);
        StringBuilder s = new StringBuilder();
        for (int i = 0; i < h.length(); i += 4) {
            if (i > 0) s.append(' ');
            s.append(h, i, i + 4);
        }
        return s.toString();
    }
}
