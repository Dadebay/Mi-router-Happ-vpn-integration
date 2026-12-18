package com.dadebay.happrouter;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.function.Consumer;

/**
 * Happ's fragment=3,1,tlshello, done as Xray does it: every 3 bytes of the TLS ClientHello become
 * their own TLS record, sent 1 ms apart. That gets past SNI-matching DPI; splitting only the TCP
 * segments does not (tested without a VPN in between). sing-box's own tls.fragment is blocked too, so
 * servers marked with "fragment" are dialed through this loopback relay instead.
 */
final class FragmentRelay {
    static final int PIECE = 3;
    private final Consumer<Socket> protect;
    /** Host and identity -> local relay port; one listener per real server for the app's lifetime. */
    private final Map<String, Integer> ports = new ConcurrentHashMap<>();

    /** Same key -> every address of that same server (equal but for tag and IP), its own first. */
    private final Map<String, List<InetSocketAddress>> targets = new ConcurrentHashMap<>();

    /** protect: VpnService.protect, so the relay's own socket bypasses the TUN. */
    FragmentRelay(Consumer<Socket> protect) {
        this.protect = protect;
    }

    /** Copy of profiles where fragment servers point at 127.0.0.1:relay; tags stay the same. */
    JSONArray route(JSONArray profiles) throws Exception {
        JSONArray out = new JSONArray();
        Map<String, Set<String>> twins = new HashMap<>();
        for (int i = 0; i < profiles.length(); i++) {
            JSONObject outbound = profiles.getJSONObject(i);
            twins.computeIfAbsent(identity(outbound), key -> new LinkedHashSet<>()).add(outbound.getString("server"));
        }
        for (int i = 0; i < profiles.length(); i++) {
            JSONObject outbound = new JSONObject(profiles.getJSONObject(i).toString());
            JSONObject tls = outbound.optJSONObject("tls");
            if (tls != null && tls.optBoolean("fragment")) {
                tls.remove("fragment");
                Set<String> hosts = new LinkedHashSet<>();
                hosts.add(outbound.getString("server"));
                String identity = identity(profiles.getJSONObject(i));
                hosts.addAll(twins.get(identity));
                outbound.put("server_port", listen(hosts, outbound.getInt("server_port"), identity))
                        .put("server", "127.0.0.1");
            }
            out.put(outbound);
        }
        return out;
    }

    /** Everything that decides which server answers, i.e. all settings except the name and the IP. */
    private static String identity(JSONObject outbound) throws Exception {
        JSONObject copy = new JSONObject(outbound.toString());
        copy.remove("tag");
        copy.remove("server");
        return copy.toString();
    }

    private int listen(Set<String> hosts, int port, String identity) throws Exception {
        String key = hosts.iterator().next() + " " + identity; // two servers can share one IP and port
        // Resolved before the TUN is up (a lookup later would loop through the VPN).
        List<InetSocketAddress> addresses = new ArrayList<>();
        for (String host : hosts) addresses.add(new InetSocketAddress(InetAddress.getByName(host), port));
        targets.put(key, addresses);
        Integer existing = ports.get(key);
        if (existing != null) return existing;
        // Explicit IPv4: Android's getLoopbackAddress() is ::1, and sing-box dials 127.0.0.1.
        ServerSocket listener = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"));
        Thread accept = new Thread(() -> {
            while (!listener.isClosed()) {
                try {
                    Socket client = listener.accept();
                    new Thread(() -> relay(client, targets.get(key)), "fragment-conn").start();
                } catch (Exception closed) {
                    return;
                }
            }
        }, "fragment-accept");
        accept.setDaemon(true);
        accept.start();
        ports.put(key, listener.getLocalPort());
        return listener.getLocalPort();
    }

    /** First address that accepts: some networks refuse single IPs of a server that has several. */
    private Socket dial(List<InetSocketAddress> addresses) throws IOException {
        IOException last = null;
        for (InetSocketAddress address : addresses) {
            Socket up = new Socket();
            try {
                up.bind(null); // creates the fd so protect() can mark it
                protect.accept(up);
                up.setTcpNoDelay(true);
                // shortcut: a silently dropped IP costs 10 s before the next one; shorten if networks do that.
                up.connect(address, 10000);
                return up;
            } catch (IOException refused) {
                up.close();
                last = refused;
            }
        }
        throw last;
    }

    private void relay(Socket client, List<InetSocketAddress> addresses) {
        try (Socket c = client; Socket up = dial(addresses)) {
            InputStream in = c.getInputStream();
            OutputStream out = up.getOutputStream();
            // Read the whole first TLS record (the ClientHello), even if it arrives split.
            byte[] first = new byte[16384 + 5];
            int n = in.read(first);
            if (n <= 0) return;
            int record = n >= 5 && first[0] == 0x16 ? 5 + ((first[3] & 0xff) << 8 | (first[4] & 0xff)) : n;
            while (n < Math.min(record, first.length)) {
                int more = in.read(first, n, Math.min(record, first.length) - n);
                if (more <= 0) break;
                n += more;
            }
            if (first[0] == 0x16 && n >= record) {
                for (int i = 5; i < record; i += PIECE) {
                    int size = Math.min(PIECE, record - i);
                    byte[] piece = {first[0], first[1], first[2], 0, (byte) size, 0, 0, 0};
                    System.arraycopy(first, i, piece, 5, size);
                    out.write(piece, 0, 5 + size);
                    Thread.sleep(1);
                }
                out.write(first, record, n - record);
            } else {
                out.write(first, 0, n);
            }
            Thread back = new Thread(() -> pump(up, c), "fragment-down");
            back.start();
            pump(c, up);
            back.join();
        } catch (Exception closed) {
            // Either side closing ends the connection; sing-box reports the failure itself.
        }
    }

    private static void pump(Socket from, Socket to) {
        try {
            InputStream in = from.getInputStream();
            OutputStream out = to.getOutputStream();
            byte[] buffer = new byte[16384];
            for (int n; (n = in.read(buffer)) != -1; ) out.write(buffer, 0, n);
            to.shutdownOutput();
        } catch (Exception closed) {
            try { to.close(); } catch (Exception ignored) { }
        }
    }
}
