package dev.tablet.display;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.Base64;

/**
 * Tablet-side persistent state, in the app's private directory (Context.getFilesDir(), mode 0700, unreadable by other apps):
 * the long-term P-256 identity ("cs") and the pinned host key + name stored after a successful pairing.
 *
 * Why not AndroidKeyStore: ECDH with a Keystore key needs API 31 and this device runs API 30, so the private scalar lives in
 * a file only this app's UID can read (same exposure as the old token in SharedPreferences, no worse than a rooted device).
 * Files are written to a temp file and renamed, so a crash never leaves a half-written identity or pin.
 */
public final class PairingStore {
    public static final class Pinned {
        public final byte[] hostKey;
        public final String name;
        Pinned(byte[] hostKey, String name) { this.hostKey = hostKey; this.name = name; }
    }

    private final File dir;
    private V4.Key identity;

    public PairingStore(File dir) { this.dir = dir; }

    private File identityFile() { return new File(dir, "identity.p256"); }
    private File pinnedFile() { return new File(dir, "host.pin"); }

    /** The long-term identity, generated on first use. A malformed file is replaced (and the now-useless pin dropped). */
    public synchronized V4.Key identity() throws IOException, GeneralSecurityException {
        if (identity != null) return identity;
        byte[] raw = read(identityFile(), 97);
        if (raw != null) {
            try {
                identity = V4.keyFromScalar(Arrays.copyOfRange(raw, 0, 32), Arrays.copyOfRange(raw, 32, 97));
                return identity;
            } catch (GeneralSecurityException e) {
                // fall through: regenerate
            }
        }
        V4.Key k = V4.generateKey();
        byte[] out = new byte[97];
        System.arraycopy(k.scalar, 0, out, 0, 32);
        System.arraycopy(k.pub, 0, out, 32, 65);
        if (identityFile().exists()) pinnedFile().delete();   // malformed old identity: the host knows only that one
        write(identityFile(), out);
        identity = k;
        return k;
    }

    /** The pinned host, or null when this tablet is not paired (or the file is malformed). */
    public synchronized Pinned pinned() {
        byte[] raw;
        try {
            raw = readAll(pinnedFile());
        } catch (IOException e) {
            return null;
        }
        if (raw == null) return null;
        String[] parts = new String(raw, StandardCharsets.UTF_8).split("\n", -1);
        if (parts.length < 2) return null;
        try {
            byte[] key = Base64.getUrlDecoder().decode(parts[0]);
            if (!V4.isValidPoint(key)) return null;
            String name = parts[1].isEmpty() ? "Mac" : new String(Base64.getUrlDecoder().decode(parts[1]), StandardCharsets.UTF_8);
            return new Pinned(key, name);
        } catch (IllegalArgumentException e) {
            return null;
        }
    }

    public synchronized void savePinned(byte[] hostKey, String name) throws IOException {
        if (!V4.isValidPoint(hostKey)) throw new IOException("invalid host key");
        String s = Base64.getUrlEncoder().withoutPadding().encodeToString(hostKey) + "\n"
                + Base64.getUrlEncoder().withoutPadding().encodeToString(name.getBytes(StandardCharsets.UTF_8)) + "\n";
        write(pinnedFile(), s.getBytes(StandardCharsets.UTF_8));
    }

    public synchronized void clearPinned() { pinnedFile().delete(); }

    private static byte[] read(File f, int exact) throws IOException {
        byte[] b = readAll(f);
        return b != null && b.length == exact ? b : null;
    }

    private static byte[] readAll(File f) throws IOException {
        if (!f.isFile() || f.length() > 4096) return null;
        byte[] b = new byte[(int) f.length()];
        try (FileInputStream in = new FileInputStream(f)) {
            int off = 0;
            while (off < b.length) {
                int n = in.read(b, off, b.length - off);
                if (n < 0) return null;
                off += n;
            }
        }
        return b;
    }

    private void write(File target, byte[] data) throws IOException {
        if (!dir.isDirectory() && !dir.mkdirs()) throw new IOException("cannot create " + dir);
        File tmp = new File(dir, target.getName() + ".tmp");
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            out.write(data);
            out.getFD().sync();
        }
        tmp.setReadable(false, false);
        tmp.setReadable(true, true);
        tmp.setWritable(false, false);
        tmp.setWritable(true, true);
        if (!tmp.renameTo(target)) throw new IOException("cannot store " + target.getName());
    }
}
