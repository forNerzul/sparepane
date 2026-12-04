package dev.tablet.display;

/**
 * In-process hand-off of a pairing link to {@link MainActivity}: from {@link PairingReceiverActivity} (the only component that
 * accepts links from outside, and only from callers holding android.permission.DUMP, i.e. adb) or from the in-app QR scanner
 * ({@link #offerScanned}, no exported entry point). MainActivity itself reads no pairing data or extras from its intent: anyone
 * can start it. The link is validated before it is stored, held in memory only (never persisted, never logged), delivered at most
 * once, and expires {@link #TTL_MS} after it was offered. The TTL runs on a monotonic clock (System.nanoTime), so changing the
 * wall clock can neither extend nor cut it. An expired link is not dropped silently: {@link #take} hands out an item with
 * {@code expired == true} so the screen can say so.
 * No android.* dependency, so the plain-JVM test covers it.
 */
public final class PairingInbox {
    private PairingInbox() {}

    public static final long TTL_MS = 5 * 60 * 1000L;

    /** What {@link #take} hands out: a validated URI, a link that failed validation (uri == null), or an expired one (expired). */
    public static final class Item {
        public final PairingUri uri;
        public final boolean fromQr;
        public final boolean expired;
        Item(PairingUri uri, boolean fromQr, boolean expired) { this.uri = uri; this.fromQr = fromQr; this.expired = expired; }
    }

    private static Item item;
    private static long offeredAtMs;

    /** Monotonic milliseconds (arbitrary origin). */
    public static long nowMs() { return System.nanoTime() / 1_000_000L; }

    /** A link from the protected receiver (adb). */
    public static void offer(String raw) { offer(raw, nowMs()); }

    /** A link decoded from the in-app QR scanner: user-initiated; the app confirms before replacing an existing pairing. */
    public static void offerScanned(String raw) { offerScanned(raw, nowMs()); }

    /** Validates {@code raw} and keeps the result, replacing anything not yet taken. */
    public static synchronized void offer(String raw, long nowMs) { store(raw, nowMs, false); }

    public static synchronized void offerScanned(String raw, long nowMs) { store(raw, nowMs, true); }

    private static void store(String raw, long nowMs, boolean fromQr) {
        wipe();
        item = new Item(raw == null ? null : PairingUri.parse(raw), fromQr, false);
        offeredAtMs = nowMs;
    }

    public static Item take() { return take(nowMs()); }

    /** The pending item, once; null when there is none. An item older than {@link #TTL_MS} (or from a clock that went backwards) comes out as expired. */
    public static synchronized Item take(long nowMs) {
        Item i = item;
        item = null;
        if (i == null) return null;
        if (nowMs - offeredAtMs > TTL_MS || nowMs < offeredAtMs) { wipe(i); return new Item(null, i.fromQr, true); }
        return i;
    }

    private static void wipe() { if (item != null) wipe(item); item = null; }
    private static void wipe(Item i) { if (i.uri != null) i.uri.wipe(); }
}
