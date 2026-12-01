// gw is the G0 prototype of the gateway's TLS side: TLS 1.3 terminated in this process, one listener that
// answers TLS-ALPN-01 challenges and serves normal traffic, ACME issuance (DNS-01 or TLS-ALPN-01) and
// renewal with a hot certificate swap, and an outbound Noise tunnel to the forwarder. No MCP, no auth.
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/rand/v2"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"gatewayg0/tunnel"
)

var (
	name      = flag.String("name", "gw.g0.test", "the one DNS name served")
	state     = flag.String("state", "/tmp/gw-state", "state directory: account key, certificate, key, order URL")
	directory = flag.String("directory", "", "ACME directory URL")
	caBundle  = flag.String("ca-bundle", "", "PEM roots to trust for the ACME directory's own TLS")
	challenge = flag.String("challenge", "dns01", "dns01 | alpn01")
	challtest = flag.String("challtest", "", "test DNS server management URL (dns01), e.g. http://192.168.64.3:8055")
	listen    = flag.String("listen", ":443", "direct TLS listener (empty disables; R1)")
	edgeAddr  = flag.String("edge", "", "forwarder tunnel address to dial out to (R2), e.g. 192.168.64.4:7443")
	keyPath   = flag.String("key", "", "gateway static key file for the tunnel")
	edgePub   = flag.String("edge-pub", "", "forwarder's pinned static public key, hex")
	keygen    = flag.String("keygen", "", "write a new tunnel static key to this path, print the public key, exit")
	renewFrac = flag.Float64("renew-fraction", 1.0/3, "renew when the remaining lifetime falls below this fraction of the total")
	retryBase = flag.Duration("renew-retry", 5*time.Second, "first retry delay after a failed renewal (doubles, capped at 8x)")
	exitAfter = flag.Bool("exit-after-issue", false, "exit after the first certificate is issued (experiment 1 timing)")
	wanDelay  = flag.Duration("wan-delay", 0, "emulate this one way delay on the tunnel read side")
	pingEvery = flag.Duration("ping", 5*time.Second, "tunnel keepalive interval")
	window    = flag.Uint("window", 256<<10, "per stream receive window")
	maxData   = flag.Int("max-data", 16<<10, "largest DATA frame")
	noSNI     = flag.Bool("serve-without-sni", false, "TEST ONLY: answer a ClientHello with no SNI (tlsfuzzer cannot send one) instead of refusing it")
)

const marker = "G0-PLAINTEXT-MARKER-4f1c9e"

type gateway struct {
	cur       atomic.Pointer[tls.Certificate]
	alpn      sync.Map
	iss       *issuer
	roots     *x509.CertPool
	conns     chanListener
	renewNow  chan struct{}
	tunSess   atomic.Pointer[tunnel.Session]
	renewals  atomic.Int64
	failures  atomic.Int64
	hsCount   atomic.Int64
	alpnCount atomic.Int64
}

func main() {
	flag.Parse()
	if *keygen != "" {
		pub, err := tunnel.GenerateKey(*keygen)
		if err != nil {
			log.Fatal(err)
		}
		fmt.Println(pub)
		return
	}
	g := &gateway{renewNow: make(chan struct{}, 1), conns: chanListener{ch: make(chan net.Conn), done: make(chan struct{})}}
	if *caBundle != "" {
		b, err := os.ReadFile(*caBundle)
		if err != nil {
			log.Fatal(err)
		}
		g.roots = x509.NewCertPool()
		g.roots.AppendCertsFromPEM(b)
	}
	iss, err := newIssuer(*state, *directory, *name, *challenge, *challtest, g.roots, &g.alpn)
	if err != nil {
		log.Fatal(err)
	}
	g.iss = iss
	if c, err := loadCert(*state); err == nil {
		g.cur.Store(c)
		log.Printf("loaded persisted certificate serial %s notAfter %s", serialOf(c), c.Leaf.NotAfter.Format(time.RFC3339))
	}

	// The same listener serves normal traffic and TLS-ALPN-01 challenges.
	cfg := &tls.Config{
		MinVersion: tls.VersionTLS13,
		NextProtos: []string{"h2", "http/1.1"},
		GetConfigForClient: func(h *tls.ClientHelloInfo) (*tls.Config, error) {
			g.hsCount.Add(1)
			if len(h.SupportedProtos) == 1 && h.SupportedProtos[0] == "acme-tls/1" {
				v, ok := g.alpn.Load(h.ServerName)
				if !ok {
					return nil, fmt.Errorf("no challenge pending for %q", h.ServerName)
				}
				g.alpnCount.Add(1)
				log.Printf("alpn01: challenge handshake for %q from %s", h.ServerName, h.Conn.RemoteAddr())
				return &tls.Config{MinVersion: tls.VersionTLS13, NextProtos: []string{"acme-tls/1"}, Certificates: []tls.Certificate{*v.(*tls.Certificate)}}, nil
			}
			return nil, nil
		},
		GetCertificate: func(h *tls.ClientHelloInfo) (*tls.Certificate, error) {
			if h.ServerName != *name && !(h.ServerName == "" && *noSNI) {
				log.Printf("refusing handshake from %s: server name %q (the one name served is %q)", h.Conn.RemoteAddr(), h.ServerName, *name)
				return nil, fmt.Errorf("unrecognized name %q", h.ServerName)
			}
			c := g.cur.Load()
			if c == nil {
				return nil, errors.New("no certificate yet")
			}
			return c, nil
		},
	}
	mux := http.NewServeMux()
	g.routes(mux)
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second, ErrorLog: log.New(io.Discard, "", 0)}
	tl := tls.NewListener(&g.conns, cfg)
	go srv.Serve(tl)

	if *listen != "" {
		l, err := net.Listen("tcp", *listen)
		if err != nil {
			log.Fatal(err)
		}
		log.Printf("direct listener on %s", l.Addr())
		go func() {
			for {
				c, err := l.Accept()
				if err != nil {
					log.Fatal(err)
				}
				g.conns.push(c)
			}
		}()
	}
	if *edgeAddr != "" {
		go g.tunnelLoop()
	}
	sig := make(chan os.Signal, 4)
	signal.Notify(sig, syscall.SIGUSR1, syscall.SIGUSR2)
	go func() {
		for s := range sig {
			if s == syscall.SIGUSR1 { // drop the tunnel
				if t := g.tunSess.Load(); t != nil {
					log.Printf("SIGUSR1: dropping the tunnel")
					t.Close()
				}
			} else { // renew now
				log.Printf("SIGUSR2: renewal requested")
				select {
				case g.renewNow <- struct{}{}:
				default:
				}
			}
		}
	}()
	g.renewLoop()
}

// ---- certificates ----

func serialOf(c *tls.Certificate) string { return hex.EncodeToString(c.Leaf.SerialNumber.Bytes())[:12] }

func loadCert(dir string) (*tls.Certificate, error) {
	c, err := tls.LoadX509KeyPair(filepath.Join(dir, "chain.pem"), filepath.Join(dir, "key.pem"))
	if err != nil {
		return nil, err
	}
	c.Leaf, err = x509.ParseCertificate(c.Certificate[0])
	return &c, err
}

func persist(dir string, chain [][]byte, key *ecdsa.PrivateKey) error {
	var pb []byte
	for _, d := range chain {
		pb = append(pb, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: d})...)
	}
	kd, _ := x509.MarshalECPrivateKey(key)
	if err := writeAtomic(filepath.Join(dir, "key.pem"), pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: kd}), 0o600); err != nil {
		return err
	}
	return writeAtomic(filepath.Join(dir, "chain.pem"), pb, 0o644)
}

func (g *gateway) issueOnce(ctx context.Context) error {
	chain, key, err := g.iss.issue(ctx)
	if err != nil {
		return err
	}
	if err := persist(g.iss.dir, chain, key); err != nil {
		return err
	}
	c, err := loadCert(g.iss.dir)
	if err != nil {
		return err
	}
	old := g.cur.Swap(c) // hot swap: new handshakes pick it up, established connections are untouched
	g.renewals.Add(1)
	log.Printf("certificate swapped: serial %s notBefore %s notAfter %s (previous %v)", serialOf(c),
		c.Leaf.NotBefore.Format(time.RFC3339), c.Leaf.NotAfter.Format(time.RFC3339), old != nil)
	return nil
}

func (g *gateway) renewLoop() {
	retry := time.Duration(0)
	next := time.Now()
	for {
		force := false
		select {
		case <-time.After(500 * time.Millisecond):
		case <-g.renewNow:
			force = true
		}
		c := g.cur.Load()
		due := c == nil
		if c != nil {
			total := c.Leaf.NotAfter.Sub(c.Leaf.NotBefore)
			due = time.Until(c.Leaf.NotAfter) <= time.Duration(float64(total)**renewFrac)
		}
		if !(due || force) || (time.Now().Before(next) && !force) {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
		err := g.issueOnce(ctx)
		cancel()
		if err != nil {
			g.failures.Add(1)
			if retry == 0 {
				retry = *retryBase
			} else {
				retry = min(retry*2, 8**retryBase)
			}
			next = time.Now().Add(retry)
			left := "none"
			if c != nil {
				left = time.Until(c.Leaf.NotAfter).Round(time.Second).String()
			}
			log.Printf("renewal FAILED: %v; keep serving serial %v, %s left; retry in %s", err, serialStr(c), left, retry)
			continue
		}
		retry, next = 0, time.Time{}
		if *exitAfter {
			log.Printf("exit-after-issue")
			os.Exit(0)
		}
	}
}

func serialStr(c *tls.Certificate) string {
	if c == nil {
		return "none"
	}
	return serialOf(c)
}

// ---- tunnel client ----

func (g *gateway) tunnelLoop() {
	k, err := tunnel.LoadKey(*keyPath)
	if err != nil {
		log.Fatal(err)
	}
	pub, err := hex.DecodeString(*edgePub)
	if err != nil {
		log.Fatal(err)
	}
	backoff := 200 * time.Millisecond
	for {
		t0 := time.Now()
		err := func() error {
			c, err := net.DialTimeout("tcp", *edgeAddr, 5*time.Second)
			if err != nil {
				return err
			}
			sec, err := tunnel.DialHandshake(c, k, pub)
			if err != nil {
				c.Close()
				return err
			}
			opt := tunnel.DefaultOptions()
			opt.Window, opt.MaxData, opt.PingInterval = uint32(*window), *maxData, *pingEvery
			if *wanDelay > 0 {
				opt.WrapConn = func(c net.Conn) net.Conn { return tunnel.DelayReads(c, *wanDelay) }
			}
			s, err := tunnel.NewSession(c, sec, opt)
			if err != nil {
				return err
			}
			g.tunSess.Store(s)
			log.Printf("tunnel up to %s (dial+handshake %d ms)", *edgeAddr, time.Since(t0).Milliseconds())
			go func() {
				for {
					st, err := s.Accept()
					if err != nil {
						return
					}
					g.conns.push(st)
				}
			}()
			<-s.Done()
			return fmt.Errorf("session ended: %v", s.Err())
		}()
		if time.Since(t0) > 10*time.Second {
			backoff = 200 * time.Millisecond
		}
		d := backoff/2 + time.Duration(rand.Int64N(int64(backoff/2)+1)) // jitter
		log.Printf("tunnel down: %v; redial in %s", err, d.Round(time.Millisecond))
		time.Sleep(d)
		backoff = min(backoff*2, 5*time.Second)
	}
}

// chanListener merges the direct listener and the tunnel into the one stream of connections the TLS layer sees.
type chanListener struct {
	ch   chan net.Conn
	done chan struct{}
	once sync.Once
}

func (l *chanListener) push(c net.Conn) {
	select {
	case l.ch <- c:
	case <-l.done:
		c.Close()
	}
}
func (l *chanListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.ch:
		return c, nil
	case <-l.done:
		return nil, net.ErrClosed
	}
}
func (l *chanListener) Close() error   { l.once.Do(func() { close(l.done) }); return nil }
func (l *chanListener) Addr() net.Addr { return &net.TCPAddr{} }

// ---- handlers ----

func (g *gateway) routes(mux *http.ServeMux) {
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Strict-Transport-Security", "max-age=63072000")
		c := g.cur.Load()
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"marker": marker, "remote": r.RemoteAddr, "sni": r.TLS.ServerName, "tls": tls.VersionName(r.TLS.Version),
			"cipher": tls.CipherSuiteName(r.TLS.CipherSuite), "alpn": r.TLS.NegotiatedProtocol, "proto": r.Proto, "serial": serialStr(c),
			"renewals": g.renewals.Load(), "alpn_challenges": g.alpnCount.Load(),
		})
	})
	mux.HandleFunc("/ping", func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "pong\n") })
	mux.HandleFunc("/bulk", func(w http.ResponseWriter, r *http.Request) { // download n bytes
		n, _ := strconv.ParseInt(r.URL.Query().Get("n"), 10, 64)
		w.Header().Set("Content-Length", strconv.FormatInt(n, 10))
		buf := make([]byte, 32<<10)
		for n > 0 {
			k := min(int64(len(buf)), n)
			if _, err := w.Write(buf[:k]); err != nil {
				return
			}
			n -= k
		}
	})
	mux.HandleFunc("/up", func(w http.ResponseWriter, r *http.Request) { // upload sink
		n, _ := io.Copy(io.Discard, r.Body)
		fmt.Fprintf(w, "%d\n", n)
	})
	mux.HandleFunc("/hold", func(w http.ResponseWriter, r *http.Request) { // slow stream: one line per interval
		secs, _ := strconv.Atoi(r.URL.Query().Get("secs"))
		every, _ := strconv.Atoi(r.URL.Query().Get("ms"))
		if every == 0 {
			every = 200
		}
		fl := w.(http.Flusher)
		end := time.Now().Add(time.Duration(secs) * time.Second)
		for i := 0; time.Now().Before(end); i++ {
			if _, err := fmt.Fprintf(w, "tick %d %s\n", i, marker); err != nil {
				return
			}
			fl.Flush()
			select {
			case <-r.Context().Done():
				return
			case <-time.After(time.Duration(every) * time.Millisecond):
			}
		}
	})
}
