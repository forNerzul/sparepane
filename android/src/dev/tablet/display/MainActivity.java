package dev.tablet.display;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.os.Bundle;
import android.util.DisplayMetrics;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.TextView;

/** Fullscreen landscape activity: SurfaceView for the decoded stream, status text, touch capture. */
public class MainActivity extends Activity implements SurfaceHolder.Callback, StreamClient.Listener {
    private static final long MOVE_INTERVAL_MS = 8;

    private SurfaceView surfaceView;
    private CursorOverlay cursor;
    private TextView status;
    private VideoDecoder decoder;
    private StreamClient client;
    private long lastMoveMs;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        surfaceView = new SurfaceView(this);
        root.addView(surfaceView, new FrameLayout.LayoutParams(-1, -1));
        cursor = new CursorOverlay(this);   // S10: local pointer above the video, below the status text
        root.addView(cursor, new FrameLayout.LayoutParams(-1, -1));
        status = new TextView(this);
        status.setTextColor(Color.WHITE);
        status.setBackgroundColor(Color.BLACK); // hides the last decoded frame while not streaming
        status.setTextSize(28);
        status.setGravity(Gravity.CENTER);
        status.setText("Waiting for Mac…");
        root.addView(status, new FrameLayout.LayoutParams(-1, -1));
        setContentView(root);
        hideSystemUi();

        DisplayMetrics dm = new DisplayMetrics();
        getWindowManager().getDefaultDisplay().getRealMetrics(dm);
        int panelW = Math.max(dm.widthPixels, dm.heightPixels);
        int panelH = Math.min(dm.widthPixels, dm.heightPixels);

        client = new StreamClient(panelW, panelH, new PairingStore(getFilesDir()), this);
        // A recreated activity (process death / config change) or a relaunch from Recents gets the ORIGINAL launch
        // intent again: its token may be older than the stored one, so only a genuinely new launch may apply it.
        boolean fromHistory = (getIntent().getFlags() & Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0;
        applyPairingIntent(savedInstanceState == null && !fromHistory ? getIntent() : null);
        updateStatusText();
        decoder = new VideoDecoder(client);
        client.setDecoder(decoder);
        decoder.setFirstFrameCallback(() -> runOnUiThread(() -> setStreaming(true)));
        surfaceView.getHolder().addCallback(this);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        applyPairingIntent(intent);
        updateStatusText();
    }

    static final String EXTRA_PAIRING_URI = "pairing_uri";

    /**
     * Takes a pairing URI from the launching intent: the string extra `pairing_uri` (`am start --es pairing_uri '<uri>'`, from
     * run.sh and the menu app: extras are not logged by ActivityTaskManager) or the data of a VIEW sparepane://pair?... intent
     * (the QR scanner, later). Strictly validated; held in memory until pairing succeeds or fails; the secret is never logged.
     * Both are dropped from the intent after use so a recreate or Recents relaunch cannot replay them. Callers apply the same
     * new-launch / onNewIntent rules to both paths (see onCreate).
     */
    private void applyPairingIntent(Intent intent) {
        if (intent == null) return;
        String raw = null;
        boolean has = false;
        if (intent.hasExtra(EXTRA_PAIRING_URI)) {
            has = true;
            raw = intent.getStringExtra(EXTRA_PAIRING_URI);   // null when it is not a String
            intent.removeExtra(EXTRA_PAIRING_URI);
        }
        if (Intent.ACTION_VIEW.equals(intent.getAction()) && intent.getData() != null) {
            if (raw == null) raw = intent.getDataString();
            has = true;
            intent.setData(null);
        }
        if (!has) return;
        setIntent(intent);
        if (raw == null || !raw.startsWith("sparepane:")) return;
        PairingUri uri = PairingUri.parse(raw);
        if (uri == null) client.rejectPairingUri();
        else client.setPairingUri(uri);
    }

    private void updateStatusText() {
        status.setText(client.statusText());
    }

    @Override
    protected void onStart() {
        super.onStart();
        client.start();
    }

    @Override
    protected void onStop() {
        client.stop();
        decoder.release();
        setStreaming(false);
        super.onStop();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) hideSystemUi();
    }

    private void hideSystemUi() {
        getWindow().getDecorView().setSystemUiVisibility(
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                | View.SYSTEM_UI_FLAG_FULLSCREEN
                | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                | View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION);
    }

    private void setStreaming(boolean streaming) {
        status.setVisibility(streaming ? View.GONE : View.VISIBLE);
        if (!streaming) cursor.hide();
        if (streaming) getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        else getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
    }

    // StreamClient.Listener (called from the network thread)
    @Override
    public void onDisconnected() {
        cursor.hide();
        runOnUiThread(() -> setStreaming(false));
    }

    @Override
    public void onCursorImage(int width, int height, int hotX, int hotY, byte[] rgba) {
        android.graphics.Bitmap b = android.graphics.Bitmap.createBitmap(width, height, android.graphics.Bitmap.Config.ARGB_8888);
        b.copyPixelsFromBuffer(java.nio.ByteBuffer.wrap(rgba));   // RGBA premultiplied = ARGB_8888 memory layout
        cursor.setImage(b, hotX, hotY);
    }

    @Override
    public void onCursorPosition(boolean visible, int x, int y, long recvNs) {
        cursor.setPosition(visible, x, y, client.getStreamWidth(), client.getStreamHeight(), recvNs);
    }

    @Override
    public void onStatusChanged() {
        runOnUiThread(this::updateStatusText);
    }

    // SurfaceHolder.Callback
    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        decoder.setSurface(holder.getSurface());
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        decoder.setSurface(null);
    }

    @Override
    public boolean onTouchEvent(MotionEvent e) {
        int w = surfaceView.getWidth(), h = surfaceView.getHeight();
        int sw = client.getStreamWidth(), sh = client.getStreamHeight();
        if (w <= 0 || h <= 0 || sw <= 0 || sh <= 0) return true;
        int count = e.getPointerCount();
        switch (e.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                sendTouch(0, 0, count, e, 0, w, h, sw, sh);
                break;
            case MotionEvent.ACTION_POINTER_DOWN:
                sendTouch(0, e.getActionIndex(), count, e, e.getActionIndex(), w, h, sw, sh);
                break;
            case MotionEvent.ACTION_MOVE: {
                long now = android.os.SystemClock.uptimeMillis();
                if (now - lastMoveMs < MOVE_INTERVAL_MS) break; // coalesce: drop, next one carries latest position
                lastMoveMs = now;
                for (int i = 0; i < Math.min(count, 2); i++) sendTouch(1, i, count, e, i, w, h, sw, sh);
                break;
            }
            case MotionEvent.ACTION_POINTER_UP:
                sendTouch(2, e.getActionIndex(), count, e, e.getActionIndex(), w, h, sw, sh);
                break;
            case MotionEvent.ACTION_UP:
                sendTouch(2, 0, count, e, 0, w, h, sw, sh);
                break;
            case MotionEvent.ACTION_CANCEL:
                sendTouch(3, 0, count, e, 0, w, h, sw, sh);
                break;
            default:
                break;
        }
        return true;
    }

    private void sendTouch(int action, int index, int count, MotionEvent e, int eventIndex,
                           int w, int h, int sw, int sh) {
        if (index > 1) return; // protocol carries pointer index 0 or 1 only
        int x = clamp(Math.round(e.getX(eventIndex) * sw / w), sw - 1);
        int y = clamp(Math.round(e.getY(eventIndex) * sh / h), sh - 1);
        client.sendTouch(action, index, count, x, y);
    }

    private static int clamp(int v, int max) {
        return Math.max(0, Math.min(v, max));
    }
}
