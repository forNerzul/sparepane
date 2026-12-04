package dev.tablet.display;

import java.security.MessageDigest;

/**
 * The pairing / trust state machine of {@link StreamClient}, without sockets, threads or Android classes (so android/test.sh can
 * drive it on a plain JVM with an injected clock). All methods are synchronized on one lock: link intake, expiry, results of a
 * session and the text for the status screen can never interleave half-way.
 */
final class ClientState {
    interface Clock { long nowMs(); }

    static final long PAIRING_VALIDITY_MS = 5 * 60 * 1000L;
    static final int REJECTS_BEFORE_HINT = 2;
    static final int EOFS_BEFORE_HINT = 5;

    private final Clock clock;
    private byte[] lastSecretHash;     // SHA-256 of the latest link's secret: duplicate check only
    private PairingUri pending;        // in memory only; never persisted or logged
    private boolean pendingFromQr;
    private long pendingSinceMs;
    private String failure;            // why the last pairing attempt failed; null = none
    private String pairedName;         // pinned host name; null = not paired
    private int rejects;               // consecutive refusals of a MODE 0 handshake
    private int preHelloEofs;          // consecutive MODE 0 connection rounds closed before the host's hello

    ClientState(Clock clock, PairingStore.Pinned pinned) {
        this.clock = clock;
        this.pairedName = pinned == null ? null : pinned.name;
    }

    private static byte[] secretHash(PairingUri uri) {
        try {
            return MessageDigest.getInstance("SHA-256").digest(uri.secret());
        } catch (java.security.NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    /** @return false when it is the same link as the last one (duplicate delivery): the new copy is wiped and nothing changes. */
    synchronized boolean offer(PairingUri uri, boolean fromQr) {
        byte[] hash = secretHash(uri);
        if (lastSecretHash != null && MessageDigest.isEqual(lastSecretHash, hash)) {
            uri.wipe();
            return false;
        }
        lastSecretHash = hash;
        if (pending != null && pending != uri) pending.wipe();   // a superseded link's raw secret must not linger
        pending = uri;
        pendingFromQr = fromQr;
        pendingSinceMs = clock.nowMs();
        failure = null;
        rejects = 0;
        return true;
    }

    synchronized PairingUri pending() { return pending; }
    synchronized boolean pendingFromQr() { return pendingFromQr; }
    synchronized String failure() { return failure; }
    synchronized int rejects() { return rejects; }
    synchronized boolean isPaired() { return pairedName != null; }
    synchronized String pairedName() { return pairedName; }

    /** Ends the attempt for `uri` if it is still the pending one, and always zeroes that link's raw secret. */
    synchronized void finishPending(PairingUri uri) {
        if (pending == uri) pending = null;
        uri.wipe();
    }

    /** Expires the pending link if its time is up. @return true when it expired (the caller reports the status change). */
    synchronized boolean expireIfDue() {
        PairingUri p = pending;
        if (p == null || clock.nowMs() - pendingSinceMs <= PAIRING_VALIDITY_MS) return false;
        return expire(p);
    }

    /**
     * Expiry of the link `seen` that the caller observed as due. Applied only if `seen` is still the pending link, in one critical
     * section: a newer link that arrived in between keeps its hash, its attempt and its (absent) failure.
     * @return true when `seen` was still pending and has expired.
     */
    synchronized boolean expire(PairingUri seen) {
        if (pending != seen) { seen.wipe(); return false; }
        pending = null;
        seen.wipe();
        lastSecretHash = null;   // a dead link may be delivered again
        failure = "the pairing code expired";
        return true;
    }

    /** A pairing attempt for `uri` failed. A superseded link's failure is not the new link's: only the pending link records it. */
    synchronized void pairingFailed(PairingUri uri, String reason) {
        boolean current = pending == uri;
        finishPending(uri);
        if (current) failure = reason;
    }

    /** A link arrived but did not validate (or expired in the inbox): nothing is stored; say so. */
    synchronized void linkRejected(String reason) { failure = reason; }

    /** A MODE 0 handshake was refused after the host's hello. */
    synchronized int refused() { return ++rejects; }

    /** One MODE 0 connection round where a connection was closed before the host's hello (nobody serving, or silently dropped). */
    synchronized void preHelloEof() { preHelloEofs++; }

    /** Handshake succeeded (any mode). @return true when something the screen shows changed. */
    synchronized boolean connected() {
        boolean changed = rejects != 0 || preHelloEofs != 0 || failure != null;
        rejects = 0;
        preHelloEofs = 0;
        failure = null;
        return changed;
    }

    /** The long-term identity (generated on first use). A regenerated identity drops the pin, so the paired name is refreshed from the store. */
    V4.Key identity(PairingStore store) throws java.io.IOException, java.security.GeneralSecurityException {
        V4.Key k = store.identity();
        refreshPaired(store.pinned());
        return k;
    }

    /** Pairing succeeded: remember the host's name. */
    synchronized void paired(PairingUri uri) {   // the link's secret is wiped, the name kept
        pairedName = uri.name;
        finishPending(uri);
        failure = null;
    }

    synchronized void refreshPaired(PairingStore.Pinned pinned) { pairedName = pinned == null ? null : pinned.name; }

    /** The text for the not-streaming screen. */
    synchronized String statusText() {
        if (pending != null) return "Pairing with " + pending.name + "…";
        if (failure != null) return "Pairing failed: " + failure + ".\nScan a new QR on the Mac, or connect by USB with run.sh.";
        if (pairedName == null) return "Not paired — scan the Mac's QR, or connect by USB with run.sh";
        return rejects >= REJECTS_BEFORE_HINT || preHelloEofs >= EOFS_BEFORE_HINT
                ? "Waiting for Mac… (Mac not running, or it no longer trusts this tablet — pair again)"
                : "Waiting for Mac…";
    }
}
