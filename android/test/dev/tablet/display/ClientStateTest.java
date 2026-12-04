package dev.tablet.display;

import java.io.File;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.Base64;

/**
 * Plain-JVM tests of the tablet's pairing / transport state machines (T4): ClientState (link intake, dedupe, expiry, races,
 * hint counters, pairedName), PairingInbox (monotonic TTL, expired link as a status) and, in TransportTests, the USB-preferred
 * transport policy and Wi-Fi discovery matching. No arguments.
 */
public class ClientStateTest {
    static int checks, failures;

    static void check(String what, boolean ok) {
        checks++;
        if (!ok) { failures++; System.out.println("FAIL: " + what); }
    }

    static String b64(byte[] b) { return Base64.getUrlEncoder().withoutPadding().encodeToString(b); }

    static final class FakeClock implements ClientState.Clock {
        long now = 1_000;
        public long nowMs() { return now; }
    }

    static PairingUri link(byte[] hostKey, int secretSeed, String name) {
        byte[] secret = new byte[32];
        for (int i = 0; i < 32; i++) secret[i] = (byte) (secretSeed + i);
        PairingUri u = PairingUri.parse("sparepane://pair?v=4&h=192.168.1.20&p=7070&n=" + name + "&k=" + b64(hostKey) + "&s=" + b64(secret));
        if (u == null) throw new IllegalStateException("test link did not parse");
        return u;
    }

    static boolean zero(byte[] b) { return Arrays.equals(b, new byte[b.length]); }

    public static void main(String[] args) throws Exception {
        byte[] hs = V4.generateKey().pub;
        clientStateTests(hs);
        inboxTests(hs);
        TransportTests.run(hs);
        PanelGeometryTest.run();
        System.out.println((checks - failures) + "/" + checks + " state-machine checks passed");
        if (failures > 0) System.exit(1);
    }

    static void clientStateTests(byte[] hs) throws Exception {
        FakeClock clock = new FakeClock();
        ClientState st = new ClientState(clock, null);
        check("fresh state: not paired, nothing pending", !st.isPaired() && st.pending() == null && st.failure() == null);
        check("fresh state text offers QR or USB", st.status() == ClientState.Status.NOT_PAIRED);

        // same-secret dedupe
        PairingUri a = link(hs, 1, "Mac");
        PairingUri a2 = link(hs, 1, "Mac");
        check("first link is accepted", st.offer(a, true));
        long since = clock.now;
        clock.now += 1000;
        check("same secret again is a duplicate (offer returns false)", !st.offer(a2, false));
        check("duplicate keeps the original attempt", st.pending() == a && st.pendingFromQr());
        check("duplicate copy is wiped", zero(a2.secret()));
        check("duplicate does not restart the 5-minute window", clock.now - since == 1000 && !st.expireIfDue());
        check("status shows the pairing in progress", st.status() == ClientState.Status.PAIRING && st.statusArg().equals("Mac"));

        // a different link supersedes: the old pending secret is wiped
        PairingUri b = link(hs, 50, "Other");
        check("different secret is accepted", st.offer(b, false));
        check("superseded pending secret is wiped", zero(a.secret()));
        check("new link is pending, not from QR", st.pending() == b && !st.pendingFromQr());
        check("new link keeps its own secret", !zero(b.secret()));

        // a failure of the superseded attempt must not clobber the new link's state
        st.pairingFailed(a, ClientState.Reason.REFUSED);
        check("failure of a superseded link does not end the new attempt", st.pending() == b);
        check("failure of a superseded link is not shown for the new one", st.failure() == null);

        // expiry
        clock.now = 10_000;
        PairingUri c = link(hs, 90, "Mac");
        st.offer(c, true);
        clock.now += ClientState.PAIRING_VALIDITY_MS;
        check("link is still valid exactly at 5 minutes", !st.expireIfDue() && st.pending() == c);
        clock.now += 1;
        check("link expires one millisecond later", st.expireIfDue());
        check("expired link is no longer pending", st.pending() == null);
        check("expiry is reported as a failure text", st.failure() == ClientState.Reason.EXPIRED);
        check("expired link's secret is wiped", zero(c.secret()));
        check("status explains the expiry", st.status() == ClientState.Status.FAILED && st.failure() == ClientState.Reason.EXPIRED);
        check("an expired link can be delivered again", st.offer(link(hs, 90, "Mac"), true));
        st.pairingFailed(st.pending(), ClientState.Reason.CRYPTO);

        // the race: expiry observed for link D, a new link E arrives before the expiry is applied
        clock.now = 100_000;
        PairingUri d = link(hs, 120, "Mac");
        st.offer(d, true);
        clock.now += ClientState.PAIRING_VALIDITY_MS + 1;
        PairingUri seen = st.pending();          // the expiry check saw D as due...
        PairingUri e = link(hs, 150, "Mac");
        st.offer(e, true);                       // ...then E arrives...
        boolean expired = st.expire(seen);       // ...and only then is the (now stale) expiry applied
        check("stale expiry of D does not touch the new link E", st.pending() == e && !zero(e.secret()));
        check("stale expiry does not set a failure for E", st.failure() == null && !expired);
        check("E is still deduplicated (its hash was not cleared)", !st.offer(link(hs, 150, "Mac"), true));
        check("E's attempt keeps going", st.pending() == e);

        // pre-hello EOF in mode 0: silent at first, the hint comes back after N attempts
        ClientState m0 = new ClientState(clock, new PairingStore.Pinned(hs, "Mac"));
        check("paired state waits quietly", m0.status() == ClientState.Status.WAITING);
        for (int i = 0; i < ClientState.EOFS_BEFORE_HINT - 1; i++) m0.preHelloEof();
        check("a few pre-hello EOFs are not yet a hint", m0.status() == ClientState.Status.WAITING);
        m0.preHelloEof();
        check("after N pre-hello EOFs the hint is shown again", m0.status() == ClientState.Status.WAITING_HINT);
        check("a successful handshake clears the hint", m0.connected() && m0.status() == ClientState.Status.WAITING);
        for (int i = 0; i < ClientState.REJECTS_BEFORE_HINT; i++) m0.refused();
        check("refusals after the host hello still produce the hint", m0.status() == ClientState.Status.WAITING_HINT);

        // pairedName refresh after the identity is regenerated
        File dir = Files.createTempDirectory("sparepane-state").toFile();
        try {
            PairingStore store = new PairingStore(dir);
            store.identity();
            store.savePinned(hs, "Robert's Mac");
            ClientState ps = new ClientState(clock, store.pinned());
            check("paired state starts with the pinned name", ps.isPaired() && ps.pairedName().equals("Robert's Mac"));
            Files.write(new File(dir, "identity.p256").toPath(), new byte[10]);   // identity corrupted -> regenerated, pin dropped
            PairingStore reopened = new PairingStore(dir);
            ps.identity(reopened);
            check("identity regeneration drops the pin in the store", reopened.pinned() == null);
            check("pairedName follows (no stale name, status says not paired)", !ps.isPaired() && ps.status() == ClientState.Status.NOT_PAIRED);
        } finally {
            deleteTree(dir);
        }
    }

    static void inboxTests(byte[] hs) {
        byte[] secret = new byte[32];
        for (int i = 0; i < 32; i++) secret[i] = (byte) (i + 9);
        String good = "sparepane://pair?v=4&h=192.168.1.20&p=7070&k=" + b64(hs) + "&s=" + b64(secret);
        PairingInbox.offer(good, 1000);
        PairingInbox.Item expired = PairingInbox.take(1000 + PairingInbox.TTL_MS + 1);
        check("an expired link surfaces as an expired item, not as nothing", expired != null && expired.uri == null && expired.expired);
        check("the expired item is delivered once", PairingInbox.take(1000 + PairingInbox.TTL_MS + 2) == null);
        PairingInbox.offer(good, 1000);
        PairingInbox.Item fresh = PairingInbox.take(1000 + PairingInbox.TTL_MS);
        check("a link exactly at the TTL is still fresh", fresh != null && fresh.uri != null && !fresh.expired && !fresh.fromQr);
        PairingInbox.offerScanned(good, 1000);
        PairingInbox.Item scanned = PairingInbox.take(2000);
        check("a scanned link is marked fromQr", scanned != null && scanned.uri != null && scanned.fromQr);
        PairingInbox.offer(good, 5000);
        PairingInbox.Item back = PairingInbox.take(4000);
        check("a clock that went backwards expires the link (reported, not silent)", back != null && back.uri == null && back.expired);
        // default clock is monotonic and independent of System.currentTimeMillis
        long wall = System.currentTimeMillis();
        PairingInbox.offer(good);
        check("default-clock take returns the fresh link", PairingInbox.take() != null);
        check("the default clock is not the wall clock", Math.abs(PairingInbox.nowMs() - wall) > 1_000_000L);
    }

    static void deleteTree(File f) {
        File[] kids = f.listFiles();
        if (kids != null) for (File k : kids) deleteTree(k);
        f.delete();
    }
}
