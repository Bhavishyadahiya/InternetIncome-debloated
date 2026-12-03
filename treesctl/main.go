// treesctl - unofficial headless Linux client for the Trees desktop app.
//
// It re-implements the Electron app's control plane (login, device
// registration, SDK token, heartbeat, retry ladder) and supervises the
// bundled ProxyCore `sdk-binary` worker (natively, or via Wine for the
// Windows build).
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	appVersion     = "1.5.1"
	defaultAPI     = "https://api.trees.app/api/v1"
	redirectURI    = "trees://auth/callback"
	heartbeatBase  = 60 * time.Second
	heartbeatJit   = 10 * time.Second
	exitAuthReject = 113
	exitFatal      = 110
)

var retryLadder = []time.Duration{0, 30 * time.Second, 60 * time.Second, 90 * time.Second,
	120 * time.Second, 180 * time.Second, 300 * time.Second}

// ---------- state ----------

type State struct {
	Email        string `json:"email"`
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	Expiry       int64  `json:"token_expiry"`
	DeviceID     string `json:"device_id"`
	DeviceName   string `json:"device_name"`
	DeviceOS     string `json:"device_os"`
	SdkToken     string `json:"sdk_token"`
}

func home() string {
	if h := os.Getenv("TREES_HOME"); h != "" {
		return h
	}
	d, _ := os.UserConfigDir()
	return filepath.Join(d, "treesctl")
}

func statePath() string { return filepath.Join(home(), "state.json") }

func loadState() (*State, error) {
	b, err := os.ReadFile(statePath())
	if err != nil {
		return &State{}, nil
	}
	s := &State{}
	return s, json.Unmarshal(b, s)
}

func (s *State) save() error {
	if err := os.MkdirAll(home(), 0o700); err != nil {
		return err
	}
	b, _ := json.MarshalIndent(s, "", "  ")
	tmp := statePath() + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, statePath())
}

// ---------- API ----------

type API struct {
	base string
	http *http.Client
	st   *State
	mu   sync.Mutex
}

type httpError struct {
	Status int
	Body   string
}

func (e *httpError) Error() string { return fmt.Sprintf("HTTP %d: %s", e.Status, e.Body) }

func newAPI(st *State) *API {
	base := os.Getenv("TREES_API")
	if base == "" {
		base = defaultAPI
	}
	return &API{base: strings.TrimRight(base, "/"), st: st,
		http: &http.Client{Timeout: 15 * time.Second}}
}

func jwtExp(tok string) int64 {
	parts := strings.Split(tok, ".")
	if len(parts) < 2 {
		return 0
	}
	b, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "="))
	if err != nil {
		return 0
	}
	var c struct {
		Exp int64 `json:"exp"`
	}
	json.Unmarshal(b, &c)
	return c.Exp
}

func (a *API) do(method, path string, body, out any, auth bool) error {
	if auth {
		if err := a.refreshIfNeeded(); err != nil {
			return err
		}
	}
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, a.base+"/"+strings.TrimLeft(path, "/"), rd)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "treesctl/"+appVersion)
	if auth {
		a.mu.Lock()
		req.Header.Set("Authorization", "Bearer "+a.st.AccessToken)
		a.mu.Unlock()
	}
	resp, err := a.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		return &httpError{resp.StatusCode, strings.TrimSpace(string(data))}
	}
	if out != nil && len(data) > 0 {
		return json.Unmarshal(data, out)
	}
	return nil
}

func (a *API) refreshIfNeeded() error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.st.RefreshToken == "" {
		return errors.New("not logged in (run: treesctl login)")
	}
	if a.st.Expiry == 0 || time.Now().Unix() <= a.st.Expiry-60 {
		return nil
	}
	var r struct {
		Access  string `json:"access_token"`
		Refresh string `json:"refresh_token"`
	}
	body, _ := json.Marshal(map[string]string{"refresh_token": a.st.RefreshToken})
	req, _ := http.NewRequest("POST", a.base+"/accounts/refresh/", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	resp, err := a.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		return &httpError{resp.StatusCode, string(data)}
	}
	if err := json.Unmarshal(data, &r); err != nil || r.Access == "" {
		return errors.New("bad refresh response")
	}
	a.st.AccessToken = r.Access
	a.st.Expiry = jwtExp(r.Access)
	if r.Refresh != "" {
		a.st.RefreshToken = r.Refresh
	}
	return a.st.save()
}

// ---------- commands ----------

func cmdLogin(args []string) error {
	st, _ := loadState()
	api := newAPI(st)
	u := fmt.Sprintf("%s/accounts/login?client_type=desktop&redirect_uri=%s", api.base, url.QueryEscape(redirectURI))
	fmt.Println("1. Open this URL in a browser and sign in:\n\n  " + u + "\n")
	fmt.Println("2. The browser will try to open trees://auth/callback?code=...")
	fmt.Println("   Copy that full URL (or just the code) from the address bar / dev tools and paste it below.")
	fmt.Print("\ncallback URL or code: ")
	line, _ := bufio.NewReader(os.Stdin).ReadString('\n')
	return loginWithCode(api, st, extractCode(strings.TrimSpace(line)))
}

func extractCode(in string) string {
	if strings.Contains(in, "code=") {
		if uu, err := url.Parse(in); err == nil {
			if c := uu.Query().Get("code"); c != "" {
				return c
			}
		}
		if m := regexp.MustCompile(`code=([^&\s]+)`).FindStringSubmatch(in); m != nil {
			return m[1]
		}
	}
	return in
}

func loginWithCode(api *API, st *State, code string) error {
	if code == "" {
		return errors.New("empty code")
	}
	var tok struct {
		Access  string `json:"access_token"`
		Refresh string `json:"refresh_token"`
	}
	if err := api.do("POST", "accounts/token/exchange/", map[string]string{"code": code}, &tok, false); err != nil {
		return fmt.Errorf("token exchange: %w", err)
	}
	st.AccessToken, st.RefreshToken, st.Expiry = tok.Access, tok.Refresh, jwtExp(tok.Access)
	var me struct {
		Email string `json:"email"`
	}
	if err := api.do("GET", "accounts/me", nil, &me, true); err != nil {
		return fmt.Errorf("fetch profile: %w", err)
	}
	st.Email = me.Email
	if err := st.save(); err != nil {
		return err
	}
	fmt.Println("logged in as", me.Email)
	return nil
}

func cmdRegister(args []string) error {
	st, _ := loadState()
	api := newAPI(st)
	name := ""
	if len(args) > 0 {
		name = strings.Join(args, " ")
	} else if h, err := os.Hostname(); err == nil {
		name = h
	}
	if st.DeviceID != "" {
		// verify it still exists server-side across all pages
		path := "devices/"
		for path != "" {
			var list struct {
				Next    string `json:"next"`
				Results []struct {
					HardwareID      string `json:"hardware_id"`
					OperatingSystem string `json:"operating_system"`
				} `json:"results"`
			}
			if err := api.do("GET", path, nil, &list, true); err != nil {
				return fmt.Errorf("verify existing device before registration: %w", err)
			}
			for _, d := range list.Results {
				if d.HardwareID != st.DeviceID {
					continue
				}
				if st.DeviceOS == nativeDeviceOS || d.OperatingSystem == nativeDeviceOS {
					st.DeviceOS = nativeDeviceOS
					fmt.Println("device already registered:", st.DeviceID)
					return st.save()
				}
				logf("existing device reports %q; registering a new %s desktop identity", d.OperatingSystem, nativeDeviceOS)
				st.DeviceID, st.DeviceOS, st.SdkToken = "", "", ""
				path = ""
				break
			}
			if st.DeviceID == "" || list.Next == "" {
				break
			}
			u, err := url.Parse(list.Next)
			if err != nil || u.RawQuery == "" {
				break
			}
			path = "devices/?" + u.RawQuery
		}
	}
	var resp struct {
		HardwareID string `json:"hardware_id"`
		SdkToken   string `json:"sdk_token"`
	}
	err := api.do("POST", "devices/", map[string]string{
		"device_type": "desktop", "device_name": name, "operating_system": nativeDeviceOS}, &resp, true)
	if err != nil {
		return fmt.Errorf("register device: %w", err)
	}
	st.DeviceID, st.DeviceName, st.DeviceOS, st.SdkToken = resp.HardwareID, name, nativeDeviceOS, resp.SdkToken
	fmt.Println("registered device", name, st.DeviceID)
	return st.save()
}

func ensureSdkToken(api *API, st *State) (string, error) {
	if st.SdkToken != "" {
		return st.SdkToken, nil
	}
	var r struct {
		T string `json:"sdk_token"`
	}
	err := api.do("POST", "devices/"+st.DeviceID+"/sdk-token/", nil, &r, true)
	var he *httpError
	if errors.As(err, &he) {
		switch he.Status {
		case 429:
			return "", errors.New("SDK token issue rate limit reached (10/hour)")
		case 404:
			return "", errors.New("device not found while issuing SDK token (re-run: treesctl register)")
		}
	}
	if err != nil {
		return "", err
	}
	st.SdkToken = r.T
	return r.T, st.save()
}

func cmdStatus(args []string) error {
	st, _ := loadState()
	if st.Email == "" {
		fmt.Println("not logged in")
		return nil
	}
	fmt.Printf("account: %s\ndevice:  %s (%s)\n", st.Email, st.DeviceName, st.DeviceID)
	api := newAPI(st)
	var bal map[string]any
	if err := api.do("GET", "transactions/balance", nil, &bal, true); err == nil {
		b, _ := json.Marshal(bal)
		fmt.Println("balance:", string(b))
	}
	var sum map[string]any
	if err := api.do("GET", "transactions/summary", nil, &sum, true); err == nil {
		b, _ := json.Marshal(sum)
		fmt.Println("summary:", string(b))
	}
	return nil
}

func cmdLogout(args []string) error {
	st, _ := loadState()
	api := newAPI(st)
	if st.RefreshToken != "" {
		api.do("POST", "accounts/logout/", map[string]string{"refresh_token": st.RefreshToken}, nil, true)
	}
	return os.Remove(statePath())
}

// ---------- run / supervisor ----------

var exitMessages = map[int]string{
	101: "another device on this network is already sharing; retrying",
	102: "VPN/datacenter network detected; this network is not eligible. Retrying",
	109: "VPN detected; retrying",
	110: "fatal: client update required",
	113: "backend rejected credential",
}

func sdkCommand(args []string) *exec.Cmd {
	bin := os.Getenv("SDK_BIN")
	if bin == "" {
		bin = "/opt/trees/sdk-binary.exe"
	}
	if strings.HasSuffix(bin, ".exe") {
		w := os.Getenv("WINE")
		if w == "" {
			w = "wine64"
		}
		return exec.Command(w, append([]string{bin}, args...)...)
	}
	return exec.Command(bin, args...)
}

func cmdRun(args []string) error {
	st, _ := loadState()
	if st.Email == "" {
		return errors.New("not logged in")
	}
	if st.DeviceID == "" {
		if err := cmdRegister(nil); err != nil {
			return err
		}
		st, _ = loadState()
	}
	api := newAPI(st)
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()

	attempt := 0
	reissued := false
	for ctx.Err() == nil {
		attempt++
		code, connected, err := runOnce(ctx, api, st)
		if ctx.Err() != nil {
			break
		}
		if err != nil {
			logf("start failed: %v", err)
		} else {
			msg := exitMessages[code]
			logf("sdk exited code=%d %s", code, msg)
			if code == exitFatal {
				api.setStatus("disconnected")
				return fmt.Errorf("fatal exit %d: %s", code, msg)
			}
			if code == exitAuthReject && !reissued {
				reissued = true
				api.mu.Lock()
				st.SdkToken = ""
				api.mu.Unlock()
				st.save()
				logf("re-issuing SDK token")
			}
		}
		if connected {
			attempt = 1
			reissued = false
		}
		api.setStatus("disconnected")
		idx := attempt
		if idx >= len(retryLadder) {
			idx = len(retryLadder) - 1
		}
		d := retryLadder[idx]
		logf("retrying in %s", d)
		select {
		case <-time.After(d):
		case <-ctx.Done():
		}
	}
	api.setStatus("disconnected")
	logf("stopped")
	return nil
}

func (a *API) setStatus(s string) {
	if a.st.DeviceID == "" {
		return
	}
	err := a.do("PATCH", "devices/"+a.st.DeviceID+"/", map[string]string{"status": s}, nil, true)
	if err != nil {
		logf("status update (%s) failed: %v", s, err)
	}
}

func logf(f string, a ...any) {
	fmt.Fprintf(os.Stderr, "%s treesctl: %s\n", time.Now().Format("15:04:05"), fmt.Sprintf(f, a...))
}

// runOnce launches the SDK once and blocks until it exits.
func runOnce(ctx context.Context, api *API, st *State) (code int, connected bool, err error) {
	if err = api.refreshIfNeeded(); err != nil {
		return
	}
	tok, err := ensureSdkToken(api, st)
	if err != nil {
		return
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port

	connCh := make(chan struct{}, 1)
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 512)
				n, _ := c.Read(buf)
				if strings.Contains(string(buf[:n]), "connected") {
					select {
					case connCh <- struct{}{}:
					default:
					}
				}
				c.Write([]byte("OK\n"))
			}(c)
		}
	}()

	cmd := sdkCommand([]string{
		fmt.Sprintf("--username=%s_%s", st.Email, st.DeviceID),
		fmt.Sprintf("--ackPort=%d", port),
		"--token=" + tok,
		"--sourceApp=trees",
		"--appVersion=" + appVersion,
	})
	stdin, _ := cmd.StdinPipe()
	stdout, _ := cmd.StdoutPipe()
	cmd.Stderr = cmd.Stdout
	logf("starting SDK (ackPort=%d)", port)
	if err = cmd.Start(); err != nil {
		return
	}
	go func() {
		sc := bufio.NewScanner(stdout)
		for sc.Scan() {
			t := sc.Text()
			if strings.Contains(t, "curl -x") {
				continue // local proxy credentials
			}
			if os.Getenv("TREES_DEBUG") != "" {
				fmt.Fprintln(os.Stderr, "[sdk]", strings.ReplaceAll(t, tok, "[REDACTED]"))
			}
		}
	}()

	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	hbCtx, hbCancel := context.WithCancel(ctx)
	defer hbCancel()
	go func() {
		select {
		case <-connCh:
			connected = true
			logf("connected")
		case <-hbCtx.Done():
			return
		}
		for {
			api.setStatus("active")
			j := time.Duration((rand.Float64()*2 - 1) * float64(heartbeatJit))
			select {
			case <-time.After(heartbeatBase + j):
			case <-hbCtx.Done():
				return
			}
		}
	}()

	select {
	case <-done:
	case <-ctx.Done():
		stdin.Write([]byte("shutdown\n")) // honoured by the SDK on Windows builds
		cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			cmd.Process.Kill()
			<-done
		}
	}
	hbCancel()
	code = cmd.ProcessState.ExitCode()
	return
}

func usage() {
	fmt.Fprintln(os.Stderr, `treesctl - headless Trees client
  login [CODE|URL]   sign in (prints URL; paste callback code)
  register [NAME]    register this machine as a device
  run                start sharing (supervised, auto-retry)
  run-native         run the native Linux ProxyCore implementation
  status             account, device, balance
  logout
env: TREES_HOME (state dir), SDK_BIN, WINE, TREES_API, TREES_DEBUG=1`)
	os.Exit(2)
}

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	cmds := map[string]func([]string) error{
		"login": func(a []string) error {
			if len(a) > 0 {
				st, _ := loadState()
				return loginWithCode(newAPI(st), st, extractCode(a[0]))
			}
			return cmdLogin(a)
		},
		"register": cmdRegister, "run": cmdRun, "run-native": cmdRunNative, "status": cmdStatus, "logout": cmdLogout,
	}
	f, ok := cmds[os.Args[1]]
	if !ok {
		usage()
	}
	if err := f(os.Args[2:]); err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
}
