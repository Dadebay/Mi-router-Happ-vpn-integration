package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/crypto/chacha20poly1305"
)

// encryptCrypt5 builds an unsalted crypt5 link the way Happ does (mirror of Android Crypt5Test).
func encryptCrypt5(t *testing.T, sub, marker string, key *rsa.PrivateKey) string {
	k := make([]byte, 32)
	for i := range k {
		k[i] = byte(i * 7)
	}
	nonce := []byte("0123456789ab")
	aead, _ := chacha20poly1305.New(k)
	b64 := base64.StdEncoding.EncodeToString
	encURL := b64(aead.Seal(nil, nonce, swapPairs([]byte(b64([]byte(sub)))), nil))
	encKey, err := rsa.EncryptPKCS1v15(rand.Reader, &key.PublicKey, swapPairs([]byte(b64(k))))
	if err != nil {
		t.Fatal(err)
	}
	s := []byte(marker[:4] + "0123456789ab" + strconv.Itoa(len(encURL)) + "x" + encURL + b64(encKey) + marker[4:])
	for i := 0; i+4 <= len(s); i += 4 {
		s[i], s[i+1], s[i+2], s[i+3] = s[i+2], s[i+3], s[i], s[i+1]
	}
	return crypt5Prefix + string(s)
}

func TestCrypt5SubscriptionAndVless(t *testing.T) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	keys := map[string]string{"abcdefgh": base64.StdEncoding.EncodeToString(der)}
	sub := "https://provider.example/sub/secret-token"
	link := encryptCrypt5(t, sub, "abcdefgh", key)
	if got, err := Crypt5(link, keys); err != nil || got != sub {
		t.Fatalf("crypt5 = %q, %v", got, err)
	}
	body := "vless://11111111-2222-3333-4444-555555555555@v.example:443?type=ws&security=tls" +
		"&sni=cdn.example&host=h.example&path=%2Fws&fp=chrome&alpn=h2%2Chttp%2F1.1&allowInsecure=1&fragment=3,1,tlshello#WS\n" +
		"vless://11111111-2222-3333-4444-555555555555@x.example:443?type=xhttp&security=tls#Skip\n" +
		"vless://11111111-2222-3333-4444-555555555555@r.example:8443?security=reality&pbk=PK&sid=ab&flow=xtls-rprx-vision&sni=www.example.com#Reality\n" +
		"vless://11111111-2222-3333-4444-555555555555@[2001:db8::1]:2053?type=ws&security=tls&extra={\"a\":1}&path=/p#🇩🇪 Germany 1"
	list, err := ParseInput(link, func(u string) (string, error) {
		if u != sub {
			t.Fatalf("fetched %q", u)
		}
		return base64.StdEncoding.EncodeToString([]byte(body)), nil // providers send base64
	}, keys)
	if err != nil || len(list) != 3 {
		t.Fatalf("list %v %v", len(list), err)
	}
	ws, reality, v6 := list[0], list[1], list[2]
	tls := ws["tls"].(map[string]any)
	if ws["tag"] != "WS" || tls["server_name"] != "cdn.example" || tls["insecure"] != true || tls["fragment"] != true ||
		len(tls["alpn"].([]string)) != 2 || ws["transport"].(map[string]any)["path"] != "/ws" {
		t.Fatalf("ws %v", ws)
	}
	if reality["flow"] != "xtls-rprx-vision" || reality["tls"].(map[string]any)["reality"].(map[string]any)["public_key"] != "PK" {
		t.Fatalf("reality %v", reality)
	}
	if v6["tag"] != "🇩🇪 Germany 1" || v6["server"] != "2001:db8::1" || v6["server_port"] != 2053 {
		t.Fatalf("v6 %v", v6)
	}
}

func TestShadowsocksAndHysteria(t *testing.T) {
	list, err := ParseInput("ss://aes-128-gcm:pw@ss.example:8388#Atlanta\n"+
		"ss://"+base64.RawURLEncoding.EncodeToString([]byte("chacha20-ietf-poly1305:p@ss"))+"@1.2.3.4:443#B64\n"+
		"ss://YWVzLTEyOC1nY206cHc@ss.example:1?plugin=obfs#Plugin\n"+
		"hysteria2://se%2Bcret@hy.example:8443?sni=cdn.example&insecure=1&obfs-password=x#Atlanta", nil, nil)
	if err != nil || len(list) != 3 {
		t.Fatalf("%d %v", len(list), err)
	}
	if list[0]["password"] != "pw" || list[1]["password"] != "p@ss" || list[1]["server"] != "1.2.3.4" {
		t.Fatalf("ss %v", list)
	}
	hy := list[2]
	if hy["tag"] != "Atlanta 2" || hy["password"] != "se+cret" || hy["obfs"] == nil {
		t.Fatalf("hy2 %v", hy)
	}
}

func TestConfigAndFragment(t *testing.T) {
	r := NewRelay()
	in := []Outbound{{"type": "vless", "tag": "A", "server": "127.0.0.2", "server_port": 443, "uuid": "u",
		"tls": map[string]any{"enabled": true, "fragment": true}}}
	routed, direct, err := r.Route(in)
	if err != nil || routed[0]["server"] != "127.0.0.1" || len(direct) != 1 || direct[0] != "127.0.0.2/32" {
		t.Fatalf("route %v %v %v", routed, direct, err)
	}
	if _, has := in[0]["tls"].(map[string]any)["fragment"]; !has {
		t.Fatal("Route changed its input")
	}
	raw, err := Config(routed, "A", 9090, "s", direct)
	var c map[string]any
	if err != nil || json.Unmarshal(raw, &c) != nil || c["route"].(map[string]any)["final"] != "A" {
		t.Fatalf("config %s %v", raw, err)
	}
	if !strings.Contains(string(raw), `{"action":"reject","network":"udp","port":443}`) ||
		!strings.Contains(string(raw), `"type":"https"`) {
		t.Fatalf("QUIC not refused or DNS not DoH: %s", raw)
	}
}

func TestFragmentSplitsClientHello(t *testing.T) {
	hello := append([]byte{0x16, 3, 1, 0, 7}, []byte("ABCDEFG")...)
	var out bytesWriter
	if err := writeFragmented(&reader{append(hello, 'Z')}, &out); err != nil {
		t.Fatal(err)
	}
	want := "\x16\x03\x01\x00\x03ABC\x16\x03\x01\x00\x03DEF\x16\x03\x01\x00\x01GZ"
	if string(out) != want {
		t.Fatalf("got %q", out)
	}
}

type reader struct{ b []byte }

func (r *reader) Read(p []byte) (int, error) { n := copy(p, r.b); r.b = r.b[n:]; return n, nil }

type bytesWriter []byte

func (w *bytesWriter) Write(p []byte) (int, error) { *w = append(*w, p...); return len(p), nil }

func TestParseUsage(t *testing.T) {
	u, ok := ParseUsage("upload=1024; download=2048;total=1.5e9; expire=1767225600")
	if !ok || u.Upload != 1024 || u.Download != 2048 || u.Total != 1500000000 || u.Expire != 1767225600 {
		t.Fatalf("%+v %v", u, ok)
	}
	if _, ok := ParseUsage(""); ok {
		t.Fatal("empty header parsed")
	}
}
