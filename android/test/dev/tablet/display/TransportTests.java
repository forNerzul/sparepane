package dev.tablet.display;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import dev.tablet.display.TransportPolicy.Endpoint;
import dev.tablet.display.TransportPolicy.Kind;

/** Plain-JVM tests of {@link TransportPolicy}: plan order, Bonjour matching, USB-preferred switching. */
final class TransportTests {
    private TransportTests() {}

    static void check(String what, boolean ok) { ClientStateTest.check(what, ok); }

    static Map<String, byte[]> txt(String v, String fp, String ip) {
        Map<String, byte[]> m = new HashMap<>();
        if (v != null) m.put("v", v.getBytes(StandardCharsets.UTF_8));
        if (fp != null) m.put("fp", fp.getBytes(StandardCharsets.UTF_8));
        if (ip != null) m.put("ip", ip.getBytes(StandardCharsets.UTF_8));
        return m;
    }

    static String describe(List<Endpoint> l) {
        StringBuilder s = new StringBuilder();
        for (Endpoint e : l) s.append(e.kind == Kind.USB ? "U" : "W").append(':').append(e.host).append(':').append(e.port).append(' ');
        return s.toString().trim();
    }

    static void run(byte[] hs) {
        String fp = Fingerprint.hex(hs);
        check("fingerprint is 64 lowercase hex characters", fp.matches("[0-9a-f]{64}"));
        check("fingerprint display is 8 groups of 4 upper-case hex digits", Fingerprint.display(hs).matches("([0-9A-F]{4} ){7}[0-9A-F]{4}"));

        // plan
        Endpoint nsd = TransportPolicy.wifi("192.168.1.20", 7070, "nsd");
        Endpoint stored = TransportPolicy.wifi("192.168.1.99", 7070, "stored");
        Endpoint link = TransportPolicy.wifi("192.168.1.20", 7070, "link");
        check("paired tablet: USB first, then discovery, then the stored address",
                describe(TransportPolicy.plan(false, null, stored, Arrays.asList(nsd))).equals("U:127.0.0.1:7070 W:192.168.1.20:7070 W:192.168.1.99:7070"));
        check("paired tablet with nothing discovered: USB, then the stored address",
                describe(TransportPolicy.plan(false, null, stored, null)).equals("U:127.0.0.1:7070 W:192.168.1.99:7070"));
        check("no stored address and nothing discovered: USB only", describe(TransportPolicy.plan(false, null, null, null)).equals("U:127.0.0.1:7070"));
        check("pairing from adb: USB first, then the link's address",
                describe(TransportPolicy.plan(false, link, null, null)).equals("U:127.0.0.1:7070 W:192.168.1.20:7070"));
        check("pairing from a scanned QR: the link's address first, then USB",
                describe(TransportPolicy.plan(true, link, null, null)).equals("W:192.168.1.20:7070 U:127.0.0.1:7070"));
        check("duplicates collapse (link == discovered)", TransportPolicy.plan(true, link, stored, Arrays.asList(nsd)).size() == 3);
        check("a loopback link address is the USB endpoint, never a Wi-Fi one", TransportPolicy.wifi("127.0.0.1", 7070, "link") == null
                && describe(TransportPolicy.plan(true, TransportPolicy.wifi("127.0.0.1", 7070, "link"), null, null)).equals("U:127.0.0.1:7070"));
        check("non-unicast / malformed Wi-Fi addresses are refused", TransportPolicy.wifi("224.0.0.1", 7070, "x") == null
                && TransportPolicy.wifi("0.1.2.3", 7070, "x") == null && TransportPolicy.wifi("fe80::1", 7070, "x") == null
                && TransportPolicy.wifi("192.168.1.2", 0, "x") == null && TransportPolicy.wifi(null, 7070, "x") == null);

        // Bonjour matching
        List<Endpoint> m = TransportPolicy.fromService("192.168.1.20", 7070, txt("4", fp, "192.168.1.20,10.0.0.5"), fp);
        check("matching service: resolved address then TXT addresses, deduplicated", describe(m).equals("W:192.168.1.20:7070 W:10.0.0.5:7070"));
        check("fingerprint match ignores case", TransportPolicy.fromService("192.168.1.20", 7070, txt("4", fp.toUpperCase(), null), fp).size() == 1);
        check("another Mac's fingerprint is not matched", TransportPolicy.fromService("192.168.1.20", 7070, txt("4", "00" + fp.substring(2), null), fp).isEmpty());
        check("service without fp is not matched", TransportPolicy.fromService("192.168.1.20", 7070, txt("4", null, null), fp).isEmpty());
        check("service with another protocol version is not matched", TransportPolicy.fromService("192.168.1.20", 7070, txt("5", fp, null), fp).isEmpty());
        check("service without TXT is not matched", TransportPolicy.fromService("192.168.1.20", 7070, null, fp).isEmpty());
        check("an IPv6 resolved address falls back to the TXT IPv4 list",
                describe(TransportPolicy.fromService("fe80::1%wlan0", 7070, txt("4", fp, "192.168.1.20"), fp)).equals("W:192.168.1.20:7070"));
        check("bad TXT addresses are skipped (loopback, multicast, junk)",
                describe(TransportPolicy.fromService(null, 7070, txt("4", fp, "127.0.0.1,224.0.0.1,junk,,192.168.1.7"), fp)).equals("W:192.168.1.7:7070"));
        check("bad port is refused", TransportPolicy.fromService("192.168.1.20", 70700, txt("4", fp, null), fp).isEmpty());
        StringBuilder many = new StringBuilder();
        for (int i = 1; i <= 20; i++) many.append(i == 1 ? "" : ",").append("10.0.0.").append(i);
        check("at most 8 TXT addresses are used", TransportPolicy.fromService(null, 7070, txt("4", fp, many.toString()), fp).size() == 8);

        // switching: USB preferred
        long t = 10_000;
        TransportPolicy p = new TransportPolicy();
        check("no probe without a session", !p.shouldProbeUsb(t));
        p.connected(Kind.USB);
        check("no probe while on USB", !p.shouldProbeUsb(t + 10_000));
        p.disconnected();
        p.connected(Kind.WIFI);
        check("on Wi-Fi the first probe is due at once", p.shouldProbeUsb(t));
        check("...but not again before the interval", !p.shouldProbeUsb(t + TransportPolicy.USB_PROBE_INTERVAL_MS - 1));
        check("...and again once the interval has passed", p.shouldProbeUsb(t + TransportPolicy.USB_PROBE_INTERVAL_MS));
        // the probe connects: switch; the USB session comes up
        p.usbProbeSucceeded();
        p.disconnected();
        p.connected(Kind.USB);
        check("after switching to USB probing stops", !p.shouldProbeUsb(t + 100_000));
        // unplugged: back on Wi-Fi, probing resumes
        p.disconnected();
        p.connected(Kind.WIFI);
        check("after unplugging, on Wi-Fi again, probing resumes", p.shouldProbeUsb(t + 100_000));
        // flapping guard: probe connects but the USB attempt then fails
        long f = t + 200_000;
        p.usbProbeSucceeded();
        p.disconnected();
        p.usbAttemptFailed(f);
        p.connected(Kind.WIFI);
        check("a failed USB attempt after a good probe starts a quiet period", !p.shouldProbeUsb(f + TransportPolicy.USB_QUIET_MS - 1));
        check("probing resumes after the quiet period", p.shouldProbeUsb(f + TransportPolicy.USB_QUIET_MS));
        // a USB failure that did not follow a probe (plain startup) is not a quiet period
        TransportPolicy q = new TransportPolicy();
        q.usbAttemptFailed(f);
        q.connected(Kind.WIFI);
        check("USB failing at startup does not silence later probes", q.shouldProbeUsb(f));
        check("current transport is tracked", q.current() == Kind.WIFI && (q.current() != Kind.USB));
        // S2: an established session that is closed by an I/O error (host stop, unplug, Wi-Fi drop, USB probe switch) ended
        // normally: the round stops, the activity is told and USB is not reported as a failed attempt.
        check("established session closed by an I/O error is ENDED", TransportPolicy.outcome(true, false) == TransportPolicy.Outcome.ENDED);
        check("established session ends as ENDED even if flagged pre-hello", TransportPolicy.outcome(true, true) == TransportPolicy.Outcome.ENDED);
        check("closed before the host hello is PRE_HELLO_EOF", TransportPolicy.outcome(false, true) == TransportPolicy.Outcome.PRE_HELLO_EOF);
        check("any other failure before the session is FAILED", TransportPolicy.outcome(false, false) == TransportPolicy.Outcome.FAILED);
    }
}
