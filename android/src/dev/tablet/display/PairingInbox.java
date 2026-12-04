package dev.tablet.display;

/**
 * In-process hand-off of a pairing link from {@link PairingReceiverActivity} (the only component that accepts links from
 * outside, and only from callers holding android.permission.DUMP, i.e. adb) to {@link MainActivity}. MainActivity itself reads
 * no pairing data or extras from its intent: anyone can start it. The link is validated before it is stored, held in memory
 * only (never persisted, never logged), delivered at most once, and dropped after {@link #TTL_MS}.
 * The QR scanner (T4) calls {@link #offer} directly. No android.* dependency, so the plain-JVM test covers it.
 */
public final class PairingInbox {
    private PairingInbox() {}

    public static final long TTL_MS = 5 * 60 * 1000L;

    /** What {@link #take} hands out: a validated URI, or (uri == null) a link that failed validation. */
    public static final class Item {
        public final PairingUri uri;
        Item(PairingUri uri) { this.uri = uri; }
    }

    private static Item item;
    private static long offeredAtMs;

    public static void offer(String raw) { offer(raw, System.currentTimeMillis()); }

    /** Validates {@code raw} and keeps the result, replacing anything not yet taken. */
    public static synchronized void offer(String raw, long nowMs) {
        wipe();
        item = new Item(raw == null ? null : PairingUri.parse(raw));
        offeredAtMs = nowMs;
    }

    public static Item take() { return take(System.currentTimeMillis()); }

    /** The pending item, once; null when there is none or it is older than {@link #TTL_MS}. */
    public static synchronized Item take(long nowMs) {
        Item i = item;
        item = null;
        if (i == null || nowMs - offeredAtMs > TTL_MS || nowMs < offeredAtMs) { if (i != null) wipe(i); return null; }
        return i;
    }

    private static void wipe() { if (item != null) wipe(item); item = null; }
    private static void wipe(Item i) { if (i.uri != null) i.uri.wipe(); }
}
