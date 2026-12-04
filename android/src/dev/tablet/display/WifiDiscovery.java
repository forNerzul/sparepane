package dev.tablet.display;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import java.net.Inet4Address;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import dev.tablet.display.TransportPolicy.Endpoint;

/**
 * Finds the paired Mac on the LAN: Bonjour `_sparepane._tcp` through Android NSD (no Google services needed). Each service is
 * resolved (one at a time: NSD allows a single active resolve) and kept with its TXT record; {@link #lookup} then keeps only the
 * services whose `fp` is the fingerprint of the pinned host key (see {@link TransportPolicy#fromService}). Discovery only says
 * where to try; the handshake under the pinned key is what authenticates the Mac.
 */
final class WifiDiscovery implements StreamClient.Discovery {
    private static final String TAG = "TabletDisplay";
    private static final String SERVICE_TYPE = "_sparepane._tcp.";
    private static final int MAX_SERVICES = 16;   // a hostile LAN cannot make this grow without bound

    private static final class Resolved {
        final String host;     // IPv4 text or null
        final int port;
        final Map<String, byte[]> txt;
        Resolved(String host, int port, Map<String, byte[]> txt) { this.host = host; this.port = port; this.txt = txt; }
    }

    private final NsdManager nsd;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Map<String, Resolved> found = new HashMap<>();     // service name -> resolved; guarded by this
    private final ArrayDeque<NsdServiceInfo> toResolve = new ArrayDeque<>();   // main thread
    private boolean resolving;                                       // main thread
    private NsdManager.DiscoveryListener listener;                   // main thread

    WifiDiscovery(Context context) {
        nsd = (NsdManager) context.getSystemService(Context.NSD_SERVICE);
    }

    /** Starts browsing (idempotent). */
    void start() {
        handler.post(this::startOnMain);
    }

    void stop() {
        handler.post(this::stopOnMain);
    }

    @Override
    public void refresh() {
        handler.post(() -> { stopOnMain(); startOnMain(); });
    }

    @Override
    public synchronized List<Endpoint> lookup(byte[] hostKey) {
        String fp = Fingerprint.hex(hostKey);
        List<Endpoint> out = new ArrayList<>();
        for (Resolved r : found.values()) {
            for (Endpoint e : TransportPolicy.fromService(r.host, r.port, r.txt, fp)) if (!out.contains(e)) out.add(e);
        }
        return out;
    }

    private void startOnMain() {
        if (nsd == null || listener != null) return;
        listener = new NsdManager.DiscoveryListener() {
            @Override public void onStartDiscoveryFailed(String type, int code) {
                Log.i(TAG, "NSD: start failed (" + code + ")");
                handler.post(() -> { listener = null; });
            }
            @Override public void onStopDiscoveryFailed(String type, int code) { Log.i(TAG, "NSD: stop failed (" + code + ")"); }
            @Override public void onDiscoveryStarted(String type) { Log.i(TAG, "NSD: browsing " + type); }
            @Override public void onDiscoveryStopped(String type) { Log.i(TAG, "NSD: stopped"); }
            @Override public void onServiceFound(NsdServiceInfo info) {
                handler.post(() -> { if (toResolve.size() < MAX_SERVICES) { toResolve.add(info); next(); } });
            }
            @Override public void onServiceLost(NsdServiceInfo info) {
                synchronized (WifiDiscovery.this) { found.remove(info.getServiceName()); }
            }
        };
        try {
            nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener);
        } catch (RuntimeException e) {
            Log.i(TAG, "NSD: cannot browse: " + e.getMessage());
            listener = null;
        }
    }

    private void stopOnMain() {
        NsdManager.DiscoveryListener l = listener;
        listener = null;
        toResolve.clear();
        synchronized (this) { found.clear(); }
        if (nsd != null && l != null) {
            try { nsd.stopServiceDiscovery(l); } catch (RuntimeException e) { /* not started yet / already stopped */ }
        }
    }

    private void next() {
        if (resolving || nsd == null) return;
        final NsdServiceInfo info = toResolve.poll();
        if (info == null) return;
        resolving = true;
        try {
            nsd.resolveService(info, new NsdManager.ResolveListener() {
                @Override public void onResolveFailed(NsdServiceInfo i, int code) {
                    Log.i(TAG, "NSD: resolve failed (" + code + ")");
                    handler.post(() -> { resolving = false; next(); });
                }
                @Override public void onServiceResolved(NsdServiceInfo i) {
                    String host = i.getHost() instanceof Inet4Address ? i.getHost().getHostAddress() : null;
                    Map<String, byte[]> txt = new HashMap<>(i.getAttributes());
                    synchronized (WifiDiscovery.this) {
                        if (found.size() < MAX_SERVICES || found.containsKey(i.getServiceName()))
                            found.put(i.getServiceName(), new Resolved(host, i.getPort(), txt));
                    }
                    Log.i(TAG, "NSD: resolved " + i.getServiceName() + " port " + i.getPort());
                    handler.post(() -> { resolving = false; next(); });
                }
            });
        } catch (RuntimeException e) {
            resolving = false;
        }
    }
}
