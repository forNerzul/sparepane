package dev.tablet.display;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;

/**
 * The only door for pairing links from outside the app. Declared in the manifest with android:permission="android.permission.DUMP"
 * (signature|privileged|development: held by the adb shell user, not granted to ordinary apps), so the system refuses to start it
 * for any other caller. It has no UI: it validates the link (string extra `pairing_uri`, as sent by run.sh and the Mac app, or
 * the data of the intent), hands it to {@link PairingInbox}, opens MainActivity without any pairing data and finishes.
 * The extra/data is removed from this intent after use and the secret is never logged.
 */
public class PairingReceiverActivity extends Activity {
    static final String EXTRA_PAIRING_URI = "pairing_uri";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        Intent in = getIntent();
        // A recreated or Recents-relaunched receiver gets the original intent again: only a genuinely new launch counts.
        boolean fresh = savedInstanceState == null && (in.getFlags() & Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) == 0;
        String raw = null;
        boolean has = false;
        if (in.hasExtra(EXTRA_PAIRING_URI)) {
            has = true;
            raw = in.getStringExtra(EXTRA_PAIRING_URI);   // null when it is not a String
            in.removeExtra(EXTRA_PAIRING_URI);
        }
        if (in.getData() != null) {
            if (raw == null) raw = in.getDataString();
            has = true;
            in.setData(null);
        }
        setIntent(in);
        if (fresh && has) PairingInbox.offer(raw);
        startActivity(new Intent(this, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        finish();
    }
}
