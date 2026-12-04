package dev.tablet.display;

import android.util.Log;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.concurrent.LinkedBlockingQueue;

/**
 * Client of the Sparepane protocol v4 (docs/PROTOCOL.md): paired, encrypted channel carrying the v3 packets as AES-GCM
 * records. Connects to 127.0.0.1:7070 (USB through `adb reverse`) and retries every second. Mode 0 (paired) uses the
 * pinned host key; mode 1 (pairing) uses a pending pairing URI, kept in memory only until pairing succeeds or fails.
 */
public class StreamClient {
    public interface Listener {
        void onDisconnected();
        /** Pairing/trust state changed (pending, failed, paired, host refusing us); UI thread not guaranteed. */
        void onStatusChanged();
        /** S10: cursor image, RGBA premultiplied, hotspot in pixels. Network thread. */
        void onCursorImage(int width, int height, int hotX, int hotY, byte[] rgba);
        /** S10: pointer hotspot in stream pixels; recvNs = System.nanoTime() when read. Network thread. */
        void onCursorPosition(boolean visible, int x, int y, long recvNs);
    }

    private static final String TAG = "TabletDisplay";
    private static final int PORT = 7070;
    private static final int TYPE_CONFIG = 1;
    private static final int TYPE_VIDEO = 2;
    private static final int TYPE_CURSOR_POSITION = 3;
    private static final int TYPE_CURSOR_IMAGE = 4;
    private static final int MAX_CURSOR_EDGE = 256;
    private static final int TYPE_TOUCH = 10;
    private static final int TYPE_REQUEST_KEYFRAME = 11;
    private static final int REJECTS_BEFORE_HINT = 2;
    private static final int MAX_PAYLOAD = 8 * 1024 * 1024;
    private static final int HANDSHAKE_TIMEOUT_MS = 3000;       // the host's deadline for the whole handshake
    private static final long PAIRING_VALIDITY_MS = 5 * 60 * 1000L;

    private final int panelW, panelH;
    private final Listener listener;
    private final PairingStore store;
    private volatile VideoDecoder decoder;
    private volatile boolean running;
    private volatile Thread thread;
    private volatile Socket socket;
    private volatile LinkedBlockingQueue<byte[]> outQueue; // plaintext packets; null when not connected
    private volatile int streamW, streamH;
    private volatile int rejects;          // consecutive refusals of a MODE 0 handshake
    private final Object lock = new Object();
    private byte[] lastSecretHash;         // SHA-256 of the latest URI's secret, for the duplicate check only (guarded by lock)
    private PairingUri sessionUri;         // the URI the current session was started with (guarded by lock)
    private volatile PairingUri pending;   // in memory only; never persisted or logged
    private volatile long pendingSinceMs;
    private volatile String failure;       // why the last pairing attempt failed; null = none
    private volatile String pairedName;    // pinned host name; null = not paired

    public StreamClient(int panelW, int panelH, PairingStore store, Listener listener) {
        this.panelW = panelW;
        this.panelH = panelH;
        this.store = store;
        this.listener = listener;
        PairingStore.Pinned p = store.pinned();
        pairedName = p == null ? null : p.name;
    }

    public void setDecoder(VideoDecoder d) {
        decoder = d;
    }

    /** Takes a validated pairing URI (S4): the next connection is a mode 1 handshake. The secret stays in memory only. */
    public void setPairingUri(PairingUri uri) {
        synchronized (lock) {
            // The same URI delivered twice (e.g. a cold launch while the screen was off, then again): the secret is single
            // use, so the second copy could only fail; keep the attempt in flight (or its result) instead of restarting it.
            byte[] hash = secretHash(uri);
            if (lastSecretHash != null && MessageDigest.isEqual(lastSecretHash, hash)) {
                uri.wipe();
                return;
            }
            lastSecretHash = hash;
            pending = uri;
            pendingSinceMs = System.currentTimeMillis();
            failure = null;
            rejects = 0;
            // A session that started before this URI (mode 0) must reconnect in mode 1; one that already took it must not
            // be cut (session() reads `pending` and registers its socket under the same lock, so the two cannot interleave).
            if (socket != null && sessionUri != uri) closeSocket();
        }
        listener.onStatusChanged();
    }

    private static byte[] secretHash(PairingUri uri) {
        try {
            return MessageDigest.getInstance("SHA-256").digest(uri.secret());
        } catch (java.security.NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    /** Ends a pairing attempt: drops it from `pending` and zeroes the raw secret (only the hash is kept, for the duplicate check). */
    private void finishPending(PairingUri uri) {
        if (pending == uri) pending = null;
        uri.wipe();
    }

    /** A URI arrived but did not validate: nothing is stored; say so. */
    public void rejectPairingUri() {
        failure = "the pairing link is not valid";
        listener.onStatusChanged();
    }

    public boolean isPaired() { return pairedName != null; }
    public boolean hasPending() { return pending != null; }

    /** The text for the not-streaming screen. */
    public String statusText() {
        String f = failure;
        PairingUri p = pending;
        if (p != null) return "Pairing with " + p.name + "…";
        if (f != null) return "Pairing failed: " + f + ".\nConnect by USB with run.sh or scan a new QR on the Mac.";
        if (pairedName == null) return "Not paired — connect by USB with run.sh or scan the Mac's QR";
        return rejects >= REJECTS_BEFORE_HINT
                ? "Waiting for Mac… (Mac not running, or it no longer trusts this tablet — pair again)"
                : "Waiting for Mac…";
    }

    public int getStreamWidth() { return streamW; }
    public int getStreamHeight() { return streamH; }

    public synchronized void start() {
        if (running) return;
        running = true;
        thread = new Thread(this::run, "tdsp-net");
        thread.start();
    }

    public synchronized void stop() {
        running = false;
        closeSocket();
        Thread t = thread;
        if (t != null) t.interrupt();
        thread = null;
    }

    private void closeSocket() {
        Socket s = socket;
        if (s != null) {
            try { s.close(); } catch (IOException ignored) {}
        }
    }

    public void requestKeyframe() {
        enqueue(new byte[] {TYPE_REQUEST_KEYFRAME});
    }

    public void sendTouch(int action, int index, int count, int x, int y) {
        enqueue(new byte[] {
            TYPE_TOUCH, (byte) action, (byte) index, (byte) count,
            (byte) (x >> 8), (byte) x, (byte) (y >> 8), (byte) y});
    }

    private void enqueue(byte[] packet) {
        LinkedBlockingQueue<byte[]> q = outQueue;
        if (q != null) q.offer(packet);
    }

    private void run() {
        while (running) {
            try {
                PairingUri p = pending;
                if (p != null && System.currentTimeMillis() - pendingSinceMs > PAIRING_VALIDITY_MS) {
                    finishPending(p);
                    synchronized (lock) { lastSecretHash = null; }   // a dead link may be delivered again
                    failure = "the pairing code expired";
                    listener.onStatusChanged();
                } else if (p != null || pairedName != null) {
                    session();
                }
            } catch (IOException e) {
                Log.i(TAG, "connection: " + e.getMessage());
            }
            outQueue = null;
            streamW = streamH = 0;
            VideoDecoder d = decoder;
            if (d != null) d.reset();
            listener.onDisconnected();
            if (!running) break;
            try {
                Thread.sleep(1000);
            } catch (InterruptedException e) {
                break;
            }
        }
    }

    private void session() throws IOException {
        Socket s = new Socket();
        final PairingUri uri;
        synchronized (lock) {
            uri = pending;
            sessionUri = uri;
            socket = s;
        }
        try {
            s.setTcpNoDelay(true);
            s.connect(new InetSocketAddress("127.0.0.1", PORT), 1000);
            Log.i(TAG, "connected to host");
            OutputStream out = s.getOutputStream();
            DataInputStream in = new DataInputStream(new java.io.BufferedInputStream(s.getInputStream(), 65536));

            PairingStore.Pinned pinned = store.pinned();
            int mode = uri != null ? 1 : 0;
            byte[] hostKey = uri != null ? uri.hostKey : pinned == null ? null : pinned.hostKey;
            if (hostKey == null) throw new IOException("not paired");
            String hostName = uri != null ? uri.name : pinned.name;

            long t0 = System.nanoTime();
            V4.Handshake hs;
            V4.Records tx, rx;
            try {
                hs = new V4.Handshake(panelW, panelH, mode, V4.generateKey(), store.identity(), hostKey,
                        uri == null ? null : uri.secret());
            } catch (GeneralSecurityException e) {
                throw new IOException("handshake setup failed: " + e.getMessage());
            }
            s.setSoTimeout(HANDSHAKE_TIMEOUT_MS);
            boolean sentConfirm = false, gotHostHello = false;
            try {
                out.write(hs.clientHello());
                out.flush();
                byte[] hostHello = new byte[V4.HOST_HELLO_LEN];
                in.readFully(hostHello);
                gotHostHello = true;
                hs.onHostHello(hostHello);
                out.write(hs.clientConfirm());
                out.flush();
                sentConfirm = true;
                byte[] confirm = new byte[V4.CONFIRM_LEN];
                in.readFully(confirm);
                hs.verifyHostConfirm(confirm);
                tx = hs.sender();
                rx = hs.receiver();
            } catch (V4.HandshakeException e) {
                handshakeFailed(uri, sentConfirm ? "the Mac did not prove its identity" : "unexpected answer from the Mac");
                throw e;
            } catch (SocketTimeoutException e) {
                throw e;   // slow network, not a refusal: keep the state and retry
            } catch (IOException e) {
                // Closed (EOF/reset) before the host's confirm. Before its hello: nobody is serving (adb reverse is up, the host
                // is not listening, or it is restarting); nothing was refused and no secret was spent, so keep the state and
                // retry. After its hello: the host refused us and sent nothing else.
                if (running && gotHostHello) handshakeFailed(uri, "the Mac refused the pairing code (expired, already used, or another Mac)");
                throw e;
            } catch (GeneralSecurityException e) {
                handshakeFailed(uri, "cryptographic error");
                throw new IOException("handshake crypto error");
            }
            s.setSoTimeout(0);
            long ms = (System.nanoTime() - t0) / 1_000_000;
            Log.i(TAG, "handshake ok: " + ms + " ms (ecdh " + hs.ecdhNanos / 1_000_000 + " ms), mode " + mode);
            if (uri != null) {
                try {
                    store.savePinned(uri.hostKey, uri.name);
                } catch (IOException e) {
                    handshakeFailed(uri, "could not store the pairing");
                    throw e;
                }
                pairedName = uri.name;
                finishPending(uri);
                failure = null;
                Log.i(TAG, "paired with " + hostName);
                listener.onStatusChanged();
            } else if (rejects != 0 || failure != null) {
                rejects = 0;
                failure = null;
                listener.onStatusChanged();
            }

            // Writer thread: the only owner of the socket output and of the C2H record counter.
            final LinkedBlockingQueue<byte[]> q = new LinkedBlockingQueue<>();
            Thread writer = new Thread(() -> {
                try {
                    while (true) {
                        byte[] p = q.take();
                        out.write(tx.sealFramed(p));
                        out.flush();
                    }
                } catch (IOException | InterruptedException | GeneralSecurityException e) {
                    closeSocket();
                }
            }, "tdsp-write");
            writer.start();

            try {
                readRecords(in, rx, q);
            } finally {
                writer.interrupt();
            }
        } finally {
            closeSocket();
            synchronized (lock) { socket = null; sessionUri = null; }
        }
    }

    /** A refused handshake: mode 1 ends the pairing attempt (the secret is single use); mode 0 counts toward the hint. */
    private void handshakeFailed(PairingUri uri, String reason) {
        if (uri != null) {
            finishPending(uri);
            failure = reason;
            Log.i(TAG, "pairing failed: " + reason);
        } else if (++rejects == REJECTS_BEFORE_HINT) {
            Log.i(TAG, "host refused the paired handshake");
        }
        listener.onStatusChanged();
    }

    private void readRecords(DataInputStream in, V4.Records rx, LinkedBlockingQueue<byte[]> q) throws IOException {
        boolean gotHello = false;
        while (running) {
            int len = in.readInt();
            if (len < V4.TAG_LEN || len > V4.MAX_RECORD) throw new IOException("bad record length " + len);
            byte[] rec = new byte[len];
            in.readFully(rec);
            byte[] pt;
            try {
                pt = rx.open(rec);
            } catch (GeneralSecurityException e) {
                throw new IOException("record authentication failed");   // tamper, replay or counter gap
            }
            if (!gotHello) {
                // First host record: the v3 hello "TDSP", u16 3, u16 stream width, u16 stream height.
                if (pt.length != 10 || pt[0] != 'T' || pt[1] != 'D' || pt[2] != 'S' || pt[3] != 'P'
                        || u16(pt, 4) != 3) throw new IOException("bad host hello record");
                streamW = u16(pt, 6);
                streamH = u16(pt, 8);
                Log.i(TAG, "host hello: stream " + streamW + "x" + streamH + ", panel " + panelW + "x" + panelH);
                outQueue = q;
                requestKeyframe();
                gotHello = true;
                continue;
            }
            dispatch(pt);
        }
    }

    private void dispatch(byte[] pt) throws IOException {
        if (pt.length < 1) throw new IOException("empty record");
        int type = pt[0] & 0xff;
        if (type == TYPE_CURSOR_POSITION) {                       // u8 flags, u16 x, u16 y
            if (pt.length != 6) throw new IOException("bad cursor position");
            listener.onCursorPosition((pt[1] & 1) != 0, u16(pt, 2), u16(pt, 4), System.nanoTime());
            return;
        }
        if (type == TYPE_CURSOR_IMAGE) {                          // u16 w, h, hotX, hotY, u32 length, RGBA
            if (pt.length < 13) throw new IOException("short cursor image");
            int cw = u16(pt, 1), ch = u16(pt, 3), hx = u16(pt, 5), hy = u16(pt, 7);
            int clen = ((pt[9] & 0xff) << 24) | ((pt[10] & 0xff) << 16) | ((pt[11] & 0xff) << 8) | (pt[12] & 0xff);
            if (cw < 1 || ch < 1 || cw > MAX_CURSOR_EDGE || ch > MAX_CURSOR_EDGE || clen != cw * ch * 4
                    || pt.length != 13 + clen)
                throw new IOException("bad cursor image " + cw + "x" + ch + " len " + clen);
            listener.onCursorImage(cw, ch, Math.min(hx, cw - 1), Math.min(hy, ch - 1), Arrays.copyOfRange(pt, 13, pt.length));
            return;
        }
        if (type != TYPE_CONFIG && type != TYPE_VIDEO) throw new IOException("unknown packet type " + type);
        if (pt.length < 14) throw new IOException("short video packet");
        boolean key = (pt[1] & 1) != 0;
        boolean repeat = (pt[1] & 2) != 0;
        long pts = 0;
        for (int i = 0; i < 8; i++) pts = (pts << 8) | (pt[2 + i] & 0xff);
        int len = ((pt[10] & 0xff) << 24) | ((pt[11] & 0xff) << 16) | ((pt[12] & 0xff) << 8) | (pt[13] & 0xff);
        if (len < 0 || len > MAX_PAYLOAD || pt.length != 14 + len) throw new IOException("bad payload length " + len);
        VideoDecoder d = decoder;
        if (d == null) return;
        byte[] payload = Arrays.copyOfRange(pt, 14, pt.length);
        if (type == TYPE_CONFIG) d.onConfig(payload);
        else d.onFrame(payload, pts, key, repeat);
    }

    private static int u16(byte[] b, int o) {
        return ((b[o] & 0xff) << 8) | (b[o + 1] & 0xff);
    }
}
