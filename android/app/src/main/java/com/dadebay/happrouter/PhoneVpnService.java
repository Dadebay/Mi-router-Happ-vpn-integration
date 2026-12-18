package com.dadebay.happrouter;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.VpnService;
import android.os.Build;
import android.os.ParcelFileDescriptor;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;

import java.net.InetAddress;
import java.net.Socket;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.List;

import io.nekohasekai.libbox.CommandServer;
import io.nekohasekai.libbox.CommandServerHandler;
import io.nekohasekai.libbox.ConnectionOwner;
import io.nekohasekai.libbox.InterfaceUpdateListener;
import io.nekohasekai.libbox.Libbox;
import io.nekohasekai.libbox.LocalDNSTransport;
import io.nekohasekai.libbox.NetworkInterfaceIterator;
import io.nekohasekai.libbox.OverrideOptions;
import io.nekohasekai.libbox.PlatformInterface;
import io.nekohasekai.libbox.RoutePrefix;
import io.nekohasekai.libbox.RoutePrefixIterator;
import io.nekohasekai.libbox.SetupOptions;
import io.nekohasekai.libbox.StringIterator;
import io.nekohasekai.libbox.SystemProxyStatus;
import io.nekohasekai.libbox.TunOptions;
import io.nekohasekai.libbox.WIFIState;

/** Phone VPN: sing-box (libbox) behind Android's VpnService. */
public final class PhoneVpnService extends VpnService implements PlatformInterface, CommandServerHandler {
    static final String ACTION_STOP = "com.dadebay.happrouter.PHONE_VPN_STOP";
    static final String ACTION_TEST = "com.dadebay.happrouter.PHONE_VPN_TEST";
    static final String PREF_PROFILES = "phone_profiles";
    static final String PREF_SELECTED = "phone_selected";
    private static final String CHANNEL = "phone_vpn";
    private static boolean libboxReady;

    /** Last state for the screen: null = stopped, "" = running, otherwise an error message. */
    static volatile String state;
    static volatile Runnable listener;
    /** Server tag -> delay in ms (-1 = no answer). Filled by ACTION_TEST. */
    static final Map<String, Integer> delays = new ConcurrentHashMap<>();
    /** Server tag -> sing-box's reason when the delay test failed. */
    static final Map<String, String> delayErrors = new ConcurrentHashMap<>();
    static volatile boolean testing;
    static volatile Runnable delayListener;
    private static int apiPort;
    private static final String API_SECRET = java.util.UUID.randomUUID().toString();
    private volatile boolean vpnWanted;
    /** Traffic since connect (bytes) and last-second speed (bytes/s), read from the clash API. */
    static volatile long upTotal, downTotal, upSpeed, downSpeed;
    static volatile Runnable statsListener;
    private Thread statsThread;

    private CommandServer server;
    private static volatile PhoneVpnService current;
    /** Static: its loopback listeners outlive one service instance; protect goes to the live one. */
    private static final FragmentRelay relay = new FragmentRelay(socket -> {
        PhoneVpnService service = current;
        if (service != null) service.protect(socket);
    });
    private ParcelFileDescriptor tun;
    private ConnectivityManager.NetworkCallback monitor;

    @Override public void onCreate() {
        super.onCreate();
        current = this;
    }

    @Override protected void attachBaseContext(Context base) {
        super.attachBaseContext(AppLanguage.wrap(base)); // Notification in the language picked in the app.
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            stopVpn(null);
            return START_NOT_STICKY;
        }
        if (intent != null && ACTION_TEST.equals(intent.getAction())) {
            if (!testing) new Thread(this::runTest, "phone-vpn-test").start();
            return START_NOT_STICKY;
        }
        vpnWanted = true;
        startForegroundNotice();
        new Thread(this::startVpn, "phone-vpn-start").start();
        return START_NOT_STICKY;
    }

    private JSONArray savedProfiles(SecretPrefs secrets) throws Exception {
        String saved = secrets.read(PREF_PROFILES);
        return new JSONArray(saved.isEmpty() ? "[]" : saved);
    }

    private synchronized void startVpn() {
        try {
            SecretPrefs secrets = new SecretPrefs(this);
            ensureServer();
            JSONObject config = new JSONObject(PhoneProfiles.config(relay.route(savedProfiles(secrets)),
                    secrets.read(PREF_SELECTED), apiPort, API_SECRET));
            File log = logFile(this);
            if (!"".equals(state)) log.delete(); // Fresh log per connection; a reload keeps it.
            config.put("log", new JSONObject().put("level", "info").put("timestamp", true)
                    .put("output", log.getPath()));
            server.startOrReloadService(config.toString(), new OverrideOptions());
            publish("");
            startStats();
        } catch (Exception error) {
            ErrorReport.record(this, error);
            stopVpn(error.getMessage() == null ? error.toString() : error.getMessage());
        }
    }

    private synchronized void ensureServer() throws Exception {
            if (!libboxReady) {
                SetupOptions options = new SetupOptions();
                options.setBasePath(getFilesDir().getPath());
                options.setWorkingPath(getFilesDir().getPath() + "/sing-box");
                options.setTempPath(getCacheDir().getPath());
                // Same switch as the upstream Android client (golang/go#68760).
                options.setFixAndroidStack(Build.VERSION.SDK_INT >= Build.VERSION_CODES.P);
                options.setLogMaxLines(300);
                Libbox.setup(options);
                libboxReady = true;
            }
            if (apiPort == 0) apiPort = Libbox.availablePort(39095);
            if (server == null) {
                server = Libbox.newCommandServer(this, this);
                server.start();
            }
    }

    /** Measures every server through sing-box; starts a TUN-less instance when disconnected. */
    private void runTest() {
        testing = true;
        notifyDelays();
        boolean temporary = false;
        try {
            JSONArray profiles = savedProfiles(new SecretPrefs(this));
            synchronized (this) {
                if (server == null) {
                    ensureServer();
                    JSONObject config = new JSONObject(PhoneProfiles.testConfig(relay.route(profiles), apiPort, API_SECRET));
                    // Failed pings show only "error occurred"; the reason lands in the in-app log.
                    config.put("log", new JSONObject().put("level", "debug").put("timestamp", true)
                            .put("output", logFile(this).getPath()));
                    server.startOrReloadService(config.toString(), new OverrideOptions());
                    temporary = true;
                }
            }
            ExecutorService pool = Executors.newFixedThreadPool(8);
            for (int i = 0; i < profiles.length(); i++) {
                String tag = profiles.getJSONObject(i).getString("tag");
                pool.execute(() -> {
                    delays.put(tag, delay(tag));
                    notifyDelays();
                });
            }
            pool.shutdown();
            pool.awaitTermination(40, TimeUnit.SECONDS);
        } catch (Exception error) {
            ErrorReport.record(this, error);
        } finally {
            synchronized (this) {
                if (temporary && !vpnWanted && server != null) {
                    CommandServer test = server;
                    server = null;
                    try { test.closeService(); } catch (Exception ignored) { }
                    test.close();
                    stopSelf();
                }
            }
            testing = false;
            notifyDelays();
        }
    }

    /** GET on the local clash API over a plain socket (the app's cleartext policy blocks HttpURLConnection). */
    private static String apiGet(String path, int timeoutMs) throws Exception {
        try (Socket socket = new Socket("127.0.0.1", apiPort)) {
            socket.setSoTimeout(timeoutMs);
            socket.getOutputStream().write(("GET " + path + " HTTP/1.0\r\nHost: 127.0.0.1\r\n"
                    + "Authorization: Bearer " + API_SECRET + "\r\n\r\n").getBytes(StandardCharsets.UTF_8));
            return new String(socket.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    private static long number(String json, String key) {
        Matcher match = Pattern.compile("\"" + key + "\"\\s*:\\s*(\\d+)").matcher(json);
        return match.find() ? Long.parseLong(match.group(1)) : -1;
    }

    /** GET /proxies/{tag}/delay: one real request through that server. */
    private static int delay(String tag) {
        delayErrors.remove(tag);
        try {
            String json = apiGet("/proxies/" + URLEncoder.encode(tag, "UTF-8").replace("+", "%20")
                    + "/delay?timeout=6000&url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204", 9000);
            long value = number(json, "delay");
            if (value < 0) {
                Matcher message = Pattern.compile("\"message\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"").matcher(json);
                delayErrors.put(tag, message.find() ? message.group(1) : "timeout");
            }
            return (int) value;
        } catch (Exception error) {
            delayErrors.put(tag, String.valueOf(error.getMessage()));
            return -1;
        }
    }

    static File logFile(Context context) {
        return new File(context.getFilesDir(), "sing-box.log");
    }

    /** Once a second: totals from /connections, speed from the change, shown in the notification. */
    private synchronized void startStats() {
        if (statsThread != null) return;
        upTotal = downTotal = upSpeed = downSpeed = 0;
        statsThread = new Thread(() -> {
            long lastUp = -1, lastDown = -1;
            NotificationManager manager = getSystemService(NotificationManager.class);
            while (vpnWanted && !Thread.currentThread().isInterrupted()) {
                try {
                    String json = apiGet("/connections", 3000);
                    long up = number(json, "uploadTotal"), down = number(json, "downloadTotal");
                    if (up >= 0 && down >= 0) {
                        upSpeed = lastUp < 0 ? 0 : Math.max(0, up - lastUp);
                        downSpeed = lastDown < 0 ? 0 : Math.max(0, down - lastDown);
                        upTotal = up;
                        downTotal = down;
                        lastUp = up;
                        lastDown = down;
                        manager.notify(1, notice(statsText(this)));
                        Runnable callback = statsListener;
                        if (callback != null) callback.run();
                    }
                    File log = logFile(this);
                    // sing-box appends; cutting the file keeps it small and writes continue at the new end.
                    if (log.length() > 1_000_000) new java.io.FileOutputStream(log).close();
                    Thread.sleep(1000);
                } catch (InterruptedException stop) {
                    break;
                } catch (Exception retry) {
                    try { Thread.sleep(1000); } catch (InterruptedException stop) { break; }
                }
            }
        }, "phone-vpn-stats");
        statsThread.start();
    }

    /** The phone-only apps show their own name; inside HappRouter this is the "Phone VPN" screen. */
    static String title(Context context) {
        return context.getString(context.getResources().getBoolean(R.bool.vpn_only)
                ? R.string.app_label : R.string.phone_vpn_title);
    }

    static String statsText(Context context) {
        return context.getString(R.string.phone_vpn_stats, Libbox.formatBytes(downSpeed),
                Libbox.formatBytes(upSpeed), Libbox.formatBytes(downTotal + upTotal));
    }

    private static void notifyDelays() {
        Runnable callback = delayListener;
        if (callback != null) callback.run();
    }

    private synchronized void stopVpn(String error) {
        vpnWanted = false;
        if (statsThread != null) {
            statsThread.interrupt();
            statsThread = null;
        }
        CommandServer running = server;
        server = null; // Before closing, so a serviceStop callback from libbox cannot re-enter.
        if (running != null) {
            try { running.closeService(); } catch (Exception ignored) { }
            running.close();
        }
        closeTun();
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
        publish(error);
    }

    private void closeTun() {
        if (tun != null) {
            try { tun.close(); } catch (Exception ignored) { }
            tun = null;
        }
    }

    private static void publish(String value) {
        state = value;
        Runnable callback = listener;
        if (callback != null) callback.run();
    }

    @Override public void onRevoke() { stopVpn(null); }

    @Override public void onDestroy() {
        if (server != null) stopVpn(null);
        if (current == this) current = null;
        super.onDestroy();
    }

    private void startForegroundNotice() {
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel(CHANNEL,
                title(this), NotificationManager.IMPORTANCE_LOW));
        Notification notice = notice(getString(R.string.phone_vpn_on));
        if (Build.VERSION.SDK_INT >= 34) startForeground(1, notice, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        else startForeground(1, notice);
    }

    private Notification notice(String text) {
        PendingIntent open = PendingIntent.getActivity(this, 0,
                new Intent(this, PhoneVpnActivity.class), PendingIntent.FLAG_IMMUTABLE);
        PendingIntent stop = PendingIntent.getService(this, 1,
                new Intent(this, PhoneVpnService.class).setAction(ACTION_STOP), PendingIntent.FLAG_IMMUTABLE);
        return new Notification.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_launcher)
                .setContentTitle(title(this))
                .setContentText(text)
                .setContentIntent(open)
                .addAction(new Notification.Action.Builder(null, getString(R.string.phone_vpn_disconnect), stop).build())
                .setOnlyAlertOnce(true)
                .setOngoing(true).build();
    }

    // ---- PlatformInterface ----

    @Override public int openTun(TunOptions options) throws Exception {
        if (prepare(this) != null) throw new Exception(getString(R.string.phone_vpn_permission));
        Builder builder = new Builder().setSession(title(this)).setMtu(options.getMTU());
        boolean ipv6 = false;
        for (RoutePrefixIterator it = options.getInet4Address(); it.hasNext(); ) {
            RoutePrefix p = it.next();
            builder.addAddress(p.address(), p.prefix());
        }
        for (RoutePrefixIterator it = options.getInet6Address(); it.hasNext(); ) {
            RoutePrefix p = it.next();
            builder.addAddress(p.address(), p.prefix());
            ipv6 = true;
        }
        if (options.getAutoRoute()) {
            builder.addDnsServer(options.getDNSServerAddress().getValue());
            for (RoutePrefixIterator it = options.getInet4RouteRange(); it.hasNext(); ) {
                RoutePrefix p = it.next();
                builder.addRoute(p.address(), p.prefix());
            }
            if (ipv6) for (RoutePrefixIterator it = options.getInet6RouteRange(); it.hasNext(); ) {
                RoutePrefix p = it.next();
                builder.addRoute(p.address(), p.prefix());
            }
        }
        // Our own DNS lookups (server host names) must not loop back into the tunnel.
        builder.addDisallowedApplication(getPackageName());
        closeTun();
        tun = builder.establish();
        if (tun == null) throw new Exception(getString(R.string.phone_vpn_permission));
        return tun.getFd();
    }

    @Override public boolean usePlatformAutoDetectInterfaceControl() { return true; }

    @Override public void autoDetectInterfaceControl(int fd) throws Exception {
        if (!protect(fd)) throw new Exception("protect failed");
    }

    @Override public void startDefaultInterfaceMonitor(InterfaceUpdateListener update) {
        ConnectivityManager connectivity = getSystemService(ConnectivityManager.class);
        monitor = new ConnectivityManager.NetworkCallback() {
            @Override public void onLinkPropertiesChanged(Network network, LinkProperties link) {
                report(update, connectivity, network, link);
            }
            @Override public void onLost(Network network) {
                update.updateDefaultInterface("", -1, false, false);
            }
        };
        connectivity.registerDefaultNetworkCallback(monitor);
    }

    private static void report(InterfaceUpdateListener update, ConnectivityManager connectivity,
                               Network network, LinkProperties link) {
        String name = link.getInterfaceName();
        if (name == null) return;
        try {
            java.net.NetworkInterface nif = java.net.NetworkInterface.getByName(name);
            NetworkCapabilities caps = connectivity.getNetworkCapabilities(network);
            boolean metered = caps != null && !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED);
            update.updateDefaultInterface(name, nif == null ? -1 : nif.getIndex(), metered, false);
        } catch (Exception ignored) { /* Next callback reports again. */ }
    }

    @Override public void closeDefaultInterfaceMonitor(InterfaceUpdateListener update) {
        if (monitor != null) {
            try { getSystemService(ConnectivityManager.class).unregisterNetworkCallback(monitor); }
            catch (Exception ignored) { }
            monitor = null;
        }
    }

    @Override public NetworkInterfaceIterator getInterfaces() throws Exception {
        ConnectivityManager connectivity = getSystemService(ConnectivityManager.class);
        List<io.nekohasekai.libbox.NetworkInterface> list = new ArrayList<>();
        for (Network network : connectivity.getAllNetworks()) {
            LinkProperties link = connectivity.getLinkProperties(network);
            NetworkCapabilities caps = connectivity.getNetworkCapabilities(network);
            if (link == null || caps == null || link.getInterfaceName() == null) continue;
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue;
            java.net.NetworkInterface nif = java.net.NetworkInterface.getByName(link.getInterfaceName());
            if (nif == null) continue;
            io.nekohasekai.libbox.NetworkInterface item = new io.nekohasekai.libbox.NetworkInterface();
            item.setName(nif.getName());
            item.setIndex(nif.getIndex());
            try { item.setMTU(nif.getMTU()); } catch (Exception ignored) { }
            List<String> addresses = new ArrayList<>();
            for (LinkAddress address : link.getLinkAddresses())
                addresses.add(address.getAddress().getHostAddress() + "/" + address.getPrefixLength());
            item.setAddresses(strings(addresses));
            List<String> dns = new ArrayList<>();
            for (InetAddress server : link.getDnsServers()) dns.add(server.getHostAddress());
            item.setDNSServer(strings(dns));
            // Unix IFF_* bits, as sing-box reads them.
            int f = 0;
            if (nif.isUp()) f |= 0x1 | 0x40;
            if (nif.isLoopback()) f |= 0x8;
            if (nif.isPointToPoint()) f |= 0x10;
            if (nif.supportsMulticast()) f |= 0x1000;
            item.setFlags(f);
            item.setType(caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ? Libbox.InterfaceTypeWIFI
                    : caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) ? Libbox.InterfaceTypeCellular
                    : caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ? Libbox.InterfaceTypeEthernet
                    : Libbox.InterfaceTypeOther);
            item.setMetered(!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED));
            list.add(item);
        }
        Iterator<io.nekohasekai.libbox.NetworkInterface> it = list.iterator();
        return new NetworkInterfaceIterator() {
            @Override public boolean hasNext() { return it.hasNext(); }
            @Override public io.nekohasekai.libbox.NetworkInterface next() { return it.next(); }
        };
    }

    private static StringIterator strings(List<String> values) {
        Iterator<String> it = values.iterator();
        return new StringIterator() {
            @Override public boolean hasNext() { return it.hasNext(); }
            @Override public int len() { return values.size(); }
            @Override public String next() { return it.next(); }
        };
    }

    @Override public LocalDNSTransport localDNSTransport() { return null; }
    @Override public boolean useProcFS() { return false; }
    @Override public ConnectionOwner findConnectionOwner(int protocol, String sourceAddress, int sourcePort,
                                                         String destinationAddress, int destinationPort) throws Exception {
        // sing-box asks for every connection on Android; the active VPN app may look up the owning uid.
        int uid = getSystemService(ConnectivityManager.class).getConnectionOwnerUid(protocol,
                new java.net.InetSocketAddress(sourceAddress, sourcePort),
                new java.net.InetSocketAddress(destinationAddress, destinationPort));
        if (uid == android.os.Process.INVALID_UID) throw new Exception("owner not found");
        ConnectionOwner owner = new ConnectionOwner();
        owner.setUserId(uid);
        String[] packages = getPackageManager().getPackagesForUid(uid);
        if (packages != null && packages.length > 0) owner.setAndroidPackageName(packages[0]);
        return owner;
    }
    @Override public boolean underNetworkExtension() { return false; }
    @Override public boolean includeAllNetworks() { return false; }
    @Override public WIFIState readWIFIState() { return null; }
    @Override public StringIterator systemCertificates() { return strings(new ArrayList<>()); } // Go reads Android's store.
    @Override public void clearDNSCache() { }
    @Override public void sendNotification(io.nekohasekai.libbox.Notification notification) { }

    // ---- CommandServerHandler ----

    @Override public void serviceStop() { if (server != null) stopVpn(null); }
    @Override public void serviceReload() { new Thread(this::startVpn, "phone-vpn-reload").start(); }
    @Override public SystemProxyStatus getSystemProxyStatus() { return new SystemProxyStatus(); }
    @Override public void setSystemProxyEnabled(boolean enabled) { }
    @Override public void writeDebugMessage(String message) { }

    static void test(Context context) {
        context.startService(new Intent(context, PhoneVpnService.class).setAction(ACTION_TEST));
    }

    static void stop(Context context) {
        context.startService(new Intent(context, PhoneVpnService.class).setAction(ACTION_STOP));
    }
}
