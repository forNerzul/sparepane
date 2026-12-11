package dev.tablet.display;

import java.security.MessageDigest;

/**
 * The pairing / trust state machine of {@link StreamClient}, without sockets, threads or Android classes (so android/test.sh can
 * drive it on a plain JVM with an injected clock). All methods are synchronized on one lock: link intake, expiry, results of a
 * session and the text for the status screen can never interleave half-way.
 */
final class ClientState {
    interface Clock { long nowMs(); }

    /** Why a pairing attempt failed. Texts live in res/values/strings.xml (and values-es) (this class stays free of Android resources). */
    enum Reason { EXPIRED, LINK_INVALID, LINK_EXPIRED, UNEXPECTED_ANSWER, NO_PROOF, REFUSED, CRYPTO, STORE }

    /** What the not-streaming screen says. */
    enum Status { PAIRING, FAILED, NOT_PAIRED, WAITING, WAITING_HINT }

    static final long PAIRING_VALIDITY_MS = 5 * 60 * 1000L;
    static final int REJECTS_BEFORE_HINT = 2;
    static final int EOFS_BEFORE_HINT = 5;

    private final Clock clock;
    private byte[] lastSecretHash;     // SHA-256 of the latest link's secret: duplicate check only
    private PairingUri pending;        // in memory only; never persisted or logged
    private boolean pendingFromQr;
    private long pendingSinceMs;
    private Reason failure;            // why the last pairing attempt failed; null = none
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
    synchronized Reason failure() { return failure; }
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
        failure = Reason.EXPIRED;
        return true;
    }

    /** A pairing attempt for `uri` failed. A superseded link's failure is not the new link's: only the pending link records it. */
    synchronized void pairingFailed(PairingUri uri, Reason reason) {
        boolean current = pending == uri;
        finishPending(uri);
        if (current) failure = reason;
    }

    /** A link arrived but did not validate (or expired in the inbox): nothing is stored; say so. */
    synchronized void linkRejected(Reason reason) { failure = reason; }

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

    /** What the not-streaming screen shows. {@link #statusArg} carries the Mac's name while pairing. */
    synchronized Status status() {
        if (pending != null) return Status.PAIRING;
        if (failure != null) return Status.FAILED;
        if (pairedName == null) return Status.NOT_PAIRED;
        return rejects >= REJECTS_BEFORE_HINT || preHelloEofs >= EOFS_BEFORE_HINT ? Status.WAITING_HINT : Status.WAITING;
    }

    /** The pending link's Mac name (for {@link Status#PAIRING}), else null. */
    synchronized String statusArg() { return pending == null ? null : pending.name; }
}
