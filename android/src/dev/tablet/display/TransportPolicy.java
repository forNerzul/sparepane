package dev.tablet.display;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/**
 * Which way to reach the Mac (S1 S2 S3), as plain logic with an injected time so android/test.sh covers it: the ordered list of
 * endpoints to try, the matching of a discovered Bonjour service to the pinned Mac, and the "USB is preferred" switching rules
 * (probe USB while on Wi-Fi, but never flap between a USB that connects and then fails).
 */
final class TransportPolicy {
    enum Kind { USB, WIFI }

    /** How one connection attempt ended (S2). */
    enum Outcome { ENDED, FAILED, PRE_HELLO_EOF }

    /**
     * A session that was established ended normally, whatever closed it (host stop, unplug, Wi-Fi drop, the USB probe switching
     * away): the round stops, the activity is told and USB is not reported as a failed attempt. Before that, a close before the
     * host's hello means nobody is serving there; anything else is a failed attempt.
     */
    static Outcome outcome(boolean established, boolean preHelloEof) {
        if (established) return Outcome.ENDED;
        return preHelloEof ? Outcome.PRE_HELLO_EOF : Outcome.FAILED;
    }

    static final String USB_HOST = "127.0.0.1";
    static final int USB_PORT = 7070;
    static final long USB_PROBE_INTERVAL_MS = 2500;
    static final long USB_QUIET_MS = 30_000;
    private static final int MAX_TXT_ADDRESSES = 8;

    static final class Endpoint {
        final Kind kind;
        final String host;
        final int port;
        final String via;   // "usb", "link", "nsd", "stored": for the log and the status line only
        Endpoint(Kind kind, String host, int port, String via) { this.kind = kind; this.host = host; this.port = port; this.via = via; }
        @Override public boolean equals(Object o) {
            return o instanceof Endpoint && ((Endpoint) o).kind == kind && ((Endpoint) o).host.equals(host) && ((Endpoint) o).port == port;
        }
        @Override public int hashCode() { return (kind.ordinal() * 31 + host.hashCode()) * 31 + port; }
        @Override public String toString() { return kind + " " + host + ":" + port + " (" + via + ")"; }
    }

    static Endpoint usb() { return new Endpoint(Kind.USB, USB_HOST, USB_PORT, "usb"); }

    static boolean isLoopback(String host) { return host.startsWith("127."); }

    /** A Wi-Fi endpoint for an address that came from a link, the store or the network: loopback and non-unicast are never Wi-Fi. */
    static Endpoint wifi(String host, int port, String via) {
        if (host == null || port < 1 || port > 65535 || !PairingUri.isUnicastIpv4(host) || isLoopback(host)) return null;
        return new Endpoint(Kind.WIFI, host, port, via);
    }

    /**
     * Endpoints to try, in order, without duplicates. {@code link} is the h/p of a pending pairing link, {@code stored} the h/p kept at
     * pairing time, {@code discovered} what Bonjour found for the pinned Mac (already matched by fingerprint). A scanned QR names a
     * Wi-Fi address on purpose, so that comes first; everything else tries USB first (S2). A loopback h/p is the USB endpoint, never Wi-Fi.
     */
    static List<Endpoint> plan(boolean fromQr, Endpoint link, Endpoint stored, List<Endpoint> discovered) {
        List<Endpoint> out = new ArrayList<>();
        if (fromQr) add(out, link);
        add(out, usb());
        if (!fromQr) add(out, link);
        if (discovered != null) for (Endpoint e : discovered) add(out, e);
        add(out, stored);
        return out;
    }

    private static void add(List<Endpoint> l, Endpoint e) {
        if (e != null && !l.contains(e)) l.add(e);
    }

    /**
     * Endpoints from one resolved Bonjour service, or none when it is not the pinned Mac's. The TXT record must carry v=4 and the fp
     * of {@code wantFp} (64 hex); candidates are the resolved address (when IPv4) followed by the TXT {@code ip} list.
     */
    static List<Endpoint> fromService(String resolvedHost, int port, Map<String, byte[]> txt, String wantFp) {
        List<Endpoint> out = new ArrayList<>();
        if (txt == null || wantFp == null) return out;
        String v = text(txt.get("v")), fp = text(txt.get("fp"));
        if (!"4".equals(v) || fp == null || !fp.equalsIgnoreCase(wantFp)) return out;
        add(out, wifi(resolvedHost, port, "nsd"));
        String ips = text(txt.get("ip"));
        if (ips != null) {
            int n = 0;
            for (String ip : ips.split(",", -1)) {
                if (n++ >= MAX_TXT_ADDRESSES) break;
                add(out, wifi(ip.trim(), port, "nsd"));
            }
        }
        return out;
    }

    private static String text(byte[] b) { return b == null ? null : new String(b, StandardCharsets.UTF_8); }

    // ---- switching between transports (S2)

    private Kind current;              // transport of the live session; null = none
    private long nextProbeAt;
    private long quietUntil;
    private boolean switching;         // a USB probe succeeded; the next USB attempt decides whether the switch worked

    /** A session on `kind` is up. */
    synchronized void connected(Kind kind) {
        current = kind;
        if (kind == Kind.USB) { switching = false; quietUntil = 0; }
    }

    synchronized void disconnected() { current = null; }

    synchronized Kind current() { return current; }

    /** True when it is time for the cheap USB reachability check: only while on Wi-Fi, at most every interval, not during the quiet period. */
    synchronized boolean shouldProbeUsb(long nowMs) {
        if (current != Kind.WIFI || nowMs < nextProbeAt || nowMs < quietUntil) return false;
        nextProbeAt = nowMs + USB_PROBE_INTERVAL_MS;
        return true;
    }

    /** The probe connected: leave Wi-Fi now; the following USB attempt will say whether USB really works. */
    synchronized void usbProbeSucceeded() { switching = true; }

    /** A USB attempt failed. If it followed a successful probe, stop probing for a while instead of bouncing Wi-Fi -> USB -> Wi-Fi. */
    synchronized void usbAttemptFailed(long nowMs) {
        if (switching) { switching = false; quietUntil = nowMs + USB_QUIET_MS; }
    }
}
