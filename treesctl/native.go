package main

import (
	"bufio"
	"bytes"
	"context"
	cryptorand "crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"embed"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/apernet/quic-go"
	"treesctl/nativecc/bbr"
)

//go:embed sdk/proxycore-root.pem
var proxyCoreRootPEM embed.FS

const (
	nativeDeviceOS      = "windows"
	nativeDeviceArch    = "amd64"
	nativeSDKVersion    = "1.2.2"
	nativeProxyHTTPPort = 5002
	nativeProxyQUICPort = 4444
	nativeBrutalBW      = 20 * 1024 * 1024
)

type proxyCoreServer struct {
	IP       string
	HTTPPort int
	QUICPort int
}

type proxyServerAPIEntry struct {
	IP string `json:"ip"`
}

type proxyIPInfo struct {
	IPAddress       string          `json:"ip_address"`
	IPType          string          `json:"ip_type"`
	VPNStatus       bool            `json:"vpn_status"`
	GeolocationInfo geolocationInfo `json:"geolocation"`
	CarrierInfo     carrierInfo     `json:"carrier"`
}

type clientIPRequest struct {
	IPAddress string `json:"ip_address"`
}

type geolocationInfo struct {
	CountryCode string  `json:"country_code"`
	CountryName string  `json:"country_name"`
	RegionName  string  `json:"region_name"`
	CityName    string  `json:"city_name"`
	Latitude    float64 `json:"latitude"`
	Longitude   float64 `json:"longitude"`
	TimeZone    string  `json:"time_zone"`
}

type carrierInfo struct {
	ASN         string `json:"asn"`
	ISP         string `json:"isp"`
	Domain      string `json:"domain"`
	MCC         string `json:"mcc"`
	MNC         string `json:"mnc"`
	MobileBrand string `json:"mobile_brand"`
}

type nativeDeviceInfo struct {
	OS   string `json:"os"`
	Arch string `json:"arch"`
}

type nativeLocalProxies struct {
	HTTP4  string
	SOCKS5 string
}

type clientInfoRequest struct {
	RequestInfo json.RawMessage `json:"request_info"`
	Timestamp   json.RawMessage `json:"timestamp"`
}

type clientAckMessage struct {
	Ack               bool            `json:"ack"`
	ErrorCode         int             `json:"error_code"`
	ErrorMsg          string          `json:"error_msg"`
	Timestamp         json.RawMessage `json:"timestamp"`
	Token             string          `json:"token"`
	CongestionControl string          `json:"congestion_control"`
	BrutalBandwidth   int             `json:"brutal_bandwidth"`
}

type nativeStreamAck struct {
	StreamType string `json:"stream_type"`
	Ack        bool   `json:"ack"`
	Error      string `json:"error,omitempty"`
}

type nativePingMessage struct {
	ID                string           `json:"id"`
	IP                string           `json:"ip"`
	IPType            string           `json:"ip_type"`
	VPNStatus         bool             `json:"vpn_status"`
	Location          geolocationInfo  `json:"location"`
	Speed             float64          `json:"speed"`
	ProxyLatency      int64            `json:"proxy_latency"`
	Carrier           carrierInfo      `json:"carrier"`
	Hostname          string           `json:"hostname"`
	Org               string           `json:"org"`
	Username          string           `json:"username"`
	HTTP4Proxy        string           `json:"http4proxy"`
	SOCKS5Proxy       string           `json:"socks5proxy"`
	Timestamp         time.Time        `json:"-"`
	Version           string           `json:"version"`
	HardwareID        string           `json:"hardware_id"`
	SourceApp         string           `json:"source_app"`
	AppVersion        string           `json:"app_version"`
	ServerListCount   int              `json:"server_list_count"`
	DeviceInfo        nativeDeviceInfo `json:"device_info"`
	CongestionControl string           `json:"congestion_control,omitempty"`
	BrutalBandwidth   int              `json:"brutal_bandwidth,omitempty"`
}

type quicStreamTypeMessage struct {
	StreamType     string `json:"stream_type"`
	Target         string `json:"target"`
	Port           int    `json:"port"`
	ConnectRequest string `json:"connect_request,omitempty"`
}

type serializableRequest struct {
	Method string      `json:"method,omitempty"`
	URL    string      `json:"url,omitempty"`
	Header http.Header `json:"headers,omitempty"`
	Body   []byte      `json:"body,omitempty"`
}

type serializableResponse struct {
	StatusCode    int         `json:"StatusCode"`
	Header        http.Header `json:"headers,omitempty"`
	ContentLength int64       `json:"ContentLength"`
	Body          []byte      `json:"body,omitempty"`
}

func getProxyCoreServers(ctx context.Context, api *API, sdkToken string) ([]proxyCoreServer, error) {
	endpoint := strings.TrimRight(api.base, "/") + "/proxy-ips/"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+sdkToken)
	req.Header.Set("User-Agent", "treesctl/"+appVersion)
	resp, err := api.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode >= 300 {
		return nil, &httpError{Status: resp.StatusCode, Body: strings.TrimSpace(string(data))}
	}
	var entries []proxyServerAPIEntry
	if err := json.Unmarshal(data, &entries); err != nil {
		return nil, fmt.Errorf("decode proxy server list: %w", err)
	}
	servers := make([]proxyCoreServer, 0, len(entries))
	for _, entry := range entries {
		if entry.IP == "" {
			continue
		}
		servers = append(servers, proxyCoreServer{IP: entry.IP, HTTPPort: nativeProxyHTTPPort, QUICPort: nativeProxyQUICPort})
	}
	if len(servers) == 0 {
		return nil, errors.New("proxy server list was empty")
	}
	return servers, nil
}

func getProxyIPInfo(ctx context.Context, api *API, sdkToken string) (proxyIPInfo, error) {
	var info proxyIPInfo
	clientIP, err := discoverNativePublicIP(ctx, api.http)
	if err != nil {
		return info, err
	}
	body, err := json.Marshal(clientIPRequest{IPAddress: clientIP})
	if err != nil {
		return info, err
	}
	endpoint := strings.TrimRight(api.base, "/") + "/ip-address/"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return info, err
	}
	req.Header.Set("Authorization", "Bearer "+sdkToken)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "treesctl/"+appVersion)
	resp, err := api.http.Do(req)
	if err != nil {
		return info, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return info, err
	}
	if resp.StatusCode >= 300 {
		return info, &httpError{Status: resp.StatusCode, Body: strings.TrimSpace(string(data))}
	}
	if err := json.Unmarshal(data, &info); err != nil {
		return info, err
	}
	if info.IPAddress == "" {
		info.IPAddress = clientIP
	}
	return info, nil
}

func discoverNativePublicIP(ctx context.Context, client *http.Client) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://icanhazip.com", nil)
	if err != nil {
		return "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("discover public IP: %w", err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 128))
	if err != nil {
		return "", err
	}
	if resp.StatusCode >= 300 {
		return "", fmt.Errorf("discover public IP: HTTP %d", resp.StatusCode)
	}
	ip := strings.TrimSpace(string(data))
	if net.ParseIP(ip) == nil {
		return "", fmt.Errorf("public IP service returned invalid address %q", ip)
	}
	return ip, nil
}

func proxyCoreTLSConfig() (*tls.Config, error) {
	pem, err := proxyCoreRootPEM.ReadFile("sdk/proxycore-root.pem")
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(pem) {
		return nil, errors.New("could not load embedded ProxyCore root CA")
	}
	return &tls.Config{
		RootCAs:    roots,
		ServerName: "sdk-server",
		NextProtos: []string{"sdk-server"},
		MinVersion: tls.VersionTLS13,
	}, nil
}

func makeNativePing(st *State, servers int, info proxyIPInfo, proxies nativeLocalProxies) nativePingMessage {
	hostname := st.DeviceName
	if runtimeHostname, err := os.Hostname(); err == nil && runtimeHostname != "" {
		hostname = runtimeHostname
	}
	return nativePingMessage{
		IP:                info.IPAddress,
		IPType:            info.IPType,
		VPNStatus:         info.VPNStatus,
		Location:          info.GeolocationInfo,
		Carrier:           info.CarrierInfo,
		Hostname:          hostname,
		Org:               "",
		Username:          st.Email + "_" + st.DeviceID,
		HTTP4Proxy:        proxies.HTTP4,
		SOCKS5Proxy:       proxies.SOCKS5,
		Timestamp:         time.Now().UTC(),
		Version:           nativeSDKVersion,
		HardwareID:        st.DeviceID,
		SourceApp:         "trees",
		AppVersion:        appVersion,
		ServerListCount:   servers,
		DeviceInfo:        nativeDeviceInfo{OS: nativeDeviceOS, Arch: nativeDeviceArch},
		CongestionControl: "brutal",
		BrutalBandwidth:   nativeBrutalBW,
	}
}

func nativePingID() (string, error) {
	var id [16]byte
	if _, err := cryptorand.Read(id[:]); err != nil {
		return "", err
	}
	id[6] = (id[6] & 0x0f) | 0x40
	id[8] = (id[8] & 0x3f) | 0x80
	encoded := hex.EncodeToString(id[:])
	return encoded[:8] + "-" + encoded[8:12] + "-" + encoded[12:16] + "-" + encoded[16:20] + "-" + encoded[20:], nil
}

func randomProxyCredential() (string, error) {
	var value [5]byte
	if _, err := cryptorand.Read(value[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(value[:]), nil
}

func startNativeLocalProxies(ctx context.Context) (nativeLocalProxies, error) {
	user, err := randomProxyCredential()
	if err != nil {
		return nativeLocalProxies{}, err
	}
	password, err := randomProxyCredential()
	if err != nil {
		return nativeLocalProxies{}, err
	}
	httpListener, err := net.Listen("tcp", "127.0.0.1:1025")
	if err != nil {
		return nativeLocalProxies{}, fmt.Errorf("listen for local HTTP proxy: %w", err)
	}
	socksListener, err := net.Listen("tcp", "127.0.0.1:1026")
	if err != nil {
		httpListener.Close()
		return nativeLocalProxies{}, fmt.Errorf("listen for local SOCKS5 proxy: %w", err)
	}
	httpServer := &http.Server{Handler: nativeHTTPProxyHandler(user, password)}
	go func() { _ = httpServer.Serve(httpListener) }()
	go serveNativeSOCKS5(ctx, socksListener, user, password)
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = httpServer.Shutdown(shutdownCtx)
		_ = socksListener.Close()
	}()
	return nativeLocalProxies{
		HTTP4:  fmt.Sprintf("http://%s:%s@localhost:1025", user, password),
		SOCKS5: fmt.Sprintf("socks5://%s:%s@localhost:1026", user, password),
	}, nil
}

func nativeHTTPProxyHandler(user, password string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		want := "Basic " + base64.StdEncoding.EncodeToString([]byte(user+":"+password))
		if r.Header.Get("Proxy-Authorization") != want {
			w.Header().Set("Proxy-Authenticate", "Basic realm=\"trees\"")
			http.Error(w, "proxy authentication required", http.StatusProxyAuthRequired)
			return
		}
		r.Header.Del("Proxy-Authorization")
		if r.Method == http.MethodConnect {
			target, err := (&net.Dialer{Timeout: 15 * time.Second}).DialContext(r.Context(), "tcp", r.Host)
			if err != nil {
				http.Error(w, "upstream connection failed", http.StatusBadGateway)
				return
			}
			hijacker, ok := w.(http.Hijacker)
			if !ok {
				target.Close()
				http.Error(w, "CONNECT is unsupported", http.StatusInternalServerError)
				return
			}
			client, rw, err := hijacker.Hijack()
			if err != nil {
				target.Close()
				return
			}
			_, _ = rw.WriteString("HTTP/1.1 200 Connection Established\r\n\r\n")
			_ = rw.Flush()
			go proxyCopy(target, client)
			go proxyCopy(client, target)
			return
		}
		if r.URL.Scheme == "" || r.URL.Host == "" {
			http.Error(w, "absolute proxy URL required", http.StatusBadRequest)
			return
		}
		r.RequestURI = ""
		resp, err := http.DefaultTransport.RoundTrip(r)
		if err != nil {
			http.Error(w, "upstream request failed", http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		for key, values := range resp.Header {
			for _, value := range values {
				w.Header().Add(key, value)
			}
		}
		w.WriteHeader(resp.StatusCode)
		_, _ = io.Copy(w, resp.Body)
	})
}

func proxyCopy(dst net.Conn, src net.Conn) {
	_, _ = io.Copy(dst, src)
	_ = dst.Close()
}

func serveNativeSOCKS5(ctx context.Context, listener net.Listener, user, password string) {
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		go handleNativeSOCKS5(ctx, conn, user, password)
	}
}

func handleNativeSOCKS5(ctx context.Context, conn net.Conn, user, password string) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(30 * time.Second))
	r := bufio.NewReader(conn)
	var greeting [2]byte
	if _, err := io.ReadFull(r, greeting[:]); err != nil || greeting[0] != 5 || greeting[1] == 0 {
		return
	}
	methods := make([]byte, int(greeting[1]))
	if _, err := io.ReadFull(r, methods); err != nil {
		return
	}
	methodOK := false
	for _, method := range methods {
		if method == 2 {
			methodOK = true
		}
	}
	if !methodOK {
		_, _ = conn.Write([]byte{5, 0xff})
		return
	}
	if _, err := conn.Write([]byte{5, 2}); err != nil {
		return
	}
	var authHead [2]byte
	if _, err := io.ReadFull(r, authHead[:]); err != nil || authHead[0] != 1 {
		return
	}
	userBuf := make([]byte, int(authHead[1]))
	if _, err := io.ReadFull(r, userBuf); err != nil {
		return
	}
	var passLen [1]byte
	if _, err := io.ReadFull(r, passLen[:]); err != nil {
		return
	}
	passBuf := make([]byte, int(passLen[0]))
	if _, err := io.ReadFull(r, passBuf); err != nil {
		return
	}
	if string(userBuf) != user || string(passBuf) != password {
		_, _ = conn.Write([]byte{1, 1})
		return
	}
	if _, err := conn.Write([]byte{1, 0}); err != nil {
		return
	}
	var request [4]byte
	if _, err := io.ReadFull(r, request[:]); err != nil || request[0] != 5 || request[1] != 1 {
		return
	}
	var host string
	switch request[3] {
	case 1:
		var ip [4]byte
		if _, err := io.ReadFull(r, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	case 3:
		var n [1]byte
		if _, err := io.ReadFull(r, n[:]); err != nil {
			return
		}
		name := make([]byte, int(n[0]))
		if _, err := io.ReadFull(r, name); err != nil {
			return
		}
		host = string(name)
	case 4:
		var ip [16]byte
		if _, err := io.ReadFull(r, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	default:
		return
	}
	var port [2]byte
	if _, err := io.ReadFull(r, port[:]); err != nil {
		return
	}
	target, err := (&net.Dialer{Timeout: 15 * time.Second}).DialContext(ctx, "tcp", net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(port[:])))))
	if err != nil {
		_, _ = conn.Write([]byte{5, 5, 0, 1, 0, 0, 0, 0, 0, 0})
		return
	}
	defer target.Close()
	_ = conn.SetDeadline(time.Time{})
	if _, err := conn.Write([]byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}
	done := make(chan struct{}, 2)
	go func() { proxyCopy(target, conn); done <- struct{}{} }()
	go func() { proxyCopy(conn, target); done <- struct{}{} }()
	<-done
}

func completeNativeHandshake(ctx context.Context, conn *quic.Conn, ping nativePingMessage) (clientAckMessage, error) {
	var ack clientAckMessage
	streamCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	stream, err := conn.AcceptStream(streamCtx)
	if err != nil {
		return ack, fmt.Errorf("waiting for client-info stream: %w", err)
	}
	defer stream.Close()
	_ = stream.SetDeadline(time.Now().Add(20 * time.Second))
	var request clientInfoRequest
	if err := json.NewDecoder(stream).Decode(&request); err != nil {
		return ack, fmt.Errorf("decode client-info request: %w", err)
	}
	if len(request.RequestInfo) == 0 || bytes.Equal(request.RequestInfo, []byte("null")) {
		return ack, errors.New("client-info request had no request_info")
	}
	data, err := json.Marshal(ping)
	if err != nil {
		return ack, fmt.Errorf("encode client-info response: %w", err)
	}
	if _, err := stream.Write(data); err != nil {
		return ack, fmt.Errorf("write client-info response: %w", err)
	}
	if err := json.NewDecoder(stream).Decode(&ack); err != nil {
		return ack, fmt.Errorf("decode client ack: %w", err)
	}
	if !ack.Ack {
		return ack, fmt.Errorf("server rejected client info (%d): %s", ack.ErrorCode, ack.ErrorMsg)
	}
	return ack, nil
}

func writeNativePing(w io.Writer, ping nativePingMessage) error {
	data, err := json.Marshal(ping)
	if err != nil {
		return fmt.Errorf("encode ping: %w", err)
	}
	_, err = w.Write(data)
	if err != nil {
		return fmt.Errorf("write ping: %w", err)
	}
	logf("sent relay ping response (%d bytes)", len(data))
	return nil
}

func connectNativeServer(ctx context.Context, server proxyCoreServer, ping nativePingMessage, connected chan<- string) error {
	tlsConfig, err := proxyCoreTLSConfig()
	if err != nil {
		return err
	}
	addr := net.JoinHostPort(server.IP, fmt.Sprint(server.QUICPort))
	conn, err := quic.DialAddr(ctx, addr, tlsConfig, &quic.Config{
		HandshakeIdleTimeout: 20 * time.Second,
		MaxIdleTimeout:       45 * time.Second,
		EnableDatagrams:      true,
	})
	if err != nil {
		return fmt.Errorf("QUIC dial %s: %w", addr, err)
	}
	defer conn.CloseWithError(0, "treesctl stopped")
	ack, err := completeNativeHandshake(ctx, conn, ping)
	if err != nil {
		return err
	}
	if strings.EqualFold(strings.TrimSpace(ack.CongestionControl), "bbr") {
		conn.SetCongestionControl(bbr.NewBbrSender(
			bbr.DefaultClock{},
			bbr.GetInitialPacketSize(conn.RemoteAddr()),
			bbr.ProfileStandard,
		))
		logf("applied relay congestion control %s", ack.CongestionControl)
	}
	logf("ProxyCore connected to %s (congestion=%s)", server.IP, ack.CongestionControl)
	select {
	case connected <- server.IP:
	default:
	}
	return serveNativeConnection(ctx, conn, ping)
}

func serveNativeConnection(ctx context.Context, conn *quic.Conn, ping nativePingMessage) error {
	streamErrors := make(chan error, 1)
	var streamWG sync.WaitGroup
	defer streamWG.Wait()
	for {
		select {
		case <-ctx.Done():
			return nil
		case err := <-streamErrors:
			return err
		case <-conn.Context().Done():
			if cause := context.Cause(conn.Context()); cause != nil {
				return cause
			}
			return conn.Context().Err()
		default:
		}
		acceptCtx, cancel := context.WithTimeout(ctx, 250*time.Millisecond)
		stream, err := conn.AcceptStream(acceptCtx)
		cancel()
		if err != nil {
			if ctx.Err() != nil || conn.Context().Err() != nil {
				continue
			}
			if errors.Is(err, context.DeadlineExceeded) {
				continue
			}
			return fmt.Errorf("accept ProxyCore stream: %w", err)
		}
		streamWG.Add(1)
		go func() {
			defer streamWG.Done()
			if err := handleNativeStream(ctx, conn, stream, ping); err != nil {
				select {
				case streamErrors <- err:
				default:
				}
			}
		}()
	}
}

func handleNativeStream(ctx context.Context, conn *quic.Conn, stream *quic.Stream, ping nativePingMessage) error {
	defer stream.Close()
	_ = stream.SetDeadline(time.Now().Add(15 * time.Second))
	var msg quicStreamTypeMessage
	if err := json.NewDecoder(stream).Decode(&msg); err != nil {
		return fmt.Errorf("decode stream type: %w", err)
	}
	logf("received relay stream type %q", msg.StreamType)
	_ = stream.SetDeadline(time.Time{})
	if msg.StreamType == "ping" {
		err := writeNativePing(stream, ping)
		stream.CancelRead(0)
		return err
	}
	switch msg.StreamType {
	case "http":
		return handleNativeHTTP(ctx, stream, msg)
	case "socks5_tunnel":
		return handleNativeSOCKS5Tunnel(ctx, stream, msg)
	case "https", "http_tunnel", "socks5":
		return handleNativeTCPTunnel(ctx, stream, msg)
	case "udp", "udp_tunnel":
		return handleNativeUDPTunnel(ctx, stream, msg)
	default:
		ack := nativeStreamAck{StreamType: msg.StreamType, Error: "native stream handler is not implemented"}
		if err := json.NewEncoder(stream).Encode(ack); err != nil {
			return fmt.Errorf("reject %s stream: %w", msg.StreamType, err)
		}
		logf("rejected unported ProxyCore stream type %q", msg.StreamType)
		return nil
	}
}

func handleNativeUDPTunnel(ctx context.Context, stream *quic.Stream, msg quicStreamTypeMessage) error {
	if msg.Target == "" || msg.Port < 1 || msg.Port > 65535 {
		return json.NewEncoder(stream).Encode(nativeStreamAck{StreamType: msg.StreamType, Error: "invalid UDP target"})
	}
	addr, err := net.ResolveUDPAddr("udp", net.JoinHostPort(msg.Target, strconv.Itoa(msg.Port)))
	if err != nil {
		return json.NewEncoder(stream).Encode(nativeStreamAck{StreamType: msg.StreamType, Error: err.Error()})
	}
	conn, err := net.DialUDP("udp", nil, addr)
	if err != nil {
		return json.NewEncoder(stream).Encode(nativeStreamAck{StreamType: msg.StreamType, Error: err.Error()})
	}
	defer conn.Close()
	if err := json.NewEncoder(stream).Encode(nativeStreamAck{StreamType: msg.StreamType, Ack: true}); err != nil {
		return fmt.Errorf("ack UDP tunnel: %w", err)
	}
	copyDone := make(chan error, 2)
	go func() {
		for {
			packet, err := readNativeUDPFrame(stream)
			if err != nil {
				copyDone <- err
				return
			}
			if _, err := conn.Write(packet); err != nil {
				copyDone <- err
				return
			}
		}
	}()
	go func() {
		buf := make([]byte, 9000)
		for {
			n, err := conn.Read(buf)
			if err != nil {
				copyDone <- err
				return
			}
			if err := writeNativeUDPFrame(stream, buf[:n]); err != nil {
				copyDone <- err
				return
			}
		}
	}()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case err := <-copyDone:
		return err
	}
}

func readNativeUDPFrame(r io.Reader) ([]byte, error) {
	var length [2]byte
	if _, err := io.ReadFull(r, length[:]); err != nil {
		return nil, err
	}
	n := int(binary.BigEndian.Uint16(length[:]))
	if n > 9000 {
		return nil, fmt.Errorf("UDP frame too large: %d", n)
	}
	packet := make([]byte, n)
	if _, err := io.ReadFull(r, packet); err != nil {
		return nil, err
	}
	return packet, nil
}

func writeNativeUDPFrame(w io.Writer, packet []byte) error {
	if len(packet) > 9000 {
		return fmt.Errorf("UDP frame too large: %d", len(packet))
	}
	var length [2]byte
	binary.BigEndian.PutUint16(length[:], uint16(len(packet)))
	if _, err := w.Write(length[:]); err != nil {
		return err
	}
	_, err := w.Write(packet)
	return err
}

func handleNativeHTTP(ctx context.Context, stream *quic.Stream, msg quicStreamTypeMessage) error {
	ack := nativeStreamAck{StreamType: msg.StreamType, Ack: true}
	if err := json.NewEncoder(stream).Encode(ack); err != nil {
		return fmt.Errorf("ack HTTP stream: %w", err)
	}
	var wireReq serializableRequest
	if err := json.NewDecoder(stream).Decode(&wireReq); err != nil {
		return fmt.Errorf("decode HTTP request: %w", err)
	}
	if wireReq.Method == "" {
		wireReq.Method = http.MethodGet
	}
	if wireReq.URL == "" {
		wireReq.URL = msg.ConnectRequest
	}
	req, err := http.NewRequestWithContext(ctx, wireReq.Method, wireReq.URL, bytes.NewReader(wireReq.Body))
	if err != nil {
		return writeNativeHTTPError(stream, err)
	}
	req.Header = wireReq.Header
	client := &http.Client{Timeout: 90 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return writeNativeHTTPError(stream, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64<<20))
	if err != nil {
		return writeNativeHTTPError(stream, err)
	}
	response := serializableResponse{StatusCode: resp.StatusCode, Header: resp.Header, ContentLength: resp.ContentLength, Body: body}
	if err := json.NewEncoder(stream).Encode(response); err != nil {
		return fmt.Errorf("encode HTTP response: %w", err)
	}
	return nil
}

func writeNativeHTTPError(stream *quic.Stream, err error) error {
	response := serializableResponse{
		StatusCode: http.StatusBadGateway,
		Header:     http.Header{"Content-Type": []string{"text/plain; charset=utf-8"}},
		Body:       []byte(err.Error()),
	}
	return json.NewEncoder(stream).Encode(response)
}

func socks5ReplyCode(err error) byte {
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return 0x06 // TTL expired / timeout
	}
	msg := strings.ToLower(err.Error())
	switch {
	case strings.Contains(msg, "refused"):
		return 0x05 // connection refused
	case strings.Contains(msg, "network is unreachable"):
		return 0x03 // network unreachable
	case strings.Contains(msg, "no such host"), strings.Contains(msg, "unreachable"):
		return 0x04 // host unreachable
	default:
		return 0x01 // general SOCKS server failure
	}
}

func handleNativeSOCKS5Tunnel(ctx context.Context, stream *quic.Stream, msg quicStreamTypeMessage) error {
	if msg.Target == "" || msg.Port < 1 || msg.Port > 65535 {
		_, _ = stream.Write([]byte{0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return nil
	}
	dialer := net.Dialer{Timeout: 15 * time.Second}
	target, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(msg.Target, strconv.Itoa(msg.Port)))
	if err != nil {
		_, _ = stream.Write([]byte{0x05, socks5ReplyCode(err), 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return nil
	}
	defer target.Close()
	if _, err := stream.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return fmt.Errorf("ack SOCKS5 tunnel: %w", err)
	}
	copyDone := make(chan error, 2)
	go func() { _, err := io.Copy(target, stream); copyDone <- err }()
	go func() { _, err := io.Copy(stream, target); copyDone <- err }()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-copyDone:
		return nil
	}
}

func handleNativeTCPTunnel(ctx context.Context, stream *quic.Stream, msg quicStreamTypeMessage) error {
	if msg.Target == "" || msg.Port < 1 || msg.Port > 65535 {
		ack := nativeStreamAck{StreamType: msg.StreamType, Error: "invalid tunnel target"}
		return json.NewEncoder(stream).Encode(ack)
	}
	dialer := net.Dialer{Timeout: 15 * time.Second}
	target, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(msg.Target, strconv.Itoa(msg.Port)))
	if err != nil {
		ack := nativeStreamAck{StreamType: msg.StreamType, Error: err.Error()}
		return json.NewEncoder(stream).Encode(ack)
	}
	defer target.Close()
	if err := json.NewEncoder(stream).Encode(nativeStreamAck{StreamType: msg.StreamType, Ack: true}); err != nil {
		return fmt.Errorf("ack TCP tunnel: %w", err)
	}
	copyDone := make(chan error, 2)
	go func() { _, err := io.Copy(target, stream); copyDone <- err }()
	go func() { _, err := io.Copy(stream, target); copyDone <- err }()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-copyDone:
		return nil
	}
}

func runNativeOnce(ctx context.Context, api *API, st *State, proxies nativeLocalProxies) error {
	if err := api.refreshIfNeeded(); err != nil {
		return err
	}
	sdkToken, err := ensureSdkToken(api, st)
	if err != nil {
		return err
	}
	servers, err := getProxyCoreServers(ctx, api, sdkToken)
	if err != nil {
		return err
	}
	serverCount := len(servers)
	info, err := getProxyIPInfo(ctx, api, sdkToken)
	if err != nil {
		return fmt.Errorf("get client IP metadata: %w", err)
	}
	ping := makeNativePing(st, serverCount, info, proxies)
	connected := make(chan string, len(servers))
	results := make(chan error, len(servers))
	for _, server := range servers {
		server := server
		serverPing := ping
		serverPing.ID, err = nativePingID()
		if err != nil {
			return fmt.Errorf("create relay ping ID: %w", err)
		}
		go func() { results <- connectNativeServer(ctx, server, serverPing, connected) }()
	}
	var hbCancel context.CancelFunc
	remaining := len(servers)
	var firstErr error
	for remaining > 0 {
		select {
		case <-ctx.Done():
			if hbCancel != nil {
				hbCancel()
			}
			api.setStatus("disconnected")
			return nil
		case ip := <-connected:
			if hbCancel == nil {
				logf("native client connected to ProxyCore (%s)", ip)
				api.setStatus("active")
				hbCtx, cancel := context.WithCancel(ctx)
				hbCancel = cancel
				go nativeHeartbeat(hbCtx, api)
			}
		case err := <-results:
			remaining--
			if err != nil {
				logf("native ProxyCore session ended: %v", err)
				if firstErr == nil {
					firstErr = err
				}
			}
		}
	}
	if hbCancel != nil {
		hbCancel()
	}
	api.setStatus("disconnected")
	if firstErr == nil {
		firstErr = errors.New("all ProxyCore sessions ended")
	}
	return firstErr
}

func nativeHeartbeat(ctx context.Context, api *API) {
	for {
		j := time.Duration(float64(heartbeatJit) * (2*randomFloat64() - 1))
		select {
		case <-ctx.Done():
			return
		case <-time.After(heartbeatBase + j):
			api.setStatus("active")
		}
	}
}

func randomFloat64() float64 {
	return rand.Float64()
}

func cmdRunNative(args []string) error {
	st, err := loadState()
	if err != nil {
		return err
	}
	if st.Email == "" {
		return errors.New("this node has no saved account login; run `treesctl login` with this node's /data volume first")
	}
	if err := cmdRegister(nil); err != nil {
		return err
	}
	st, _ = loadState()
	api := newAPI(st)
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()
	proxies, err := startNativeLocalProxies(ctx)
	if err != nil {
		return fmt.Errorf("start SDK-compatible local proxies: %w", err)
	}
	attempt := 0
	for ctx.Err() == nil {
		attempt++
		err := runNativeOnce(ctx, api, st, proxies)
		if ctx.Err() != nil {
			break
		}
		if err != nil {
			logf("native run failed: %v", err)
		}
		api.setStatus("disconnected")
		idx := attempt
		if idx >= len(retryLadder) {
			idx = len(retryLadder) - 1
		}
		d := retryLadder[idx]
		logf("retrying native client in %s", d)
		select {
		case <-time.After(d):
		case <-ctx.Done():
		}
	}
	api.setStatus("disconnected")
	return nil
}
