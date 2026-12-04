package dev.tablet.display;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.os.Bundle;
import android.util.DisplayMetrics;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.util.Arrays;

/** Fullscreen landscape activity: SurfaceView for the decoded stream, status text, touch capture. */
public class MainActivity extends Activity implements SurfaceHolder.Callback, StreamClient.Listener {
    private static final long MOVE_INTERVAL_MS = 8;

    private SurfaceView surfaceView;
    private CursorOverlay cursor;
    private LinearLayout overlay;        // black screen with the status, hidden while video plays
    private TextView status;
    private TextView transport;          // small second line: USB / Wi-Fi
    private String notice;               // one-off message (e.g. camera permission denied), replaces the transport line
    private VideoDecoder decoder;
    private StreamClient client;
    private WifiDiscovery discovery;
    private AlertDialog confirmDialog;
    private PairingUri confirmUri;
    private long lastMoveMs;
    private static final int REQUEST_CAMERA = 1;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        surfaceView = new SurfaceView(this);
        root.addView(surfaceView, new FrameLayout.LayoutParams(-1, -1));
        cursor = new CursorOverlay(this);   // S10: local pointer above the video, below the status text
        root.addView(cursor, new FrameLayout.LayoutParams(-1, -1));
        overlay = new LinearLayout(this);
        overlay.setOrientation(LinearLayout.VERTICAL);
        overlay.setGravity(Gravity.CENTER);
        overlay.setBackgroundColor(Color.BLACK); // hides the last decoded frame while not streaming
        status = new TextView(this);
        status.setTextColor(Color.WHITE);
        status.setTextSize(28);
        status.setGravity(Gravity.CENTER);
        status.setText("Waiting for Mac…");
        overlay.addView(status, new LinearLayout.LayoutParams(-1, -2));
        transport = new TextView(this);
        transport.setTextColor(0xFF8A8A8A);   // subtle: only while waiting, never over the video
        transport.setTextSize(14);
        transport.setGravity(Gravity.CENTER);
        transport.setPadding(0, 16, 0, 32);
        overlay.addView(transport, new LinearLayout.LayoutParams(-1, -2));
        Button pair = new Button(this);
        pair.setText("Pair with a Mac");
        pair.setOnClickListener(v -> onPairTapped());
        overlay.addView(pair, new LinearLayout.LayoutParams(-2, -2));
        root.addView(overlay, new FrameLayout.LayoutParams(-1, -1));
        setContentView(root);
        hideSystemUi();

        DisplayMetrics dm = new DisplayMetrics();
        getWindowManager().getDefaultDisplay().getRealMetrics(dm);
        int panelW = Math.max(dm.widthPixels, dm.heightPixels);
        int panelH = Math.min(dm.widthPixels, dm.heightPixels);

        client = new StreamClient(panelW, panelH, new PairingStore(getFilesDir()), this);
        discovery = new WifiDiscovery(this);
        client.setDiscovery(discovery);
        takePairing();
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
        takePairing();
        updateStatusText();
    }

    /**
     * Applies a pairing link handed over through PairingInbox (in-process, validated, once): from PairingReceiverActivity (adb) or
     * from the in-app QR scanner. This activity is exported (launcher), so it deliberately reads NO pairing data or extras from its
     * own intent: any app can send those. A scanned link for a different Mac than the one this tablet is paired with needs the user's
     * confirmation first (the adb path stays as it was). The secret is never logged.
     */
    private void takePairing() {
        PairingInbox.Item item = PairingInbox.take();
        if (item == null) return;
        notice = null;
        if (item.expired) { client.rejectPairingUri("the pairing link expired, scan a new one"); return; }
        if (item.uri == null) { client.rejectPairingUri(); return; }
        PairingStore.Pinned pinned = client.pinned();
        if (item.fromQr && pinned != null && !Arrays.equals(pinned.hostKey, item.uri.hostKey)) { confirmReplace(item.uri, pinned); return; }
        client.setPairingUri(item.uri, item.fromQr);
    }

    /** Re-pairing with another Mac: name and key fingerprint of both, before the pin may be replaced. */
    private void confirmReplace(PairingUri uri, PairingStore.Pinned old) {
        dismissConfirm();
        confirmUri = uri;
        confirmDialog = new AlertDialog.Builder(this)
                .setTitle("Pair with a different Mac?")
                .setMessage("This tablet is paired with \"" + old.name + "\"\n" + Fingerprint.display(old.hostKey)
                        + "\n\nReplace it with \"" + uri.name + "\"\n" + Fingerprint.display(uri.hostKey)
                        + "\n\nThe Mac shows its key fingerprint in the pairing window.")
                .setCancelable(false)
                .setPositiveButton("Replace", (d, w) -> { PairingUri u = confirmUri; confirmUri = null; confirmDialog = null; client.setPairingUri(u, true); })
                .setNegativeButton("Keep current", (d, w) -> { dismissConfirm(); })
                .show();
    }

    /** Closes the confirmation (if open) and zeroes the link's secret: a link is never kept around unconfirmed. */
    private void dismissConfirm() {
        AlertDialog d = confirmDialog;
        PairingUri u = confirmUri;
        confirmDialog = null;
        confirmUri = null;
        if (u != null) u.wipe();
        if (d != null && d.isShowing()) d.dismiss();
    }

    /** "Pair with a Mac": the camera permission is asked only now, when the user taps the button. */
    private void onPairTapped() {
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) openScanner();
        else requestPermissions(new String[] {Manifest.permission.CAMERA}, REQUEST_CAMERA);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode != REQUEST_CAMERA) return;
        if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) openScanner();
        else {
            notice = "Camera permission denied. Allow it in Settings > Apps > Sparepane, or pair over USB.";
            updateStatusText();
        }
    }

    private void openScanner() {
        notice = null;
        startActivity(new Intent(this, ScanActivity.class));
    }

    private void updateStatusText() {
        status.setText(client.statusText());
        transport.setText(notice != null ? notice : client.transportText());
    }

    @Override
    protected void onStart() {
        super.onStart();
        takePairing();   // a scan that just finished left its link in the inbox
        updateStatusText();
        discovery.start();
        client.start();
    }

    @Override
    protected void onStop() {
        dismissConfirm();
        discovery.stop();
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
        overlay.setVisibility(streaming ? View.GONE : View.VISIBLE);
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
