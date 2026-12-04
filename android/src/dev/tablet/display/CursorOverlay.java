package dev.tablet.display;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.util.Log;
import android.view.View;

import java.util.Locale;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Draws the Mac pointer locally above the video (S10). The host sends the cursor image (RGBA, premultiplied, with
 * hotspot) when it changes and the hotspot position in stream pixels as it moves; the position is applied as soon
 * as the packet arrives (any thread), and drawn on the next UI frame. Logs recv->draw pointer latency (S7).
 */
public class CursorOverlay extends View {
    private static final String TAG = "TabletDisplay";

    private final Paint paint = new Paint(Paint.FILTER_BITMAP_FLAG);
    /** Immutable snapshots: each is published through ONE volatile reference, so a draw never mixes fields (S11d, R3-004). */
    private static final class Image {
        final Bitmap bitmap;
        final int hotX, hotY;
        Image(Bitmap bitmap, int hotX, int hotY) { this.bitmap = bitmap; this.hotX = hotX; this.hotY = hotY; }
    }

    private static final class Pos {
        final boolean visible;
        final int x, y, streamW, streamH;
        Pos(boolean visible, int x, int y, int streamW, int streamH) {
            this.visible = visible; this.x = x; this.y = y; this.streamW = streamW; this.streamH = streamH;
        }
    }

    private volatile Image image;
    private volatile Pos pos;

    // Latency stats: oldest undrawn packet (worst case for the frame) and newest packet, both until the draw call.
    private final AtomicLong firstUndrawnNs = new AtomicLong();
    private volatile long newestRecvNs;
    private long sumOldestNs, sumNewestNs, maxOldestNs, draws;
    private long lastLogNs = System.nanoTime();
    private int packets; // guarded by this

    public CursorOverlay(Context context) {
        super(context);
        setWillNotDraw(false);
    }

    /** Any thread. */
    public void setImage(Bitmap b, int hotX, int hotY) {
        image = new Image(b, hotX, hotY);
        postInvalidate();
    }

    /** Any thread. recvNs = System.nanoTime() when the packet was read. */
    public void setPosition(boolean visible, int x, int y, int streamW, int streamH, long recvNs) {
        pos = new Pos(visible, x, y, streamW, streamH);
        newestRecvNs = recvNs;
        synchronized (this) { packets++; }
        firstUndrawnNs.compareAndSet(0, recvNs);
        postInvalidate();
    }

    /** Any thread: not streaming / disconnected. */
    public void hide() {
        Pos p = pos;
        pos = new Pos(false, p == null ? 0 : p.x, p == null ? 0 : p.y, p == null ? 0 : p.streamW, p == null ? 0 : p.streamH);
        postInvalidate();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        Image im = image;
        Pos cur = pos;   // one read each: the draw below only uses these snapshots
        if (cur != null && im != null && cur.visible && im.bitmap != null && cur.streamW > 0 && cur.streamH > 0) {
            canvas.save();
            canvas.scale(getWidth() / (float) cur.streamW, getHeight() / (float) cur.streamH);
            canvas.drawBitmap(im.bitmap, cur.x - im.hotX, cur.y - im.hotY, paint);
            canvas.restore();
        }
        long now = System.nanoTime();
        long first = firstUndrawnNs.getAndSet(0);
        if (first != 0) {
            long oldest = now - first, newest = now - newestRecvNs;
            sumOldestNs += oldest;
            sumNewestNs += newest;
            if (oldest > maxOldestNs) maxOldestNs = oldest;
            draws++;
        }
        if (now - lastLogNs >= 2_000_000_000L) {
            int p;
            synchronized (this) { p = packets; packets = 0; }
            if (p > 0 && draws > 0) {
                Log.i(TAG, String.format(Locale.US,
                        "cursor: %d position packets, %d overlay draws, recv->onDraw avg %.2f ms (newest packet) / %.2f ms (oldest undrawn packet), max %.2f ms",
                        p, draws, sumNewestNs / 1e6 / draws, sumOldestNs / 1e6 / draws, maxOldestNs / 1e6));
            }
            sumOldestNs = sumNewestNs = maxOldestNs = draws = 0;
            lastLogNs = now;
        }
    }
}
