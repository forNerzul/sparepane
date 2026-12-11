package dev.tablet.display;

import android.app.Activity;
import android.graphics.Insets;
import android.util.TypedValue;
import android.view.View;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;

/**
 * Edge-to-edge immersive fullscreen through the WindowInsets APIs (API 30+; the deprecated systemUiVisibility flags are gone).
 * Android 15+ forces edge-to-edge for apps targeting 35+, so the same code path serves the API 30 tablet and the API 36 phone.
 */
final class SystemUi {
    private SystemUi() {}

    /** Draw behind the bars and the cutout, then hide the bars (a swipe from an edge shows them briefly). Call again on focus. */
    static void immersive(Activity a) {
        Window w = a.getWindow();
        w.setDecorFitsSystemWindows(false);
        WindowManager.LayoutParams lp = w.getAttributes();
        lp.layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        w.setAttributes(lp);
        WindowInsetsController c = w.getInsetsController();
        if (c == null) return;   // decor not attached yet: onWindowFocusChanged calls this again
        c.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
        c.hide(WindowInsets.Type.systemBars());
    }

    /**
     * Keeps the content of `v` (texts, buttons) out of the cutout and any visible bar by padding it; the video surface is a
     * different view and stays full-bleed. `extra` pixels are added on every side.
     */
    static void padForInsets(View v, int extra) {
        v.setOnApplyWindowInsetsListener((view, insets) -> {
            Insets i = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
            view.setPadding(i.left + extra, i.top + extra, i.right + extra, i.bottom + extra);
            return insets;
        });
        v.requestApplyInsets();
    }

    static int dp(Activity a, int resId) { return a.getResources().getDimensionPixelSize(resId); }

    static void textSize(android.widget.TextView t, Activity a, int dimenRes) {
        t.setTextSize(TypedValue.COMPLEX_UNIT_PX, a.getResources().getDimension(dimenRes));
    }
}
