package main

import (
	"crypto/rand"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime/debug"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	webview "github.com/jchv/go-webview2"
	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

//go:embed ui.html
var page string

//go:embed assets/crypt5-keys.json
var crypt5KeysJSON []byte

const maxSubscription = 512 * 1024

// saved is the on-disk state, encrypted with DPAPI for this Windows user (subscription links are secrets).
type saved struct {
	Inputs   []string   `json:"inputs"`   // pasted links / subscriptions, refreshed on demand
	Profiles []Outbound `json:"profiles"` // last fetched result, so the app works without refetching
	Selected string     `json:"selected"`
	HWID     string     `json:"hwid"` // custom HWID from the provider; empty = this PC's own
	Lang     string     `json:"lang"`
	Usage    *Usage     `json:"usage"` // from the subscription's userinfo header, if it sends one
}

type App struct {
	mu        sync.Mutex
	w         webview.WebView
	dir       string
	st        saved
	keys      map[string]string
	relay     *Relay
	engine    *exec.Cmd
	job       windows.Handle
	apiPort   int
	secret    string
	status    string // off, connecting, on
	busy      string
	exitIP    string
	delays    map[string]int
	fetched   *Usage // userinfo of the fetch in progress
	speed     [2]int64 // live down/up bytes per second while connected
	session   int64    // bytes moved since connecting
	pinged    bool // after a ping, unmeasured servers show "no reply"
	ownHWID   string
	osVersion string
	model     string
}

func main() {
	// The exe's manifest (rsrc_windows_amd64.syso, made by build.py) makes Windows ask for admin
	// rights, which TUN (wintun) needs; -H windowsgui hides panics, so show and keep them instead.
	defer func() {
		if r := recover(); r != nil {
			msg := fmt.Sprintf("%v\n\n%s", r, debug.Stack())
			_ = os.WriteFile(filepath.Join(os.Getenv("LOCALAPPDATA"), "HappVPN", "crash.txt"), []byte(msg), 0o600)
			windows.MessageBox(0, ptr("Happ VPN: "+fmt.Sprint(r)), ptr("Happ VPN"), windows.MB_ICONERROR)
		}
	}()
	if len(os.Args) > 1 && os.Args[1] == "--diag" {
		diag()
		return
	}
	name, _ := windows.UTF16PtrFromString("Local\\HappVPN-Windows")
	if _, err := windows.CreateMutex(nil, false, name); errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		return // already running
	}
	exe, _ := os.Executable()
	dir := filepath.Join(os.Getenv("LOCALAPPDATA"), "HappVPN")
	_ = os.MkdirAll(dir, 0o700)
	a := &App{dir: dir, relay: NewRelay(), status: "off", delays: map[string]int{}}
	_ = json.Unmarshal(crypt5KeysJSON, &a.keys)
	a.load()
	a.ownHWID, a.osVersion, a.model = machineInfo()
	a.job = killOnCloseJob()
	_ = os.Chdir(filepath.Dir(exe))

	w := webview.NewWithOptions(webview.WebViewOptions{
		DataPath:      filepath.Join(dir, "webview"),
		AutoFocus:     true,
		WindowOptions: webview.WindowOptions{Title: "Happ VPN 2.0", Width: 460, Height: 820, Center: true},
	})
	if w == nil {
		windows.MessageBox(0, ptr("WebView2 tapylmady / не найден WebView2.\nhttps://go.microsoft.com/fwlink/p/?LinkId=2124703"), ptr("Happ VPN"), 0)
		return
	}
	a.w = w
	defer w.Destroy()
	_ = w.Bind("call", a.call)
	w.SetHtml(page)
	w.Run()
	a.stop()
}

// call is the single JS -> Go entry point. It returns at once; slow work runs in the background and
// pushes the new state with render(), so the window never freezes.
func (a *App) call(action, arg string) error {
	switch action {
	case "state":
		a.push()
	case "lang":
		a.mu.Lock()
		a.st.Lang = arg
		a.save()
		a.mu.Unlock()
	case "select":
		a.mu.Lock()
		a.st.Selected = arg
		a.save()
		on := a.status == "on"
		a.mu.Unlock()
		if on {
			a.background("connect", func() error { a.stop(); return a.start() })
		}
		a.push()
	case "hwid":
		v := strings.TrimSpace(arg)
		if v != "" && !regexp.MustCompile(`^[\x21-\x7e]{1,128}$`).MatchString(v) {
			return errors.New("HWID nädogry / неверный HWID")
		}
		a.mu.Lock()
		a.st.HWID = v
		a.save()
		a.mu.Unlock()
		a.push()
	case "add":
		a.background("add", func() error { return a.refresh(append(a.inputs(), arg)) })
	case "refresh":
		a.background("add", func() error { return a.refresh(a.inputs()) })
	case "clear":
		a.mu.Lock()
		a.st.Inputs, a.st.Profiles = nil, nil
		a.save()
		a.mu.Unlock()
		a.push()
	case "connect":
		a.background("connect", a.start)
	case "disconnect":
		a.stop()
		a.push()
	case "ping":
		a.background("ping", a.ping)
	}
	return nil
}

func (a *App) background(kind string, f func() error) {
	a.mu.Lock()
	if a.busy != "" {
		a.mu.Unlock()
		return
	}
	a.busy = kind
	a.mu.Unlock()
	a.push()
	go func() {
		err := f()
		a.mu.Lock()
		a.busy = ""
		a.mu.Unlock()
		a.push()
		if err != nil {
			a.toast(err.Error(), true)
		}
	}()
}

func (a *App) inputs() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.st.Inputs...)
}

// refresh refetches every saved link; the list changes only if all of them still work.
func (a *App) refresh(inputs []string) error {
	var all []Outbound
	var kept []string
	a.mu.Lock()
	a.fetched = nil
	a.mu.Unlock()
	for _, in := range inputs {
		in = strings.TrimSpace(in)
		if in == "" {
			continue
		}
		list, err := ParseInput(in, a.fetch, a.keys)
		if err != nil {
			return err
		}
		for _, o := range list {
			add(&all, o)
		}
		kept = append(kept, in)
	}
	a.mu.Lock()
	a.st.Inputs, a.st.Profiles, a.st.Usage = kept, all, a.fetched
	a.delays, a.pinged = map[string]int{}, false
	a.save()
	a.mu.Unlock()
	a.toast(fmt.Sprintf("+%d", len(all)), false)
	return nil
}

// fetch downloads a subscription with Happ-style headers; providers bind it to x-hwid.
func (a *App) fetch(address string) (string, error) {
	client := &http.Client{Timeout: 25 * time.Second, CheckRedirect: func(r *http.Request, _ []*http.Request) error {
		if r.URL.Scheme != "https" {
			return errors.New("redirect to http")
		}
		return nil
	}}
	req, err := http.NewRequest("GET", address, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "Happ/4.8.0")
	req.Header.Set("x-hwid", a.hwid())
	req.Header.Set("x-device-os", "Windows")
	req.Header.Set("x-ver-os", a.osVersion)
	req.Header.Set("x-device-model", a.model)
	resp, err := client.Do(req)
	if err != nil {
		return "", errors.New("abuna ýüklenmedi, interneti barlaň / подписка не загрузилась, проверьте интернет")
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return "", fmt.Errorf("abuna jogap bermedi / подписка не ответила (HTTP %d)", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxSubscription+1))
	if err != nil || len(body) > maxSubscription {
		return "", errors.New("abuna jogaby nädogry / неверный ответ подписки")
	}
	if u, ok := ParseUsage(resp.Header.Get("subscription-userinfo")); ok {
		a.mu.Lock()
		a.fetched = &u
		a.mu.Unlock()
	}
	return string(body), nil
}

func (a *App) hwid() string {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.st.HWID != "" {
		return a.st.HWID
	}
	return a.ownHWID
}

func (a *App) profiles() []Outbound {
	a.mu.Lock()
	defer a.mu.Unlock()
	var list []Outbound // only the user's own links: no servers ship with the app
	for _, o := range a.st.Profiles {
		add(&list, clone(o))
	}
	return list
}

func (a *App) start() error {
	a.mu.Lock()
	running := a.engine != nil
	a.mu.Unlock()
	if running {
		return nil
	}
	control, err := physicalBinding() // while the TUN is still down
	if err != nil {
		return err
	}
	a.relay.mu.Lock()
	a.relay.Control = control
	a.relay.mu.Unlock()
	profiles := a.profiles()
	routed, direct, err := a.relay.Route(profiles)
	if err != nil {
		return err
	}
	a.mu.Lock()
	selected := a.st.Selected
	a.status, a.exitIP = "connecting", ""
	a.mu.Unlock()
	a.push()
	port, secret := freePort(), randomHex(16)
	cfg, err := Config(routed, selected, port, secret, direct)
	var cmd *exec.Cmd
	if err == nil {
		cmd, err = a.run(cfg, port, secret, a.engineExited)
	}
	a.mu.Lock()
	if err != nil {
		a.status = "off"
	} else {
		a.engine, a.apiPort, a.secret, a.status = cmd, port, secret, "on"
	}
	a.mu.Unlock()
	if err != nil {
		return err
	}
	a.push()
	go a.lookupIP()
	go a.watchTraffic(cmd)
	return nil
}

// watchTraffic shows live speed and session total from sing-box's API until this engine stops.
func (a *App) watchTraffic(cmd *exec.Cmd) {
	var last [2]int64
	for range time.Tick(2 * time.Second) {
		a.mu.Lock()
		current, port, secret := a.engine == cmd, a.apiPort, a.secret
		a.mu.Unlock()
		if !current {
			return
		}
		body, err := api(port, secret, "/connections")
		var c struct{ DownloadTotal, UploadTotal int64 }
		if err != nil || json.Unmarshal(body, &c) != nil {
			continue
		}
		now := [2]int64{c.DownloadTotal, c.UploadTotal}
		a.mu.Lock()
		if last != [2]int64{} {
			a.speed = [2]int64{(now[0] - last[0]) / 2, (now[1] - last[1]) / 2}
		}
		a.session, last = now[0]+now[1], now
		a.mu.Unlock()
		a.push()
	}
}

func (a *App) engineExited(cmd *exec.Cmd, log string) {
	a.mu.Lock()
	unexpected := a.engine == cmd
	if unexpected {
		a.engine, a.status, a.exitIP = nil, "off", ""
	}
	a.mu.Unlock()
	if unexpected {
		a.push()
		a.toast("VPN öçdi / VPN отключился: "+log, true)
	}
}

// run starts sing-box.exe with cfg and waits until its local API answers. onExit runs when it ends.
func (a *App) run(cfg []byte, port int, secret string, onExit func(*exec.Cmd, string)) (*exec.Cmd, error) {
	file := filepath.Join(a.dir, fmt.Sprintf("run-%d.json", port))
	if err := os.WriteFile(file, cfg, 0o600); err != nil {
		return nil, err
	}
	defer os.Remove(file) // holds server passwords; sing-box has read it once the API is up
	logFile := filepath.Join(a.dir, fmt.Sprintf("sing-box-%d.log", port))
	logOut, _ := os.Create(logFile)
	// Full path: Go's exec refuses to run a program found only in the current folder.
	self, _ := os.Executable()
	cmd := exec.Command(filepath.Join(filepath.Dir(self), "sing-box.exe"), "run", "-c", file, "--disable-color")
	cmd.Stdout, cmd.Stderr = logOut, logOut
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: windows.CREATE_NO_WINDOW}
	if err := cmd.Start(); err != nil {
		logOut.Close()
		return nil, errors.New("sing-box.exe tapylmady / не найден sing-box.exe: " + err.Error())
	}
	if h, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(cmd.Process.Pid)); err == nil {
		_ = windows.AssignProcessToJobObject(a.job, h) // dies with this app, even after a crash
		windows.CloseHandle(h)
	}
	exited := make(chan struct{})
	var exitLog string // written before close(exited), so safe to read after it
	go func() {
		_ = cmd.Wait()
		logOut.Close()
		exitLog = tail(logFile)
		os.Remove(logFile)
		close(exited)
		if onExit != nil {
			onExit(cmd, exitLog)
		}
	}()
	for i := 0; i < 60; i++ {
		select {
		case <-exited:
			return nil, errors.New("sing-box: " + exitLog)
		case <-time.After(250 * time.Millisecond):
		}
		if _, err := api(port, secret, "/version"); err == nil {
			return cmd, nil
		}
	}
	_ = cmd.Process.Kill()
	return nil, errors.New("sing-box jogap bermedi / sing-box не ответил")
}

func (a *App) stop() {
	a.mu.Lock()
	cmd := a.engine
	a.engine, a.status, a.exitIP, a.speed, a.session = nil, "off", "", [2]int64{}, 0
	a.mu.Unlock()
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

// ping measures every server through sing-box's urltest group; while disconnected it runs a
// short-lived engine without TUN.
func (a *App) ping() error {
	a.mu.Lock()
	on := a.status == "on"
	port, secret := a.apiPort, a.secret
	a.mu.Unlock()
	if !on {
		routed, _, err := a.relay.Route(a.profiles())
		if err != nil {
			return err
		}
		port, secret = freePort(), randomHex(16)
		cfg, err := TestConfig(routed, port, secret)
		if err != nil {
			return err
		}
		cmd, err := a.run(cfg, port, secret, nil)
		if err != nil {
			return err
		}
		defer cmd.Process.Kill()
	}
	// Per server, in parallel: the "auto" group answers {} while its own startup check runs.
	d := map[string]int{}
	var dm sync.Mutex
	var wg sync.WaitGroup
	limit := make(chan struct{}, 8)
	for _, o := range a.profiles() {
		tag := o["tag"].(string)
		wg.Add(1)
		go func() {
			defer wg.Done()
			limit <- struct{}{}
			defer func() { <-limit }()
			body, err := api(port, secret, "/proxies/"+url.PathEscape(tag)+"/delay?url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=5000")
			var r struct{ Delay int }
			if err == nil && json.Unmarshal(body, &r) == nil && r.Delay > 0 {
				dm.Lock()
				d[tag] = r.Delay
				dm.Unlock()
			}
		}()
	}
	wg.Wait()
	a.mu.Lock()
	a.delays, a.pinged = d, true
	a.mu.Unlock()
	return nil
}

func (a *App) lookupIP() {
	client := &http.Client{Timeout: 15 * time.Second}
	for i := 0; i < 3; i++ {
		resp, err := client.Get("https://ipinfo.io/json")
		if err == nil {
			var info struct{ IP, Country, City string }
			_ = json.NewDecoder(resp.Body).Decode(&info)
			resp.Body.Close()
			a.mu.Lock()
			if a.status == "on" {
				a.exitIP = strings.Trim(info.IP+" · "+info.City+" "+info.Country, " ·")
			}
			a.mu.Unlock()
			a.push()
			return
		}
		time.Sleep(3 * time.Second)
	}
}

type serverView struct {
	Tag   string `json:"tag"`
	Type  string `json:"type"`
	Delay int    `json:"delay"` // ms; 0 = not measured, -1 = no reply
}

func (a *App) push() {
	if a.w == nil {
		return
	}
	list := a.profiles()
	a.mu.Lock()
	servers := make([]serverView, 0, len(list))
	for _, o := range list {
		tag := o["tag"].(string)
		d, measured := a.delays[tag]
		if !measured && a.pinged {
			d = -1
		}
		servers = append(servers, serverView{tag, fmt.Sprint(o["type"]), d})
	}
	hwid := a.st.HWID
	if hwid == "" {
		hwid = a.ownHWID
	}
	state := map[string]any{"status": a.status, "busy": a.busy, "ip": a.exitIP, "servers": servers,
		"selected": a.st.Selected, "hwid": hwid, "customHwid": a.st.HWID != "", "subs": len(a.st.Inputs),
		"lang": a.st.Lang, "usage": a.st.Usage, "down": a.speed[0], "up": a.speed[1], "session": a.session}
	a.mu.Unlock()
	b, _ := json.Marshal(state)
	a.w.Dispatch(func() { a.w.Eval("render(" + string(b) + ")") })
}

func (a *App) toast(msg string, isError bool) {
	if a.w == nil {
		fmt.Println("toast:", msg)
		return
	}
	b, _ := json.Marshal(msg)
	a.w.Dispatch(func() { a.w.Eval(fmt.Sprintf("toast(%s,%v)", b, isError)) })
}

// load / save keep the state DPAPI-encrypted under %LOCALAPPDATA%\HappVPN.
func (a *App) load() {
	raw, err := os.ReadFile(filepath.Join(a.dir, "state.bin"))
	if err != nil {
		return
	}
	in := windows.DataBlob{Size: uint32(len(raw)), Data: &raw[0]}
	var out windows.DataBlob
	if windows.CryptUnprotectData(&in, nil, nil, 0, nil, 0, &out) != nil {
		return
	}
	defer windows.LocalFree(windows.Handle(unsafe.Pointer(out.Data)))
	_ = json.Unmarshal(unsafe.Slice(out.Data, out.Size), &a.st)
}

func (a *App) save() { // caller holds a.mu
	raw, _ := json.Marshal(a.st)
	in := windows.DataBlob{Size: uint32(len(raw)), Data: &raw[0]}
	var out windows.DataBlob
	if windows.CryptProtectData(&in, nil, nil, 0, nil, 0, &out) != nil {
		return
	}
	defer windows.LocalFree(windows.Handle(unsafe.Pointer(out.Data)))
	tmp := filepath.Join(a.dir, "state.tmp")
	if os.WriteFile(tmp, unsafe.Slice(out.Data, out.Size), 0o600) == nil {
		_ = os.Rename(tmp, filepath.Join(a.dir, "state.bin"))
	}
}

// machineInfo: this PC's own HWID (stable per Windows install, like Android's), OS version, model.
func machineInfo() (hwid, version, model string) {
	guid := ""
	if k, err := registry.OpenKey(registry.LOCAL_MACHINE, `SOFTWARE\Microsoft\Cryptography`, registry.QUERY_VALUE|registry.WOW64_64KEY); err == nil {
		guid, _, _ = k.GetStringValue("MachineGuid")
		k.Close()
	}
	sum := sha256.Sum256([]byte("happrouter:" + guid))
	hwid = hex.EncodeToString(sum[:8])
	v := windows.RtlGetVersion()
	version = fmt.Sprintf("%d.%d.%d", v.MajorVersion, v.MinorVersion, v.BuildNumber)
	model = "PC"
	if k, err := registry.OpenKey(registry.LOCAL_MACHINE, `HARDWARE\DESCRIPTION\System\BIOS`, registry.QUERY_VALUE); err == nil {
		maker, _, _ := k.GetStringValue("SystemManufacturer")
		product, _, _ := k.GetStringValue("SystemProductName")
		k.Close()
		if m := strings.TrimSpace(maker + " " + product); m != "" {
			model = m
		}
	}
	return
}

// physicalBinding pins sockets to the interface that reaches the internet now, before the TUN takes
// the default route; sing-box binds its own direct connections the same way.
// shortcut: switching Wi-Fi while connected keeps the old interface; reconnect to pick the new one.
func physicalBinding() (func(network, address string, c syscall.RawConn) error, error) {
	var index uint32
	if err := windows.GetBestInterfaceEx(&windows.SockaddrInet4{Addr: [4]byte{1, 1, 1, 1}}, &index); err != nil {
		return nil, errors.New("internet ýok / нет сети: " + err.Error())
	}
	const ipUnicastIf = 31 // IP_UNICAST_IF and IPV6_UNICAST_IF
	return func(network, _ string, c syscall.RawConn) error {
		var serr error
		err := c.Control(func(fd uintptr) {
			if strings.HasSuffix(network, "6") {
				serr = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IPV6, ipUnicastIf, int(index))
			} else { // IPv4 wants the index in network byte order
				be := index>>24 | index>>8&0xff00 | index<<8&0xff0000 | index<<24
				serr = windows.SetsockoptInt(windows.Handle(fd), windows.IPPROTO_IP, ipUnicastIf, int(be))
			}
		})
		if err != nil {
			return err
		}
		return serr
	}, nil
}

func killOnCloseJob() windows.Handle {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return 0
	}
	info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	_, _ = windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info)))
	return job
}

func api(port int, secret, path string) ([]byte, error) {
	req, _ := http.NewRequest("GET", fmt.Sprintf("http://127.0.0.1:%d%s", port, path), nil)
	req.Header.Set("Authorization", "Bearer "+secret)
	resp, err := (&http.Client{Timeout: 20 * time.Second}).Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("api %d: %s", resp.StatusCode, body)
	}
	return body, err
}

func freePort() int {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return 9090
	}
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port
}

func randomHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func tail(file string) string {
	b, _ := os.ReadFile(file)
	s := strings.TrimSpace(string(b))
	if len(s) > 300 {
		s = s[len(s)-300:]
	}
	return s
}

func ptr(s string) *uint16 { p, _ := windows.UTF16PtrFromString(s); return p }

// diag (HappVPN.exe --diag, run from an admin console) checks the saved servers and a real
// connection with the app's own code, printing no passwords. For support over a remote shell.
func diag() {
	exe, _ := os.Executable()
	a := &App{dir: filepath.Join(os.Getenv("LOCALAPPDATA"), "HappVPN"), relay: NewRelay(), status: "off", delays: map[string]int{}}
	a.load()
	a.ownHWID, a.osVersion, a.model = machineInfo()
	a.job = killOnCloseJob()
	_ = os.Chdir(filepath.Dir(exe))
	fmt.Println("servers:", len(a.profiles()), "selected:", a.st.Selected)
	if err := a.ping(); err != nil {
		fmt.Println("ping error:", err)
	}
	for i, o := range a.profiles() {
		fmt.Printf("  #%d %s: %d ms\n", i+1, o["type"], a.delays[o["tag"].(string)])
	}
	if err := a.start(); err != nil {
		fmt.Println("connect error:", err)
		return
	}
	defer a.stop()
	time.Sleep(5 * time.Second)
	client := &http.Client{Timeout: 15 * time.Second}
	// Three rounds, fresh connections each time: round 1 is the cold start, later rounds are what browsing feels like.
	client.Transport = &http.Transport{DisableKeepAlives: true}
	for round := 1; round <= 3; round++ {
		for _, u := range []string{"https://ipinfo.io/ip", "https://www.youtube.com/generate_204", "https://www.google.com/generate_204",
			"https://i.ytimg.com/generate_204", "https://telegram.org/"} {
			start := time.Now()
			resp, err := client.Get(u)
			if err != nil {
				fmt.Println(round, u, "FAIL", err)
				continue
			}
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 64))
			resp.Body.Close()
			fmt.Println(round, u, resp.StatusCode, time.Since(start).Round(time.Millisecond), strings.TrimSpace(string(body)))
		}
	}
	ips, err := net.LookupHost("www.youtube.com")
	fmt.Println("dns youtube:", ips, err)
}
