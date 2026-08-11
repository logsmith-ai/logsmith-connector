package main

import (
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"time"

	"github.com/logsmith-ai/logsmith-connector/connector"
)

// Build metadata, stamped at release time via -ldflags by GoReleaser.
var (
	version = "dev"
	commit  = "none"
	date    = "unknown"
)

func dialTLS(server string, insecure bool) (net.Conn, error) {
	return tls.DialWithDialer(
		&net.Dialer{Timeout: 10 * time.Second},
		"tcp", server,
		&tls.Config{InsecureSkipVerify: insecure}, //nolint:gosec // gated behind --insecure dev flag
	)
}

type options struct {
	server      string
	token       string
	insecure    bool
	showVersion bool
}

func parseOptions(args []string, getenv func(string) string) (options, error) {
	fs := flag.NewFlagSet("logsmith-connector", flag.ContinueOnError)
	server := fs.String("server", "", "tunnel-server host:port")
	token := fs.String("token", "", "enrollment token")
	insecure := fs.Bool("insecure", false, "skip TLS verification (dev only)")
	showVersion := fs.Bool("version", false, "print version and exit")
	if err := fs.Parse(args); err != nil {
		return options{}, err
	}
	if *server == "" {
		*server = getenv("LOGSMITH_SERVER")
	}
	if *token == "" {
		*token = getenv("LOGSMITH_TOKEN")
	}
	opts := options{server: *server, token: *token, insecure: *insecure, showVersion: *showVersion}
	if opts.showVersion {
		return opts, nil
	}
	if opts.server == "" || opts.token == "" {
		return options{}, errors.New("--server and --token are required (or set LOGSMITH_SERVER and LOGSMITH_TOKEN)")
	}
	return opts, nil
}

func main() {
	opts, err := parseOptions(os.Args[1:], os.Getenv)
	if err != nil {
		log.Fatal(err)
	}

	if opts.showVersion {
		fmt.Printf("logsmith-connector %s (commit %s, built %s)\n", version, commit, date)
		os.Exit(0)
	}

	for { // reconnect loop
		conn, err := dialTLS(opts.server, opts.insecure)
		if err != nil {
			log.Printf("dial %s: %v; retrying in 5s", opts.server, err)
			time.Sleep(5 * time.Second)
			continue
		}
		log.Printf("connected to %s", opts.server)
		if err := connector.Run(conn, connector.Options{Token: opts.token}); err != nil {
			log.Printf("session ended: %v; reconnecting in 5s", err)
		}
		time.Sleep(5 * time.Second)
	}
}
