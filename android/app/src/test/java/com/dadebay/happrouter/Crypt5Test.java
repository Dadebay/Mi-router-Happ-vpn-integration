package com.dadebay.happrouter;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;

import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.util.Base64;

import javax.crypto.Cipher;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;

import static org.junit.Assert.*;

public class Crypt5Test {
    /** Builds an unsalted crypt5 link the way Happ does, with a throwaway RSA key. */
    private static String encrypt(String url, String marker, KeyPair pair) throws Exception {
        Base64.Encoder b64 = Base64.getEncoder();
        byte[] key = new byte[32], nonce = "0123456789ab".getBytes(StandardCharsets.US_ASCII);
        for (int i = 0; i < 32; i++) key[i] = (byte) (i * 7);
        Cipher chacha = Crypt5.chacha();
        chacha.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(key, "ChaCha20"), new IvParameterSpec(nonce));
        String encUrl = b64.encodeToString(chacha.doFinal(Crypt5.swapPairs(
                b64.encodeToString(url.getBytes(StandardCharsets.UTF_8)).getBytes(StandardCharsets.US_ASCII))));
        Cipher rsa = Cipher.getInstance("RSA/ECB/PKCS1Padding");
        rsa.init(Cipher.ENCRYPT_MODE, pair.getPublic());
        String encKey = b64.encodeToString(rsa.doFinal(Crypt5.swapPairs(
                b64.encodeToString(key).getBytes(StandardCharsets.US_ASCII))));
        byte[] s = (marker.substring(0, 4) + "0123456789ab" + encUrl.length() + "x" + encUrl + encKey
                + marker.substring(4)).getBytes(StandardCharsets.US_ASCII);
        for (int i = 0; i + 4 <= s.length; i += 4) {
            byte a = s[i], b = s[i + 1];
            s[i] = s[i + 2]; s[i + 1] = s[i + 3]; s[i + 2] = a; s[i + 3] = b;
        }
        return Crypt5.PREFIX + new String(s, StandardCharsets.US_ASCII);
    }

    @Test public void decryptsAndFetchesHiddenSubscription() throws Exception {
        KeyPairGenerator generator = KeyPairGenerator.getInstance("RSA");
        generator.initialize(2048);
        KeyPair pair = generator.generateKeyPair();
        JSONObject keys = new JSONObject().put("abcdefgh",
                Base64.getEncoder().encodeToString(pair.getPrivate().getEncoded()));
        String sub = "https://provider.example/sub/secret-token";
        String link = encrypt(sub, "abcdefgh", pair);
        assertEquals(sub, Crypt5.decrypt(link, keys));

        JSONArray list = PhoneProfiles.parseInput(link, url -> {
            assertEquals(sub, url);
            return "vless://11111111-2222-3333-4444-555555555555@v.example:443?type=ws&security=tls"
                    + "&sni=cdn.example&host=h.example&path=%2Fws&fp=chrome&alpn=h2%2Chttp%2F1.1&allowInsecure=1&fragment=3,1,tlshello#WS\n"
                    + "vless://11111111-2222-3333-4444-555555555555@x.example:443?type=xhttp&security=tls#Skip\n"
                    + "vless://11111111-2222-3333-4444-555555555555@r.example:8443?security=reality&pbk=PK&sid=ab"
                    + "&flow=xtls-rprx-vision&sni=www.example.com#Reality\n"
                    // Real providers: raw spaces/emoji in the name, JSON in a query value.
                    + "vless://11111111-2222-3333-4444-555555555555@[2001:db8::1]:2053?type=ws&security=tls"
                    + "&extra={\"a\":1}&path=/p#🇩🇪 Germany 1";
        }, keys);
        assertEquals(3, list.length());
        assertEquals("🇩🇪 Germany 1", list.getJSONObject(2).getString("tag"));
        assertEquals("2001:db8::1", list.getJSONObject(2).getString("server"));
        assertEquals(2053, list.getJSONObject(2).getInt("server_port"));
        JSONObject ws = list.getJSONObject(0);
        assertEquals("vless", ws.getString("type"));
        assertEquals("WS", ws.getString("tag"));
        assertEquals("/ws", ws.getJSONObject("transport").getString("path"));
        assertEquals("h.example", ws.getJSONObject("transport").getJSONObject("headers").getString("Host"));
        JSONObject tls = ws.getJSONObject("tls");
        assertEquals("cdn.example", tls.getString("server_name"));
        assertTrue(tls.getBoolean("insecure"));
        assertTrue(tls.getBoolean("fragment"));
        assertEquals(2, tls.getJSONArray("alpn").length());
        assertEquals("chrome", tls.getJSONObject("utls").getString("fingerprint"));
        JSONObject reality = list.getJSONObject(1);
        assertEquals("xtls-rprx-vision", reality.getString("flow"));
        assertEquals("PK", reality.getJSONObject("tls").getJSONObject("reality").getString("public_key"));
        assertFalse(reality.has("transport"));
    }

    @Test public void unknownMarkerIsRejected() {
        assertThrows(IllegalArgumentException.class,
                () -> Crypt5.decrypt(Crypt5.PREFIX + "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", new JSONObject()));
    }

    @Test public void customHwidMustBeHeaderSafe() {
        assertEquals("A1B2-c3d4", SubscriptionParser.checkHwid("  A1B2-c3d4 "));
        assertEquals("", SubscriptionParser.checkHwid(" "));
        assertThrows(IllegalArgumentException.class, () -> SubscriptionParser.checkHwid("a b"));
        assertThrows(IllegalArgumentException.class, () -> SubscriptionParser.checkHwid("a\r\nX-Evil: 1"));
    }
}
