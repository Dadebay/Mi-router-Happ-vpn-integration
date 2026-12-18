package com.dadebay.happrouter;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.Assert.*;

public class FragmentRelayTest {
    @Test public void clientHelloIsSplitIntoTlsRecordsAndTrafficFlowsBothWays() throws Exception {
        ServerSocket target = new ServerSocket(0, 5, InetAddress.getLoopbackAddress());
        AtomicInteger records = new AtomicInteger();
        ByteArrayOutputStream got = new ByteArrayOutputStream();
        Thread server = new Thread(() -> {
            try (Socket s = target.accept()) {
                DataInputStream in = new DataInputStream(s.getInputStream());
                while (got.size() < 30) {
                    assertEquals(0x16, in.readUnsignedByte());
                    assertEquals(0x0301, in.readUnsignedShort());
                    byte[] piece = new byte[in.readUnsignedShort()];
                    assertTrue("record larger than a piece", piece.length <= FragmentRelay.PIECE);
                    in.readFully(piece);
                    got.write(piece);
                    records.incrementAndGet();
                }
                byte[] rest = new byte[4];
                in.readFully(rest); // bytes after the ClientHello stay as they are
                assertEquals("tail", new String(rest));
                s.getOutputStream().write("pong".getBytes());
                s.shutdownOutput();
            } catch (Exception error) { throw new RuntimeException(error); }
        });
        server.start();

        AtomicInteger protectedSockets = new AtomicInteger();
        FragmentRelay relay = new FragmentRelay(socket -> protectedSockets.incrementAndGet());
        JSONArray routed = relay.route(new JSONArray()
                .put(new JSONObject().put("tag", "A").put("server", "127.0.0.1").put("server_port", target.getLocalPort())
                        .put("tls", new JSONObject().put("enabled", true).put("fragment", true)))
                .put(new JSONObject().put("tag", "B").put("server", "b.example").put("server_port", 443)));
        JSONObject a = routed.getJSONObject(0);
        assertNotEquals(target.getLocalPort(), a.getInt("server_port"));
        assertFalse(a.getJSONObject("tls").has("fragment"));
        assertEquals("b.example", routed.getJSONObject(1).getString("server"));

        try (Socket client = new Socket("127.0.0.1", a.getInt("server_port"))) {
            ByteArrayOutputStream hello = new ByteArrayOutputStream();
            hello.write(new byte[] {0x16, 3, 1, 0, 30});
            hello.write("0123456789abcdefghijklmnopqrsttail".getBytes());
            client.getOutputStream().write(hello.toByteArray());
            byte[] reply = new byte[4];
            int n = 0;
            while (n < 4) n += client.getInputStream().read(reply, n, 4 - n);
            assertEquals("pong", new String(reply));
        }
        server.join(5000);
        assertEquals("0123456789abcdefghijklmnopqrst", got.toString());
        assertEquals(10, records.get());
        assertEquals(1, protectedSockets.get());
    }

    @Test public void refusedIpFallsBackOnlyToTheSameServer() throws Exception {
        ServerSocket target = new ServerSocket(0, 5, InetAddress.getByName("127.0.0.1"));
        Thread server = new Thread(() -> {
            try (Socket s = target.accept()) {
                new DataInputStream(s.getInputStream()).readFully(new byte[2]);
                s.getOutputStream().write('!');
            } catch (Exception error) { throw new RuntimeException(error); }
        });
        server.start();
        // 0:0:0:0:0:0:0:1 has no listener on this port, so it is refused.
        JSONArray routed = new FragmentRelay(socket -> { }).route(new JSONArray()
                .put(fragment("refused", "::1", target.getLocalPort(), "same"))
                .put(fragment("other", "::1", target.getLocalPort(), "different"))
                .put(fragment("open", "127.0.0.1", target.getLocalPort(), "same")));
        try (Socket client = new Socket("127.0.0.1", routed.getJSONObject(0).getInt("server_port"))) {
            client.getOutputStream().write("hi".getBytes());
            assertEquals('!', client.getInputStream().read());
        }
        try (Socket client = new Socket("127.0.0.1", routed.getJSONObject(1).getInt("server_port"))) {
            assertEquals("another server's IP must not be used", -1, client.getInputStream().read());
        }
        server.join(5000);
    }

    private static JSONObject fragment(String tag, String host, int port, String uuid) throws Exception {
        return new JSONObject().put("tag", tag).put("server", host).put("server_port", port).put("uuid", uuid)
                .put("tls", new JSONObject().put("enabled", true).put("fragment", true));
    }
}
