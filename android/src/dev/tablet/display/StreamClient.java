package dev.tablet.display;

import android.util.Log;

import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.LinkedBlockingQueue;

import dev.tablet.display.TransportPolicy.Endpoint;
import dev.tablet.display.TransportPolicy.Kind;
import dev.tablet.display.TransportPolicy.Outcome;

/**
 * Client of the Sparepane protocol v4 (docs/PROTOCOL.md): paired, encrypted channel carrying the v3 packets as AES-GCM records,
 * over USB (127.0.0.1:7070 through `adb reverse`) or Wi-Fi (the paired Mac found by Bonjour/NSD, else the address stored at pairing).
 * Mode 0 (paired) uses the pinned host key; mode 1 (pairing) uses a pending pairing URI, kept in memory only until pairing succeeds
 * or fails. Which endpoints to try, and when to leave Wi-Fi for USB, is {@link TransportPolicy}; the pairing/trust bookkeeping is
 * {@link ClientState}: both are plain Java and covered by android/test.sh. This class is the sockets-and-threads glue.
 */
public class StreamClient {
    public interface Listener {
        void onDisconnected();
        /** Pairing/trust/transport state changed (pending, failed, paired, host refusing us, connected over...); UI thread not guaranteed. */
        void onStatusChanged();
        /** S10: cursor image, RGBA premultiplied, hotspot in pixels. Network thread. */
        void onCursorImage(int width, int height, int hotX, int hotY, byte[] rgba);
        /** S10: pointer hotspot in stream pixels; recvNs = System.nanoTime() when read. Network thread. */
        void onCursorPosition(boolean visible, int x, int y, long recvNs);
    }

    /** Finds the paired Mac on the LAN (Bonjour through NSD). */
    interface Discovery {
        /** Endpoints of the advertisements whose fingerprint is that of `hostKey`. */
        List<Endpoint> lookup(byte[] hostKey);
        /** Nothing worked: forget what was found and look again. */
        void refresh();
    }

    private static final String TAG = "TabletDisplay";
    private static final int TYPE_CONFIG = 1;
    private static final int TYPE_VIDEO = 2;
    private static final int TYPE_CURSOR_POSITION = 3;
    private static final int TYPE_CURSOR_IMAGE = 4;
    private static final int MAX_CURSOR_EDGE = 256;
    private static final int TYPE_TOUCH = 10;
    private static final int TYPE_REQUEST_KEYFRAME = 11;
    private static final int MAX_PAYLOAD = 8 * 1024 * 1024;
    private static final int HANDSHAKE_TIMEOUT_MS = 3000;       // the host's deadline for the whole handshake
    private static final int USB_CONNECT_MS = 1000;
    private static final int WIFI_CONNECT_MS = 2000;
    private static final int USB_PROBE_CONNECT_MS = 300;
    private static final long DISCOVERY_REFRESH_MS = 15_000;

    /** Connection closed before the host's hello: nobody is serving there (not a refusal). */
    private static final class PreHelloEof extends IOException {
        PreHelloEof(String m) { super(m); }
    }

    private final int panelW, panelH, panelWidthMM10, panelHeightMM10;
    private final Listener listener;
    private final PairingStore store;
    private final ClientState state;
    private final TransportPolicy policy = new TransportPolicy();
    private volatile Discovery discovery;
    private volatile VideoDecoder decoder;
    private volatile boolean running;
    private volatile Thread thread;
    private volatile Socket socket;
    private volatile LinkedBlockingQueue<byte[]> outQueue; // plaintext packets; null when not connected
    private volatile int streamW, streamH;
    private volatile TransportLine transportLine = TransportLine.NONE;
    private final Object lock = new Object();   // guards socket/sessionUri registration against link intake
    private PairingUri sessionUri;              // the URI the current session was started with (guarded by lock)
    private long lastDiscoveryRefreshMs;

    public StreamClient(int panelW, int panelH, int panelWidthMM10, int panelHeightMM10, PairingStore store, Listener listener) {
        this.panelW = panelW;
        this.panelH = panelH;
        this.panelWidthMM10 = panelWidthMM10;
        this.panelHeightMM10 = panelHeightMM10;
        this.store = store;
        this.listener = listener;
        this.state = new ClientState(() -> nowMs(), store.pinned());
    }

    private static long nowMs() { return System.nanoTime() / 1_000_000L; }

    public void setDecoder(VideoDecoder d) {
        decoder = d;
    }

    void setDiscovery(Discovery d) {
        discovery = d;
    }

    /** Takes a validated pairing URI (S4): the next connection is a mode 1 handshake. The secret stays in memory only. */
    public void setPairingUri(PairingUri uri) { setPairingUri(uri, false); }

    /** @param fromQr the link was scanned by the user (its h/p is tried first); otherwise it came from adb (USB first). */
    public void setPairingUri(PairingUri uri, boolean fromQr) {
        synchronized (lock) {
            // The same URI delivered twice (e.g. a cold launch while the screen was off, then again): the secret is single
            // use, so the second copy could only fail; keep the attempt in flight (or its result) instead of restarting it.
            if (!state.offer(uri, fromQr)) return;
            // A session that started before this URI (mode 0) must reconnect in mode 1; one that already took it must not
            // be cut (session() reads the pending link and registers its socket under the same lock, so the two cannot interleave).
            if (socket != null && sessionUri != uri) closeSocket();
        }
        listener.onStatusChanged();
    }

    /** A URI arrived but did not validate (or expired before it was taken): nothing is stored; say so. */
    public void rejectPairingUri() { rejectPairingUri(ClientState.Reason.LINK_INVALID); }

    public void rejectPairingUri(ClientState.Reason reason) {
        state.linkRejected(reason);
        listener.onStatusChanged();
    }

    public boolean isPaired() { return state.isPaired(); }
    public boolean hasPending() { return state.pending() != null; }
    /** The pinned Mac (key, name, fallback address), or null when not paired. */
    public PairingStore.Pinned pinned() { return store.pinned(); }

    /** What the not-streaming screen says (MainActivity maps it to localized text). */
    public ClientState.Status status() { return state.status(); }
    public ClientState.Reason failure() { return state.failure(); }
    public String statusArg() { return state.statusArg(); }

    /** The small second line while not streaming: which transports are being tried / used. */
    public TransportLine transportLine() { return transportLine; }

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

    private void setTransportLine(TransportLine s) {
        if (s != transportLine) {
            transportLine = s;
            listener.onStatusChanged();
        }
    }

    private void run() {
        while (running) {
            boolean ranSession = false;
            if (state.expireIfDue()) listener.onStatusChanged();
            else if (state.pending() != null || state.isPaired()) ranSession = tryEndpoints();
            outQueue = null;
            streamW = streamH = 0;
            VideoDecoder d = decoder;
            if (d != null) d.reset();
            if (ranSession) listener.onDisconnected();
            if (!running) break;
            try {
                Thread.sleep(ranSession ? 300 : 1000);
            } catch (InterruptedException e) {
                break;
            }
        }
    }

    /**
     * One round: tries every endpoint of the plan in order (USB first, S2) until a session is established. @return true when a
     * session was up (and has now ended), false when nothing connected.
     */
    private boolean tryEndpoints() {
        PairingUri p = state.pending();
        PairingStore.Pinned pinned = store.pinned();
        byte[] hostKey = p != null ? p.hostKey : pinned == null ? null : pinned.hostKey;
        if (hostKey == null) return false;
        Endpoint link = p == null ? null : TransportPolicy.wifi(p.host, p.port, "link");
        Endpoint stored = p != null || pinned == null ? null : TransportPolicy.wifi(pinned.host, pinned.port, "stored");
        Discovery disc = discovery;
        List<Endpoint> found = disc == null ? Collections.<Endpoint>emptyList() : disc.lookup(hostKey);
        List<Endpoint> plan = TransportPolicy.plan(p != null && state.pendingFromQr(), link, stored, found);
        boolean sawEof = false, wifiTried = false;
        for (Endpoint ep : plan) {
            if (!running) return false;
            Outcome o = session(ep);
            if (o == Outcome.ENDED) return true;
            if (ep.kind == Kind.USB) policy.usbAttemptFailed(nowMs());
            else wifiTried = true;
            if (o == Outcome.PRE_HELLO_EOF) sawEof = true;
            if (p != null && state.pending() != p) return false;   // the pairing attempt ended (refused, superseded, expired)
        }
        if (p == null && sawEof) {
            state.preHelloEof();
            listener.onStatusChanged();
        }
        setTransportLine(!wifiTried ? TransportLine.WIFI_SEARCHING : found.isEmpty() ? TransportLine.WIFI_STORED_SILENT : TransportLine.WIFI_FOUND_SILENT);
        long now = nowMs();
        if (disc != null && found.isEmpty() && now - lastDiscoveryRefreshMs > DISCOVERY_REFRESH_MS) {
            lastDiscoveryRefreshMs = now;
            disc.refresh();
        }
        return false;
    }

    private Outcome session(Endpoint ep) {
        boolean[] established = {false};
        boolean preHelloEof = false;
        try {
            sessionIo(ep, established);
        } catch (PreHelloEof e) {
            preHelloEof = true;
            Log.i(TAG, ep.kind + " " + ep.via + ": " + e.getMessage());
        } catch (IOException e) {
            // After the handshake this is how a session normally ends (host stop, unplug, Wi-Fi drop, USB probe switch).
            Log.i(TAG, ep.kind + " " + ep.via + (established[0] ? ": session ended: " : ": ") + e.getMessage());
        }
        return TransportPolicy.outcome(established[0], preHelloEof);
    }

    /** Runs one connection; sets established[0] once the handshake succeeded. Returns or throws when it is over. */
    private void sessionIo(Endpoint ep, boolean[] established) throws IOException {
        Socket s = new Socket();
        final PairingUri uri;
        synchronized (lock) {
            uri = state.pending();
            sessionUri = uri;
            socket = s;
        }
        Thread usbProbe = null;
        try {
            s.setTcpNoDelay(true);
            s.connect(new InetSocketAddress(ep.host, ep.port), ep.kind == Kind.USB ? USB_CONNECT_MS : WIFI_CONNECT_MS);
            Log.i(TAG, "connected to host over " + ep.kind + " (" + ep.via + ")");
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
                boolean wasPaired = state.isPaired();
                V4.Key identity = state.identity(store);   // may regenerate the identity and drop the pin: keeps the paired name in step
                if (wasPaired != state.isPaired()) listener.onStatusChanged();
                hs = new V4.Handshake(panelW, panelH, panelWidthMM10, panelHeightMM10, mode, V4.generateKey(), identity, hostKey,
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
                handshakeFailed(uri, sentConfirm ? ClientState.Reason.NO_PROOF : ClientState.Reason.UNEXPECTED_ANSWER);
                throw e;
            } catch (SocketTimeoutException e) {
                throw e;   // slow network, not a refusal: keep the state and retry
            } catch (IOException e) {
                // Closed (EOF/reset) before the host's confirm. Before its hello: nobody is serving (adb reverse is up, the host
                // is not listening, or it is restarting); nothing was refused and no secret was spent, so keep the state and
                // retry (and, in mode 0, count it: after a few rounds the screen says the Mac may not be running). After its
                // hello: the host refused us and sent nothing else.
                if (running && gotHostHello) handshakeFailed(uri, ClientState.Reason.REFUSED);
                if (!gotHostHello && (e instanceof EOFException || e instanceof SocketException)) throw new PreHelloEof("closed before the host hello");
                throw e;
            } catch (GeneralSecurityException e) {
                handshakeFailed(uri, ClientState.Reason.CRYPTO);
                throw new IOException("handshake crypto error");
            }
            s.setSoTimeout(0);
            long ms = (System.nanoTime() - t0) / 1_000_000;
            Log.i(TAG, "handshake ok over " + ep.kind + ": " + ms + " ms (ecdh " + hs.ecdhNanos / 1_000_000 + " ms), mode " + mode);
            if (uri != null) {
                // Address kept for later Wi-Fi connections: the link's LAN address, else the one this session used (if it was Wi-Fi).
                Endpoint keep = TransportPolicy.wifi(uri.host, uri.port, "link");
                if (keep == null && ep.kind == Kind.WIFI) keep = ep;
                try {
                    store.savePinned(uri.hostKey, uri.name, keep == null ? null : keep.host, keep == null ? 0 : keep.port);
                } catch (IOException e) {
                    handshakeFailed(uri, ClientState.Reason.STORE);
                    throw e;
                }
                state.paired(uri);
                Log.i(TAG, "paired with " + hostName);
            } else {
                if (ep.kind == Kind.WIFI) {
                    try { store.updateEndpoint(hostKey, ep.host, ep.port); } catch (IOException e) { Log.i(TAG, "could not remember the Wi-Fi address"); }
                }
            }
            state.connected();
            established[0] = true;
            policy.connected(ep.kind);
            setTransportLine(ep.kind == Kind.USB ? TransportLine.VIA_USB : TransportLine.VIA_WIFI);
            listener.onStatusChanged();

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
            if (ep.kind == Kind.WIFI) {
                usbProbe = new Thread(() -> probeUsb(s), "tdsp-usbprobe");
                usbProbe.start();
            }

            try {
                readRecords(in, rx, q);
            } finally {
                writer.interrupt();
            }
        } finally {
            if (usbProbe != null) usbProbe.interrupt();
            if (established[0]) policy.disconnected();
            try { s.close(); } catch (IOException ignored) {}
            synchronized (lock) { socket = null; sessionUri = null; }
        }
    }

    /**
     * While on Wi-Fi: every few seconds a cheap connect to the USB endpoint; when it succeeds the Wi-Fi session is closed so the next
     * round (USB first) takes over. The probe connection itself is closed unused (the host drops it as an unauthenticated peer).
     */
    private void probeUsb(Socket wifiSocket) {
        try {
            while (running && !wifiSocket.isClosed()) {
                Thread.sleep(250);
                if (!policy.shouldProbeUsb(nowMs())) continue;
                Socket probe = new Socket();
                boolean up = false;
                try {
                    probe.connect(new InetSocketAddress(TransportPolicy.USB_HOST, TransportPolicy.USB_PORT), USB_PROBE_CONNECT_MS);
                    up = true;
                } catch (IOException e) {
                    // no adb reverse: stay on Wi-Fi
                } finally {
                    try { probe.close(); } catch (IOException ignored) {}
                }
                if (up) {
                    Log.i(TAG, "USB is available again: switching from Wi-Fi");
                    policy.usbProbeSucceeded();
                    try { wifiSocket.close(); } catch (IOException ignored) {}
                    return;
                }
            }
        } catch (InterruptedException e) {
            // session ended
        }
    }

    /** A refused handshake: mode 1 ends the pairing attempt (the secret is single use); mode 0 counts toward the hint. */
    private void handshakeFailed(PairingUri uri, ClientState.Reason reason) {
        if (uri != null) {
            state.pairingFailed(uri, reason);
            Log.i(TAG, "pairing failed: " + reason);
        } else if (state.refused() == ClientState.REJECTS_BEFORE_HINT) {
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
