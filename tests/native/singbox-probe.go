// Optional isolated native integration probe. Build with the Go standard library.
// Only loopback destinations are probed; no system service is touched.
package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

type obj = map[string]any

func must(err error) {
	if err != nil {
		panic(err)
	}
}
func readJSON(path string) obj {
	b, e := os.ReadFile(path)
	must(e)
	var v obj
	must(json.Unmarshal(b, &v))
	return v
}
func writeJSON(path string, v any) {
	b, e := json.Marshal(v)
	must(e)
	must(os.WriteFile(path, b, 0600))
}

// Only the server's routing decisions for the current request are evidence.
// Keep logs private: native errors can contain details of the test config.
type process struct {
	cmd  *exec.Cmd
	done chan struct{}
	mu   sync.Mutex
	log  bytes.Buffer
}

func (p *process) Write(b []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.log.Write(b)
}

func (p *process) logs(reset bool) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	if reset {
		p.log.Reset()
		return ""
	}
	return p.log.String()
}

func start(ctx context.Context, bin string, args ...string) *process {
	p := &process{cmd: exec.CommandContext(ctx, bin, args...), done: make(chan struct{})}
	p.cmd.Stdout, p.cmd.Stderr = p, p
	must(p.cmd.Start())
	go func() { _ = p.cmd.Wait(); close(p.done) }()
	return p
}

func (p *process) check() {
	select {
	case <-p.done:
		panic(fmt.Sprintf("sing-box pid %d exited unexpectedly (status %d)", p.cmd.Process.Pid, p.cmd.ProcessState.ExitCode()))
	default:
	}
}

func (p *process) stop() {
	_ = p.cmd.Process.Kill()
	<-p.done
}

func (p *process) waitTCP(addr string) {
	for i := 0; i < 150; i++ {
		p.check()
		// A successful dial alone could be an unrelated listener on the same port.
		if strings.Contains(p.logs(false), "sing-box started") {
			if c, err := net.DialTimeout("tcp", addr, 50*time.Millisecond); err == nil {
				c.Close()
				p.check()
				return
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	panic("sing-box startup timeout: " + addr)
}

const socksAddr = "127.0.0.1:29103"

func preflight(ip string) {
	// Shadowsocks serves both transports; Reality and the SOCKS control port use TCP.
	for _, addr := range []string{net.JoinHostPort(ip, "29101"), net.JoinHostPort(ip, "29102"), socksAddr} {
		l, err := net.Listen("tcp", addr)
		must(err)
		l.Close()
	}
	u, err := net.ListenPacket("udp", net.JoinHostPort(ip, "29101"))
	must(err)
	u.Close()
}

func address(host string, port int) []byte {
	ip := net.ParseIP(host)
	var result []byte
	if ip == nil {
		result = append([]byte{3, byte(len(host))}, []byte(host)...)
	} else if v4 := ip.To4(); v4 != nil {
		result = append([]byte{1}, v4...)
	} else {
		result = append([]byte{4}, ip.To16()...)
	}
	return append(result, byte(port>>8), byte(port))
}
func socksHost(addr string, command byte, host string, port int) (net.Conn, string) {
	c, e := net.DialTimeout("tcp", addr, time.Second)
	must(e)
	defer func() {
		if r := recover(); r != nil {
			c.Close()
			panic(r)
		}
	}()
	must(c.SetDeadline(time.Now().Add(5 * time.Second)))
	_, e = c.Write([]byte{5, 1, 0})
	must(e)
	b := make([]byte, 2)
	_, e = io.ReadFull(c, b)
	must(e)
	if !bytes.Equal(b, []byte{5, 0}) {
		panic("SOCKS authentication")
	}
	request := append([]byte{5, command, 0}, address(host, port)...)
	_, e = c.Write(request)
	must(e)
	b = make([]byte, 4)
	_, e = io.ReadFull(c, b)
	must(e)
	if b[0] != 5 || b[1] != 0 || b[2] != 0 || (b[3] != 1 && b[3] != 4) {
		panic(fmt.Sprintf("SOCKS reply: %v", b))
	}
	n := 16
	if b[3] == 1 {
		n = 4
	}
	tail := make([]byte, n+2)
	_, e = io.ReadFull(c, tail)
	must(e)
	if command == 3 {
		ip, port := net.IP(tail[:n]), binary.BigEndian.Uint16(tail[n:])
		if !ip.IsLoopback() || port == 0 {
			panic("invalid SOCKS UDP relay")
		}
		return c, net.JoinHostPort(ip.String(), fmt.Sprint(port))
	}
	return c, ""
}

// Negotiation failures and malformed replies must fail even a negative case.
// Only a closed stream or missing UDP reply can be paired with a server decision.
var noReply = errors.New("no response")

func closedStream(err error) error {
	if errors.Is(err, io.EOF) || errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE) {
		return noReply
	}
	return err
}

func forwardHTTP(host string, port int, httpHost, family string) error {
	c, _ := socksHost(socksAddr, 1, host, port)
	defer c.Close()
	if _, err := c.Write([]byte("GET / HTTP/1.0\r\nHost: " + httpHost + "\r\n\r\n")); err != nil {
		return closedStream(err)
	}
	data, err := io.ReadAll(c)
	if len(data) == 0 {
		if err == nil {
			return noReply
		}
		return closedStream(err)
	}
	if err != nil {
		return err
	}
	header, body, ok := bytes.Cut(data, []byte("\r\n\r\n"))
	if !ok || !bytes.HasPrefix(header, []byte("HTTP/1.0 200 ")) {
		return errors.New("invalid HTTP response")
	}
	return checkEcho(string(body), "vpsbox-native-ok", "", family)
}

func forwardUDP(host string, port int, family string) error {
	control, udpRelay := socksHost(socksAddr, 3, "0.0.0.0", 0)
	defer control.Close()
	u, err := net.Dial("udp", udpRelay)
	must(err)
	defer u.Close()
	must(u.SetDeadline(time.Now().Add(time.Second)))
	packet := append([]byte{0, 0, 0}, address(host, port)...)
	packet = append(packet, []byte("udp-native-ok")...)
	_, err = u.Write(packet)
	must(err)
	b := make([]byte, 2048)
	n, err := u.Read(b)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return noReply
	}
	if err != nil {
		return err
	}
	if n < 4 || !bytes.Equal(b[:3], []byte{0, 0, 0}) {
		return errors.New("invalid SOCKS UDP header")
	}
	offset := 0
	switch b[3] {
	case 1:
		offset = 8
	case 4:
		offset = 20
	case 3:
		if n > 4 {
			offset = 5 + int(b[4])
		}
	}
	if offset == 0 || n < offset+2 || int(binary.BigEndian.Uint16(b[offset:])) != port {
		return errors.New("invalid SOCKS UDP address")
	}
	return checkEcho(string(b[offset+2:n]), "", "udp-native-ok", family)
}

func forwardTLS(port int, name string) error {
	c, _ := socksHost(socksAddr, 1, "127.0.0.1", port)
	defer c.Close()
	// Local fixture certificate; the test varies SNI to exercise server-side sniffing.
	t := tls.Client(c, &tls.Config{ServerName: name, InsecureSkipVerify: true})
	defer t.Close()
	return closedStream(t.Handshake())
}

func checkEcho(data, prefix, suffix, family string) error {
	if data != prefix+"|ipv4|"+suffix && data != prefix+"|ipv6|"+suffix {
		return errors.New("invalid echo")
	}
	if family != "" && data != prefix+"|"+family+"|"+suffix {
		return fmt.Errorf("unexpected egress family, want %s", family)
	}
	return nil
}

type decision string

const (
	allow          decision = "allow"
	rejectCN       decision = "CN rule"
	rejectIPv6     decision = "IPv6 rule"
	missingIPv4DNS decision = "IPv4 NXDOMAIN"
	missingDualDNS decision = "dual-stack NXDOMAIN"
	noIPv4         decision = "no IPv4 answer"
)

// Fail closed if a different core changes its diagnostic format.
func observed(want decision, log string) bool {
	for _, line := range strings.Split(log, "\n") {
		switch want {
		case rejectCN, rejectIPv6:
			if strings.Contains(line, "router: match[") && strings.Contains(line, "=> reject") {
				if want == rejectCN && strings.Contains(line, "vpsbox-cn") || want == rejectIPv6 && strings.Contains(line, "ip_version=6") {
					return true
				}
			}
		case missingIPv4DNS, missingDualDNS:
			_, result, ok := strings.Cut(line, "lookup missing.native.test: ")
			if !ok {
				continue
			}
			// sing-box 1.14.9 reports both exchanges in either order. Never
			// accept one NXDOMAIN as proof that the other lookup also failed that way.
			switch strings.TrimSpace(result) {
			case "NXDOMAIN":
				return want == missingIPv4DNS
			case "(exchange6: NXDOMAIN | exchange4: NXDOMAIN)", "(exchange4: NXDOMAIN | exchange6: NXDOMAIN)":
				return want == missingDualDNS
			default:
				return false
			}
		case noIPv4:
			if strings.HasSuffix(line, "lookup aaaa.native.test: empty result") {
				return true
			}
		}
	}
	return false
}

type checks struct {
	server, client *process
	tcp, udp       int
	echo           echoFailures
}

func (p checks) live() {
	p.echo.check()
	p.server.check()
	p.client.check()
}

func (p checks) verify(label string, want decision, probe func() error) {
	p.live()
	p.server.logs(true)
	err := probe()
	p.live()
	if want == allow {
		if err != nil {
			panic(fmt.Sprintf("%s: expected forwarding: %v", label, err))
		}
		return
	}
	if err == nil {
		panic(fmt.Sprintf("%s: expected %s, got successful forwarding", label, want))
	}
	if err != noReply {
		panic(fmt.Sprintf("%s: expected %s, got %v", label, want, err))
	}
	// Wait briefly for the process output pipe, never accept a timeout by itself.
	for i := 0; i < 25; i++ {
		if observed(want, p.server.logs(false)) {
			return
		}
		p.live()
		time.Sleep(10 * time.Millisecond)
	}
	panic(fmt.Sprintf("%s: no server evidence for %s", label, want))
}

func (p checks) transfer(host string, want decision, family string) {
	if want != allow {
		family = ""
	}
	p.verify("TCP "+host, want, func() error { return forwardHTTP(host, p.tcp, "native.example", family) })
	p.verify("UDP "+host, want, func() error { return forwardUDP(host, p.udp, family) })
	fmt.Printf("PASS TCP/UDP %s (%s)\n", host, want)
}

func (p checks) ipPolicy(strategy string, cn bool, tcp4Port, tcp6Port int) {
	preferred := ""
	if strategy == "prefer_ipv4" || strategy == "ipv4_only" {
		preferred = "ipv4"
	}
	if strategy == "prefer_ipv6" {
		preferred = "ipv6"
	}
	ipv6, aaaa, blocked := allow, allow, allow
	missing := missingDualDNS
	if strategy == "ipv4_only" {
		ipv6, aaaa = rejectIPv6, noIPv4
		// CN filtering first resolves both families, even in IPv4-only mode.
		if !cn {
			missing = missingIPv4DNS
		}
	}
	if cn {
		blocked = rejectCN
	}
	p.transfer("127.0.0.1", allow, "ipv4")
	p.transfer("::1", ipv6, "ipv6")
	p.transfer("allowed.native.test", allow, "ipv4")
	p.transfer("aaaa.native.test", aaaa, "ipv6")
	p.transfer("dual.native.test", allow, preferred)
	p.transfer("missing.native.test", missing, "")
	p.transfer("127.0.0.2", blocked, "ipv4")
	p.transfer("blocked-domain.native.test", blocked, "ipv4")
	p.transfer("mixed.native.test", blocked, preferred)
	p.transfer("allowed.native.test", allow, "ipv4")
	if strategy == "prefer_ipv4" || strategy == "prefer_ipv6" {
		port, fallback := tcp6Port, "ipv6"
		if strategy == "prefer_ipv6" {
			port, fallback = tcp4Port, "ipv4"
		}
		p.verify("TCP fallback", allow, func() error { return forwardHTTP("dual.native.test", port, "native.example", fallback) })
		fmt.Printf("PASS TCP fallback to %s\n", fallback)
	}
}

func (p checks) policy(tlsPort int) {
	p.transfer("127.0.0.1", allow, "ipv4")
	p.transfer("allowed.native.test", allow, "ipv4")
	for _, host := range []string{"127.0.0.2", "::1", "blocked4.native.test", "blocked6.native.test", "mixed.native.test", "blocked-domain.native.test", "child.blocked-domain.native.test", "cn123.native.test"} {
		p.transfer(host, rejectCN, "")
	}
	p.transfer("missing.native.test", missingDualDNS, "")
	p.transfer("allowed.native.test", allow, "ipv4")
	for _, name := range []string{"allowed.native.test", "blocked-domain.native.test", "child.blocked-domain.native.test", "cn123.native.test", "allowed.native.test"} {
		want := rejectCN
		if name == "allowed.native.test" {
			want = allow
		}
		p.verify("HTTP "+name, want, func() error { return forwardHTTP("127.0.0.1", p.tcp, name, "ipv4") })
		p.verify("TLS "+name, want, func() error { return forwardTLS(tlsPort, name) })
		fmt.Printf("PASS HTTP/TLS sniff %s (%s)\n", name, want)
	}
}

var echoHandler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
	address := r.Context().Value(http.LocalAddrContextKey).(net.Addr).String()
	family := "ipv4"
	if strings.HasPrefix(address, "[") {
		family = "ipv6"
	}
	fmt.Fprint(w, "vpsbox-native-ok|"+family+"|")
})

// Workers report the first failure to the probe goroutine so its deferred
// cleanup still runs. Listener shutdown after the final check is silent.
type echoFailures chan error

func (f echoFailures) report(op string, addr net.Addr, err error) {
	select {
	case f <- fmt.Errorf("%s echo %s: %w", op, addr, err):
	default:
	}
}

func (f echoFailures) check() {
	select {
	case err := <-f:
		panic(err)
	default:
	}
}

func (f echoFailures) serveHTTP(l net.Listener, handler http.Handler) {
	addr := l.Addr()
	f.report("HTTP", addr, http.Serve(l, handler))
}

func (f echoFailures) serveUDP(udp net.PacketConn, family string) {
	addr := udp.LocalAddr()
	b := make([]byte, 2048)
	for {
		n, a, err := udp.ReadFrom(b)
		if err != nil {
			f.report("UDP read", addr, err)
			return
		}
		if _, err = udp.WriteTo(append([]byte("|"+family+"|"), b[:n]...), a); err != nil {
			f.report("UDP write", addr, err)
			return
		}
	}
}

func main() {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer cancel()
	run(ctx)
}

// The core also creates UDP sockets for outbound traffic. Limit those to
// loopback, even if an outbound uses an unconnected packet socket.
func bindLoopback(out obj) {
	out["inet4_bind_address"] = "127.0.0.1"
	out["inet6_bind_address"] = "::1"
}

func run(ctx context.Context) {
	bin, source, family := os.Args[1], os.Args[2], os.Args[3]
	mode, strategy := "basic", ""
	if len(os.Args) > 4 {
		mode = os.Args[4]
	}
	if len(os.Args) > 5 {
		strategy = os.Args[5]
	}
	ip := "127.0.0.1"
	if family == "ipv6" {
		ip = "::1"
	}
	preflight(ip)

	// The checked production templates remain unchanged across matrix entries.
	work, e := os.MkdirTemp(filepath.Dir(source), "probe-")
	must(e)
	defer os.RemoveAll(work)
	dir := filepath.Join(work, "server")
	must(os.Mkdir(dir, 0700))
	// Each transport needs a shared port for dual-stack address selection.
	echo := make(echoFailures, 1)
	tcpPort, udpPort := 0, 0
	for _, host := range []string{"127.0.0.1", "127.0.0.2", "::1"} {
		target, e := net.Listen("tcp", net.JoinHostPort(host, fmt.Sprint(tcpPort)))
		must(e)
		defer target.Close()
		tcpPort = target.Addr().(*net.TCPAddr).Port
		udp, e := net.ListenPacket("udp", net.JoinHostPort(host, fmt.Sprint(udpPort)))
		must(e)
		defer udp.Close()
		udpPort = udp.LocalAddr().(*net.UDPAddr).Port
		version := "ipv4"
		if host == "::1" {
			version = "ipv6"
		}
		go echo.serveUDP(udp, version)
		go echo.serveHTTP(target, echoHandler)
	}
	target4, e := net.Listen("tcp4", "127.0.0.1:0")
	must(e)
	defer target4.Close()
	target6, e := net.Listen("tcp6", "[::1]:0")
	must(e)
	defer target6.Close()
	go echo.serveHTTP(target4, echoHandler)
	go echo.serveHTTP(target6, echoHandler)
	key, e := rsa.GenerateKey(rand.Reader, 2048)
	must(e)
	cert := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "native.example"}, DNSNames: []string{"native.example"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, e := x509.CreateCertificate(rand.Reader, cert, cert, &key.PublicKey, key)
	must(e)
	pair, e := tls.X509KeyPair(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)}))
	must(e)
	reality, e := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS13, NextProtos: []string{"h2", "http/1.1"}})
	must(e)
	defer reality.Close()
	go echo.serveHTTP(reality, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, "reality-target") }))

	ss := readJSON(filepath.Join(source, "10-ss.json"))
	si := ss["inbounds"].([]any)[0].(map[string]any)
	si["listen"] = ip
	bindLoopback(ss["outbounds"].([]any)[0].(map[string]any))
	ss["log"] = obj{"level": "debug"}
	writeJSON(filepath.Join(dir, "10-ss.json"), ss)
	vless := readJSON(filepath.Join(source, "20-vless-reality.json"))
	vi := vless["inbounds"].([]any)[0].(map[string]any)
	vi["listen"] = ip
	bindLoopback(vless["outbounds"].([]any)[0].(map[string]any))
	vless["log"] = obj{"level": "debug"}
	vr := vi["tls"].(map[string]any)["reality"].(map[string]any)
	vr["handshake"] = obj{"server": "127.0.0.1", "server_port": reality.Addr().(*net.TCPAddr).Port}
	writeJSON(filepath.Join(dir, "20-vless-reality.json"), vless)
	if mode != "basic" {
		const policyFile = "30-egress-policy.json"
		config := obj{}
		if mode == "ip" && strategy == "default" {
			config["route"] = obj{"default_domain_resolver": "vpsbox-egress-dns"}
		} else {
			config = readJSON(filepath.Join(source, policyFile))
		}
		// Only loopback answers, including when a reject rule is broken.
		mixed := []string{"127.0.0.1", "::1"}
		if mode != "mixed" && strategy != "" {
			mixed[0] = "127.0.0.2"
		}
		config["dns"] = obj{"servers": []any{obj{"type": "hosts", "tag": "vpsbox-egress-dns", "predefined": obj{
			"allowed.native.test": []string{"127.0.0.1"}, "blocked4.native.test": []string{"127.0.0.2"},
			"blocked6.native.test": []string{"::1"}, "mixed.native.test": mixed,
			"aaaa.native.test": []string{"::1"}, "dual.native.test": []string{"127.0.0.1", "::1"},
			"blocked-domain.native.test": []string{"127.0.0.1"}, "child.blocked-domain.native.test": []string{"127.0.0.1"},
			"cn123.native.test": []string{"127.0.0.1"},
		}}}}
		writeJSON(filepath.Join(dir, policyFile), config)
	}
	raw, e := base64.RawURLEncoding.DecodeString(vr["private_key"].(string))
	must(e)
	priv, e := ecdh.X25519().NewPrivateKey(raw)
	must(e)
	must(exec.CommandContext(ctx, bin, "check", "-C", dir).Run())
	server := start(ctx, bin, "run", "-C", dir)
	defer server.stop()
	server.waitTCP(net.JoinHostPort(ip, "29101"))
	server.waitTCP(net.JoinHostPort(ip, "29102"))
	for _, protocol := range []string{"shadowsocks", "vless"} {
		port := 29101
		if protocol == "vless" {
			port = 29102
		}
		out := obj{"type": protocol, "server": ip, "server_port": port}
		bindLoopback(out)
		if protocol == "shadowsocks" {
			out["method"] = si["method"]
			out["password"] = si["password"]
		} else {
			out["uuid"] = vi["users"].([]any)[0].(map[string]any)["uuid"]
			out["flow"] = "xtls-rprx-vision"
			out["tls"] = obj{"enabled": true, "server_name": "native.example", "utls": obj{"enabled": true, "fingerprint": "chrome"}, "reality": obj{"enabled": true, "public_key": base64.RawURLEncoding.EncodeToString(priv.PublicKey().Bytes()), "short_id": vr["short_id"].([]any)[0]}}
		}
		client := filepath.Join(filepath.Dir(dir), "client.json")
		writeJSON(client, obj{"log": obj{"level": "info"}, "inbounds": []any{obj{"type": "socks", "listen": "127.0.0.1", "listen_port": 29103}}, "outbounds": []any{out}})
		func() {
			fmt.Printf("CHECK %s %s %s %s\n", protocol, family, mode, strategy)
			clientProcess := start(ctx, bin, "run", "-c", client)
			defer clientProcess.stop()
			clientProcess.waitTCP(socksAddr)
			p := checks{server, clientProcess, tcpPort, udpPort, echo}
			switch {
			case mode == "basic":
				p.transfer(ip, allow, family)
			case mode == "mixed":
				p.transfer("allowed.native.test", allow, "ipv4")
				p.transfer("mixed.native.test", rejectCN, "")
				p.transfer("allowed.native.test", allow, "ipv4")
			case strategy != "":
				p.ipPolicy(strategy, mode == "policy", target4.Addr().(*net.TCPAddr).Port, target6.Addr().(*net.TCPAddr).Port)
			default:
				p.policy(reality.Addr().(*net.TCPAddr).Port)
			}
			p.live()
		}()
	}
	server.check()
	echo.check()
}
