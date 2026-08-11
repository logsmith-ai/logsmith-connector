package main

import (
	"crypto/tls"
	"net"
	"testing"
	"time"
)

// TestDialTLSConnects starts a throwaway TLS listener and checks dialTLS reaches it.
func TestDialTLSConnects(t *testing.T) {
	cert := selfSignedCert(t)
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}})
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer ln.Close()
	go func() {
		c, err := ln.Accept()
		if err == nil {
			_ = c.(*tls.Conn).Handshake()
			time.Sleep(50 * time.Millisecond)
			_ = c.Close()
		}
	}()

	conn, err := dialTLS(ln.Addr().String(), true)
	if err != nil {
		t.Fatalf("dialTLS: %v", err)
	}
	_ = conn.Close()
	var _ net.Conn = conn
}

func TestParseOptionsUsesEnvironmentFallbacks(t *testing.T) {
	getenv := func(key string) string {
		return map[string]string{
			"LOGSMITH_SERVER": "tunnel.logsmith.ai:8443",
			"LOGSMITH_TOKEN":  "env-token",
		}[key]
	}
	opts, err := parseOptions(nil, getenv)
	if err != nil {
		t.Fatalf("parseOptions: %v", err)
	}
	if opts.server != "tunnel.logsmith.ai:8443" || opts.token != "env-token" {
		t.Fatalf("unexpected options: %+v", opts)
	}
}

func TestParseOptionsFlagsOverrideEnvironment(t *testing.T) {
	getenv := func(key string) string {
		return map[string]string{
			"LOGSMITH_SERVER": "env-server:8443",
			"LOGSMITH_TOKEN":  "env-token",
		}[key]
	}
	opts, err := parseOptions(
		[]string{"--server", "flag-server:8443", "--token", "flag-token", "--insecure"},
		getenv,
	)
	if err != nil {
		t.Fatalf("parseOptions: %v", err)
	}
	if opts.server != "flag-server:8443" || opts.token != "flag-token" || !opts.insecure {
		t.Fatalf("unexpected options: %+v", opts)
	}
}

func TestParseOptionsRequiresServerAndToken(t *testing.T) {
	_, err := parseOptions(nil, func(string) string { return "" })
	if err == nil || err.Error() != "--server and --token are required (or set LOGSMITH_SERVER and LOGSMITH_TOKEN)" {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestParseOptionsVersionNeedsNoEnrollmentValues(t *testing.T) {
	opts, err := parseOptions([]string{"--version"}, func(string) string { return "" })
	if err != nil {
		t.Fatalf("parseOptions: %v", err)
	}
	if !opts.showVersion {
		t.Fatalf("expected showVersion, got %+v", opts)
	}
}
