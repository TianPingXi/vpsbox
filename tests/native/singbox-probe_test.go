package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"
)

func expectFailure(t *testing.T, want string, f func()) {
	t.Helper()
	defer func() {
		got := recover()
		if got == nil || !strings.Contains(fmt.Sprint(got), want) {
			t.Fatalf("expected failure containing %q, got %v", want, got)
		}
	}()
	f()
}

func TestDecisionEvidence(t *testing.T) {
	const cn = "router: match[0] rule_set=vpsbox-cn => reject"
	for _, tc := range []struct {
		want decision
		line string
	}{
		{rejectCN, cn},
		{rejectIPv6, "router: match[0] ip_version=6 => reject"},
		{missingIPv4DNS, "router: lookup missing.native.test: NXDOMAIN"},
		{missingDualDNS, "router: lookup missing.native.test: (exchange6: NXDOMAIN | exchange4: NXDOMAIN)"},
		{missingDualDNS, "router: lookup missing.native.test: (exchange4: NXDOMAIN | exchange6: NXDOMAIN)"},
		{noIPv4, "router: lookup aaaa.native.test: empty result"},
	} {
		for _, other := range []decision{rejectCN, rejectIPv6, missingIPv4DNS, missingDualDNS, noIPv4} {
			if observed(other, tc.line) != (other == tc.want) {
				t.Fatalf("%q incorrectly classified for %s", tc.line, other)
			}
		}
	}
	p := checks{server: &process{}, client: &process{}}
	p.verify("blocked", rejectCN, func() error {
		fmt.Fprintln(p.server, cn)
		return noReply
	})
	// A previous rejection must not turn a later timeout into a pass.
	expectFailure(t, "no server evidence", func() {
		p.verify("timeout", rejectCN, func() error { return noReply })
	})
	for _, err := range []error{nil, errors.New("invalid echo"), os.ErrDeadlineExceeded} {
		expectFailure(t, "expected CN rule", func() {
			p.verify("broken", rejectCN, func() error {
				fmt.Fprintln(p.server, cn)
				return err
			})
		})
	}
	expectFailure(t, "expected forwarding", func() {
		p.verify("control", allow, func() error { return noReply })
	})
}

func TestRejectMixedDNSFailures(t *testing.T) {
	for _, result := range []string{
		"(exchange6: NXDOMAIN | exchange4: timeout)",
		"(exchange4: SERVFAIL | exchange6: NXDOMAIN)",
		"(exchange4: NXDOMAIN | exchange4: NXDOMAIN)",
		"(exchange6: NXDOMAIN)",
		"NXDOMAIN followed by another error",
	} {
		line := "router: lookup missing.native.test: " + result
		if observed(missingIPv4DNS, line) || observed(missingDualDNS, line) {
			t.Errorf("accepted unexpected lookup result: %s", result)
		}
	}
}

func TestEcho(t *testing.T) {
	for _, tc := range []struct{ data, family string }{
		{"vpsbox-native-ok|ipv6|", "ipv4"},
		{"vpsbox-native-ok|invalid|", ""},
		{"vpsbox-native-ok|ipv4|extra", "ipv4"},
	} {
		if err := checkEcho(tc.data, "vpsbox-native-ok", "", tc.family); err == nil || err == noReply {
			t.Fatalf("invalid echo did not fail: %q", tc.data)
		}
	}
}

type failedUDPWrite struct{ net.PacketConn }

func (u failedUDPWrite) ReadFrom(b []byte) (int, net.Addr, error) {
	return copy(b, "test"), u.LocalAddr(), nil
}

func (u failedUDPWrite) WriteTo([]byte, net.Addr) (int, error) {
	return 0, errors.New("injected write failure")
}

func TestEchoFailures(t *testing.T) {
	p := checks{server: &process{}, client: &process{}, echo: make(echoFailures, 1)}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	u, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		l.Close()
		t.Fatal(err)
	}
	defer u.Close()
	// Inject an early listener close while the probe is still checking health.
	l.Close()
	p.echo.serveHTTP(l, echoHandler)
	expectFailure(t, "HTTP echo "+l.Addr().String(), p.live)
	p.echo.serveUDP(failedUDPWrite{u}, "ipv4")
	expectFailure(t, "UDP write echo "+u.LocalAddr().String()+": injected write failure", p.live)
	u.Close()
	p.echo.serveUDP(u, "ipv4")
	expectFailure(t, "UDP read echo "+u.LocalAddr().String(), p.live)
}

func TestBadSOCKS(t *testing.T) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go func() {
		c, err := l.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		if _, err := io.ReadFull(c, make([]byte, 3)); err != nil {
			return
		}
		c.Write([]byte{5, 255})
	}()
	expectFailure(t, "SOCKS authentication", func() {
		socksHost(l.Addr().String(), 1, "127.0.0.1", 80)
	})
}

func TestExitedProcess(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	child := start(ctx, os.Args[0], "-test.run=^$", "-test.count=1")
	defer child.stop()
	select {
	case <-child.done:
	case <-ctx.Done():
		t.Fatal("child did not exit")
	}
	for _, p := range []checks{{server: child, client: &process{}}, {server: &process{}, client: child}} {
		expectFailure(t, "exited unexpectedly", p.live)
	}
}
