package main

// Go port of the Android PhoneProfiles / SubscriptionParser / Crypt5 classes: same links in, same
// sing-box outbounds out, so the Windows app connects exactly like the phone app.

import (
	"crypto/rsa"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"golang.org/x/crypto/chacha20poly1305"
)

type Outbound = map[string]any

const crypt5Prefix = "happ://crypt5/"

var (
	hostPattern = regexp.MustCompile(`^[A-Za-z0-9.:\[\]-]{1,253}$`)
	uuidPattern = regexp.MustCompile(`^[0-9A-Za-z-]{1,64}$`)
	controls    = regexp.MustCompile(`[\x00-\x1f\x7f]+`)
	lineBreaks  = regexp.MustCompile(`\r\n|\r|\n`)
	ssMethods   = map[string]bool{
		"aes-128-gcm": true, "aes-192-gcm": true, "aes-256-gcm": true, "chacha20-ietf-poly1305": true,
		"xchacha20-ietf-poly1305": true, "aes-128-cfb": true, "aes-192-cfb": true, "aes-256-cfb": true,
		"aes-128-ctr": true, "aes-192-ctr": true, "aes-256-ctr": true, "chacha20-ietf": true, "salsa20": true,
		"2022-blake3-aes-128-gcm": true, "2022-blake3-aes-256-gcm": true, "2022-blake3-chacha20-poly1305": true,
	}
)

// ParseInput: pasted ss:// / hysteria2:// / vless:// links, base64 lists, https or happ://crypt5 subscriptions.
func ParseInput(input string, fetch func(string) (string, error), keys map[string]string) ([]Outbound, error) {
	input = strings.TrimSpace(input)
	if input == "" {
		return nil, errors.New("link gerek / ссылка нужна")
	}
	var result []Outbound
	for _, line := range lineBreaks.Split(input, -1) {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, crypt5Prefix) {
			plain, err := Crypt5(line, keys)
			if err != nil {
				return nil, err
			}
			line = plain
		}
		if strings.HasPrefix(line, "happ://") {
			return nil, errors.New("bu Happ link görnüşi goldanylmaýar / этот тип ссылки Happ не поддерживается")
		}
		if strings.HasPrefix(line, "https://") {
			body, err := fetch(line)
			if err != nil {
				return nil, err
			}
			parseContent(body, &result)
		} else if line != "" {
			parseContent(line, &result)
		}
	}
	if len(result) == 0 {
		return nil, errors.New("serwer tapylmady / серверы не найдены")
	}
	return result, nil
}

func parseContent(content string, result *[]Outbound) {
	content = strings.TrimSpace(content)
	if !strings.Contains(content, "://") {
		decoded, err := decodeBase64(strings.Join(strings.Fields(content), ""))
		if err != nil {
			return
		}
		content = strings.TrimSpace(string(decoded))
	}
	for _, line := range lineBreaks.Split(content, -1) {
		line = strings.TrimSpace(line)
		var o Outbound
		var err error
		switch {
		case strings.HasPrefix(line, "ss://"):
			o, err = shadowsocksLink(line)
		case strings.HasPrefix(line, "hysteria2://"), strings.HasPrefix(line, "hy2://"):
			o, err = hysteria2(line)
		case strings.HasPrefix(line, "vless://"):
			o, err = vless(line)
		default:
			continue // shortcut: VMess/Trojan lines are skipped, as on Android; add parsers if needed.
		}
		if err == nil { // One unsupported line must not hide the rest of a subscription.
			add(result, o)
		}
	}
}

type link struct {
	user, host, name string
	port             int
	query            map[string]string
}

// parseLink splits scheme://user@host:port?query#name by hand: real subscriptions carry spaces,
// emoji and JSON that net/url rejects.
func parseLink(raw string) (link, error) {
	l := link{query: map[string]string{}}
	rest := raw[strings.Index(raw, "://")+3:]
	if i := strings.Index(rest, "#"); i >= 0 {
		l.name = strings.TrimSpace(lenient(rest[i+1:]))
		rest = rest[:i]
	}
	if i := strings.Index(rest, "?"); i >= 0 {
		for _, pair := range strings.Split(rest[i+1:], "&") {
			if eq := strings.Index(pair, "="); eq > 0 {
				l.query[pair[:eq]] = lenient(pair[eq+1:])
			}
		}
		rest = rest[:i]
	}
	rest = strings.TrimSuffix(rest, "/")
	at := strings.LastIndex(rest, "@")
	if at >= 0 {
		l.user = lenient(rest[:at])
	}
	hostPort := rest[at+1:]
	portText := ""
	if c := strings.LastIndex(hostPort, ":"); c > strings.LastIndex(hostPort, "]") {
		portText, hostPort = hostPort[c+1:], hostPort[:c]
	}
	l.host = strings.TrimSuffix(strings.TrimPrefix(hostPort, "["), "]")
	l.port = 443
	if portText != "" {
		p, err := strconv.Atoi(portText)
		if err != nil {
			return l, errors.New("bad port")
		}
		l.port = p
	}
	if !hostPattern.MatchString(l.host) || l.port < 1 || l.port > 65535 {
		return l, errors.New("bad address")
	}
	return l, nil
}

// lenient: a stray "%" in a name must not drop the server. "+" stays "+" (passwords contain it).
func lenient(v string) string {
	if d, err := url.PathUnescape(v); err == nil {
		return d
	}
	return v
}

func hysteria2(raw string) (Outbound, error) {
	l, err := parseLink(raw)
	if err != nil {
		return nil, err
	}
	if l.user == "" || len(l.user) > 512 {
		return nil, errors.New("bad password")
	}
	sni := l.query["sni"]
	if sni == "" {
		sni = l.host
	}
	o := Outbound{"type": "hysteria2", "tag": nameOr(l.name, l.host), "server": l.host, "server_port": l.port,
		"password": l.user, "tls": map[string]any{"enabled": true, "server_name": sni,
			"insecure": l.query["insecure"] == "1" || l.query["insecure"] == "true"}}
	if obfs := l.query["obfs-password"]; obfs != "" {
		o["obfs"] = map[string]any{"type": "salamander", "password": obfs}
	}
	return o, nil
}

// vless: tcp/ws/grpc/httpupgrade over none/tls/reality. xhttp is Xray-only: sing-box lacks it.
func vless(raw string) (Outbound, error) {
	l, err := parseLink(raw)
	if err != nil {
		return nil, err
	}
	if !uuidPattern.MatchString(l.user) {
		return nil, errors.New("bad uuid")
	}
	q := map[string]string{}
	for k, v := range l.query {
		q[strings.ToLower(k)] = v
	}
	get := func(k, def string) string {
		if v, ok := q[k]; ok {
			return v
		}
		return def
	}
	o := Outbound{"type": "vless", "tag": nameOr(l.name, l.host), "server": l.host, "server_port": l.port, "uuid": l.user}
	if f := get("flow", ""); f != "" {
		o["flow"] = f
	}
	switch security := get("security", "none"); security {
	case "tls", "reality":
		sni := get("sni", get("host", ""))
		if sni == "" {
			sni = l.host
		}
		tls := map[string]any{"enabled": true, "server_name": sni,
			"insecure": q["allowinsecure"] == "1" || q["allowinsecure"] == "true"}
		if a := get("alpn", ""); a != "" {
			tls["alpn"] = strings.Split(a, ",")
		}
		if fp := get("fp", ""); fp != "" {
			tls["utls"] = map[string]any{"enabled": true, "fingerprint": fp}
		}
		if security == "reality" {
			tls["reality"] = map[string]any{"enabled": true, "public_key": get("pbk", ""), "short_id": get("sid", "")}
		}
		// Happ's fragment=…,tlshello: dialed through the local fragment relay (relay.go).
		if get("fragment", "") != "" {
			tls["fragment"] = true
		}
		o["tls"] = tls
	case "none":
	default:
		return nil, errors.New("unsupported security")
	}
	host, path := get("host", ""), get("path", "/")
	switch t := get("type", "tcp"); t {
	case "tcp":
		if get("headertype", "none") != "none" {
			return nil, errors.New("unsupported header")
		}
	case "ws":
		ws := map[string]any{"type": "ws", "path": path}
		if host != "" {
			ws["headers"] = map[string]any{"Host": host}
		}
		o["transport"] = ws
	case "httpupgrade":
		o["transport"] = map[string]any{"type": "httpupgrade", "path": path, "host": host}
	case "grpc":
		o["transport"] = map[string]any{"type": "grpc", "service_name": get("servicename", "")}
	default:
		return nil, fmt.Errorf("unsupported transport %s", t)
	}
	return o, nil
}

func shadowsocksLink(raw string) (Outbound, error) {
	body := raw[5:]
	name := ""
	if i := strings.Index(body, "#"); i >= 0 {
		name, body = lenient(body[i+1:]), body[:i]
	}
	if i := strings.Index(body, "?"); i >= 0 {
		if strings.Contains(body[i+1:], "plugin=") {
			return nil, errors.New("plugin not supported")
		}
		body = body[:i]
	}
	if !strings.Contains(body, "@") {
		d, err := decodeBase64(body)
		if err != nil {
			return nil, err
		}
		body = string(d)
	}
	at := strings.LastIndex(body, "@")
	if at < 1 {
		return nil, errors.New("bad ss link")
	}
	cred := body[:at]
	if !strings.Contains(cred, ":") {
		d, err := decodeBase64(cred)
		if err != nil {
			return nil, err
		}
		cred = string(d)
	} else {
		cred = lenient(cred)
	}
	method, password, ok := strings.Cut(cred, ":")
	l, err := parseLink("ss://" + body[at+1:])
	if err != nil || !ok || !ssMethods[method] || password == "" || len(password) > 512 ||
		l.host == "127.0.0.1" || l.host == "0.0.0.0" {
		return nil, errors.New("bad ss server")
	}
	return Outbound{"type": "shadowsocks", "tag": nameOr(name, l.host), "server": l.host,
		"server_port": l.port, "method": method, "password": password}, nil
}

// add appends with a unique tag; same-named entries get " 2", " 3"...
func add(list *[]Outbound, o Outbound) {
	used := map[string]bool{"auto": true, "direct": true}
	for _, x := range *list {
		used[x["tag"].(string)] = true
	}
	base := o["tag"].(string)
	tag := base
	for n := 2; used[tag]; n++ {
		tag = fmt.Sprintf("%s %d", base, n)
	}
	o["tag"] = tag
	*list = append(*list, o)
}

func nameOr(value, fallback string) string {
	v := strings.TrimSpace(controls.ReplaceAllString(value, " "))
	if v == "" {
		v = strings.TrimSpace(fallback)
	}
	if v == "" {
		v = "Server"
	}
	if r := []rune(v); len(r) > 80 {
		v = string(r[:80])
	}
	return v
}

// Config: TUN in, chosen server (or urltest "auto" over all) out. directIPs: relay targets that must
// bypass the tunnel, or the relay's own connection would loop back into it.
func Config(profiles []Outbound, selected string, apiPort int, secret string, directIPs []string) ([]byte, error) {
	if len(profiles) == 0 {
		return nil, errors.New("serwer ýok / нет серверов")
	}
	final := "auto"
	tags := []string{}
	outbounds := []any{}
	for _, o := range profiles {
		tags = append(tags, o["tag"].(string))
		outbounds = append(outbounds, o)
		if o["tag"] == selected {
			final = selected
		}
	}
	outbounds = append(outbounds,
		map[string]any{"type": "urltest", "tag": "auto", "outbounds": tags,
			"url": "https://www.gstatic.com/generate_204", "interval": "3m"},
		map[string]any{"type": "direct", "tag": "direct"})
	rules := []any{
		map[string]any{"action": "sniff"},
		map[string]any{"protocol": "dns", "action": "hijack-dns"},
		// QUIC over the proxy stalls Chrome/YouTube before it falls back; refusing it makes them use TCP at once.
		map[string]any{"network": "udp", "port": 443, "action": "reject"},
		map[string]any{"ip_is_private": true, "outbound": "direct"},
	}
	if len(directIPs) > 0 {
		rules = append(rules, map[string]any{"ip_cidr": directIPs, "outbound": "direct"})
	}
	return json.Marshal(map[string]any{
		"log": map[string]any{"level": "info"},
		"dns": map[string]any{"servers": []any{
			// DoH keeps one connection through the proxy; plain TCP DNS opened one per query (~1.4 s each).
			map[string]any{"type": "https", "tag": "remote", "server": "1.1.1.1", "detour": final},
			map[string]any{"type": "local", "tag": "local"}}, "final": "remote"},
		"inbounds": []any{map[string]any{"type": "tun", "tag": "tun-in", "interface_name": "HappVPN",
			"address": []string{"172.19.0.1/30", "fdfe:dcba:9876::1/126"}, "mtu": 9000,
			"auto_route": true, "strict_route": true, "stack": "mixed"}},
		"outbounds": outbounds,
		"route": map[string]any{"rules": rules, "final": final, "auto_detect_interface": true,
			"default_domain_resolver": "local"},
		// Local-only API with a per-run secret; the app reads server delays from it.
		"experimental": map[string]any{"clash_api": map[string]any{
			"external_controller": fmt.Sprintf("127.0.0.1:%d", apiPort), "secret": secret}},
	})
}

// TestConfig: outbounds only, no TUN; used to measure delays while disconnected.
func TestConfig(profiles []Outbound, apiPort int, secret string) ([]byte, error) {
	raw, err := Config(profiles, "", apiPort, secret, nil)
	if err != nil {
		return nil, err
	}
	var c map[string]any
	_ = json.Unmarshal(raw, &c)
	delete(c, "inbounds")
	c["route"] = map[string]any{"final": "direct", "auto_detect_interface": false, "default_domain_resolver": "local"}
	c["dns"] = map[string]any{"servers": []any{map[string]any{"type": "local", "tag": "local"}}, "final": "local"}
	return json.Marshal(c)
}

// Crypt5 turns happ://crypt5/... into the plain subscription URL (port of Android Crypt5.decrypt).
// keys: marker -> base64 PKCS#8 RSA private key.
func Crypt5(raw string, keys map[string]string) (string, error) {
	fail := errors.New("Happ crypt5 linki çözülmedi / не удалось расшифровать ссылку crypt5")
	s := []byte(strings.TrimSpace(raw)[len(crypt5Prefix):])
	for i := 0; i+4 <= len(s); i += 4 { // ABCD -> CDAB per complete block
		s[i], s[i+1], s[i+2], s[i+3] = s[i+2], s[i+3], s[i], s[i+1]
	}
	if len(s) < 30 {
		return "", fail
	}
	marker := string(s[:4]) + string(s[len(s)-4:])
	der, err := base64.StdEncoding.DecodeString(keys[marker])
	if keys[marker] == "" || err != nil {
		return "", errors.New("näbelli crypt5 wersiýasy / неизвестная версия crypt5")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(der)
	key, ok := parsed.(*rsa.PrivateKey)
	if err != nil || !ok {
		return "", fail
	}
	body := s[4 : len(s)-4]
	isDigit := func(b byte) bool { return b >= '0' && b <= '9' }
	preferSalted := len(body) > 12 && !isDigit(body[12])
	for _, salted := range []bool{preferSalted, !preferSalted} {
		if out, err := crypt5Layout(body, key, salted, isDigit); err == nil {
			return out, nil
		}
	}
	return "", fail
}

func crypt5Layout(body []byte, key *rsa.PrivateKey, salted bool, isDigit func(byte) bool) (string, error) {
	start := 12
	if salted {
		start = 22
	}
	end := start
	for end < len(body) && isDigit(body[end]) {
		end++
	}
	n, err := strconv.Atoi(string(body[start:end]))
	if err != nil || end+1+n > len(body) {
		return "", errors.New("layout")
	}
	encURL, rsaPart := string(body[end+1:end+1+n]), string(body[end+1+n:])
	rsaBytes, err := decodeBase64(rsaPart)
	if err != nil {
		return "", err
	}
	plain, err := rsa.DecryptPKCS1v15(nil, key, rsaBytes)
	if err != nil {
		return "", err
	}
	value, err := decodeBase64(string(swapPairs(plain)))
	if err != nil || len(value) != 32 {
		return "", errors.New("key")
	}
	if salted {
		for i := range value {
			value[i] ^= body[14+i%8]
		}
	}
	aead, err := chacha20poly1305.New(value)
	if err != nil {
		return "", err
	}
	ct, err := decodeBase64(encURL)
	if err != nil {
		return "", err
	}
	inner, err := aead.Open(nil, body[:12], ct, nil)
	if err != nil {
		return "", err
	}
	out, err := decodeBase64(string(swapPairs(inner)))
	return strings.TrimSpace(string(out)), err
}

func swapPairs(b []byte) []byte {
	out := append([]byte(nil), b...)
	for i := 0; i+1 < len(out); i += 2 {
		out[i], out[i+1] = out[i+1], out[i]
	}
	return out
}

// decodeBase64: standard or URL-safe, padding optional.
func decodeBase64(v string) ([]byte, error) {
	v = strings.TrimRight(strings.Join(strings.Fields(v), ""), "=")
	v = strings.NewReplacer("-", "+", "_", "/").Replace(v)
	return base64.RawStdEncoding.DecodeString(v)
}

// Usage is the provider's "subscription-userinfo" header: bytes used and allowed, expiry (unix s).
type Usage struct {
	Upload   int64 `json:"upload"`
	Download int64 `json:"download"`
	Total    int64 `json:"total"`  // 0 = unlimited
	Expire   int64 `json:"expire"` // 0 = never
}

// ParseUsage reads "upload=1; download=2; total=3; expire=4"; ok is false if no field is present.
func ParseUsage(header string) (u Usage, ok bool) {
	for _, part := range strings.Split(header, ";") {
		k, v, found := strings.Cut(strings.TrimSpace(part), "=")
		n, err := strconv.ParseFloat(strings.TrimSpace(v), 64) // some panels send 1.5e9
		if !found || err != nil {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "upload":
			u.Upload, ok = int64(n), true
		case "download":
			u.Download, ok = int64(n), true
		case "total":
			u.Total, ok = int64(n), true
		case "expire":
			u.Expire, ok = int64(n), true
		}
	}
	return u, ok
}
