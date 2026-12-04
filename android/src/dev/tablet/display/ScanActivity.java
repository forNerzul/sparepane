package dev.tablet.display;

import android.app.Activity;
import android.graphics.Color;
import android.hardware.Camera;
import android.os.Bundle;
import android.util.Log;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.io.IOException;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * "Pair with a Mac": camera preview that looks for the pairing QR the Mac shows. Internal only (android:exported="false", no intent
 * filter): MainActivity starts it after the user tapped the button and the CAMERA permission was granted. A decoded
 * {@code sparepane://pair?...} text goes to {@link PairingInbox#offerScanned} (validated there) and this screen closes; other QR codes
 * are ignored. Uses the legacy android.hardware.Camera API: on this 2014 tablet (API 30, LineageOS) it is the dependable path, and
 * it hands out NV21 frames whose luma plane is exactly what ZXing wants. The camera is released as soon as the activity pauses.
 * Nothing from the QR (it holds the pairing secret) is logged.
 */
@SuppressWarnings("deprecation")
public class ScanActivity extends Activity implements SurfaceHolder.Callback, Camera.PreviewCallback {
    private static final String TAG = "TabletDisplay";

    private SurfaceView surface;
    private FrameLayout root;
    private TextView hint;
    private Camera camera;
    private boolean surfaceReady;
    private int previewW, previewH, displayRotation;
    private volatile boolean decoding;
    private volatile boolean done;
    private int frames;
    private final ExecutorService decoder = Executors.newSingleThreadExecutor();

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        surface = new SurfaceView(this);
        root.addView(surface, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.VERTICAL);
        bar.setGravity(Gravity.CENTER_HORIZONTAL);
        bar.setBackgroundColor(0x99000000);
        hint = new TextView(this);
        hint.setTextColor(Color.WHITE);
        SystemUi.textSize(hint, this, R.dimen.text_scan_hint);
        hint.setGravity(Gravity.CENTER);
        int pad = SystemUi.dp(this, R.dimen.gap_small);
        hint.setPadding(pad * 2, pad, pad * 2, pad / 2);
        hint.setText(R.string.scan_hint);
        Button cancel = new Button(this);
        cancel.setText(R.string.scan_cancel);
        cancel.setOnClickListener(v -> finish());
        bar.addView(hint);
        bar.addView(cancel, new LinearLayout.LayoutParams(-2, -2));
        root.addView(bar, new FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM));
        setContentView(root);
        surface.getHolder().addCallback(this);
        SystemUi.immersive(this);
        SystemUi.padForInsets(bar, 0);   // the preview is full-bleed; the hint and Cancel stay clear of the cutout and bars
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) SystemUi.immersive(this);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (surfaceReady) openCamera();
    }

    @Override
    protected void onPause() {
        releaseCamera();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        decoder.shutdownNow();
        super.onDestroy();
    }

    @Override public void surfaceCreated(SurfaceHolder holder) { surfaceReady = true; openCamera(); }
    @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}
    @Override public void surfaceDestroyed(SurfaceHolder holder) { surfaceReady = false; releaseCamera(); }

    private void openCamera() {
        if (camera != null || done) return;
        try {
            int id = 0;
            Camera.CameraInfo info = new Camera.CameraInfo();
            for (int i = 0; i < Camera.getNumberOfCameras(); i++) {
                Camera.getCameraInfo(i, info);
                if (info.facing == Camera.CameraInfo.CAMERA_FACING_BACK) { id = i; break; }
            }
            Camera.getCameraInfo(id, info);
            Camera c = Camera.open(id);
            camera = c;   // owned from here on, so a failure below still releases it (no camera left held by the process)
            Camera.Parameters p = c.getParameters();
            Camera.Size best = null;
            for (Camera.Size s : p.getSupportedPreviewSizes()) {   // closest to 1280x720 (enough detail, cheap to decode)
                if (best == null || Math.abs(s.width * s.height - 1280 * 720) < Math.abs(best.width * best.height - 1280 * 720)) best = s;
            }
            if (best != null) p.setPreviewSize(best.width, best.height);
            List<String> modes = p.getSupportedFocusModes();
            if (modes != null && modes.contains(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE)) p.setFocusMode(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE);
            else if (modes != null && modes.contains(Camera.Parameters.FOCUS_MODE_AUTO)) p.setFocusMode(Camera.Parameters.FOCUS_MODE_AUTO);
            p.setPreviewFormat(android.graphics.ImageFormat.NV21);
            c.setParameters(p);
            previewW = p.getPreviewSize().width;
            previewH = p.getPreviewSize().height;
            int rotation = getDisplay().getRotation();
            int degrees = rotation == Surface.ROTATION_90 ? 90 : rotation == Surface.ROTATION_180 ? 180 : rotation == Surface.ROTATION_270 ? 270 : 0;
            int orientation = info.facing == Camera.CameraInfo.CAMERA_FACING_FRONT ? (360 - (info.orientation + degrees) % 360) % 360
                    : (info.orientation - degrees + 360) % 360;
            c.setDisplayOrientation(orientation);
            fitPreview(orientation);
            c.setPreviewDisplay(surface.getHolder());
            c.setPreviewCallback(this);
            c.startPreview();
            Log.i(TAG, "scanner: camera " + id + " preview " + previewW + "x" + previewH + " orientation " + orientation);
        } catch (RuntimeException | IOException e) {
            Log.i(TAG, "scanner: camera unavailable: " + e.getMessage());
            hint.setText(R.string.scan_camera_unavailable);
            releaseCamera();
        }
    }

    /** Letterboxes the preview to its aspect ratio (rotated by the display orientation) inside the screen. */
    private void fitPreview(int orientation) {
        boolean swap = orientation % 180 == 90;
        float aspect = swap ? (float) previewH / previewW : (float) previewW / previewH;
        int sw = root.getWidth() > 0 ? root.getWidth() : getResources().getDisplayMetrics().widthPixels;
        int sh = root.getHeight() > 0 ? root.getHeight() : getResources().getDisplayMetrics().heightPixels;
        int w = sw, h = Math.round(sw / aspect);
        if (h > sh) { h = sh; w = Math.round(sh * aspect); }
        surface.setLayoutParams(new FrameLayout.LayoutParams(w, h, Gravity.CENTER));
    }

    private void releaseCamera() {
        Camera c = camera;
        camera = null;
        if (c != null) {
            try { c.setPreviewCallback(null); c.stopPreview(); } catch (RuntimeException ignored) {}
            c.release();
        }
    }

    @Override
    public void onPreviewFrame(final byte[] data, Camera cam) {
        if (done || decoding || data == null) return;
        decoding = true;
        final boolean harder = (++frames % 3) == 0;   // every third attempt takes the slower, more thorough pass
        final int w = previewW, h = previewH;
        try {
            decoder.execute(() -> {
                try {
                    String text = QrDecoder.decodeLuma(data, w, h, harder);
                    if (text != null) onDecoded(text);
                } catch (RuntimeException e) {
                    // A malformed frame or link must not kill the app: skip it and keep scanning (never log the payload).
                    Log.i(TAG, "scanner: frame skipped (" + e.getClass().getSimpleName() + ")");
                } finally {
                    decoding = false;
                }
            });
        } catch (RuntimeException rejected) {
            decoding = false;   // activity is closing
        }
    }

    private void onDecoded(String text) {
        if (!text.startsWith(PairingUri.PREFIX)) {
            runOnUiThread(() -> hint.setText(R.string.scan_not_ours));
            return;
        }
        if (done) return;
        done = true;
        PairingInbox.offerScanned(text);   // validated there; MainActivity takes it when it resumes
        runOnUiThread(this::finish);
    }
}
