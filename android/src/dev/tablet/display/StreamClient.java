package dev.tablet.display;

import android.util.Log;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.LinkedBlockingQueue;

/** TCP client for the TDSP protocol (S5). Connects to 127.0.0.1:7070 and retries every second. */
public class StreamClient {
    public interface Listener {
        void onDisconnected();
        /** The host closed the connection right after our hello, without answering: token (or version) rejected. */
        void onTokenRejected(boolean rejected);
        /** S10: cursor image, RGBA premultiplied, hotspot in pixels. Network thread. */
        void onCursorImage(int width, int height, int hotX, int hotY, byte[] rgba);
        /** S10: pointer hotspot in stream pixels; recvNs = System.nanoTime() when read. Network thread. */
        void onCursorPosition(boolean visible, int x, int y, long recvNs);
    }

    private static final String TAG = "TabletDisplay";
    private static final int PORT = 7070;
    private static final int VERSION = 3;
    private static final int TYPE_CONFIG = 1;
    private static final int TYPE_CURSOR_POSITION = 3;
    private static final int TYPE_CURSOR_IMAGE = 4;
    private static final int MAX_CURSOR_EDGE = 256;
    private static final int TYPE_TOUCH = 10;
    private static final int TYPE_REQUEST_KEYFRAME = 11;
    private static final int REJECTS_BEFORE_HINT = 2;
    private static final int MAX_PAYLOAD = 8 * 1024 * 1024;

    private final int panelW, panelH;
    private final Listener listener;
    private volatile VideoDecoder decoder;
    private volatile boolean running;
    private volatile Thread thread;
    private volatile Socket socket;
    private volatile LinkedBlockingQueue<byte[]> outQueue; // null when not connected
    private volatile int streamW, streamH;
    private volatile int rejects;     // consecutive EOFs between our hello and the host hello
    private volatile byte[] token; // UTF-8, 1..64 bytes; null = do not connect

    public StreamClient(int panelW, int panelH, Listener listener) {
        this.panelW = panelW;
        this.panelH = panelH;
        this.listener = listener;
    }

    public void setDecoder(VideoDecoder d) {
        decoder = d;
    }

    /** Sets the session token (S3/S5). Null/empty/over 64 bytes means "no token": the client does not connect. */
    public void setToken(String t) {
        byte[] b = t == null ? null : t.getBytes(StandardCharsets.UTF_8);
        if (b != null && (b.length < 1 || b.length > 64)) b = null;
        byte[] old = token;
        token = b;
        if (!java.util.Arrays.equals(old, b)) rejects = 0;
        if (!java.util.Arrays.equals(old, b)) closeSocket(); // reconnect with the new token
    }

    public boolean isTokenRejected() { return rejects >= REJECTS_BEFORE_HINT; }

    public boolean hasToken() { return token != null; }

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
                if (token != null) session();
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
        socket = s;
        try {
            s.setTcpNoDelay(true);
            s.connect(new InetSocketAddress("127.0.0.1", PORT), 1000);
            Log.i(TAG, "connected to host");
            OutputStream out = s.getOutputStream();
            DataInputStream in = new DataInputStream(new java.io.BufferedInputStream(s.getInputStream(), 65536));

            byte[] tok = token;
            if (tok == null) throw new IOException("no token");
            byte[] hello = new byte[11 + tok.length];
            hello[0] = 'T'; hello[1] = 'D'; hello[2] = 'S'; hello[3] = 'P';
            hello[4] = 0; hello[5] = VERSION;
            hello[6] = (byte) (panelW >> 8); hello[7] = (byte) panelW;
            hello[8] = (byte) (panelH >> 8); hello[9] = (byte) panelH;
            hello[10] = (byte) tok.length;
            System.arraycopy(tok, 0, hello, 11, tok.length);
            out.write(hello);
            out.flush();

            byte[] host = new byte[10];
            try {
                in.readFully(host);
            } catch (java.io.EOFException e) {
                // Closed right after our hello with no host hello: the host refused it (wrong token/version).
                if (running && token != null && ++rejects == REJECTS_BEFORE_HINT) listener.onTokenRejected(true);
                throw e;
            }
            if (rejects != 0) { rejects = 0; listener.onTokenRejected(false); }
            if (host[0] != 'T' || host[1] != 'D' || host[2] != 'S' || host[3] != 'P') {
                throw new IOException("bad host hello magic");
            }
            int version = ((host[4] & 0xff) << 8) | (host[5] & 0xff);
            if (version != VERSION) throw new IOException("unsupported version " + version);
            streamW = ((host[6] & 0xff) << 8) | (host[7] & 0xff);
            streamH = ((host[8] & 0xff) << 8) | (host[9] & 0xff);
            Log.i(TAG, "host hello: stream " + streamW + "x" + streamH + ", panel " + panelW + "x" + panelH);

            // Writer thread so UI-thread touch sends never touch the socket directly.
            final LinkedBlockingQueue<byte[]> q = new LinkedBlockingQueue<>();
            outQueue = q;
            Thread writer = new Thread(() -> {
                try {
                    while (true) {
                        byte[] p = q.take();
                        out.write(p);
                        out.flush();
                    }
                } catch (IOException | InterruptedException e) {
                    closeSocket();
                }
            }, "tdsp-write");
            writer.start();

            try {
                requestKeyframe();
                byte[] header = new byte[13];
                byte[] cur = new byte[12];
                while (running) {
                    int type = in.readUnsignedByte();
                    if (type == TYPE_CURSOR_POSITION) {            // u8 flags, u16 x, u16 y
                        in.readFully(cur, 0, 5);
                        long recv = System.nanoTime();
                        listener.onCursorPosition((cur[0] & 1) != 0, ((cur[1] & 0xff) << 8) | (cur[2] & 0xff),
                                ((cur[3] & 0xff) << 8) | (cur[4] & 0xff), recv);
                        continue;
                    }
                    if (type == TYPE_CURSOR_IMAGE) {               // u16 w, h, hotX, hotY, u32 length, RGBA
                        in.readFully(cur, 0, 12);
                        int cw = ((cur[0] & 0xff) << 8) | (cur[1] & 0xff), ch = ((cur[2] & 0xff) << 8) | (cur[3] & 0xff);
                        int hx = ((cur[4] & 0xff) << 8) | (cur[5] & 0xff), hy = ((cur[6] & 0xff) << 8) | (cur[7] & 0xff);
                        int clen = ((cur[8] & 0xff) << 24) | ((cur[9] & 0xff) << 16) | ((cur[10] & 0xff) << 8) | (cur[11] & 0xff);
                        if (cw < 1 || ch < 1 || cw > MAX_CURSOR_EDGE || ch > MAX_CURSOR_EDGE || clen != cw * ch * 4)
                            throw new IOException("bad cursor image " + cw + "x" + ch + " len " + clen);
                        byte[] rgba = new byte[clen];
                        in.readFully(rgba);
                        listener.onCursorImage(cw, ch, Math.min(hx, cw - 1), Math.min(hy, ch - 1), rgba);
                        continue;
                    }
                    if (type != TYPE_CONFIG && type != 2) throw new IOException("unknown packet type " + type);
                    in.readFully(header);
                    boolean key = (header[0] & 1) != 0;
                    boolean repeat = (header[0] & 2) != 0;
                    long pts = 0;
                    for (int i = 0; i < 8; i++) pts = (pts << 8) | (header[1 + i] & 0xff);
                    int len = ((header[9] & 0xff) << 24) | ((header[10] & 0xff) << 16)
                            | ((header[11] & 0xff) << 8) | (header[12] & 0xff);
                    if (len < 0 || len > MAX_PAYLOAD) throw new IOException("bad payload length " + len);
                    byte[] payload = new byte[len];
                    in.readFully(payload);
                    VideoDecoder d = decoder;
                    if (d == null) continue;
                    if (type == TYPE_CONFIG) d.onConfig(payload);
                    else d.onFrame(payload, pts, key, repeat);
                }
            } finally {
                writer.interrupt();
            }
        } finally {
            closeSocket();
            socket = null;
        }
    }
}
