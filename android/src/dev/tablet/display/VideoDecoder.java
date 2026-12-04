package dev.tablet.display;

import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Process;
import android.util.Log;
import android.view.Surface;

import java.io.IOException;
import java.util.Arrays;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;

/** Low-latency H.264 decoder rendering straight to a Surface, plus S7 stats logging. */
public class VideoDecoder {
    private static final String TAG = "TabletDisplay";
    private static final String MIME = "video/avc";
    private static final String PREFERRED = "OMX.qcom.video.decoder.avc";

    private final StreamClient client;
    private final Object lock = new Object();

    private Surface surface;
    private byte[] sps, pps;       // current codec config (with start codes)
    private volatile MediaCodec codec;
    private Thread outputThread;
    private boolean waitKey = true; // drop deltas until a keyframe after (re)start
    private Runnable firstFrameCallback;
    private volatile boolean firstFrameSent;

    private final ConcurrentHashMap<Long, Long> queuedAt = new ConcurrentHashMap<>();
    private final AtomicLong recvFrames = new AtomicLong();
    private final AtomicLong renderedFrames = new AtomicLong();
    private final AtomicLong recvRepeats = new AtomicLong();
    private final AtomicLong droppedFrames = new AtomicLong();
    private final AtomicLong decodeNanos = new AtomicLong();
    private final AtomicLong decodeSamples = new AtomicLong();
    private volatile boolean statsRunning = true;

    public VideoDecoder(StreamClient client) {
        this.client = client;
        Thread t = new Thread(this::statsLoop, "tdsp-stats");
        t.setDaemon(true);
        t.start();
    }

    public void setFirstFrameCallback(Runnable r) {
        firstFrameCallback = r;
    }

    public void setSurface(Surface s) {
        synchronized (lock) {
            surface = s;
            if (s == null) {
                stopCodec();
            } else if (sps != null) {
                startCodec();
                client.requestKeyframe();
            }
        }
    }

    /** Payload is Annex-B SPS+PPS. */
    public void onConfig(byte[] annexB) {
        byte[][] parts = splitSpsPps(annexB);
        if (parts == null) {
            Log.w(TAG, "config packet without SPS/PPS");
            return;
        }
        synchronized (lock) {
            if (Arrays.equals(parts[0], sps) && Arrays.equals(parts[1], pps) && codec != null) return;
            sps = parts[0];
            pps = parts[1];
            Log.i(TAG, "config: sps=" + sps.length + "B pps=" + pps.length + "B, (re)configuring decoder");
            stopCodec();
            if (surface != null) startCodec();
        }
    }

    /** isRepeat: a host static-screen flush frame (unchanged image): counted in fps, excluded from received->decoded. */
    public void onFrame(byte[] data, long ptsUs, boolean key, boolean isRepeat) {
        recvFrames.incrementAndGet();
        if (isRepeat) recvRepeats.incrementAndGet();
        synchronized (lock) {
            if (codec == null) return;
            if (waitKey) {
                if (!key) return;
                waitKey = false;
            }
            try {
                int idx = codec.dequeueInputBuffer(15000);
                if (idx < 0) {
                    // Decoder is behind: drop and resync from the next keyframe rather than queue stale data.
                    droppedFrames.incrementAndGet();
                    waitKey = true;
                    client.requestKeyframe();
                    return;
                }
                java.nio.ByteBuffer buf = codec.getInputBuffer(idx);
                buf.clear();
                buf.put(data);
                if (!isRepeat) queuedAt.put(ptsUs, System.nanoTime());
                codec.queueInputBuffer(idx, 0, data.length, ptsUs, key ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0);
            } catch (RuntimeException e) {
                Log.e(TAG, "queue input failed", e);
                resetLocked();
            }
        }
    }

    /** Called when the connection drops: release the decoder and forget the config. */
    public void reset() {
        synchronized (lock) {
            stopCodec();
            sps = pps = null;
            firstFrameSent = false;
        }
    }

    public void release() {
        reset();
    }

    private void resetLocked() {
        stopCodec();
        if (surface != null && sps != null) startCodec();
        client.requestKeyframe();
    }

    // Must hold lock.
    private void startCodec() {
        if (codec != null || surface == null || sps == null || pps == null) return;
        try {
            int w = client.getStreamWidth(), h = client.getStreamHeight();
            if (w <= 0 || h <= 0) return;
            MediaFormat format = MediaFormat.createVideoFormat(MIME, w, h);
            format.setByteBuffer("csd-0", java.nio.ByteBuffer.wrap(sps));
            format.setByteBuffer("csd-1", java.nio.ByteBuffer.wrap(pps));
            format.setInteger(MediaFormat.KEY_PRIORITY, 0);
            MediaCodec c = createDecoder(format);
            c.configure(format, surface, null, 0);
            c.start();
            codec = c;
            waitKey = true;
            queuedAt.clear();
            final MediaCodec mine = c;
            outputThread = new Thread(() -> outputLoop(mine), "tdsp-decode-out");
            outputThread.start();
            Log.i(TAG, "decoder started: " + c.getName() + " " + w + "x" + h);
        } catch (IOException | RuntimeException e) {
            Log.e(TAG, "decoder start failed", e);
            codec = null;
        }
    }

    private MediaCodec createDecoder(MediaFormat format) throws IOException {
        MediaCodecList list = new MediaCodecList(MediaCodecList.REGULAR_CODECS);
        String name = null;
        for (MediaCodecInfo info : list.getCodecInfos()) {
            if (info.isEncoder()) continue;
            boolean supports = false;
            for (String t : info.getSupportedTypes()) if (t.equalsIgnoreCase(MIME)) supports = true;
            if (!supports) continue;
            if (info.getName().equals(PREFERRED)) { name = info.getName(); break; }
            if (name == null && info.isHardwareAccelerated()) name = info.getName();
        }
        MediaCodec c = name != null ? MediaCodec.createByCodecName(name) : MediaCodec.createDecoderByType(MIME);
        try {
            if (c.getCodecInfo().getCapabilitiesForType(MIME)
                    .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
                Log.i(TAG, "low-latency feature enabled");
            }
        } catch (RuntimeException ignored) {}
        return c;
    }

    // Must hold lock.
    private void stopCodec() {
        MediaCodec c = codec;
        Thread t = outputThread;
        codec = null;
        outputThread = null;
        if (c == null) return;
        try { c.stop(); } catch (RuntimeException ignored) {}
        try { c.release(); } catch (RuntimeException ignored) {}
        if (t != null && t != Thread.currentThread()) {
            try { t.join(500); } catch (InterruptedException ignored) {}
        }
        queuedAt.clear();
    }

    private void outputLoop(MediaCodec c) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        MediaCodec.BufferInfo next = new MediaCodec.BufferInfo();
        try {
            while (true) {
                int idx = c.dequeueOutputBuffer(info, 10000);
                if (idx < 0) {
                    if (codec != c) return;
                    continue;
                }
                long now = System.nanoTime();
                noteDecoded(info.presentationTimeUs, now);
                // If more frames are already ready, keep only the newest.
                int n;
                while ((n = c.dequeueOutputBuffer(next, 0)) >= 0) {
                    c.releaseOutputBuffer(idx, false);
                    droppedFrames.incrementAndGet();
                    noteDecoded(next.presentationTimeUs, System.nanoTime());
                    idx = n;
                    info.set(next.offset, next.size, next.presentationTimeUs, next.flags);
                }
                c.releaseOutputBuffer(idx, true);
                renderedFrames.incrementAndGet();
                if (!firstFrameSent && codec == c) {
                    firstFrameSent = true;
                    Runnable cb = firstFrameCallback;
                    if (cb != null) cb.run();
                }
            }
        } catch (RuntimeException e) {
            if (codec != c) return; // we were stopped on purpose
            synchronized (lock) {
                if (codec != c) return;
                Log.e(TAG, "decoder error, resetting", e);
                resetLocked();
            }
        }
    }

    /** Splits Annex-B data into [SPS, PPS], each keeping a 4-byte start code. Null if either is missing. */
    private static byte[][] splitSpsPps(byte[] d) {
        byte[] sps = null, pps = null;
        int i = 0;
        int start = -1; // payload start of current NAL
        int n = d.length;
        java.util.ArrayList<int[]> nals = new java.util.ArrayList<>(); // {payloadStart, end}
        while (i + 2 < n) {
            if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1) {
                if (start >= 0) nals.add(new int[] {start, i});
                start = i + 3;
                i += 3;
            } else {
                i++;
            }
        }
        if (start >= 0) nals.add(new int[] {start, n});
        for (int[] r : nals) {
            int end = r[1];
            while (end > r[0] && d[end - 1] == 0 && end != n) end--; // trailing zero of next 4-byte start code
            if (end <= r[0]) continue;
            int type = d[r[0]] & 0x1f;
            byte[] out = new byte[4 + end - r[0]];
            out[3] = 1;
            System.arraycopy(d, r[0], out, 4, end - r[0]);
            if (type == 7) sps = out;
            else if (type == 8) pps = out;
        }
        return (sps != null && pps != null) ? new byte[][] {sps, pps} : null;
    }

    private void noteDecoded(long pts, long nowNanos) {
        Long t0 = queuedAt.remove(pts);
        if (t0 != null) {
            decodeNanos.addAndGet(nowNanos - t0);
            decodeSamples.incrementAndGet();
        }
    }

    private void statsLoop() {
        long last = System.nanoTime();
        while (statsRunning) {
            try { Thread.sleep(2000); } catch (InterruptedException e) { return; }
            long now = System.nanoTime();
            double secs = (now - last) / 1e9;
            last = now;
            long recv = recvFrames.getAndSet(0), rend = renderedFrames.getAndSet(0);
            long drop = droppedFrames.getAndSet(0), reps = recvRepeats.getAndSet(0);
            long ns = decodeNanos.getAndSet(0), cnt = decodeSamples.getAndSet(0);
            if (recv == 0 && rend == 0) continue;
            Log.i(TAG, String.format(java.util.Locale.US,
                    "stats: recv %.1f fps (of which repeat frames %.1f), rendered %.1f fps, dropped %d, avg received->decoded %.2f ms (real frames only, %d samples)",
                    recv / secs, reps / secs, rend / secs, drop, cnt > 0 ? ns / 1e6 / cnt : 0.0, cnt));
        }
    }
}
