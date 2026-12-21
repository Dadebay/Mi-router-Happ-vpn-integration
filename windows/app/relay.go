package main

// Port of Android FragmentRelay: Happ's fragment=3,1,tlshello done as Xray does it. Every 3 bytes of
// the TLS ClientHello become their own TLS record, sent 1 ms apart, which gets past SNI-matching DPI
// (sing-box's own tls.fragment is blocked). Servers marked "fragment" are dialed via this loopback relay.

import (
	"encoding/json"
	"io"
	"net"
	"strconv"
	"sync"
	"syscall"
	"time"
)

const piece = 3

type Relay struct {
	// Control binds the relay's own sockets to the physical network, so they bypass the TUN
	// (Android does this with VpnService.protect). Set before each connect; nil = no binding.
	Control func(network, address string, c syscall.RawConn) error
	mu      sync.Mutex
	ports map[string]int // server identity -> local port; one listener per real server
	addrs map[string][]string
}

func NewRelay() *Relay { return &Relay{ports: map[string]int{}, addrs: map[string][]string{}} }

// Route returns a copy where fragment servers point at 127.0.0.1:relay, plus the real server IPs
// (they must be routed around the tunnel). Hosts are resolved now, before the TUN is up.
func (r *Relay) Route(profiles []Outbound) ([]Outbound, []string, error) {
	twins := map[string][]string{} // same server reachable through several IPs
	for _, o := range profiles {
		id := identity(o)
		twins[id] = append(twins[id], o["server"].(string))
	}
	var out []Outbound
	var direct []string
	for _, o := range profiles {
		c := clone(o)
		tls, _ := c["tls"].(map[string]any)
		if frag, _ := tls["fragment"].(bool); frag {
			delete(tls, "fragment")
			id := identity(o)
			port := toInt(o["server_port"])
			var targets []string
			seen := map[string]bool{}
			for _, host := range append([]string{o["server"].(string)}, twins[id]...) {
				if seen[host] {
					continue
				}
				seen[host] = true
				ips, err := net.LookupHost(host)
				if err != nil {
					continue
				}
				for _, ip := range ips {
					targets = append(targets, net.JoinHostPort(ip, strconv.Itoa(port)))
					if parsed := net.ParseIP(ip); parsed.To4() != nil {
						direct = append(direct, ip+"/32")
					} else {
						direct = append(direct, ip+"/128")
					}
				}
			}
			local, err := r.listen(o["server"].(string)+" "+id, targets)
			if err != nil {
				return nil, nil, err
			}
			c["server"], c["server_port"] = "127.0.0.1", local
		}
		out = append(out, c)
	}
	return out, direct, nil
}

func (r *Relay) listen(key string, targets []string) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.addrs[key] = targets
	if p, ok := r.ports[key]; ok {
		return p, nil
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return 0, err
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			r.mu.Lock()
			t := r.addrs[key]
			r.mu.Unlock()
			go r.relay(c, t)
		}
	}()
	r.ports[key] = ln.Addr().(*net.TCPAddr).Port
	return r.ports[key], nil
}

// dial: first address that accepts; some networks refuse single IPs of a server that has several.
func (r *Relay) dial(targets []string) (net.Conn, error) {
	r.mu.Lock()
	d := net.Dialer{Timeout: 10 * time.Second, Control: r.Control}
	r.mu.Unlock()
	var last error = io.EOF
	for _, t := range targets {
		c, err := d.Dial("tcp", t)
		if err == nil {
			return c, nil
		}
		last = err
	}
	return nil, last
}

func (r *Relay) relay(client net.Conn, targets []string) {
	defer client.Close()
	up, err := r.dial(targets)
	if err != nil {
		return
	}
	defer up.Close()
	if err := writeFragmented(client, up); err != nil {
		return
	}
	go func() { io.Copy(client, up); client.Close() }()
	io.Copy(up, client)
}

// writeFragmented reads the whole first TLS record (the ClientHello) and sends it in tiny records.
func writeFragmented(in io.Reader, out io.Writer) error {
	first := make([]byte, 16384+5)
	n, err := in.Read(first)
	if n <= 0 {
		return err
	}
	record := n
	if n >= 5 && first[0] == 0x16 {
		record = 5 + (int(first[3])<<8 | int(first[4]))
		record = min(record, len(first))
	}
	for n < record {
		m, err := in.Read(first[n:record])
		if m <= 0 || err != nil {
			break
		}
		n += m
	}
	if first[0] != 0x16 || n < record {
		_, err := out.Write(first[:n])
		return err
	}
	for i := 5; i < record; i += piece {
		size := min(piece, record-i)
		if _, err := out.Write(append([]byte{first[0], first[1], first[2], 0, byte(size)}, first[i:i+size]...)); err != nil {
			return err
		}
		time.Sleep(time.Millisecond)
	}
	_, err = out.Write(first[record:n])
	return err
}

// identity: everything that decides which server answers, i.e. all settings but the name and the IP.
func identity(o Outbound) string {
	c := clone(o)
	delete(c, "tag")
	delete(c, "server")
	b, _ := json.Marshal(c)
	return string(b)
}

func clone(o Outbound) Outbound {
	var c Outbound
	b, _ := json.Marshal(o)
	_ = json.Unmarshal(b, &c)
	return c
}

func toInt(v any) int {
	switch x := v.(type) {
	case int:
		return x
	case float64:
		return int(x)
	}
	return 0
}
