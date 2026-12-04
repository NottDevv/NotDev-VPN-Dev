//go:build windows

package main

import (
	"bytes"
	"crypto/tls"
	"encoding/binary"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	firefoxCoreName = "NotDev-Proxy.exe"
	firefoxProxy    = "127.0.0.1:10810"
	firefoxDashboardDefaultPort = 11820
	firefoxDashboardPortFile = "dashboard-port"
	firefoxTokenFile = "local-api.token"
)

type firefoxProcessState struct {
	mu          sync.Mutex
	startMu     sync.Mutex
	configMu    sync.Mutex
	cmd         *exec.Cmd
	stdin       io.WriteCloser
	done        chan struct{}
	exitErr     error
	token       string
	dataDir     string
	configured  bool
}

var firefoxCore firefoxProcessState

var firefoxSignInID = regexp.MustCompile(`^[a-fA-F0-9]{24}$`)
var firefoxAccountID = regexp.MustCompile(`^[a-fA-F0-9]{12}$`)
var firefoxRelayPath = regexp.MustCompile(`^/r/([a-f0-9]{16}|[a-f0-9]{64})$`)

func firefoxDataDirectory() (string, error) {
	base, err := os.UserCacheDir()
	if err != nil {
		return "", fmt.Errorf("locate the Windows user data folder: %w", err)
	}
	return filepath.Join(base, "NotDev VPN Edition 2", "Proxy"), nil
}

func firefoxDashboardAddress() (string, int, error) {
	dataDir, err := firefoxDataDirectory()
	if err != nil { return "", 0, err }
	port := firefoxDashboardDefaultPort
	if raw, readErr := os.ReadFile(filepath.Join(dataDir, firefoxDashboardPortFile)); readErr == nil {
		if parsed, parseErr := strconv.Atoi(strings.TrimSpace(string(raw))); parseErr == nil && parsed >= 1024 && parsed <= 65535 { port = parsed }
	}
	return net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), port, nil
}

func ensureFirefoxDashboardPort() (string, int, error) {
	_, preferred, err := firefoxDashboardAddress()
	if err != nil { return "", 0, err }
	dataDir, err := firefoxDataDirectory()
	if err != nil { return "", 0, err }
	for port := preferred; port <= 65535 && port < preferred+100; port++ {
		address := net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
		listener, listenErr := net.Listen("tcp", address)
		if listenErr != nil { continue }
		_ = listener.Close()
		if port != preferred {
			if err := os.WriteFile(filepath.Join(dataDir, firefoxDashboardPortFile), []byte(strconv.Itoa(port)), 0600); err != nil {
				return "", 0, fmt.Errorf("save available NotDev proxy dashboard port: %w", err)
			}
		}
		return address, port, nil
	}
	return "", 0, errors.New("no available NotDev proxy dashboard port was found in the next 100 ports")
}

func firefoxDNSQuery() []byte {
	id := uint16(time.Now().UnixNano())
	return []byte{byte(id >> 8), byte(id), 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 0x07, 'e', 'x', 'a', 'm', 'p', 'l', 'e', 0x03, 'c', 'o', 'm', 0, 0, 1, 0, 1}
}

func validateFirefoxDNSReply(reply []byte) error {
	if len(reply) < 12 { return errors.New("DNS response was too short") }
	if reply[2]&0x80 == 0 { return errors.New("DNS server returned a non-response packet") }
	if reply[3]&0x0f != 0 { return fmt.Errorf("DNS server returned response code %d", reply[3]&0x0f) }
	if binary.BigEndian.Uint16(reply[6:8]) == 0 { return errors.New("DNS server returned no answers") }
	return nil
}

func testFirefoxDNS(server string) error {
	server = strings.TrimSpace(server)
	if server == "" { return errors.New("enter a DNS server to test") }
	if strings.HasPrefix(strings.ToLower(server), "https://") {
		u, err := url.Parse(server)
		if err != nil || u.Host == "" { return errors.New("invalid DNS-over-HTTPS URL") }
		ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second); defer cancel()
		req, _ := http.NewRequestWithContext(ctx, http.MethodPost, u.String(), bytes.NewReader(firefoxDNSQuery()))
		req.Header.Set("Content-Type", "application/dns-message")
		req.Header.Set("Accept", "application/dns-message")
		resp, err := (&http.Client{Timeout: 6*time.Second}).Do(req)
		if err != nil { return fmt.Errorf("DNS-over-HTTPS test failed: %w", err) }
		defer resp.Body.Close()
		if resp.StatusCode < 200 || resp.StatusCode >= 300 { return fmt.Errorf("DNS-over-HTTPS returned HTTP %d", resp.StatusCode) }
		reply, err := io.ReadAll(io.LimitReader(resp.Body, 4096))
		if err != nil { return fmt.Errorf("read DNS-over-HTTPS response: %w", err) }
		return validateFirefoxDNSReply(reply)
	}
	if strings.HasPrefix(strings.ToLower(server), "tls://") {
		target := strings.TrimPrefix(server, "tls://")
		host, port, err := net.SplitHostPort(target)
		if err != nil { host = target; port = "853"; target = net.JoinHostPort(host, port) }
		if host == "" { return errors.New("invalid DNS-over-TLS server") }
		conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 5*time.Second}, "tcp", target, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12})
		if err != nil { return fmt.Errorf("DNS-over-TLS connection failed: %w", err) }
		defer conn.Close()
		query := firefoxDNSQuery()
		frame := make([]byte, 2+len(query))
		binary.BigEndian.PutUint16(frame[:2], uint16(len(query)))
		copy(frame[2:], query)
		_ = conn.SetDeadline(time.Now().Add(5*time.Second))
		if _, err := conn.Write(frame); err != nil { return fmt.Errorf("send DNS-over-TLS query: %w", err) }
		length := make([]byte, 2)
		if _, err := io.ReadFull(conn, length); err != nil { return fmt.Errorf("read DNS-over-TLS response length: %w", err) }
		reply := make([]byte, int(binary.BigEndian.Uint16(length)))
		if _, err := io.ReadFull(conn, reply); err != nil { return fmt.Errorf("read DNS-over-TLS response: %w", err) }
		return validateFirefoxDNSReply(reply)
	}
	if _, _, err := net.SplitHostPort(server); err != nil {
		if net.ParseIP(server) == nil { return errors.New("enter an IP address with optional :port, or a DNS-over-HTTPS URL") }
		server = net.JoinHostPort(server, "53")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second); defer cancel()
	resolver := &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{Timeout: 4*time.Second}).DialContext(ctx, "udp", server)
	}}
	ips, err := resolver.LookupHost(ctx, "example.com")
	if err != nil { return fmt.Errorf("DNS query through %s failed: %w", server, err) }
	if len(ips) == 0 { return errors.New("DNS server returned no addresses for example.com") }
	return nil
}

func firefoxProcessRunning(done chan struct{}) bool {
	if done == nil {
		return false
	}
	select {
	case <-done:
		return false
	default:
		return true
	}
}

func ensureFirefoxCore(root string) error {
	firefoxCore.startMu.Lock()
	defer firefoxCore.startMu.Unlock()

	firefoxCore.mu.Lock()
	if firefoxProcessRunning(firefoxCore.done) && firefoxCore.token != "" {
		firefoxCore.mu.Unlock()
		return nil
	}
	if firefoxProcessRunning(firefoxCore.done) && firefoxCore.token == "" {
		done := firefoxCore.done
		firefoxCore.mu.Unlock()
		return waitFirefoxCoreReady(done)
	}
	firefoxCore.mu.Unlock()

	executable := filepath.Join(root, firefoxCoreName)
	if info, err := os.Stat(executable); err != nil || info.IsDir() {
		return fmt.Errorf("NotDev proxy core was not found: %s", executable)
	}
	dataDir, err := firefoxDataDirectory()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dataDir, 0700); err != nil {
		return fmt.Errorf("create NotDev proxy private data folder: %w", err)
	}

	cmd := exec.Command(executable, "-app", "-data-dir", dataDir)
	cmd.Dir = root
	address, _, addressErr := ensureFirefoxDashboardPort()
	if addressErr != nil { return addressErr }
	cmd.Env = append(os.Environ(), "NOTDEV_FIREFOX_DASHBOARD_LISTEN="+address)
	cmd.Stdout = os.Stderr
	cmd.Stderr = os.Stderr
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return fmt.Errorf("open NotDev proxy core control pipe: %w", err)
	}
	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		return fmt.Errorf("start NotDev proxy core: %w", err)
	}

	done := make(chan struct{})
	firefoxCore.mu.Lock()
	firefoxCore.cmd = cmd
	firefoxCore.stdin = stdin
	firefoxCore.done = done
	firefoxCore.exitErr = nil
	firefoxCore.token = ""
	firefoxCore.dataDir = dataDir
	firefoxCore.configured = false
	firefoxCore.mu.Unlock()

	go func() {
		waitErr := cmd.Wait()
		firefoxCore.mu.Lock()
		if firefoxCore.cmd == cmd {
			firefoxCore.cmd = nil
			firefoxCore.stdin = nil
			firefoxCore.token = ""
			firefoxCore.configured = false
			firefoxCore.exitErr = waitErr
		}
		close(done)
		firefoxCore.mu.Unlock()
		if waitErr != nil {
			fmt.Fprintln(os.Stderr, "NotDev proxy core exited:", waitErr)
		}
	}()

	return waitFirefoxCoreReady(done)
}

func waitFirefoxCoreReady(done chan struct{}) error {
	deadline := time.Now().Add(25 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-done:
			firefoxCore.mu.Lock()
			err := firefoxCore.exitErr
			firefoxCore.mu.Unlock()
			if err != nil {
				return fmt.Errorf("NotDev proxy core exited during startup: %w", err)
			}
			return errors.New("NotDev proxy core stopped during startup")
		default:
		}

		firefoxCore.mu.Lock()
		dataDir := firefoxCore.dataDir
		firefoxCore.mu.Unlock()
		if dataDir != "" {
			tokenPath := filepath.Join(dataDir, firefoxTokenFile)
			if raw, err := os.ReadFile(tokenPath); err == nil {
				token := strings.TrimSpace(string(raw))
				if token != "" {
					firefoxCore.mu.Lock()
					firefoxCore.token = token
					firefoxCore.mu.Unlock()
					if _, err := firefoxAPI("GET", "/api/status", nil); err == nil {
						return nil
					}
				}
			}
		}
		time.Sleep(150 * time.Millisecond)
	}
	return errors.New("NotDev proxy core did not become ready within 25 seconds")
}

func firefoxAPI(method, path string, payload []byte) ([]byte, error) {
	firefoxCore.mu.Lock()
	token := firefoxCore.token
	firefoxCore.mu.Unlock()
	if token == "" {
		return nil, errors.New("Firefox VPN local API is not ready")
	}
	if !strings.HasPrefix(path, "/api/") || strings.Contains(path, "..") {
		return nil, errors.New("invalid Firefox VPN API path")
	}

	timeout := 45 * time.Second
	if path == "/api/locations/ping" {
		timeout = 150 * time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	var body io.Reader
	if len(payload) > 0 {
		body = bytes.NewReader(payload)
	}
	address, _, addressErr := firefoxDashboardAddress()
	if addressErr != nil { return nil, addressErr }
	req, err := http.NewRequestWithContext(ctx, method, "http://"+address+path, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("X-Local-Token", token)
	req.Header.Set("Accept", "application/json")
	if len(payload) > 0 {
		req.Header.Set("Content-Type", "application/json")
	}
	client := &http.Client{Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("Firefox VPN local API request failed: %w", err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var detail struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(raw, &detail)
		if detail.Error == "" {
			detail.Error = fmt.Sprintf("HTTP %d", resp.StatusCode)
		}
		return nil, fmt.Errorf("Firefox VPN: %s", detail.Error)
	}
	return raw, nil
}

// contextWithTimeout is kept local so this Windows-only helper does not alter
// the shared context policy of the Xray host.
func firefoxAccountsAvailable() (bool, error) {
	raw, err := firefoxAPI("GET", "/api/accounts", nil)
	if err != nil {
		return false, err
	}
	var result struct {
		Accounts []struct {
			Enabled bool `json:"enabled"`
		} `json:"accounts"`
	}
	if err := json.Unmarshal(raw, &result); err != nil {
		return false, fmt.Errorf("read Firefox VPN accounts: %w", err)
	}
	for _, account := range result.Accounts {
		if account.Enabled {
			return true, nil
		}
	}
	return false, nil
}

func setFirefoxPower(on bool) error {
	payload, _ := json.Marshal(map[string]bool{"on": on})
	_, err := firefoxAPI("POST", "/api/power", payload)
	return err
}

func startFirefoxProxy(root string) error {
	if err := ensureFirefoxCore(root); err != nil {
		return err
	}
	if err := ensureFirefoxCoreSettings(); err != nil {
		return err
	}
	available, err := firefoxAccountsAvailable()
	if err != nil {
		return err
	}
	if !available {
		return errors.New("Add and enable a Mozilla account in Settings → Connection → Firefox VPN before connecting.")
	}
	if err := setFirefoxPower(true); err != nil {
		return err
	}

	deadline := time.Now().Add(12 * time.Second)
	for time.Now().Before(deadline) {
		conn, err := net.DialTimeout("tcp", firefoxProxy, 250*time.Millisecond)
		if err == nil {
			_ = conn.Close()
			return nil
		}
		time.Sleep(150 * time.Millisecond)
	}
	_ = setFirefoxPower(false)
	return errors.New("Firefox VPN did not open its local SOCKS5 listener on 127.0.0.1:10810.")
}

func stopFirefoxProxy() error {
	firefoxCore.mu.Lock()
	running := firefoxProcessRunning(firefoxCore.done) && firefoxCore.token != ""
	firefoxCore.mu.Unlock()
	if !running {
		return nil
	}
	return setFirefoxPower(false)
}

func stopFirefoxCore() {
	firefoxCore.startMu.Lock()
	defer firefoxCore.startMu.Unlock()

	_ = stopFirefoxProxy()
	firefoxCore.mu.Lock()
	stdin, done := firefoxCore.stdin, firefoxCore.done
	firefoxCore.mu.Unlock()
	if stdin == nil || done == nil {
		return
	}
	_ = stdin.Close()
	select {
	case <-done:
	case <-time.After(4 * time.Second):
		firefoxCore.mu.Lock()
		cmd := firefoxCore.cmd
		firefoxCore.mu.Unlock()
		if cmd != nil && cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		select {
		case <-done:
		case <-time.After(time.Second):
		}
	}
}

func ensureFirefoxCoreSettings() error {
	firefoxCore.configMu.Lock()
	defer firefoxCore.configMu.Unlock()
	firefoxCore.mu.Lock()
	if firefoxCore.configured {
		firefoxCore.mu.Unlock()
		return nil
	}
	firefoxCore.mu.Unlock()

	raw, err := firefoxAPI("GET", "/api/settings", nil)
	if err != nil {
		return err
	}
	var view map[string]any
	if err := json.Unmarshal(raw, &view); err != nil {
		return fmt.Errorf("parse Firefox VPN settings: %w", err)
	}
	cfg, ok := view["config"].(map[string]any)
	if !ok {
		return errors.New("NotDev proxy core returned no settings config")
	}

	accountsRaw, err := firefoxAPI("GET", "/api/accounts", nil)
	if err != nil {
		return err
	}
	var accountView struct {
		Accounts []struct {
			ID       string `json:"id"`
			Position int    `json:"position"`
			Enabled  bool   `json:"enabled"`
		} `json:"accounts"`
	}
	if err := json.Unmarshal(accountsRaw, &accountView); err != nil {
		return fmt.Errorf("parse Firefox VPN accounts: %w", err)
	}
	sort.Slice(accountView.Accounts, func(i, j int) bool {
		return accountView.Accounts[i].Position < accountView.Accounts[j].Position
	})
	order := make([]map[string]any, 0, len(accountView.Accounts))
	for _, account := range accountView.Accounts {
		order = append(order, map[string]any{"id": account.ID, "enabled": account.Enabled})
	}
	accounts, _ := cfg["accounts"].(map[string]any)
	if accounts == nil {
		accounts = map[string]any{}
		cfg["accounts"] = accounts
	}
	accounts["order"] = order

	proxy, _ := cfg["proxy"].(map[string]any)
	if proxy == nil {
		proxy = map[string]any{}
		cfg["proxy"] = proxy
	}
	proxy["listen"] = firefoxProxy
	proxy["username"] = ""
	proxy["password"] = ""
	country, _ := proxy["country"].(string)
	if strings.TrimSpace(country) == "" {
		proxy["country"] = "fastest"
	}

	dashboard, _ := cfg["dashboard"].(map[string]any)
	if dashboard == nil {
		dashboard = map[string]any{}
		cfg["dashboard"] = dashboard
	}
	dashboard["enabled"] = true
	address, _, addressErr := firefoxDashboardAddress()
	if addressErr != nil { return addressErr }
	dashboard["listen"] = address

	systemProxy, _ := cfg["system_proxy"].(map[string]any)
	if systemProxy == nil {
		systemProxy = map[string]any{}
		cfg["system_proxy"] = systemProxy
	}
	systemProxy["mode"] = "clear"

	routing, _ := cfg["routing"].(map[string]any)
	if routing == nil {
		routing = map[string]any{}
		cfg["routing"] = routing
	}
	routing["enabled"] = false

	network, _ := cfg["network"].(map[string]any)
	if network == nil {
		network = map[string]any{}
		cfg["network"] = network
	}
	// Migrate legacy URL query credentials into the dedicated DPAPI-protected field.
	if relay, ok := network["api_relay"].(string); ok && strings.TrimSpace(relay) != "" {
		if parsed, parseErr := url.Parse(strings.TrimSpace(relay)); parseErr == nil {
			query := parsed.Query()
			if legacySecret := query.Get("secret"); legacySecret != "" {
				if current, _ := network["api_relay_secret"].(string); strings.TrimSpace(current) == "" {
					network["api_relay_secret"] = legacySecret
				}
				parsed.RawQuery = ""
				network["api_relay"] = parsed.String()
			}
		}
	}
	network["shared_relay_enabled"] = false
	network["upstream_proxy_enabled"] = false
	network["upstream_proxy"] = ""
	network["upstream_proxy_username"] = ""
	network["upstream_proxy_password"] = ""

	body, err := json.Marshal(map[string]any{"config": cfg})
	if err != nil {
		return err
	}
	if _, err := firefoxAPI("PUT", "/api/settings", body); err != nil {
		return err
	}

	firefoxCore.mu.Lock()
	firefoxCore.configured = true
	firefoxCore.mu.Unlock()
	return nil
}

func handleFirefoxCommand(root string, action, rawPayload string) (string, error) {
	var earlyPayload map[string]any
	if strings.TrimSpace(rawPayload) != "" { _ = json.Unmarshal([]byte(rawPayload), &earlyPayload) }
	if action == "dashboardPort" {
		_, port, err := firefoxDashboardAddress(); if err != nil { return "", err }
		return string(mustJSON(map[string]any{"port": port})), nil
	}
	if action == "setDashboardPort" {
		value, _ := earlyPayload["port"].(float64); port := int(value)
		if port < 1024 || port > 65535 { return "", errors.New("dashboard port must be between 1024 and 65535") }
		_, currentPort, currentErr := firefoxDashboardAddress()
		if currentErr != nil { return "", currentErr }
		if port == currentPort { return string(mustJSON(map[string]any{"port": port})), nil }
		listener, err := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
		if err != nil { return "", fmt.Errorf("dashboard port %d is unavailable: %w", port, err) }; _ = listener.Close()
		stopFirefoxCore()
		dataDir, err := firefoxDataDirectory(); if err != nil { return "", err }
		if err := os.MkdirAll(dataDir, 0700); err != nil { return "", err }
		if err := os.WriteFile(filepath.Join(dataDir, firefoxDashboardPortFile), []byte(strconv.Itoa(port)), 0600); err != nil { return "", fmt.Errorf("save NotDev proxy dashboard port: %w", err) }
		return string(mustJSON(map[string]any{"port": port})), nil
	}
	if action == "testDns" {
		server, _ := earlyPayload["server"].(string); if err := testFirefoxDNS(server); err != nil { return "", err }
		return string(mustJSON(map[string]any{"ok": true})), nil
	}
	if err := ensureFirefoxCore(root); err != nil {
		return "", err
	}
	if err := ensureFirefoxCoreSettings(); err != nil {
		return "", err
	}

	var payload map[string]any
	if strings.TrimSpace(rawPayload) != "" {
		if err := json.Unmarshal([]byte(rawPayload), &payload); err != nil {
			return "", fmt.Errorf("invalid Firefox VPN request data: %w", err)
		}
	}
	jsonPayload := func() []byte {
		if payload == nil {
			return []byte("{}")
		}
		data, _ := json.Marshal(payload)
		return data
	}

	switch action {
	case "status":
		raw, err := firefoxAPI("GET", "/api/status", nil)
		return string(raw), err
	case "locations":
		raw, err := firefoxAPI("GET", "/api/locations", nil)
		return string(raw), err
	case "locationPings":
		raw, err := firefoxAPI("POST", "/api/locations/ping", []byte(`{"fresh":false}`))
		return string(raw), err
	case "accounts":
		raw, err := firefoxAPI("GET", "/api/accounts", nil)
		return string(raw), err
	case "activateAccount":
		id, _ := payload["id"].(string); if !firefoxAccountID.MatchString(id) { return "", errors.New("invalid Firefox VPN account id") }
		raw, err := firefoxAPI("POST", "/api/accounts/"+id+"/activate", []byte("{}")); return string(raw), err
	case "deleteAccount":
		id, _ := payload["id"].(string)
		if !firefoxAccountID.MatchString(id) { return "", errors.New("invalid Firefox VPN account id") }
		raw, err := firefoxAPI("DELETE", "/api/accounts/"+id, nil); return string(raw), err
	case "setAccountEnabled":
		id, _ := payload["id"].(string); enabled, _ := payload["enabled"].(bool)
		if !firefoxAccountID.MatchString(id) { return "", errors.New("invalid Firefox VPN account id") }
		raw, err := firefoxAPI("POST", "/api/accounts/"+id+"/enabled", mustJSON(map[string]bool{"enabled": enabled})); return string(raw), err
	case "refreshAccountQuota":
		id, _ := payload["id"].(string)
		if !firefoxAccountID.MatchString(id) { return "", errors.New("invalid Firefox VPN account id") }
		raw, err := firefoxAPI("POST", "/api/accounts/"+id+"/refresh", []byte("{}")); return string(raw), err
	case "moveAccount":
		id, _ := payload["id"].(string)
		direction, ok := payload["direction"].(float64)
		if !firefoxAccountID.MatchString(id) || !ok || (direction != -1 && direction != 1) { return "", errors.New("invalid Firefox VPN account move") }
		accountsRaw, err := firefoxAPI("GET", "/api/accounts", nil)
		if err != nil { return "", err }
		var accountView struct {
			Accounts []struct {
				ID string `json:"id"`
				Position int `json:"position"`
			} `json:"accounts"`
		}
		if err := json.Unmarshal(accountsRaw, &accountView); err != nil { return "", fmt.Errorf("parse Firefox VPN account order: %w", err) }
		sort.Slice(accountView.Accounts, func(i, j int) bool { return accountView.Accounts[i].Position < accountView.Accounts[j].Position })
		index := -1
		for i, account := range accountView.Accounts { if account.ID == id { index = i; break } }
		target := index + int(direction)
		if index < 0 { return "", errors.New("Firefox VPN account was not found") }
		if target < 0 || target >= len(accountView.Accounts) { return string(accountsRaw), nil }
		accountView.Accounts[index], accountView.Accounts[target] = accountView.Accounts[target], accountView.Accounts[index]
		ids := make([]string, 0, len(accountView.Accounts))
		for _, account := range accountView.Accounts { ids = append(ids, account.ID) }
		raw, err := firefoxAPI("POST", "/api/accounts/order", mustJSON(map[string]any{"ids": ids}))
		return string(raw), err
	case "settings":
		raw, err := firefoxAPI("GET", "/api/settings", nil)
		return string(raw), err
	case "saveSettings":
		if payload == nil {
			return "", errors.New("Firefox VPN settings are required")
		}
		settingsRaw, err := firefoxAPI("GET", "/api/settings", nil)
		if err != nil {
			return "", err
		}
		var view map[string]any
		if err := json.Unmarshal(settingsRaw, &view); err != nil {
			return "", err
		}
		cfg, _ := view["config"].(map[string]any)
		if cfg == nil {
			return "", errors.New("NotDev proxy core returned no settings config")
		}
		accountsRaw, err := firefoxAPI("GET", "/api/accounts", nil)
		if err != nil {
			return "", err
		}
		var accountView struct {
			Accounts []struct {
				ID       string `json:"id"`
				Position int    `json:"position"`
				Enabled  bool   `json:"enabled"`
			} `json:"accounts"`
		}
		if err := json.Unmarshal(accountsRaw, &accountView); err != nil {
			return "", fmt.Errorf("parse Firefox VPN accounts: %w", err)
		}
		sort.Slice(accountView.Accounts, func(i, j int) bool {
			return accountView.Accounts[i].Position < accountView.Accounts[j].Position
		})
		order := make([]map[string]any, 0, len(accountView.Accounts))
		for _, account := range accountView.Accounts {
			order = append(order, map[string]any{"id": account.ID, "enabled": account.Enabled})
		}
		accounts, _ := cfg["accounts"].(map[string]any)
		if accounts == nil {
			accounts = map[string]any{}
			cfg["accounts"] = accounts
		}
		accounts["order"] = order

		changed := false
		network, _ := cfg["network"].(map[string]any)
		if network == nil {
			network = map[string]any{}
			cfg["network"] = network
		}
		if relay, ok := payload["apiRelay"].(string); ok {
			relay = strings.TrimSpace(relay)
			if relay != "" {
				u, parseErr := url.Parse(relay)
				if parseErr != nil || u.Scheme != "https" || u.Host == "" || !strings.HasSuffix(strings.ToLower(u.Hostname()), ".workers.dev") || u.User != nil || u.Fragment != "" || u.RawQuery != "" || !firefoxRelayPath.MatchString(u.EscapedPath()) || (u.Port() != "" && u.Port() != "443") {
					return "", errors.New("Firefox VPN Worker URL must be HTTPS and include its generated /r/<16- or 64-character-path> route")
				}
				relay = "https://" + u.Host + u.EscapedPath()
			}
			network["api_relay"] = relay
			changed = true
		}
		if secret, ok := payload["apiRelaySecret"].(string); ok {
			secret = strings.TrimSpace(secret)
			if secret != "" && len(secret) < 32 {
				return "", errors.New("Worker secret must contain at least 32 characters")
			}
			network["api_relay_secret"] = secret
			changed = true
		}
		if enabled, ok := payload["apiRelayEnabled"].(bool); ok {
			relay, _ := network["api_relay"].(string)
			secret, _ := network["api_relay_secret"].(string)
			if enabled && (strings.TrimSpace(relay) == "" || len(strings.TrimSpace(secret)) < 32) {
				return "", errors.New("Enter the Worker root URL and a secret of at least 32 characters before enabling the relay")
			}
			network["api_relay_enabled"] = enabled
			changed = true
		}
		network["shared_relay_enabled"] = false
		network["upstream_proxy_enabled"] = false
		network["upstream_proxy"] = ""
		network["upstream_proxy_username"] = ""
		network["upstream_proxy_password"] = ""

		if rawServers, ok := payload["dnsServers"].([]any); ok {
			servers := make([]string, 0, len(rawServers))
			for _, raw := range rawServers {
				server, ok := raw.(string)
				if !ok || strings.TrimSpace(server) == "" || len(server) > 512 {
					return "", errors.New("Firefox VPN DNS servers must be non-empty strings no longer than 512 characters")
				}
				servers = append(servers, strings.TrimSpace(server))
			}
			dns, _ := cfg["dns"].(map[string]any)
			if dns == nil {
				dns = map[string]any{}
				cfg["dns"] = dns
			}
			dns["servers"] = servers
			changed = true
		}
		if helloSplit, ok := payload["helloSplit"].(string); ok {
			switch helloSplit { case "off", "auto", "sni", "first-byte", "record": default: return "", errors.New("invalid TLS fragment mode") }
			network["hello_split"] = helloSplit; changed = true
		}
		if fallback, ok := payload["dnsFallback"].(bool); ok {
			dns, _ := cfg["dns"].(map[string]any)
			if dns == nil {
				dns = map[string]any{}
				cfg["dns"] = dns
			}
			dns["fallback_to_system"] = fallback
			changed = true
		}
		if changed {
			if _, err := firefoxAPI("PUT", "/api/settings", mustJSON(map[string]any{"config": cfg})); err != nil {
				return "", err
			}
		}
		raw, err := firefoxAPI("GET", "/api/settings", nil)
		return string(raw), err
	case "setLocation":
		country, _ := payload["country"].(string)
		if country == "" {
			return "", errors.New("a country code or fastest is required")
		}
		raw, err := firefoxAPI("POST", "/api/location", mustJSON(map[string]string{"country": country}))
		return string(raw), err
	case "signInBrowser":
		raw, err := firefoxAPI("POST", "/api/signin/browser", jsonPayload())
		return string(raw), err
	case "signInBrowserProxyOpen":
		raw, err := firefoxAPI("POST", "/api/signin/browser/proxy", jsonPayload())
		return string(raw), err
	case "signInBrowserProxyClose":
		raw, err := firefoxAPI("DELETE", "/api/signin/browser/proxy", nil)
		return string(raw), err
	case "signInStart":
		raw, err := firefoxAPI("POST", "/api/signin", jsonPayload())
		return string(raw), err
	case "signInPoll", "signInAnswer", "signInCancel":
		id, _ := payload["id"].(string)
		if !firefoxSignInID.MatchString(id) {
			return "", errors.New("invalid Firefox VPN sign-in session")
		}
		switch action {
		case "signInPoll":
			raw, err := firefoxAPI("GET", "/api/signin/"+id, nil)
			return string(raw), err
		case "signInAnswer":
			value, _ := payload["value"].(string)
			raw, err := firefoxAPI("POST", "/api/signin/"+id, mustJSON(map[string]string{"value": value}))
			return string(raw), err
		default:
			raw, err := firefoxAPI("DELETE", "/api/signin/"+id, nil)
			return string(raw), err
		}
	case "connect":
		if err := startFirefoxProxy(root); err != nil {
			return "", err
		}
		raw, err := firefoxAPI("GET", "/api/status", nil)
		return string(raw), err
	case "disconnect":
		if err := stopFirefoxProxy(); err != nil {
			return "", err
		}
		raw, err := firefoxAPI("GET", "/api/status", nil)
		return string(raw), err
	default:
		return "", fmt.Errorf("unknown Firefox VPN action %q", action)
	}
}

func mustJSON(value any) []byte {
	data, _ := json.Marshal(value)
	return data
}
