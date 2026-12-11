package dev.tablet.display;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Rect;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.ImageView;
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
    private TextView hint;               // short advice under it
    private int notice;                  // string resource of a one-off message (e.g. camera permission denied), 0 = none; replaces the transport line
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
        overlay.setBackgroundColor(0xFF0B0E24); // opaque: hides the last decoded frame while not streaming
        ImageView logo = new ImageView(this);
        logo.setImageResource(R.mipmap.ic_launcher);
        logo.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        int logoSize = SystemUi.dp(this, R.dimen.logo_size);
        LinearLayout.LayoutParams logoLp = new LinearLayout.LayoutParams(logoSize, logoSize);
        logoLp.bottomMargin = SystemUi.dp(this, R.dimen.logo_gap);
        overlay.addView(logo, logoLp);
        status = text(R.dimen.text_status, Color.WHITE);
        overlay.addView(status, column(0));
        transport = text(R.dimen.text_transport, 0xFF8E96BD);   // subtle: only while waiting, never over the video
        overlay.addView(transport, column(SystemUi.dp(this, R.dimen.gap_small)));
        hint = text(R.dimen.text_hint, 0xFFC4C9E6);
        overlay.addView(hint, column(SystemUi.dp(this, R.dimen.gap_small)));
        Button pair = new Button(this);
        pair.setText(R.string.pair_button);
        pair.setAllCaps(false);
        pair.setTextColor(0xFF0B0E24);
        SystemUi.textSize(pair, this, R.dimen.text_button);
        pair.setMinHeight(SystemUi.dp(this, R.dimen.button_min_height));
        pair.setPadding(SystemUi.dp(this, R.dimen.button_pad_h), 0, SystemUi.dp(this, R.dimen.button_pad_h), 0);
        GradientDrawable pill = new GradientDrawable();
        pill.setColor(0xFF4FE3D6);
        pill.setCornerRadius(SystemUi.dp(this, R.dimen.button_min_height));
        pair.setBackground(pill);
        pair.setOnClickListener(v -> onPairTapped());
        LinearLayout.LayoutParams pairLp = new LinearLayout.LayoutParams(-2, -2);
        pairLp.topMargin = SystemUi.dp(this, R.dimen.gap_large);
        overlay.addView(pair, pairLp);
        SystemUi.padForInsets(overlay, SystemUi.dp(this, R.dimen.screen_padding));
        root.addView(overlay, new FrameLayout.LayoutParams(-1, -1));
        setContentView(root);
        SystemUi.immersive(this);

        // The whole physical panel (maximum window bounds: physical pixels, cutout and bars included), landscape order.
        Rect panel = getWindowManager().getMaximumWindowMetrics().getBounds();
        int[] size = PanelGeometry.panelSize(panel.width(), panel.height());
        int panelW = size[0], panelH = size[1];

        // Physical size (landscape, tenths of a mm) from the display's real dpi; {0, 0} when unknown or implausible.
        int[] mm10 = {0, 0};
        android.view.Display display = getDisplay();
        if (display != null) {
            android.util.DisplayMetrics dm = new android.util.DisplayMetrics();
            display.getRealMetrics(dm);
            mm10 = PanelGeometry.physicalMM10(dm.widthPixels, dm.heightPixels, dm.xdpi, dm.ydpi);
            android.util.Log.i("MainActivity", "panel " + panelW + "x" + panelH + ", dpi " + dm.xdpi + "x" + dm.ydpi
                    + ", physical " + mm10[0] / 10.0 + "x" + mm10[1] / 10.0 + " mm");
        }

        client = new StreamClient(panelW, panelH, mm10[0], mm10[1], new PairingStore(getFilesDir()), this);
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
        notice = 0;
        if (item.expired) { client.rejectPairingUri(ClientState.Reason.LINK_EXPIRED); return; }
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
                .setTitle(R.string.confirm_title)
                .setMessage(getString(R.string.confirm_message, old.name, Fingerprint.display(old.hostKey), uri.name, Fingerprint.display(uri.hostKey)))
                .setCancelable(false)
                .setPositiveButton(R.string.confirm_replace, (d, w) -> { PairingUri u = confirmUri; confirmUri = null; confirmDialog = null; client.setPairingUri(u, true); })
                .setNegativeButton(R.string.confirm_keep, (d, w) -> { dismissConfirm(); })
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
            notice = R.string.camera_denied;
            updateStatusText();
        }
    }

    private void openScanner() {
        notice = 0;
        startActivity(new Intent(this, ScanActivity.class));
    }

    private void updateStatusText() {
        ClientState.Status st = client.status();
        switch (st) {
            case PAIRING: status.setText(getString(R.string.status_pairing, client.statusArg())); break;
            case FAILED: status.setText(getString(R.string.status_failed, getString(reasonRes(client.failure())))); break;
            case NOT_PAIRED: status.setText(R.string.status_not_paired); break;
            case WAITING_HINT: status.setText(R.string.status_waiting_hint); break;
            default: status.setText(R.string.status_waiting); break;
        }
        int line = notice != 0 ? notice : transportRes(client.transportLine());
        transport.setText(line == 0 ? "" : getString(line));
        transport.setVisibility(line == 0 ? View.GONE : View.VISIBLE);
        int h = st == ClientState.Status.NOT_PAIRED ? R.string.hint_not_paired
                : st == ClientState.Status.WAITING || st == ClientState.Status.WAITING_HINT ? R.string.hint_waiting : 0;
        if (h == 0) hint.setVisibility(View.GONE);
        else { hint.setText(h); hint.setVisibility(View.VISIBLE); }
    }

    static int reasonRes(ClientState.Reason r) {
        if (r == null) return R.string.reason_link_invalid;
        switch (r) {
            case EXPIRED: return R.string.reason_expired;
            case LINK_EXPIRED: return R.string.reason_link_expired;
            case UNEXPECTED_ANSWER: return R.string.reason_unexpected_answer;
            case NO_PROOF: return R.string.reason_no_proof;
            case REFUSED: return R.string.reason_refused;
            case CRYPTO: return R.string.reason_crypto;
            case STORE: return R.string.reason_store;
            default: return R.string.reason_link_invalid;
        }
    }

    static int transportRes(TransportLine t) {
        switch (t) {
            case VIA_USB: return R.string.transport_via_usb;
            case VIA_WIFI: return R.string.transport_via_wifi;
            case WIFI_SEARCHING: return R.string.transport_wifi_searching;
            case WIFI_STORED_SILENT: return R.string.transport_wifi_stored_silent;
            case WIFI_FOUND_SILENT: return R.string.transport_wifi_found_silent;
            default: return 0;
        }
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
        if (hasFocus) SystemUi.immersive(this);
    }

    private TextView text(int sizeRes, int color) {
        TextView t = new TextView(this);
        t.setMaxWidth(SystemUi.dp(this, R.dimen.content_max_width));
        t.setTextColor(color);
        SystemUi.textSize(t, this, sizeRes);
        t.setGravity(Gravity.CENTER);
        return t;
    }

    private static LinearLayout.LayoutParams column(int topMargin) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-2, -2);
        lp.topMargin = topMargin;
        return lp;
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
        int x = PanelGeometry.mapAxis(e.getX(eventIndex), w, sw);
        int y = PanelGeometry.mapAxis(e.getY(eventIndex), h, sh);
        client.sendTouch(action, index, count, x, y);
    }
}
