package com.dadebay.happrouter;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;

import static org.junit.Assert.*;

public class PhoneProfilesTest {
    @Test public void parsesMixedSubscriptionAndSkipsUnsupportedLines() throws Exception {
        String sub = "https://provider.example/sub/token";
        JSONArray list = PhoneProfiles.parseInput(sub, url -> {
            assertEquals(sub, url);
            return "ss://aes-128-gcm:pw@ss.example:8388#Atlanta\n"
                    + "vless://uuid@v.example:443?type=xhttp#Skip\n"
                    + "hysteria2://se%2Bcret@hy.example:8443?sni=cdn.example&insecure=1"
                    + "&obfs=salamander&obfs-password=ob#London\n"
                    + "hy2://pw2@hy.example#London";
        }, null);
        assertEquals(3, list.length());
        assertEquals("Atlanta", list.getJSONObject(0).getString("tag"));
        JSONObject hy = list.getJSONObject(1);
        assertEquals("hysteria2", hy.getString("type"));
        assertEquals("se+cret", hy.getString("password"));
        assertEquals(8443, hy.getInt("server_port"));
        assertEquals("cdn.example", hy.getJSONObject("tls").getString("server_name"));
        assertTrue(hy.getJSONObject("tls").getBoolean("insecure"));
        assertEquals("ob", hy.getJSONObject("obfs").getString("password"));
        assertEquals("London 2", list.getJSONObject(2).getString("tag"));
        assertEquals(443, list.getJSONObject(2).getInt("server_port"));
    }

    @Test public void rejectsEncryptedHappLinks() {
        assertThrows(IllegalArgumentException.class,
                () -> PhoneProfiles.parseInput("happ://crypt5/abc", url -> "", null));
    }

    @Test public void readsRouterProfilesWithoutRouterOnlyFields() throws Exception {
        String output = "hy2-profiles/hy2-hey-1.json\t{\"outbounds\":[{\"type\":\"hysteria2\",\"tag\":\"hy2-hey-2\","
                + "\"server\":\"other.example\",\"server_port\":443,\"password\":\"o\"},"
                + "{\"type\":\"hysteria2\",\"tag\":\"hy2-hey-1\","
                + "\"server\":\"h.example\",\"server_port\":443,\"password\":\"p\",\"detour\":\"wan\","
                + "\"domain_resolver\":\"dns-direct\"},{\"type\":\"direct\",\"tag\":\"direct\"}]}\n"
                + "profiles/ss-00.json\t{\"server\":\"s.example\",\"server_port\":8388,"
                + "\"method\":\"aes-256-gcm\",\"password\":\"q\",\"local_port\":1080}\n"
                + "nodes\t[{\"tag\":\"ss-00\",\"name\":\"Miami\"},{\"tag\":\"hy2-hey-1\",\"name\":\"Belgium\"}]\n";
        JSONArray list = PhoneProfiles.fromRouter(output);
        assertEquals(2, list.length());
        JSONObject hy = list.getJSONObject(0);
        assertEquals("Belgium", hy.getString("tag"));
        assertEquals("h.example", hy.getString("server"));
        assertFalse(hy.has("detour"));
        assertFalse(hy.has("domain_resolver"));
        JSONObject ss = list.getJSONObject(1);
        assertEquals("Miami", ss.getString("tag"));
        assertFalse(ss.has("local_port"));

        // A list saved with raw tags gets the names; the user's own servers stay.
        JSONArray saved = new JSONArray().put(new JSONObject().put("tag", "hy2-hey-1"))
                .put(new JSONObject().put("tag", "My server"));
        JSONArray renamed = PhoneProfiles.rename(saved, PhoneProfiles.routerNames(output));
        assertEquals("Belgium", renamed.getJSONObject(0).getString("tag"));
        assertEquals("My server", renamed.getJSONObject(1).getString("tag"));
        assertEquals(renamed.toString(), PhoneProfiles.rename(renamed, PhoneProfiles.routerNames(output)).toString());
    }

    @Test public void configRoutesToSelectedOrAuto() throws Exception {
        JSONArray list = new JSONArray();
        PhoneProfiles.add(list, PhoneProfiles.shadowsocks("A", "a.example", 1, "aes-128-gcm", "p"));
        JSONObject auto = new JSONObject(PhoneProfiles.config(list, "", 9095, "s"));
        assertEquals("auto", auto.getJSONObject("route").getString("final"));
        JSONObject chosen = new JSONObject(PhoneProfiles.config(list, "A", 9095, "s"));
        assertEquals("A", chosen.getJSONObject("route").getString("final"));
        assertEquals("tun", chosen.getJSONArray("inbounds").getJSONObject(0).getString("type"));
        assertEquals("gvisor", chosen.getJSONArray("inbounds").getJSONObject(0).getString("stack"));
        assertEquals("udp", chosen.getJSONObject("dns").getJSONArray("servers").getJSONObject(0).getString("type"));
        JSONObject quic = chosen.getJSONObject("route").getJSONArray("rules").getJSONObject(2);
        assertEquals("udp", quic.getString("network"));
        assertEquals(443, quic.getInt("port"));
        assertEquals("reject", quic.getString("action"));
        JSONObject test = new JSONObject(PhoneProfiles.testConfig(list, 9095, "s"));
        assertFalse(test.has("inbounds"));
        assertEquals("127.0.0.1:9095", test.getJSONObject("experimental").getJSONObject("clash_api")
                .getString("external_controller"));
    }
}
