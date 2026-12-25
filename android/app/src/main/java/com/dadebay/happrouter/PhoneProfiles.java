package com.dadebay.happrouter;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Base64;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/** Phone-side VPN profiles, kept as sing-box outbounds whose tag is the display name. */
final class PhoneProfiles {
    static final String ROUTER_COMMAND = "cd /etc/happvpn || exit 1; "
            + "for f in hy2-profiles/*.json profiles/*.json; do [ -f \"$f\" ] || continue; "
            + "case \"$f\" in */auto.json) continue;; esac; "
            + "printf '%s\\t' \"$f\"; tr -d '\\n' < \"$f\"; echo; done; "
            + "printf 'nodes\\t'; tr -d '\\n' < nodes.json 2>/dev/null; echo";

    private PhoneProfiles() { }

    /** Pasted ss:// / hysteria2:// / vless:// links, base64 lists, https or happ://crypt5 subscriptions. */
    static JSONArray parseInput(String input, SubscriptionParser.Fetcher fetcher, JSONObject crypt5Keys)
            throws Exception {
        input = input.trim();
        if (input.isEmpty()) throw new IllegalArgumentException("Bağlantı gerekli.");
        JSONArray result = new JSONArray();
        for (String line : input.split("\\R")) {
            line = line.trim();
            if (line.startsWith(Crypt5.PREFIX) && crypt5Keys != null) line = Crypt5.decrypt(line, crypt5Keys);
            if (line.startsWith("happ://"))
                throw new IllegalArgumentException("Şifreli Happ bağlantısı desteklenmiyor.");
            if (line.startsWith("https://")) parseContent(fetcher.get(line), result);
            else if (!line.isEmpty()) parseContent(line, result);
        }
        if (result.length() == 0)
            throw new IllegalArgumentException("Shadowsocks, Hysteria2 veya VLESS sunucusu bulunamadı.");
        return result;
    }

    private static void parseContent(String content, JSONArray result) throws Exception {
        content = content.trim();
        if (!content.contains("://")) {
            try { content = decodeBase64(content.replaceAll("\\s+", "")).trim(); }
            catch (IllegalArgumentException ignored) { return; }
        }
        for (String line : content.split("\\R")) {
            line = line.trim();
            try {
                if (line.startsWith("ss://")) {
                    VpnProfile ss = SubscriptionParser.parseInputs(line, "", null).get(0);
                    add(result, shadowsocks(ss.name, ss.server, ss.port, ss.method, ss.password));
                } else if (line.startsWith("hysteria2://") || line.startsWith("hy2://")) {
                    add(result, hysteria2(line));
                } else if (line.startsWith("vless://")) {
                    add(result, vless(line));
                }
            } catch (IllegalArgumentException skipped) {
                // One unsupported line (plugin, bad port) must not hide the rest of a subscription.
            }
            // shortcut: VMess/Trojan lines are skipped; add parsers if a subscription needs them.
        }
    }

    static JSONObject hysteria2(String link) throws Exception {
        Link uri = new Link(link);
        String host = uri.host;
        int port = uri.port;
        String password = uri.user;
        if (host == null || !host.matches("[A-Za-z0-9.:\\[\\]-]{1,253}") || port < 1 || port > 65535)
            throw new IllegalArgumentException("Sunucu adresi veya portu geçersiz.");
        if (password.isEmpty() || password.length() > 512)
            throw new IllegalArgumentException("Sunucu parolası geçersiz.");
        Map<String, String> query = uri.query;
        JSONObject tls = new JSONObject().put("enabled", true)
                .put("server_name", query.getOrDefault("sni", host))
                .put("insecure", "1".equals(query.get("insecure")) || "true".equals(query.get("insecure")));
        JSONObject outbound = new JSONObject().put("type", "hysteria2")
                .put("tag", name(uri.name.isEmpty() ? host : uri.name))
                .put("server", host).put("server_port", port).put("password", password).put("tls", tls);
        String obfs = query.get("obfs-password");
        if (obfs != null && !obfs.isEmpty())
            outbound.put("obfs", new JSONObject().put("type", "salamander").put("password", obfs));
        return outbound;
    }

    /** vless:// with tcp/ws/grpc/httpupgrade over none/tls/reality. xhttp is Xray-only: sing-box lacks it. */
    static JSONObject vless(String link) throws Exception {
        Link uri = new Link(link);
        String host = uri.host;
        int port = uri.port;
        String uuid = uri.user;
        if (host == null || !host.matches("[A-Za-z0-9.:\\[\\]-]{1,253}") || port < 1 || port > 65535)
            throw new IllegalArgumentException("Sunucu adresi veya portu geçersiz.");
        if (!uuid.matches("[0-9A-Za-z-]{1,64}")) throw new IllegalArgumentException("VLESS kimliği geçersiz.");
        Map<String, String> q = new HashMap<>();
        for (Map.Entry<String, String> e : uri.query.entrySet())
            q.put(e.getKey().toLowerCase(java.util.Locale.ROOT), e.getValue());
        JSONObject outbound = new JSONObject().put("type", "vless")
                .put("tag", name(uri.name.isEmpty() ? host : uri.name))
                .put("server", host).put("server_port", port).put("uuid", uuid);
        String flow = q.getOrDefault("flow", "");
        if (!flow.isEmpty()) outbound.put("flow", flow);
        String security = q.getOrDefault("security", "none");
        if (security.equals("tls") || security.equals("reality")) {
            String sni = q.getOrDefault("sni", q.getOrDefault("host", ""));
            JSONObject tls = new JSONObject().put("enabled", true).put("server_name", sni.isEmpty() ? host : sni)
                    .put("insecure", "1".equals(q.get("allowinsecure")) || "true".equals(q.get("allowinsecure")));
            String alpn = q.getOrDefault("alpn", "");
            if (!alpn.isEmpty()) tls.put("alpn", new JSONArray(Arrays.asList(alpn.split(","))));
            String fp = q.getOrDefault("fp", "");
            if (!fp.isEmpty()) tls.put("utls", new JSONObject().put("enabled", true).put("fingerprint", fp));
            if (security.equals("reality"))
                tls.put("reality", new JSONObject().put("enabled", true)
                        .put("public_key", q.getOrDefault("pbk", "")).put("short_id", q.getOrDefault("sid", "")));
            // Happ's fragment=…,tlshello splits the ClientHello to get past DPI; sing-box does the same with this.
            if (!q.getOrDefault("fragment", "").isEmpty()) tls.put("fragment", true);
            outbound.put("tls", tls);
        } else if (!security.equals("none")) {
            throw new IllegalArgumentException("VLESS güvenlik türü desteklenmiyor.");
        }
        String type = q.getOrDefault("type", "tcp");
        String hostHeader = q.getOrDefault("host", "");
        String path = q.getOrDefault("path", "/");
        switch (type) {
            case "tcp":
                if (!q.getOrDefault("headertype", "none").equals("none"))
                    throw new IllegalArgumentException("VLESS taşıma türü desteklenmiyor.");
                break;
            case "ws": {
                JSONObject ws = new JSONObject().put("type", "ws").put("path", path);
                if (!hostHeader.isEmpty()) ws.put("headers", new JSONObject().put("Host", hostHeader));
                outbound.put("transport", ws);
                break;
            }
            case "httpupgrade":
                outbound.put("transport", new JSONObject().put("type", "httpupgrade").put("path", path)
                        .put("host", hostHeader));
                break;
            case "grpc":
                outbound.put("transport", new JSONObject().put("type", "grpc")
                        .put("service_name", q.getOrDefault("servicename", "")));
                break;
            default:
                throw new IllegalArgumentException("VLESS taşıma türü desteklenmiyor: " + type);
        }
        return outbound;
    }

    /**
     * scheme://user@host:port?query#name, split by hand: java.net.URI rejects what real subscriptions
     * contain (spaces and emoji in names, JSON in "extra").
     */
    static final class Link {
        final String user, host, name;
        final int port;
        final Map<String, String> query = new HashMap<>();

        Link(String link) throws Exception {
            String rest = link.substring(link.indexOf("://") + 3);
            int hash = rest.indexOf('#');
            name = hash < 0 ? "" : lenient(rest.substring(hash + 1)).trim();
            if (hash >= 0) rest = rest.substring(0, hash);
            int mark = rest.indexOf('?');
            if (mark >= 0) {
                for (String pair : rest.substring(mark + 1).split("&")) {
                    int eq = pair.indexOf('=');
                    if (eq > 0) query.put(pair.substring(0, eq), lenient(pair.substring(eq + 1)));
                }
                rest = rest.substring(0, mark);
            }
            if (rest.endsWith("/")) rest = rest.substring(0, rest.length() - 1);
            int at = rest.lastIndexOf('@');
            user = at < 0 ? "" : decode(rest.substring(0, at));
            String hostPort = rest.substring(at + 1);
            int colon = hostPort.lastIndexOf(':');
            String portText = colon > hostPort.lastIndexOf(']') ? hostPort.substring(colon + 1) : "";
            host = (portText.isEmpty() ? hostPort : hostPort.substring(0, colon)).replaceAll("^\\[|\\]$", "");
            try { port = portText.isEmpty() ? 443 : Integer.parseInt(portText); }
            catch (NumberFormatException error) { throw new IllegalArgumentException("Sunucu adresi veya portu geçersiz."); }
        }

        /** A stray "%" in a name or value must not drop the whole server. */
        private static String lenient(String value) {
            try { return decode(value); } catch (Exception error) { return value; }
        }
    }

    static JSONObject shadowsocks(String name, String server, int port, String method, String password)
            throws JSONException {
        return new JSONObject().put("type", "shadowsocks").put("tag", name(name))
                .put("server", server).put("server_port", port)
                .put("method", method).put("password", password);
    }

    /** Router tag -> display name, from the "nodes\t[...]" line of ROUTER_COMMAND. */
    static Map<String, String> routerNames(String output) throws JSONException {
        Map<String, String> names = new HashMap<>();
        for (String line : output.split("\\R")) if (line.startsWith("nodes\t")) {
            JSONArray nodes = new JSONArray(line.substring(6).isEmpty() ? "[]" : line.substring(6));
            for (int i = 0; i < nodes.length(); i++) {
                JSONObject node = nodes.optJSONObject(i);
                if (node != null && !node.optString("name").isEmpty())
                    names.put(node.optString("tag"), node.optString("name"));
            }
        }
        return names;
    }

    /** Lists saved by older versions show raw router tags; returns them with display names. */
    static JSONArray rename(JSONArray profiles, Map<String, String> names) throws JSONException {
        JSONArray result = new JSONArray();
        for (int i = 0; i < profiles.length(); i++) {
            JSONObject outbound = new JSONObject(profiles.getJSONObject(i).toString());
            String tag = outbound.getString("tag");
            add(result, outbound.put("tag", name(names.getOrDefault(tag, tag))));
        }
        return result;
    }

    /** Output of ROUTER_COMMAND: "path\tjson" lines plus one "nodes\t[...]" line with names. */
    static JSONArray fromRouter(String output) throws JSONException {
        Map<String, String> names = routerNames(output);
        JSONArray result = new JSONArray();
        for (String line : output.split("\\R")) {
            int tab = line.indexOf('\t');
            if (tab < 0 || line.startsWith("nodes\t")) continue;
            String path = line.substring(0, tab);
            String tag = path.substring(path.lastIndexOf('/') + 1).replace(".json", "");
            JSONObject doc;
            try { doc = new JSONObject(line.substring(tab + 1)); }
            catch (JSONException error) { continue; }
            if (path.startsWith("profiles/")) {
                add(result, shadowsocks(names.getOrDefault(tag, tag), doc.optString("server"),
                        doc.optInt("server_port"), doc.optString("method"), doc.optString("password")));
                continue;
            }
            JSONArray outbounds = doc.optJSONArray("outbounds");
            if (outbounds == null) continue;
            // Router files are failover groups: the file's own server is the outbound tagged like the file.
            for (int i = 0; i < outbounds.length(); i++) {
                JSONObject outbound = outbounds.optJSONObject(i);
                if (outbound == null || !tag.equals(outbound.optString("tag"))) continue;
                JSONObject copy = new JSONObject(outbound.toString());
                // Router-only fields would point at tags or interfaces the phone config lacks.
                for (String key : new String[] {"detour", "bind_interface", "routing_mark", "domain_resolver"})
                    copy.remove(key);
                add(result, copy.put("tag", name(names.getOrDefault(tag, tag))));
                break;
            }
        }
        return result;
    }

    /** sing-box 1.13 config: TUN in, chosen server (or urltest over all) out. */
    /** Outbounds only, no TUN: used to measure each server's delay while disconnected. */
    static String testConfig(JSONArray profiles, int apiPort, String secret) throws JSONException {
        JSONObject config = new JSONObject(config(profiles, "", apiPort, secret));
        config.remove("inbounds");
        config.getJSONObject("route").put("auto_detect_interface", false).put("final", "direct")
                .put("rules", new JSONArray());
        config.getJSONObject("dns").put("servers", new JSONArray()
                .put(new JSONObject().put("type", "local").put("tag", "local"))).put("final", "local");
        return config.toString();
    }

    static String config(JSONArray profiles, String selected, int apiPort, String secret) throws JSONException {
        if (profiles.length() == 0) throw new IllegalArgumentException("Sunucu yok.");
        JSONArray outbounds = new JSONArray();
        JSONArray tags = new JSONArray();
        boolean found = false;
        for (int i = 0; i < profiles.length(); i++) {
            JSONObject outbound = profiles.getJSONObject(i);
            outbounds.put(outbound);
            tags.put(outbound.getString("tag"));
            if (outbound.getString("tag").equals(selected)) found = true;
        }
        outbounds.put(new JSONObject().put("type", "urltest").put("tag", "auto").put("outbounds", tags)
                .put("url", "https://www.gstatic.com/generate_204").put("interval", "3m"));
        outbounds.put(new JSONObject().put("type", "direct").put("tag", "direct"));
        String fin = found ? selected : "auto";

        JSONObject dns = new JSONObject()
                .put("servers", new JSONArray()
                        // Plain UDP inside the tunnel: when the one DoH connection stalled, every lookup hung with it.
                        .put(new JSONObject().put("type", "udp").put("tag", "remote")
                                .put("server", "1.1.1.1").put("detour", fin))
                        .put(new JSONObject().put("type", "local").put("tag", "local")))
                .put("final", "remote");
        JSONObject tun = new JSONObject().put("type", "tun").put("tag", "tun-in")
                .put("address", new JSONArray().put("172.19.0.1/30").put("fdfe:dcba:9876::1/126"))
                // Not "mixed": its TCP goes through the kernel, and some phones route this app's replies to Wi-Fi.
                .put("mtu", 9000).put("auto_route", true).put("strict_route", true).put("stack", "gvisor");
        JSONObject route = new JSONObject()
                .put("rules", new JSONArray()
                        .put(new JSONObject().put("action", "sniff"))
                        .put(new JSONObject().put("protocol", "dns").put("action", "hijack-dns"))
                        // QUIC over the proxy stalls Chrome/Google/Instagram; refused, they use TCP at once.
                        .put(new JSONObject().put("network", "udp").put("port", 443).put("action", "reject"))
                        .put(new JSONObject().put("ip_is_private", true).put("outbound", "direct")))
                .put("final", fin).put("auto_detect_interface", true)
                .put("default_domain_resolver", "local");
        // Local-only API with a per-run secret; the app reads server delays from it.
        JSONObject experimental = new JSONObject().put("clash_api", new JSONObject()
                .put("external_controller", "127.0.0.1:" + apiPort).put("secret", secret));
        return new JSONObject().put("log", new JSONObject().put("level", "warn"))
                .put("experimental", experimental)
                .put("dns", dns).put("inbounds", new JSONArray().put(tun))
                .put("outbounds", outbounds).put("route", route).toString();
    }

    /** Appends with a unique tag; existing same-named entries get " 2", " 3"... */
    static void add(JSONArray list, JSONObject outbound) throws JSONException {
        Set<String> used = new HashSet<>(java.util.Arrays.asList("auto", "direct"));
        for (int i = 0; i < list.length(); i++) used.add(list.getJSONObject(i).getString("tag"));
        String base = outbound.getString("tag");
        String tag = base;
        for (int n = 2; used.contains(tag); n++) tag = base + " " + n;
        list.put(outbound.put("tag", tag));
    }

    private static String name(String value) {
        String name = (value == null ? "" : value).replaceAll("[\\x00-\\x1f\\x7f]+", " ").trim();
        return name.isEmpty() ? "Sunucu" : name.substring(0, Math.min(name.length(), 80));
    }

    private static String decode(String value) throws Exception {
        return URLDecoder.decode(value.replace("+", "%2B"), StandardCharsets.UTF_8.name());
    }

    private static String decodeBase64(String value) {
        String padded = value + "====".substring(0, (4 - value.length() % 4) % 4);
        try { return new String(Base64.getDecoder().decode(padded), StandardCharsets.UTF_8); }
        catch (IllegalArgumentException error) {
            return new String(Base64.getUrlDecoder().decode(padded), StandardCharsets.UTF_8);
        }
    }
}
