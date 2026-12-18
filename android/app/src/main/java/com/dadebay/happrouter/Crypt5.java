package com.dadebay.happrouter;

import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.spec.PKCS8EncodedKeySpec;
import java.util.Arrays;
import java.util.Base64;

import javax.crypto.Cipher;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** happ://crypt5/... -> the plain subscription URL. Java port of decrypt_crypt5 in Scripts/routerctl.py. */
final class Crypt5 {
    static final String PREFIX = "happ://crypt5/";

    private Crypt5() { }

    /** keys: marker -> base64 PKCS#8 RSA private key (assets/crypt5-keys.json). */
    static String decrypt(String link, JSONObject keys) throws Exception {
        byte[] s = link.trim().substring(PREFIX.length()).getBytes(StandardCharsets.US_ASCII);
        // ABCD -> CDAB per complete 4-byte block (self-inverse)
        for (int i = 0; i + 4 <= s.length; i += 4) {
            byte a = s[i], b = s[i + 1];
            s[i] = s[i + 2]; s[i + 1] = s[i + 3]; s[i + 2] = a; s[i + 3] = b;
        }
        if (s.length < 30) throw new IllegalArgumentException("Happ crypt5 bağlantısı çözülemedi.");
        String marker = new String(s, 0, 4, StandardCharsets.US_ASCII)
                + new String(s, s.length - 4, 4, StandardCharsets.US_ASCII);
        if (!keys.has(marker)) throw new IllegalArgumentException("Bilinmeyen crypt5 sürümü.");
        java.security.PrivateKey key = KeyFactory.getInstance("RSA").generatePrivate(
                new PKCS8EncodedKeySpec(Base64.getDecoder().decode(keys.getString(marker))));
        byte[] body = Arrays.copyOfRange(s, 4, s.length - 4);
        boolean preferSalted = body.length > 12 && !digit(body[12]);
        for (boolean salted : new boolean[] {preferSalted, !preferSalted}) {
            try {
                int start = salted ? 22 : 12, end = start;
                while (end < body.length && digit(body[end])) end++;
                int length = Integer.parseInt(new String(body, start, end - start, StandardCharsets.US_ASCII));
                String encryptedUrl = new String(body, end + 1, length, StandardCharsets.US_ASCII);
                String rsaPart = new String(body, end + 1 + length, body.length - end - 1 - length,
                        StandardCharsets.US_ASCII);
                Cipher rsa = Cipher.getInstance("RSA/ECB/PKCS1Padding");
                rsa.init(Cipher.DECRYPT_MODE, key);
                byte[] value = b64(new String(swapPairs(rsa.doFinal(b64(rsaPart))), StandardCharsets.US_ASCII));
                if (value.length != 32) throw new IllegalArgumentException("crypt5 anahtarı geçersiz.");
                if (salted) for (int i = 0; i < 32; i++) value[i] ^= body[14 + i % 8];
                // shortcut: ChaCha20-Poly1305 needs Android 9+; older phones get the error below.
                Cipher chacha = chacha();
                chacha.init(Cipher.DECRYPT_MODE, new SecretKeySpec(value, "ChaCha20"),
                        new IvParameterSpec(Arrays.copyOf(body, 12)));
                byte[] inner = chacha.doFinal(b64(encryptedUrl));
                return new String(b64(new String(swapPairs(inner), StandardCharsets.US_ASCII)),
                        StandardCharsets.UTF_8).trim();
            } catch (Exception ignored) {
                // Try the other layout; both failing means a damaged or unknown link.
            }
        }
        throw new IllegalArgumentException("Happ crypt5 bağlantısı çözülemedi.");
    }

    /** Android (Conscrypt) and desktop JDK name the same cipher differently. */
    static Cipher chacha() throws Exception {
        try { return Cipher.getInstance("ChaCha20/Poly1305/NoPadding"); }
        catch (java.security.NoSuchAlgorithmException jdk) { return Cipher.getInstance("ChaCha20-Poly1305"); }
    }

    private static boolean digit(byte b) { return b >= '0' && b <= '9'; }

    static byte[] swapPairs(byte[] data) {
        byte[] out = data.clone();
        for (int i = 0; i + 1 < out.length; i += 2) { byte t = out[i]; out[i] = out[i + 1]; out[i + 1] = t; }
        return out;
    }

    /** Standard or URL-safe base64, padding optional. */
    static byte[] b64(String value) {
        value = value.replaceAll("\\s+", "").replaceAll("=+$", "").replace('-', '+').replace('_', '/');
        return Base64.getDecoder().decode(value + "===".substring(0, (4 - value.length() % 4) % 4));
    }
}
